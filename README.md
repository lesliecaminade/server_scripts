# Server Scripts

A collection of automation and maintenance scripts for the homelab server.

## Repository Layout

```
server_scripts/
├── backups/
│   ├── backup_to_backblaze.sh   # Off-site backup to Backblaze B2 via restic
│   ├── backup_to_laptop.sh      # Local-network backup to laptop via SFTP/restic
│   └── daily.sh                 # Wrapper that runs the backup scripts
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
- `backups/daily.sh` — convenience wrapper that can invoke the backup scripts.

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
- The script skips the run while `daily.sh` is running, and stops downloading after 100 minutes
  (the next run continues where it stopped).

**Cookies (required):** Liked Music is private, so yt-dlp needs a logged-in session. Export the cookies
for `music.youtube.com` in Netscape `cookies.txt` format and save them as
`/home/leslie/.config/yt-dlp/youtube-cookies.txt` (owner leslie, mode 600). yt-dlp keeps the file up to date.
When the cookies expire, the daily email says the sync failed. Export them again to fix it.

**Logs and email:** each run writes `~/.local/log/youtube-music/sync.log` and `last_run.out` (full output).
It also writes a `status` file that `backups/backup_status_email.py` shows in the daily email under
"YouTube Music (Liked Music)", with the added, changed, removed and failed tracks. Problems there are
warnings, not backup failures.

Settings can be changed with environment variables: `PLAYLIST_URL`, `DEST`, `COOKIES`, `MAX_REMOVE_PCT`, `RUN_TIMEOUT`.

## License

This repository is for personal homelab use.
