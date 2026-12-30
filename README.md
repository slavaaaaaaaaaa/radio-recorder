# radio-recorder

Records an internet radio stream (Icecast/Shoutcast, any `http(s)://` URL) in
fixed slots, 2 hours by default. It logs every song that plays, tags the
recordings for Plex, and keeps the folder under a size and file-count limit.
Everything runs from cron. Each station is one small config file, and several
stations can run side by side.

Ours is NASHE Radio: `stations/nashe.conf`, `cron/nashe.cron`.

## How it works

| Cron (station's time zone) | Script | What it does |
|---|---|---|
| start of every slot | `bin/radio-record` | streamripper records `STREAM_URL` until the slot ends; `lib/nowplaying.py` logs each song change to `tracks.tsv`. If the stream drops, it retries (and tries `FALLBACK_URLS`) until the slot ends. |
| :20 every 2 h | `bin/radio-tag` | For each finished recording: deletes partial ones, writes ID3 tags (artist, monthly album, title), the song list as the comment, one chapter per song, and a timed `.lrc` lyrics file. Deletes `.cue` files. |
| 04:40 daily | `bin/radio-prune` | Deletes the oldest recordings until under `RETENTION_MAX_FILES` and `RETENTION_MAX_GB`. |
| :50 hourly | `bin/radio-status --check` | Logs problems: no new recording, logger not running, no songs logged, disk full, untagged files, missing slots. |

Files in the station's `OUT_DIR` (flat):

```
2026_12_30_14_00_00.mp3   recording; name = start time in NAMING_TZ
2026_12_30_14_00_00.lrc   timed song names; Plex shows them as lyrics
tracks.tsv                every song change ever logged (never pruned)
```

`tracks.tsv` is plain tab-separated text, e.g. `grep Кино /mnt/stuff/nashe/tracks.tsv`.

## Stations and settings

Three files are read in order, and later ones win:

1. `recorder.conf`: defaults for every station, each one commented. Don't edit it for a station.
2. `stations/NAME.conf`: one station. At least `STREAM_URL` and `OUT_DIR`.
3. `stations/NAME.local.conf` (optional, gitignored): this machine's overrides for that station.

All three are run as shell code, so the scripts refuse to load one that isn't
yours or that other users can write to.

Every script picks its station from `--station NAME` (or a path to a station
file), else `$RADIO_STATION` (the cron file sets it), else the only file in
`stations/`.

A new station:

```bash
cat > stations/example.conf <<'EOF'
STATION_NAME="Example FM"
STREAM_URL="https://stream.example.com/live.mp3"
OUT_DIR="/mnt/stuff/example"   # its own folder: one station per folder
NAMING_TZ="America/Los_Angeles"
EOF
mkdir -p /mnt/stuff/example
sed -e 's/^RADIO_STATION=.*/RADIO_STATION=example/' \
    -e 's|^CRON_TZ=.*|CRON_TZ=America/Los_Angeles|' cron/nashe.cron > cron/example.cron
./install.sh example
```

Settings you're most likely to change:

| Setting | Default | |
|---|---|---|
| `STREAM_URL` | none, required | The stream. `FALLBACK_URLS` = space-separated mirrors. |
| `OUT_DIR` | none, required | The station's recordings folder. |
| `NAMING_TZ` | the system's zone | File names, slots and tags. **Must equal `CRON_TZ` in the station's cron file.** |
| `STATION_NAME` | file name | Artist tag and album name (`TAG_ARTIST`, `TAG_ALBUM` override them). |
| `RETENTION_MAX_GB` | `30` | Size limit for the recordings. `0` = off. |
| `RETENTION_MAX_FILES` | `260` | Count limit; 260 × 2 h ≈ 30 GB ≈ 21–22 days at 128 kbps. `0` = off. The stricter limit wins. |
| `CHUNK_SECONDS` | `7200` | Slot length. **Also change the `radio-record` line in the station's cron file.** |
| `TRACKS_OFFSET_SECONDS` | `0` | Shift song times if chapters/lyrics are consistently early or late. Then `bin/radio-tag --force`. |
| `TRACKS_SKIP_REGEX` | none | Left out of chapters and lyrics (still in the comment and `tracks.tsv`); NASHE uses `JINGLE`. |
| `LYRICS_MODE` | `lrc` | `lrc` sidecar file, `embedded` (inside the MP3), or `none`. |
| `PLEX_REFRESH` | `no` | Ask Plex to rescan the folder after changes; needs `PLEX_SECTION_ID` and `PLEX_TOKEN_FILE`. |

## Install

```bash
./install.sh [STATION...]   # checks dependencies, each station's config and cron file; prints the sudo step
tests/smoke.sh              # optional: runs everything against a throwaway station (needs ffmpeg)
```

Then install each station's cron file:

```bash
sudo install -m 644 -o root -g root cron/nashe.cron /etc/cron.d/radio-nashe
```

Recording starts at the next slot. `/etc/cron.d/radio-NAME` is a copy: after
editing the cron file, run the `sudo install` line again. Script and config
changes need nothing.

## Plex

Point a Music library at the station's `OUT_DIR`. Recordings appear with the
station as the artist, one album per month. Turn on the library's
local-assets/sidecar lyrics setting for the `.lrc` files (Plex Pass), and
"Empty trash automatically after every scan" so pruned recordings disappear.
Optional automatic rescans:

```bash
# prompts for the token without echoing it or saving it in shell history; file is created mode 600
(umask 077; read -rsp 'Plex token: ' t && echo && printf '%s\n' "$t" > ~/.config/radio-recorder/plex.token)
cat >> stations/nashe.local.conf <<'EOF'
PLEX_REFRESH=yes
PLEX_SECTION_ID=5
EOF
```

## Everyday commands

```bash
bin/radio-status --station nashe    # report (--station can be left out while there's only one station)
bin/radio-tag --force               # re-tag everything since the cutover (after changing TAG_* settings)
bin/radio-prune --dry-run           # see what would be deleted
tail -f ~/.local/state/radio-recorder/nashe/recorder.log
```

Every script takes `--station`, `--dry-run` and `--help`.

## Files

```
recorder.conf   defaults for every station
stations/       one NAME.conf per station (nashe.conf = NASHE Radio)
bin/            the scripts cron and you run
lib/            common.sh (config, logging, locks), nowplaying.py (song logger), tagger.py (tags, chapters, lyrics)
cron/           NAME.cron per station → /etc/cron.d/radio-NAME
tests/          smoke.sh, fake_plex.py
```

Each station's state lives in `~/.local/state/radio-recorder/NAME/`: the log,
lock files, the song logger's pid, and `cutover` (the time of the station's
first `radio-record` run; `radio-tag` only tags recordings made since then,
and `radio-backfill --from-tz TZ` renames and tags the ones from before).

## Backlog

- Email alerts from `radio-status --check` (needs msmtp and an SMTP account).
- Splitting recordings into per-song files from `tracks.tsv`.
- A systemd service instead of cron for the recorder.
