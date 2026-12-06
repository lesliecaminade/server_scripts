#!/usr/bin/env bash
# Mounts a USB drive again after it dropped off the USB bus and came back.
#
# Usage: usb-remount.sh MOUNTPOINT        (for example /mnt/ssd-black)
#
# Started by usb-remount@.service each time the drive's device appears (at boot
# and after a reconnect). The mount point must have a UUID= line in /etc/fstab.
#
# 1. If the mount point is mounted once, from the drive, and can be written to: nothing to do.
# 2. Otherwise it lazily unmounts what is there (a dead mount of the old device,
#    or several mounts stacked on top of each other),
# 3. runs `e2fsck -p` (the journal is often aborted when the drive drops),
# 4. mounts it again from /etc/fstab and checks that it can be written to,
# 5. emails the result (through backups/backup_status_email.py, queued if offline).
#
# mergerfs finds its branches by path, so the /mnt/hdd-stripe pool sees the new
# mount at once. Nothing else has to be restarted.
set -uo pipefail

MNT="${1:?usage: $0 MOUNTPOINT}"
MNT="${MNT%/}"
LOG_DIR=/home/leslie/.local/log
LOG="$LOG_DIR/usb-remount.log"
EMAIL_DIR=/home/leslie/scripts/backups
HOST=$(hostname)

mkdir -p "$LOG_DIR"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') [$MNT] $*" | tee -a "$LOG"; }

email() {  # email SUBJECT BODY
    local r
    r=$(python3 - "$1" "$2" 2>&1 <<EOF
import sys
sys.path.insert(0, "$EMAIL_DIR")
import backup_status_email as m
rc = m.send_or_queue(sys.argv[1], sys.argv[2])
print({0: "sent", 1: "queued (offline)"}.get(rc, "not sent"))
sys.exit(0 if rc in (0, 1) else 1)
EOF
) && log "Email $r: $1" || log "WARNING: email not sent or queued: $1 ($r)"
}

# One run at a time per mount point.
exec 9>"/run/usb-remount-$(systemd-escape -p "$MNT").lock"
flock 9

UUID=$(awk -v m="$MNT" '$1 !~ /^#/ && $2 == m && $1 ~ /^UUID=/ { sub(/^UUID=/, "", $1); print $1; exit }' /etc/fstab)
if [ -z "$UUID" ]; then
    log "ERROR: no UUID= line for $MNT in /etc/fstab"
    exit 1
fi
DEV_LINK=/dev/disk/by-uuid/$UUID

# udev may still be creating the link.
for _ in $(seq 30); do [ -e "$DEV_LINK" ] && break; sleep 1; done
if [ ! -e "$DEV_LINK" ]; then
    log "Drive $UUID is not connected. Nothing to do."
    exit 0
fi
DEV=$(readlink -f "$DEV_LINK")

writable() {
    local f="$MNT/.usb-remount-check"
    timeout 15 touch "$f" 2>/dev/null && timeout 15 rm -f "$f" 2>/dev/null
}

mapfile -t SOURCES < <(findmnt -n -o SOURCE --mountpoint "$MNT")
if [ "${#SOURCES[@]}" -eq 1 ] && [ "${SOURCES[0]}" = "$DEV" ] && writable; then
    log "Mounted and working ($DEV). Nothing to do."
    exit 0
fi

log "Not healthy: mounts here: ${SOURCES[*]:-none}; drive is now $DEV. Mounting it again."
KLOG=$(journalctl -k --since "-15min" --no-pager -o short 2>/dev/null \
       | grep -E "USB disconnect|disabled by hub|EMI|EXT4-fs (error|\(.*\): (shut|I/O|recovery|mounted))|Aborting journal" \
       | tail -20)

# Take away everything mounted here. A lazy unmount also works when the old
# device is gone and the mount is busy (mergerfs keeps files open on it).
for _ in $(seq 10); do
    mountpoint -q "$MNT" || break
    umount -l "$MNT" || break
done
if mountpoint -q "$MNT"; then
    log "ERROR: could not unmount $MNT"
    email "[$HOST] $MNT: could not be mounted again" "The USB drive for $MNT came back as $DEV, but the old mount could not be removed.
Mount it by hand: umount -l $MNT; e2fsck -p $DEV; mount $MNT

Kernel log:
$KLOG"
    exit 1
fi

# e2fsck only when nothing holds the device. If the same device was mounted here
# (healthy, only stacked), its file system stays alive after the lazy unmount
# while mergerfs has files open on it: checking a live file system would damage it.
if python3 -c 'import os,sys; os.close(os.open(sys.argv[1], os.O_RDONLY | os.O_EXCL))' "$DEV" 2>/dev/null; then
    log "Running e2fsck -p $DEV"
    FSCK_OUT=$(e2fsck -p "$DEV" 2>&1); FSCK_RC=$?
    echo "$FSCK_OUT" | sed 's/^/    /' >> "$LOG"
    log "e2fsck exit code $FSCK_RC"
else
    FSCK_OUT="(skipped: $DEV is still in use by its earlier mount, so it was not checked)"; FSCK_RC=0
    log "e2fsck skipped: $DEV is still in use by its earlier mount"
fi
if [ "$FSCK_RC" -ge 4 ]; then
    log "ERROR: e2fsck could not fix the file system on its own. NOT mounting it."
    email "[$HOST] $MNT: file system needs a manual check" "The USB drive for $MNT dropped off and came back as $DEV.
e2fsck -p found problems it will not fix on its own (exit code $FSCK_RC), so $MNT is NOT mounted.
Files on it are missing from /mnt/hdd-stripe until it is fixed.

Fix it by hand:
  e2fsck -f $DEV      # answer the questions, or use -y
  mount $MNT

e2fsck output:
$FSCK_OUT

Kernel log:
$KLOG"
    exit 1
fi

if ! mount "$MNT"; then
    log "ERROR: mount $MNT failed"
    email "[$HOST] $MNT: could not be mounted again" "The USB drive for $MNT came back as $DEV, e2fsck passed (exit code $FSCK_RC), but 'mount $MNT' failed.
See $LOG and journalctl -k.

Kernel log:
$KLOG"
    exit 1
fi
systemctl reset-failed "$(systemd-escape -p --suffix=mount "$MNT")" 2>/dev/null || true

if ! writable; then
    log "ERROR: $MNT is mounted again but cannot be written to"
    email "[$HOST] $MNT: mounted again but not writable" "See $LOG and journalctl -k."
    exit 1
fi

log "Mounted again from $DEV and working."
email "[$HOST] $MNT: USB drive dropped off and was mounted again" "The USB drive for $MNT dropped off the USB bus and came back as $DEV.
It was mounted again (e2fsck output below). The /mnt/hdd-stripe pool sees it again.

If this keeps happening, the drive is losing power or signal: plug its adapter into a port on the
server or into a powered hub, or try another cable.

Kernel log:
$KLOG

e2fsck output:
$FSCK_OUT"
exit 0
