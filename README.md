# Server Scripts

A collection of automation and maintenance scripts for the homelab server.

## Repository Layout

```
server_scripts/
├── backups/
│   ├── backup_to_backblaze.sh   # Off-site backup to Backblaze B2 via restic
│   ├── backup_to_laptop.sh      # Local-network backup to laptop via SFTP/restic
│   └── daily.sh                 # Daily run: SnapRAID, containers, backups, email
├── youtube_liked_music.sh       # Daily mirror of the YouTube Music "Liked Music" playlist
├── .env.b2                      # Backblaze B2 credentials (gitignored)
│   (backups/.env.mail           # Gmail settings for the daily status email (gitignored))
└── README.md                    # This file
```

## Backups

Backups are managed with [restic](https://restic.net/).

### Scripts

- `backups/backup_to_backblaze.sh` — backs up selected directories to a Backblaze B2 bucket, then runs `forget --prune` and `check`.
- `backups/backup_to_laptop.sh` — backs up selected directories to a restic repository on a laptop over SFTP, then runs `forget --prune`.
- `backups/daily.sh` — the daily run at 10:00 from root's crontab (see "Daily run order" below).

### Daily run order

`daily.sh` keeps the container downtime as short as it can:

1. Stop all running containers (their names are saved in `~/.local/log/daily_backup.containers`), then start `pihole` again.
2. `snapraid sync`, then `snapraid scrub`. The containers must be stopped here, so the data disks do not change while SnapRAID reads them.
3. **Start the containers again right away**, and wait until they are all running and healthy (at most about 16 minutes).
   Any that stopped are started again, up to 3 times.
4. The backups: laptop (optional), then Backblaze. They now run while the services are up.
5. Send the summary email.

If any step fails or the script is stopped, the containers are still started again on exit. If the server
restarts in the middle, the next run starts them, because their names are still in `daily_backup.containers`.
A SnapRAID failure (other than soft errors) skips the backups.

Note: the backups now read the container data while the containers run. A database copied this way
(for example Immich's PostgreSQL files) may need crash recovery when it is restored, like after a power cut.

### 24-Hour Guard

Both `backup_to_backblaze.sh` and `backups/backup_to_laptop.sh` now track their last successful run in `~/.local/log/backup_to_*.last`. If a script is invoked again within 24 hours of the previous successful run, it exits immediately and logs a skip message.

This prevents overlapping or redundant backups when the scripts are triggered multiple times per day (e.g., by cron, systemd timers, or manual runs).

### Logging

Every script prints timestamped progress to the terminal and appends the same lines to its log in `~/.local/log/` (`daily_backup.log`, `backup_to_backblaze.log`, `backup_to_laptop.log`). Each run reports the repository, the paths being backed up, any restic locks it finds, when each step starts and finishes with its duration, and the step and exit code if something fails. restic's own output is printed to the terminal at its default verbosity but is not written to the log files.

### Credentials

Backblaze B2 credentials are loaded from `backups/.env.b2`, which is gitignored. The file must define the environment variables that restic expects, for example:

```bash
export B2_ACCOUNT_ID=your_account_id
export B2_ACCOUNT_KEY=your_account_key
export RESTIC_PASSWORD=your_restic_password
```

### Retention Policy

Both scripts keep:

- last 10 snapshots
- daily snapshots for the last 10 days
- weekly snapshots for the last 10 weeks
- monthly snapshots for the last 10 months
- yearly snapshots for the last 10 years

## Usage

Run a backup manually:

```bash
./backups/backup_to_backblaze.sh
./backups/backup_to_laptop.sh
```

Or run the daily wrapper:

```bash
./backups/daily.sh
```

## YouTube Music: Liked Music

`youtube_liked_music.sh` keeps `/mnt/hdd-stripe/hdd-black/Music/Standard/Youtube Music/Liked Music`
in sync with the YouTube Music "Liked Music" playlist, for Navidrome and Jellyfin.

It runs daily at 08:00 from **leslie's** crontab (so the files belong to leslie), and so it is done
before `daily.sh` starts its SnapRAID sync at 10:00:

```
0 8 * * * /home/leslie/scripts/youtube_liked_music.sh >/dev/null 2>&1
```

What each run does:

- **Updates yt-dlp** with `pipx upgrade yt-dlp`. yt-dlp is installed for leslie with
  `pipx install "yt-dlp[default]"` (that includes the YouTube JS challenge solver). It uses `node` as its JS runtime.
- **Additions:** downloads every liked track that is not on disk yet as `.m4a` (YouTube's AAC stream, not
  re-encoded). Each file gets embedded tags and square cover art and is named `Artist - Title [videoid].m4a`.
- **Changes:** if a track's title changed since the last run, it is downloaded again and the old file is replaced.
  If the download fails, the old file is kept.
- **Removals:** deletes the files of tracks that are no longer liked.
- Writes `Liked Music.m3u` in playlist order (newest like first).

Safety:

- If the playlist cannot be listed or comes back empty (for example expired cookies), no file is touched.
- If a run would delete more than 25% of the tracks, it keeps them and warns. To delete them anyway, run
  `MAX_REMOVE_PCT=100 ./youtube_liked_music.sh`.
- Tracks that turned private or were deleted on YouTube stay on disk.
- Liked videos that were already private, deleted or from a terminated account before they were downloaded
  are skipped. The email lists them as information, not as a warning, because nothing can download them.
- The script skips the run while `daily.sh` is running, and stops downloading after 100 minutes
  (the next run continues where it stopped).

### Cookies (required)

Liked Music is private, so yt-dlp needs a logged-in YouTube session. The script reads it from
`/home/leslie/.config/yt-dlp/youtube-cookies.txt` on the fileserver (owner leslie, mode 600), and
yt-dlp keeps that file up to date. When the cookies expire (signing out of YouTube in the browser
expires them too), the daily email says "YouTube Music sync failed". To fix it, export the cookies
from the laptop again with the steps below.

All the commands run **on the laptop** (`leslie-IdeaPad-Slim-5-Light-14ABR8`) in a normal terminal.

**1. One-time setup.** yt-dlp needs the `secretstorage` module to decrypt Brave's cookies (from the
GNOME keyring):

```bash
pipx install "yt-dlp[default]"     # skip if yt-dlp is already installed with pipx
pipx inject yt-dlp secretstorage
```

**2. Export the cookies from Brave.** Use the Brave profile that is logged in to YouTube Music.
That is `Profile 2` (`Default` has no cookies). To list the profiles, run
`ls ~/.config/BraveSoftware/Brave-Browser/`. Brave can stay open.

```bash
umask 077
yt-dlp --ignore-config --cookies-from-browser "brave:Profile 2" \
  --cookies /tmp/all-cookies.txt \
  --flat-playlist --playlist-items 1 --print title \
  "https://music.youtube.com/playlist?list=LM"
```

This prints the title of your newest liked track, which shows the login works. It also writes
**every** Brave cookie to `/tmp/all-cookies.txt`, so step 3 keeps only the YouTube ones.

**3. Keep only the youtube.com cookies:**

```bash
{ echo "# Netscape HTTP Cookie File"
  grep -P '^(#HttpOnly_)?\.?([a-z]+\.)?youtube\.com\t' /tmp/all-cookies.txt
} > /tmp/youtube-cookies.txt
rm -f /tmp/all-cookies.txt
grep -cP '\t(SAPISID|__Secure-3PSID|LOGIN_INFO)\t' /tmp/youtube-cookies.txt   # should print 3
```

**4. Copy them to the fileserver, set owner and mode, and delete the local copy:**

```bash
scp /tmp/youtube-cookies.txt root@leslie-fileserver:/home/leslie/.config/yt-dlp/youtube-cookies.txt
ssh root@leslie-fileserver 'chown leslie:leslie /home/leslie/.config/yt-dlp/youtube-cookies.txt &&
  chmod 600 /home/leslie/.config/yt-dlp/youtube-cookies.txt'
rm -f /tmp/youtube-cookies.txt
```

**5. Check that the fileserver can read the playlist** (prints the number of liked tracks):

```bash
ssh root@leslie-fileserver "su - leslie -c '~/.local/bin/yt-dlp --ignore-config \
  --cookies ~/.config/yt-dlp/youtube-cookies.txt --js-runtimes node --force-ipv4 \
  --flat-playlist --print id \"https://music.youtube.com/playlist?list=LM\" | wc -l'"
```

**6. Optional: sync now instead of waiting for 08:00.** The sync runs in the background on the server,
and the result goes to `~/.local/log/youtube-music/sync.log` there:

```bash
ssh root@leslie-fileserver "su - leslie -c 'setsid nohup /home/leslie/scripts/youtube_liked_music.sh >/dev/null 2>&1 < /dev/null &'"
ssh root@leslie-fileserver 'tail -f /home/leslie/.local/log/youtube-music/sync.log'
```

**Logs and email:** each run writes `~/.local/log/youtube-music/sync.log` and `last_run.out` (full output).
It also writes a `status` file that `backups/backup_status_email.py` shows in the daily email under
"YouTube Music (Liked Music)", with the added, changed, removed and failed tracks. Problems there are
warnings, not backup failures.

Settings can be changed with environment variables: `PLAYLIST_URL`, `DEST`, `COOKIES`, `MAX_REMOVE_PCT`, `RUN_TIMEOUT`.

## License

This repository is for personal homelab use.
