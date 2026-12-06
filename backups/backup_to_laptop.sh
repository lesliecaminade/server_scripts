#!/bin/bash
set -Eeuo pipefail

# Load shared configuration from a separate, gitignored file.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$SCRIPT_DIR/.env.b2" ]]; then
    # shellcheck source=/dev/null
    source "$SCRIPT_DIR/.env.b2"
else
    echo "Missing credentials file: $SCRIPT_DIR/.env.b2" >&2
    exit 1
fi

LAPTOP_USER="leslie"
LAPTOP_HOST="leslie-ideapad-slim-5-light-14abr8"
LAPTOP_REPO_PATH="/home/leslie/backups/leslie-fileserver/restic"
REPO="sftp:${LAPTOP_USER}@${LAPTOP_HOST}:${LAPTOP_REPO_PATH}"

BACKUP_PATHS=(
    /etc
    /home/leslie
    /var/lib/docker/volumes/paperless-ngx_pgdata
    /mnt/hdd-stripe/hdd-black/paperless
    /mnt/hdd-stripe/hdd-red/torrents
)

LOG_DIR="/home/leslie/.local/log"
LOG_FILE="$LOG_DIR/backup_to_laptop.log"
LAST_SUCCESS_FILE="$LOG_DIR/backup_to_laptop.last"
mkdir -p "$LOG_DIR"

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG_FILE"
}

format_duration() {
    local seconds="$1"
    printf '%dh%02dm%02ds' $((seconds / 3600)) $(((seconds % 3600) / 60)) $((seconds % 60))
}

on_error() {
    local exit_code=$?
    log "ERROR: '$BASH_COMMAND' failed with exit code $exit_code (line $1), aborting backup"
    exit "$exit_code"
}
trap 'on_error $LINENO' ERR

run_step() {
    local name="$1"
    shift
    local start=$SECONDS
    log "Starting: $name"
    "$@" || {
        local exit_code=$?
        log "ERROR: $name failed with exit code $exit_code after $(format_duration $((SECONDS - start))), aborting backup"
        exit "$exit_code"
    }
    log "Finished: $name in $(format_duration $((SECONDS - start)))"
}

# Runs "restic backup". Exit code 3 means restic wrote a snapshot but could not
# read some source files (for example files that changed or vanished during the
# run). The snapshot is usable, so this is a warning and the run continues with
# forget/prune and the success timestamp. Any other failure still aborts. The
# stderr of restic is copied into the log so the cause of a failure is kept.
run_restic_backup() {
    local start=$SECONDS
    local exit_code=0
    local err
    err=$(mktemp)
    log "Starting: restic backup"
    restic "$@" 2> "$err" || exit_code=$?
    cat "$err" >&2
    if (( exit_code != 0 )); then
        tail -n 20 "$err" | while IFS= read -r line; do log "  restic: $line"; done
    fi
    rm -f "$err"
    if (( exit_code == 0 )); then
        log "Finished: restic backup in $(format_duration $((SECONDS - start)))"
    elif (( exit_code == 3 )); then
        log "WARNING: restic backup created a snapshot but could not read some files (exit code 3) after $(format_duration $((SECONDS - start))), continuing"
    else
        log "ERROR: restic backup failed with exit code $exit_code after $(format_duration $((SECONDS - start))), aborting backup"
        exit "$exit_code"
    fi
}

# The laptop is often switched off or asleep (for example in the morning). This
# backup is optional, so an unreachable laptop is not an error: the script
# exits with EXIT_TARGET_OFFLINE, which daily.sh logs as a skip.
EXIT_TARGET_OFFLINE=75

laptop_is_online() {
    timeout 10 bash -c 'exec 3<>"/dev/tcp/$1/22"' _ "$LAPTOP_HOST" 2>/dev/null
}

check_laptop_online() {
    if ! laptop_is_online; then
        log "Laptop $LAPTOP_HOST is offline, skipping the optional laptop backup"
        exit "$EXIT_TARGET_OFFLINE"
    fi
}

check_last_run() {
    local interval_seconds=86400
    if [[ -f "$LAST_SUCCESS_FILE" ]]; then
        local last_ts now_ts elapsed
        last_ts=$(stat -c %Y "$LAST_SUCCESS_FILE")
        now_ts=$(date +%s)
        elapsed=$((now_ts - last_ts))
        local hours=$((elapsed / 3600))
        local minutes=$(((elapsed % 3600) / 60))
        if (( elapsed < interval_seconds )); then
            log "Skipping backup because last successful run was ${hours}h${minutes}m ago"
            exit 0
        fi
        log "Last successful run was ${hours}h${minutes}m ago, proceeding"
    else
        log "No previous successful run recorded, proceeding"
    fi
}

unlock_stale_locks() {
    local repo="$1"
    local max_age_seconds=86400
    local now_ts lock_id lock_time lock_ts age
    local lock_count=0
    now_ts=$(date +%s)
    for lock_id in $(restic -r "$repo" list locks 2>/dev/null || true); do
        lock_count=$((lock_count + 1))
        lock_time=$(restic -r "$repo" cat lock "$lock_id" 2>/dev/null | grep -o '"time": *"[^"]*"' | head -1 | sed -E 's/.*"([^"]+)"$/\1/' || true)
        if [[ -z "$lock_time" ]]; then
            log "Could not read creation time of restic lock $lock_id, leaving it"
            continue
        fi
        if ! lock_ts=$(date -d "$lock_time" +%s 2>/dev/null); then
            log "Could not parse time '$lock_time' of restic lock $lock_id, leaving it"
            continue
        fi
        age=$((now_ts - lock_ts))
        if (( age > max_age_seconds )); then
            log "Restic lock $lock_id is $((age / 3600))h old, running unlock"
            restic -r "$repo" unlock --remove-all
            return
        fi
        log "Restic lock $lock_id is $((age / 3600))h old, leaving it"
    done
    log "Found $lock_count restic lock(s), none older than $((max_age_seconds / 3600))h"
}

# Removes the locks of restic processes that have ended, right before the
# clean-up. Plain "restic unlock" (without --remove-all) only removes locks that
# restic judges stale: the owning process is gone on this host, or the lock was
# not refreshed for 30+ minutes. Locks of restic runs that are still alive stay.
# On 2026-11-30 the backup ended but left its lock behind, and forget --prune
# failed with exit code 11 (cannot lock) 15 seconds later. Never fails the run.
remove_stale_locks() {
    local out
    if out=$(restic -r "$1" unlock 2>&1); then
        log "restic unlock: ${out:-no stale locks}"
    else
        log "WARNING: restic unlock failed (continuing, forget waits for the lock): ${out//$'\n'/ }"
    fi
    return 0
}

SCRIPT_START=$SECONDS
check_last_run
check_laptop_online
log "Backup to laptop started"
log "Repository: $REPO"
log "Paths to back up:"
for path in "${BACKUP_PATHS[@]}"; do
    log "  $path"
done

run_step "check for stale restic locks" unlock_stale_locks "$REPO"

run_restic_backup -r "$REPO" backup \
    "${BACKUP_PATHS[@]}" \
    --exclude-caches \
    -e "*/.cache/*"

run_step "remove stale restic locks" remove_stale_locks "$REPO"

# --retry-lock: if the repository is locked, wait up to 10 minutes for the
# lock instead of failing at once.
run_step "restic forget --prune" restic -r "$REPO" forget --retry-lock 10m \
    --keep-last 10 \
    --keep-daily 10 \
    --keep-weekly 10 \
    --keep-monthly 10 \
    --keep-yearly 10 \
    --prune

echo "$(date +%s)" > "$LAST_SUCCESS_FILE"
log "Backup to laptop completed successfully in $(format_duration $((SECONDS - SCRIPT_START)))"
