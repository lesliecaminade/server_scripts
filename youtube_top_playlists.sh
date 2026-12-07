#!/bin/bash
# Build a car-friendly YouTube Music collection from the top official playlists,
# sorted by genre and time of day, sized to fit a 16 GB SD card.
#
# Every run:
#   1. upgrades yt-dlp (installed with pipx for leslie)
#   2. for each Genre/Slot folder in PLAN, searches YouTube Music and keeps the
#      top official editorial playlists (IDs start RDCLAK5uy_), skipping
#      regional ones (EXCLUDE_TITLE_RE)
#   3. ADDITIONS ONLY: downloads new tracks as 192 kbps MP3 (tags, square cover)
#      until the folder reaches its share of TOTAL_CAP_BYTES
#   4. writes a status file that backup_status_email.py puts in the daily email
#
# Never deletes or overwrites a file. Each track is downloaded once (shared
# archive), so a song is in one folder only, and a song you delete by hand is
# not downloaded again.
#
# Layout: $DEST/<Genre>/<N Slot>/<Artist> - <Title>.mp3
#
# Cron (leslie's crontab on leslie-fileserver, done before the 08:00 Liked
# Music sync and daily.sh's SnapRAID sync at 10:00):
#   0 1 * * * /home/leslie/scripts/youtube_top_playlists.sh >/dev/null 2>&1
#
# Cookies: uses the same logged-in cookies file as youtube_liked_music.sh
# (see "Cookies (required)" in README.md for how to export it from Brave).
#
# Env overrides: COOKIES, TOTAL_CAP_BYTES, MAX_PER_FOLDER, RUN_TIMEOUT_S, EXCLUDE_TITLE_RE
#   First full fill: MAX_PER_FOLDER=1000 ./youtube_top_playlists.sh

set -uo pipefail

DEST="${DEST:-/mnt/hdd-stripe/hdd-black/Music/Standard/Youtube Music}"
TOTAL_CAP_BYTES="${TOTAL_CAP_BYTES:-15000000000}"  # whole $DEST (incl. Liked Music); fits a 16 GB card
MAX_PER_FOLDER="${MAX_PER_FOLDER:-40}"             # new tracks per folder per run
RUN_TIMEOUT_S="${RUN_TIMEOUT_S:-21600}"            # 6 h: a 01:00 run ends by 07:00
PLAYLISTS_PER_QUERY=2
AVG_TRACK_BYTES=6000000                            # ~4 min at 192 kbps, for budgeting
EXCLUDE_TITLE_RE="${EXCLUDE_TITLE_RE:-Hindi|Bollywood|Tollywood|Telugu|Tamil|Punjabi|Kannada|Malayalam|Bengali|Marathi|Bhojpuri|Safarnama|Korean|K-Pop|J-Pop|Japanese|Chinese|Mandarin|Cantonese|Arabic|Turkish|Latin|Latino|Spanish|Español|Reggaeton|Afro|Naija|Brazil|Sertanejo|French|German|Italian|OPM|Indonesian|Thai|Vietnamese}"
LOG_DIR="/home/leslie/.local/log/youtube-music"
STATE_DIR="/home/leslie/.local/share/youtube-top-playlists"
COOKIES="${COOKIES:-/home/leslie/.config/yt-dlp/youtube-cookies.txt}"
YTDLP="/home/leslie/.local/bin/yt-dlp"
PIPX="/usr/bin/pipx"
export PATH="/home/leslie/.local/bin:/usr/local/bin:/usr/bin:/bin"

LOG="$LOG_DIR/top_playlists.log"
STATUS="$LOG_DIR/top_playlists.status"   # read by backup_status_email.py
ARCHIVE="$STATE_DIR/archive.txt"
mkdir -p "$LOG_DIR" "$STATE_DIR/tmp" "$DEST"

# Folder plan: "Genre|Slot|search query; search query"
PLAN=(
  "R&B|1 Morning|morning r&b; feel good r&b"
  "R&B|2 Afternoon|r&b hits; throwback r&b"
  "R&B|3 Evening|chill r&b; r&b slow jams"
  "R&B|4 Late Night|late night r&b; quiet storm"
  "Jazz|1 Morning|coffee jazz; morning jazz"
  "Jazz|2 Afternoon|smooth jazz; jazz classics"
  "Jazz|3 Evening|dinner jazz; jazz vocals"
  "Jazz|4 Late Night|late night jazz; jazz ballads"
  "Pop|1 Morning|happy pop hits; morning pop"
  "Pop|2 Afternoon|pop hits; pop throwbacks"
  "Pop|3 Evening|chill pop; mellow pop"
  "Pop|4 Late Night|late night pop; acoustic pop"
  "Country|1 Morning|feel good country; country morning"
  "Country|2 Afternoon|country hits; country classics"
  "Country|3 Evening|country chill; country love songs"
  "Country|4 Late Night|country ballads; late night country"
  "Car Commute|1 Morning|morning drive; commute"
  "Car Commute|2 Afternoon|sing along road trip; driving songs"
  "Car Commute|3 Evening|evening drive; feel good driving"
  "Car Commute|4 Late Night|night drive; late night drive"
)
FOLDER_CAP=$(( TOTAL_CAP_BYTES / ${#PLAN[@]} ))

exec 9>"$STATE_DIR/.lock"
flock -n 9 || { echo "$(date '+%F %T') Another run is in progress. Skipping." >> "$LOG"; exit 0; }

START=$SECONDS
log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

added=0 full=0 no_playlists=0 total=0
result=FAIL message="the script stopped early"
write_status() {
    {
        echo "last_run=$(date '+%F %T')"
        echo "result=$result"
        echo "message=$message"
        echo "added=$added"
        echo "collection_mb=$(( total / 1000000 ))"
        echo "cap_mb=$(( TOTAL_CAP_BYTES / 1000000 ))"
        echo "full_folders=$full/${#PLAN[@]}"
        echo "duration_s=$((SECONDS - START))"
        echo "ytdlp_version=$("$YTDLP" --version 2>/dev/null || echo unknown)"
    } > "$STATUS.tmp" && mv "$STATUS.tmp" "$STATUS"
    log "Result: $result - $message"
}
trap write_status EXIT

# Do not write to the array while daily.sh runs SnapRAID.
if pgrep -f 'bash.*daily\.sh' >/dev/null; then
    result=WARN; message="skipped: daily.sh (SnapRAID) is running"; exit 0
fi

log "===== YouTube top playlists sync started ====="

# YouTube breaks old yt-dlp versions often.
"$PIPX" upgrade yt-dlp >/dev/null 2>&1 || log "WARNING: pipx upgrade yt-dlp failed"
log "yt-dlp $("$YTDLP" --version 2>/dev/null)"

YT=("$YTDLP" --js-runtimes node --force-ipv4 --no-warnings --ignore-config)
# Logged-in cookies (shared with youtube_liked_music.sh) avoid YouTube's
# "Sign in to confirm you're not a bot" block. yt-dlp keeps the file fresh.
if [[ -s "$COOKIES" ]]; then
    YT+=(--cookies "$COOKIES")
else
    log "WARNING: no cookies file at $COOKIES, YouTube may block downloads as a bot"
fi

# Top official playlists for a search query, as "ID<TAB>title".
find_playlists() {
    local q id title n=0
    q=$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$1")
    while read -r id; do
        title=$("${YT[@]}" --flat-playlist -I 0 --print 'playlist:%(title)s' \
            "https://music.youtube.com/playlist?list=$id" 2>/dev/null | head -n1)
        [[ -z "$title" ]] && continue
        grep -qiE "$EXCLUDE_TITLE_RE" <<< "$title" && continue
        printf '%s\t%s\n' "$id" "$title"
        (( ++n >= PLAYLISTS_PER_QUERY )) && break
    done < <("${YT[@]}" --flat-playlist --print url --playlist-end 20 \
        "https://music.youtube.com/search?q=$q" 2>/dev/null \
        | grep -o 'RDCLAK5uy_[A-Za-z0-9_-]*' | awk '!seen[$0]++')
    return 0
}

count_mp3() { find "$1" -maxdepth 1 -name '*.mp3' 2>/dev/null | wc -l; }
size_of()   { du -sb "$1" 2>/dev/null | cut -f1 || echo 0; }

# The cap covers all of $DEST (Liked Music too): the whole folder goes on the card.
total=$(size_of "$DEST")
log "Collection is $(( total / 1000000 )) MB of $(( TOTAL_CAP_BYTES / 1000000 )) MB cap."

timed_out=0
for entry in "${PLAN[@]}"; do
    IFS='|' read -r genre slot queries <<< "$entry"
    rel="$genre/$slot"; dir="$DEST/$rel"
    left=$(( RUN_TIMEOUT_S - (SECONDS - START) ))
    if (( left < 60 )); then timed_out=1; log "Time limit reached, the next run continues."; break; fi

    have=$(size_of "$dir"); have=${have:-0}
    room=$(( FOLDER_CAP - have ))
    if (( room < AVG_TRACK_BYTES || total + AVG_TRACK_BYTES > TOTAL_CAP_BYTES )); then
        ((full++)); log "$rel: full ($(( have / 1000000 )) MB)."; continue
    fi
    want=$(( room / AVG_TRACK_BYTES ))
    (( want > MAX_PER_FOLDER )) && want=$MAX_PER_FOLDER

    ids=(); declare -A names=()
    IFS=';' read -ra qs <<< "$queries"
    for q in "${qs[@]}"; do
        q="${q#"${q%%[![:space:]]*}"}"
        while IFS=$'\t' read -r id title; do
            [[ -n "$id" && ! " ${ids[*]} " == *" $id "* ]] && ids+=("$id") && names[$id]=$title
        done < <(find_playlists "$q")
    done
    if (( ${#ids[@]} == 0 )); then
        ((no_playlists++)); log "$rel: WARNING no playlists found."; continue
    fi

    mkdir -p "$dir"
    before=$(count_mp3 "$dir")
    per=$(( (want + ${#ids[@]} - 1) / ${#ids[@]} ))
    for id in "${ids[@]}"; do
        (( $(count_mp3 "$dir") - before >= want )) && break
        left=$(( RUN_TIMEOUT_S - (SECONDS - START) ))
        (( left < 60 )) && break
        log "$rel: playlist \"${names[$id]}\" $id (up to $per new tracks)."
        # Exit 101 = --max-downloads reached; single-video errors are expected.
        timeout --signal=INT --kill-after=2m "$left" "${YT[@]}" -q --ignore-errors \
            --download-archive "$ARCHIVE" --max-downloads "$per" --no-overwrites \
            --match-filter "duration > 60 & duration < 600 & !is_live" \
            -f bestaudio -x --audio-format mp3 --audio-quality 192K \
            --parse-metadata '%(artist|)s|%(title)s:^\|(?P<artist>[^|]+?)\s+[-–—]\s+(?P<title>.+)$' \
            --replace-in-metadata title '(?i)\s*[\(\[][^\)\]]*(official|lyrics?|visuali[sz]er|audio|video)[^\)\]]*[\)\]]' '' \
            --embed-metadata --embed-thumbnail --convert-thumbnails jpg \
            --ppa "ThumbnailsConvertor+FFmpeg_o:-c:v mjpeg -vf crop=\"'if(gt(ih,iw),iw,ih)':'if(gt(iw,ih),ih,iw)'\"" \
            --windows-filenames --trim-filenames 120 \
            --sleep-requests 1 --sleep-interval 3 --max-sleep-interval 8 \
            --paths "temp:$STATE_DIR/tmp" --paths "home:$dir" \
            -o '%(artist,uploader)s - %(track,title)s.%(ext)s' \
            "https://music.youtube.com/playlist?list=$id" >>"$LOG" 2>&1
    done
    n=$(( $(count_mp3 "$dir") - before ))
    added=$(( added + n ))
    total=$(size_of "$DEST")
    log "$rel: added $n tracks, folder now $(( $(size_of "$dir") / 1000000 )) MB."
done

msg="added $added tracks, collection $(( total / 1000000 )) of $(( TOTAL_CAP_BYTES / 1000000 )) MB, $full/${#PLAN[@]} folders full"
(( timed_out )) && msg="$msg, stopped at the time limit (next run continues)"
if (( no_playlists == ${#PLAN[@]} )); then
    result=FAIL; message="no playlists found for any folder (YouTube search broken?)"
elif (( no_playlists > 0 )); then
    result=WARN; message="$msg, $no_playlists folder(s) found no playlists"
else
    result=OK; message="$msg"
fi
log "===== Finished in $((SECONDS - START))s ====="
exit 0
