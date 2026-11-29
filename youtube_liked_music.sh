#!/bin/bash
# Mirror the YouTube Music "Liked Music" playlist into a local folder.
#
# Every run:
#   1. upgrades yt-dlp (installed with pipx for leslie)
#   2. lists the playlist (needs a logged-in cookies file)
#   3. ADDITIONS: downloads every liked track that is not on disk yet
#   4. CHANGES:   re-downloads a track whose title changed since the last run
#   5. REMOVALS:  deletes the files of tracks that are no longer liked
#   6. writes "Liked Music.m3u" in playlist order (newest like first)
#   7. writes a status file that backup_status_email.py puts in the daily email
#
# Safety: nothing is deleted when the playlist cannot be listed or comes back
# empty (expired cookies, network problem), and a run that would delete more
# than MAX_REMOVE_PCT % of the tracks keeps the files and warns instead.
# Private/deleted videos stay on disk (only their title changed on YouTube).
#
# Cookies: export music.youtube.com cookies (Netscape cookies.txt format) from
# a logged-in browser to $COOKIES (mode 600). yt-dlp refreshes the file itself.
#
# Cron (leslie's crontab on leslie-fileserver, before daily.sh at 10:00):
#   0 8 * * * /home/leslie/scripts/youtube_liked_music.sh >/dev/null 2>&1
#
# Env overrides: PLAYLIST_URL, DEST, COOKIES, MAX_REMOVE_PCT, RUN_TIMEOUT

set -uo pipefail

PLAYLIST_URL="${PLAYLIST_URL:-https://music.youtube.com/playlist?list=LM}"
DEST="${DEST:-/mnt/hdd-stripe/hdd-black/Music/Standard/Youtube Music/Liked Music}"
COOKIES="${COOKIES:-/home/leslie/.config/yt-dlp/youtube-cookies.txt}"
MAX_REMOVE_PCT="${MAX_REMOVE_PCT:-25}"
RUN_TIMEOUT="${RUN_TIMEOUT:-100m}"   # must end before daily.sh's SnapRAID sync
LOG_DIR="${LOG_DIR:-/home/leslie/.local/log/youtube-music}"
STATE_DIR="${STATE_DIR:-/home/leslie/.local/share/youtube-liked-music}"
YTDLP="/home/leslie/.local/bin/yt-dlp"
PIPX="/usr/bin/pipx"
export PATH="/home/leslie/.local/bin:/usr/local/bin:/usr/bin:/bin"

LOG="$LOG_DIR/sync.log"
STATUS="$LOG_DIR/status"            # read by backup_status_email.py
LAST_RUN="$LOG_DIR/last_run.out"    # full output of the last run
TITLES="$STATE_DIR/titles.tsv"      # id<TAB>title from the last good listing
AUDIO_RE='\.(m4a|opus|mp3|ogg|webm|flac|aac)$'
mkdir -p "$LOG_DIR" "$STATE_DIR" "$DEST"

exec 9>"$STATE_DIR/.lock"
flock -n 9 || { echo "$(date '+%F %T') Another run is in progress. Skipping." >> "$LOG"; exit 0; }

START=$SECONDS
: > "$LAST_RUN"
exec > >(tee -a "$LAST_RUN") 2>&1
log() { echo "$(date '+%F %T') $*" | tee -a "$LOG"; }

added=0 removed=0 changed=0 failed=0 held=0 unavail=0 total=0 local_count=0
result=FAIL message="the script stopped early"
write_status() {
    {
        echo "last_run=$(date '+%F %T')"
        echo "result=$result"
        echo "message=$message"
        echo "playlist_total=$total"
        echo "local_files=$local_count"
        echo "added=$added"
        echo "changed=$changed"
        echo "removed=$removed"
        echo "removals_held_back=$held"
        echo "failed=$failed"
        echo "unavailable=$unavail"
        echo "duration_s=$((SECONDS - START))"
        echo "ytdlp_version=$("$YTDLP" --version 2>/dev/null || echo unknown)"
    } > "$STATUS.tmp" && mv "$STATUS.tmp" "$STATUS"
    log "Result: $result - $message (playlist $total, added $added, changed $changed, removed $removed, held back $held, failed $failed, unavailable $unavail)"
}
trap write_status EXIT
fail() { result=FAIL; message="$1"; log "ERROR: $1"; exit 1; }

# Do not write to the array while daily.sh runs SnapRAID.
if pgrep -f 'bash.*daily\.sh' >/dev/null; then
    result=WARN; message="skipped: daily.sh (SnapRAID) is running"; exit 0
fi

log "===== YouTube Liked Music sync started ====="

# 1. Keep yt-dlp current: YouTube breaks old versions often.
"$PIPX" upgrade yt-dlp >/dev/null 2>&1 || log "WARNING: pipx upgrade yt-dlp failed, using $("$YTDLP" --version 2>/dev/null)"
log "yt-dlp $("$YTDLP" --version 2>/dev/null)"

[[ -s "$COOKIES" ]] || fail "no cookies file at $COOKIES (Liked Music is private, yt-dlp must be logged in)"

YT=("$YTDLP" --cookies "$COOKIES" --js-runtimes node --force-ipv4 --no-warnings --ignore-config)

# 2. List the playlist: id<TAB>title, in playlist order.
listing=$(mktemp); trap 'rm -f "$listing"; write_status' EXIT
if ! "${YT[@]}" --flat-playlist --print '%(id)s	%(title)s' "$PLAYLIST_URL" > "$listing" 2>"$listing.err"; then
    err=$(grep -m1 'ERROR' "$listing.err" || tail -1 "$listing.err"); rm -f "$listing.err"
    fail "could not list the playlist (cookies expired?): ${err:0:200}"
fi
rm -f "$listing.err"
grep -E '^[A-Za-z0-9_-]{11}	' "$listing" > "$listing.ok"; mv "$listing.ok" "$listing"
total=$(wc -l < "$listing")
(( total > 0 )) || fail "the playlist came back empty, not touching any files (cookies for the wrong account?)"
log "Playlist has $total tracks"

declare -A want=() title_now=() title_before=() have=()
order=()
while IFS=$'\t' read -r id title; do
    [[ -n "${want[$id]:-}" ]] && continue
    want[$id]=1; title_now[$id]="$title"; order+=("$id")
done < "$listing"
if [[ -s "$TITLES" ]]; then
    while IFS=$'\t' read -r id title; do title_before[$id]="$title"; done < "$TITLES"
fi

# Local files are named "... [<id>].<ext>".
scan_local() {
    have=()
    while IFS= read -r -d '' f; do
        name=${f##*/}
        [[ "$name" =~ $AUDIO_RE ]] || continue
        [[ "$name" =~ \[([A-Za-z0-9_-]{11})\]\.[A-Za-z0-9]+$ ]] || continue
        have[${BASH_REMATCH[1]}]="$f"
    done < <(find "$DEST" -maxdepth 1 -type f -print0)
}
scan_local
local_count=${#have[@]}
# Private, deleted or terminated videos: the listing gives a "[Private video]"
# style title, or no title at all ("NA").
unavailable() { [[ -z "$1" || "$1" == "NA" || "$1" =~ ^\[(Private|Deleted|Unavailable).*\]$ ]]; }

# 5. Removals (before downloads, so a failed download never loses a file).
gone=()
for id in "${!have[@]}"; do [[ -z "${want[$id]:-}" ]] && gone+=("$id"); done
if (( ${#gone[@]} > 0 )); then
    if (( local_count > 8 && ${#gone[@]} * 100 > local_count * MAX_REMOVE_PCT )); then
        held=${#gone[@]}
        log "WARNING: ${#gone[@]} of $local_count tracks are no longer liked (over $MAX_REMOVE_PCT %). Keeping them; rerun with MAX_REMOVE_PCT=100 to delete."
    else
        for id in "${gone[@]}"; do
            log "Removed (unliked): ${have[$id]##*/}"
            rm -f -- "${have[$id]}"; ((removed++))
        done
    fi
fi

# 4. Changes: the title of a liked track changed -> download it again.
redo=()
for id in "${order[@]}"; do
    [[ -n "${have[$id]:-}" && -n "${title_before[$id]:-}" ]] || continue
    new=${title_now[$id]}; old=${title_before[$id]}
    [[ "$new" == "$old" ]] && continue
    if unavailable "$new"; then
        log "Kept (now ${new}): ${have[$id]##*/}"; continue
    fi
    log "Changed title: '$old' -> '$new'"
    redo+=("$id")
done

# 3. Additions + changes: download what is missing. The archive is rebuilt
# from the files on disk, so a file deleted by hand is downloaded again.
declare -A is_redo=() old_name=()
aside="$STATE_DIR/changed-old"
mkdir -p "$aside"
for id in "${redo[@]}"; do
    is_redo[$id]=1; old_name[$id]=${have[$id]##*/}
    mv -- "${have[$id]}" "$aside/"; unset 'have[$id]'
done
archive="$STATE_DIR/archive.txt"
for id in "${!have[@]}"; do echo "youtube $id"; done > "$archive"
missing=()
for id in "${order[@]}"; do
    [[ -n "${have[$id]:-}" ]] && continue
    if unavailable "${title_now[$id]}"; then
        ((unavail++)); log "Unavailable on YouTube (skipped): $id ${title_now[$id]}"; continue
    fi
    missing+=("$id")
done
log "To download: ${#missing[@]} (${#redo[@]} changed)"

if (( ${#missing[@]} > 0 )); then
    printf 'https://music.youtube.com/watch?v=%s\n' "${missing[@]}" > "$STATE_DIR/todo.txt"
    timeout --signal=INT --kill-after=2m "$RUN_TIMEOUT" "${YT[@]}" \
        --batch-file "$STATE_DIR/todo.txt" \
        --download-archive "$archive" \
        --ignore-errors --no-overwrites --no-playlist \
        -f 'bestaudio[ext=m4a]/bestaudio' -x --audio-format m4a \
        --embed-metadata --embed-thumbnail --convert-thumbnails jpg \
        --ppa "ThumbnailsConvertor+FFmpeg_o:-c:v mjpeg -vf crop=\"'if(gt(ih,iw),iw,ih)':'if(gt(iw,ih),ih,iw)'\"" \
        --sleep-requests 1 --sleep-interval 2 --max-sleep-interval 6 \
        --paths "temp:$STATE_DIR/tmp" --paths "home:$DEST" \
        -o '%(artist,creator,uploader,channel)s - %(track,title)s [%(id)s].%(ext)s'
    rc=$?
    (( rc == 124 )) && log "WARNING: downloads stopped after $RUN_TIMEOUT, the next run continues"
fi

# Changed tracks: drop the old copy if the new one arrived, else put it back.
scan_local
for id in "${redo[@]}"; do
    old="$aside/${old_name[$id]}"
    if [[ -n "${have[$id]:-}" ]]; then
        rm -f -- "$old"; ((changed++))
    else
        mv -- "$old" "$DEST/"; log "Re-download failed, kept the old file: ${old_name[$id]}"
    fi
done
scan_local
for id in "${missing[@]}"; do
    if [[ -n "${have[$id]:-}" ]]; then
        [[ -n "${is_redo[$id]:-}" ]] || { ((added++)); log "Added: ${have[$id]##*/}"; }
    elif [[ -z "${is_redo[$id]:-}" ]]; then
        # YouTube itself says the video is gone: not a failure of this script.
        if grep -qE "ERROR: \[youtube\] $id: (Video unavailable|Private video|This video is private|This video has been removed)" "$LAST_RUN"; then
            ((unavail++)); log "Unavailable on YouTube (skipped): $id ${title_now[$id]}"
        else
            ((failed++)); log "Not downloaded: $id ${title_now[$id]}"
        fi
    fi
done
local_count=${#have[@]}

# 6. Playlist file in YouTube order, for Navidrome/Jellyfin.
{
    echo "#EXTM3U"
    for id in "${order[@]}"; do [[ -n "${have[$id]:-}" ]] && echo "${have[$id]##*/}"; done
} > "$DEST/Liked Music.m3u"

# Remember titles for next run's change check (only after a good listing).
cp "$listing" "$TITLES"

if (( failed > 0 || held > 0 )); then
    result=WARN; message="$failed track(s) could not be downloaded, $held removal(s) held back"
else
    result=OK; message="in sync"
fi
(( unavail > 0 )) && message="$message, $unavail liked video(s) are private or deleted on YouTube"
log "===== Finished in $((SECONDS - START))s ====="
exit 0
