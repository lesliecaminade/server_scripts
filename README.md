# Server Scripts

A collection of automation and maintenance scripts for the homelab server.

## Repository Layout

```
server_scripts/
├── backups/
│   ├── backup_to_backblaze.sh   # Off-site backup to Backblaze B2 via restic
│   ├── backup_to_laptop.sh      # Local-network backup to laptop via SFTP/restic
│   └── daily.sh                 # Daily run: SnapRAID, Immich DB dump, containers, backups, email
├── storage/
│   ├── usb-remount.sh           # Mounts a USB drive again after it drops off and reconnects
│   └── usb-remount@.service     # systemd unit that runs it when the drive appears
├── youtube_liked_music.sh       # Daily mirror of the YouTube Music "Liked Music" playlist
├── youtube_top_playlists.sh     # Top YouTube Music playlists by genre and time of day (additions only)
├── youtube-top-playlists.service # systemd unit that keeps it always running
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
3. **Immich database dump:** start only `immich_postgres` and dump the database to
   `/home/leslie/backups/immich-db/` (see "Immich database dump" below).
4. **Start the containers again right away**, and wait until they are all running and healthy (at most about 16 minutes).
   Any that stopped are started again, up to 3 times.
5. The backups: laptop (optional), then Backblaze. They now run while the services are up.
6. Send the summary email. Each check in it has 60 seconds; a slower check is skipped and named in the
   email, so a busy server cannot stop the email. The time of each check is written to `daily_backup.log`
   (`report check ...` lines). The whole email step has 10 minutes.

### When the email cannot be sent

If the server cannot send an email (internet down, Gmail unreachable, Gmail login refused), the email is
not lost. It is saved in `~/.local/log/email_queue/`, and root's crontab tries to send it again every hour,
with no limit on the number of attempts:

```
0 * * * * /usr/bin/python3 /home/leslie/scripts/backups/backup_status_email.py --retry-pending >> /home/leslie/.local/log/backup_status_email.log 2>&1
```

When it finally goes out, the subject starts with `[Delayed]`, and a note at the top of the email says
when it was written, how many attempts it took, and why it was late. The reasons are:

- "Internet down": the server could not reach any of 1.1.1.1, 8.8.8.8 or 9.9.9.9.
- "DNS not working".
- "Gmail could not be reached" (the internet itself works).
- "Gmail refused the login".

Older queued emails are sent before a new one. Laptop failure alerts that come in through `--notify` are
queued the same way. Each attempt is logged in `~/.local/log/backup_status_email.log`.
To see what is waiting: `ls ~/.local/log/email_queue/`.

If any step fails or the script is stopped, the containers are still started again on exit. If the server
restarts in the middle, the next run starts them, because their names are still in `daily_backup.containers`.
A SnapRAID failure (other than soft errors) skips the backups.

Note: the backups read the container data while the containers run. The live Immich database folder
(`/home/leslie/services/immich/database`) is still backed up, but a copy made like this may need crash
recovery, like after a power cut. That is why the clean dump below is made first.

### Immich database dump

Each run, after the SnapRAID scrub and while every other container is still stopped, `daily.sh`:

1. starts only `immich_postgres` and waits until it accepts connections;
2. runs `pg_dumpall --clean --if-exists` (the format Immich's restore guide uses), compressed with `gzip --rsyncable`
   so that restic stores only the changes;
3. checks the file (`gzip -t`, larger than 1 MB), then renames it to
   `/home/leslie/backups/immich-db/immich-db-YYYYMMDD-HHMMSS.sql.gz` (about 490 MB);
4. keeps the newest 2 dumps (`IMMICH_DUMP_KEEP`).

Both backups (Backblaze and laptop) include `/home/leslie`, so they include the dump. If the dump fails, the
log gets an `ERROR` line and the summary email warns about it. The containers still start and the backups still run.
If `immich_postgres` was not running before the run, there is no dump.

**Restore** (this replaces the whole Immich database):

```bash
# 1. If needed, get the dump out of restic first, for example from Backblaze:
#    source /home/leslie/scripts/backups/.env.b2
#    restic -r b2:Homelab2002349994:fileserver restore latest --include /home/leslie/backups/immich-db --target /tmp/restore
cd /home/leslie/services/immich
docker compose down
sudo mv database database.old        # keep the old copy until the restore works
docker compose create
docker start immich_postgres
sleep 10
gunzip --stdout /home/leslie/backups/immich-db/immich-db-YYYYMMDD-HHMMSS.sql.gz \
  | sed "s/SELECT pg_catalog.set_config('search_path', '', false);/SELECT pg_catalog.set_config('search_path', 'public, pg_catalog', true);/g" \
  | docker exec -i immich_postgres psql --dbname=postgres --username=postgres
docker compose up -d
```

Once Immich works and shows your photos, delete `database.old`.

Immich also makes its own nightly dump in `.../immich_library/upload/backups`, at 02:00 UTC (10:00 local). That is
the minute `daily.sh` stops the containers, so it gets cut off, and Immich makes it again later in the day. To avoid
that, change its schedule in Immich (Administration > Settings > Backup Settings), for example to 06:00 local
(`0 22 * * *` UTC).

### 24-Hour Guard

Both `backup_to_backblaze.sh` and `backups/backup_to_laptop.sh` now track their last successful run in `~/.local/log/backup_to_*.last`. If a script is invoked again within 24 hours of the previous successful run, it exits immediately and logs a skip message.

This prevents overlapping or redundant backups when the scripts are triggered multiple times per day (e.g., by cron, systemd timers, or manual runs).

### Restic locks

restic locks a repository while it works on it. A lock left behind by a run that ended badly would stop
the next step. Both backup scripts handle this:

1. Before the backup, they remove locks older than 24 hours (`restic unlock --remove-all`).
2. Right before the clean-up (`forget --prune`), they run `restic unlock`. This removes only stale locks:
   locks whose process has ended on this host, or that were not refreshed for 30+ minutes. Locks of restic runs
   that are still alive stay. A failure here is logged as a warning and does not stop the run.
3. `forget --prune` and `check` use `--retry-lock 10m`: if the repository is locked, they wait up to
   10 minutes for the lock instead of failing at once.

To remove stale locks by hand: `source backups/.env.b2 && restic -r b2:Homelab2002349994:fileserver unlock`.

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

## USB drive auto-remount

`/mnt/ssd-black` (a 500 GB HDD in an Initio USB 2.0 adapter) sometimes drops off the USB bus while the
server runs. The kernel log then shows `usb 2-1.1-port4: disabled by hub (EMI?)`, `USB disconnect` and
EXT4 I/O errors. The drive comes back a second later under a new name (for example `sde` becomes `sdf`),
but nothing mounted it again: `/mnt/ssd-black` stayed on the dead device, and its files were missing
from `/mnt/hdd-stripe`. It mounts fine at boot; the drops happen later.

`storage/usb-remount.sh` fixes this on its own. Each time the drive appears (at boot and after every
reconnect), systemd starts `usb-remount@mnt-ssd\x2dblack.service`, which runs
`usb-remount.sh /mnt/ssd-black`:

1. If `/mnt/ssd-black` is mounted once, from the drive, and can be written to, it does nothing.
2. Otherwise it lazily unmounts whatever is there (`umount -l`, also for several mounts stacked on top
   of each other).
3. It runs `e2fsck -p` on the drive, because the journal is usually aborted when it drops. If the
   device is still held by its earlier mount, the check is skipped, because checking a file system
   that is still live would damage it. If `e2fsck -p` cannot fix the problems on its own (exit code 4 or
   higher), the drive is **not** mounted and an email says how to fix it by hand.
4. It mounts it again from `/etc/fstab` and checks that it can be written to.
5. It sends an email ("USB drive dropped off and was mounted again", or the failure), through
   `backups/backup_status_email.py`. Without internet, the email is queued like the others.

mergerfs finds its branches by path, so `/mnt/hdd-stripe` and the containers see the drive again
at once. Nothing has to be restarted (tested on 2026-12-06). Files that were open at the moment of
the drop stay broken until the program that opened them reopens them (for example restart
`qbittorrent-nox`).

Log: `~/.local/log/usb-remount.log`. Status: `systemctl status 'usb-remount@mnt-ssd\x2dblack.service'`.
To run it by hand: `systemctl start 'usb-remount@mnt-ssd\x2dblack.service'`.

**Installed with** (as root; the unit file stays in this repository, `/etc/systemd/system` only has links):

```bash
systemctl link /home/leslie/scripts/storage/usb-remount@.service
DEVUNIT=$(systemd-escape -p --suffix=device /dev/disk/by-uuid/e0b667ce-8f23-4486-805e-a9dddff9aec4)
mkdir -p "/etc/systemd/system/$DEVUNIT.wants"
ln -sfn /etc/systemd/system/usb-remount@.service \
  "/etc/systemd/system/$DEVUNIT.wants/usb-remount@$(systemd-escape -p /mnt/ssd-black).service"
systemctl daemon-reload
```

(`systemctl add-wants` does not work here: it refuses device units.) To cover another drive, repeat the
last three lines with its UUID and mount point. The mount point needs a `UUID=` line in `/etc/fstab`.

The real fix is the hardware: the adapter sits behind two Realtek hubs chained on the USB 2.0 bus. Plug
it into a port on the server or into a hub with its own power supply, or try another cable or adapter.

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

**Automatic refresh:** the laptop does this by itself. `refresh_youtube_cookies.sh` in the laptop's
`/home/leslie/scripts` runs every 15 minutes from the laptop's crontab. When these cookies stop working, it
exports fresh ones from Brave and copies them here (the laptop must be on and logged in). The steps below
are the manual way. `youtube_top_playlists.sh` uses the same cookies file.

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

## YouTube Music: Top Playlists (car / SD card)

`youtube_top_playlists.sh` builds a car-friendly collection in
`/mnt/hdd-stripe/hdd-black/Music/Standard/Youtube Music`, sized to fit a 16 GB SD card.

It is **always running**: the systemd service `youtube-top-playlists.service` (runs as leslie) starts it at
boot, once the network and `/mnt/hdd-stripe` are up, and restarts it 10 minutes after every exit, also after a
crash or a kill. The script then decides whether there is work to do. It leaves at once, with no log line,
when:

- it is the daily pause from 07:55 to 12:30 (keeps it clear of the 08:00 Liked Music sync and `daily.sh`,
  10:00 to about 12:00). A run that is still going at 07:55 stops, and the next one continues where it stopped.
- `daily.sh` is running (a run also stops if `daily.sh` starts).
- the network is down (it cannot resolve `music.youtube.com`). A run also stops when the network drops.
- a run went through every folder less than 6 hours ago (`COOLDOWN_S`), so YouTube is not searched every 10 minutes.

```bash
systemctl status youtube-top-playlists.service      # is it running?
systemctl restart youtube-top-playlists.service     # start a run now instead of waiting up to 10 minutes
systemctl disable --now youtube-top-playlists.service   # stop it for good
```

Installed with `systemctl link /home/leslie/scripts/youtube-top-playlists.service` and
`systemctl enable --now youtube-top-playlists.service`.

Layout (the numbers keep the slots in time order on car stereos):

```
Youtube Music/
  R&B/          1 Morning/  2 Afternoon/  3 Evening/  4 Late Night/
  Jazz/         (same four slots)
  Pop/          (same four slots)
  Country/      (same four slots)
  Car Commute/  (same four slots)
  Liked Music/  (from youtube_liked_music.sh)
```

Files are `Artist - Title.mp3`, 192 kbps, with tags and square cover art. MP3 plays on almost any car stereo.

What each run does:

- **Updates yt-dlp** with `pipx upgrade yt-dlp`.
- **Finds playlists:** each folder has two search phrases (`PLAN` in the script, for example
  `Jazz|4 Late Night|late night jazz; jazz ballads`). For each phrase it keeps the top 2 official YouTube Music
  playlists (IDs that start with `RDCLAK5uy_`). It skips regional playlists by title (`EXCLUDE_TITLE_RE`:
  Hindi, Korean, Latin, OPM and so on). Remove a word from that list to allow those playlists.
- **Additions only:** downloads new tracks until each folder reaches its size share (`MAX_PER_FOLDER`
  can limit the tracks per folder per run). It never deletes or
  overwrites a file. `~/.local/share/youtube-top-playlists/archive.txt` lists every track already downloaded, so
  a track is downloaded once only. Each song is in one folder, and a song you delete by hand does not come back.
- Skips tracks shorter than 1 minute or longer than 10 minutes, and live streams.

**Size limit:** 15 GB for all of `Youtube Music`, Liked Music included (`TOTAL_CAP_BYTES`). Each of the 20 folders
gets an equal share, 750 MB (about 150 songs). A full folder stops growing. To get newer music once folders are
full, delete some songs or raise the cap.

Safety:

- Only one copy runs at a time (flock).
- It skips the run if `/mnt/hdd-stripe` is not mounted, so it never writes to the system disk.
- Before each playlist it measures the folder again, so long tracks do not overfill it.
- Downloads go to `~/.local/share/youtube-top-playlists/tmp` first, so partial files never appear in the music folders.

**Follow the progress:** `tail -f /home/leslie/.local/log/youtube-music/top_playlists.log`

**Logs and email:** each run writes `~/.local/log/youtube-music/top_playlists.log` and a `top_playlists.status`
file that `backups/backup_status_email.py` shows in the daily email under "YouTube Music (Top Playlists)".
Problems there are warnings, not backup failures.

Settings can be changed with environment variables: `DEST`, `COOKIES`, `TOTAL_CAP_BYTES`, `MAX_PER_FOLDER`,
`RUN_TIMEOUT_S`, `PAUSE_FROM`, `PAUSE_UNTIL`, `COOLDOWN_S`, `EXCLUDE_TITLE_RE`
(set them with `systemctl edit youtube-top-playlists.service`, `Environment=...`).

## License

This repository is for personal homelab use.
