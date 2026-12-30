# Plan: NASHE recorder scripts

## Why

The old setup was four lines in `/etc/crontab`:

```
0 */2 * * * slava streamripper https://nashe1.hostingradio.ru:80/nashe-128.mp3 -a \%d -A -l 7200 -d /mnt/stuff/nashe/ -u 'curl/7.51.0'
0 6 * * *   slava cd /mnt/stuff/nashe/; rm *cue; find -mtime 1 -exec id3v2 -a nashe -A nashe -t {} {} \;; done
4 4 * * *   slava find /mnt/stuff/nashe/ -mtime +30 -delete
4 3 50 * *  slava find /mnt/stuff/nashe/ -size -80M -type f | xargs rm
```

| # | Problem | Fix |
|---|---|---|
| 1 | The 6am tagging job had a `; done` syntax error and never ran | `radio-tag` |
| 2 | Even fixed, it would write ID3 data into `.cue` files and set titles like `./file.mp3` | Tag only finished `.mp3` files, with proper titles |
| 3 | `rm *cue` would delete the cue of the recording in progress | Every script skips the file being recorded |
| 4 | `4 3 50 * *` is invalid (skipped); if it ran it would delete the recording in progress | `radio-prune` + partial-file handling in `radio-tag` |
| 5 | streamripper progress flooded the system log every ~13 s | Output to `/dev/null`; scripts log to their own file |
| 6 | No ID3 tags, so Plex showed Unknown Artist | Tags on every new file, plus a one-time backfill |
| 7 | Song names lost: cue files held 3 garbage bytes per song (no UTF-8 locale under cron) | Own now-playing logger; UTF-8 flags for streamripper as a fallback |
| 8 | Retention by age only (~42 GB) | `RETENTION_MAX_GB` + `RETENTION_MAX_FILES` |
| 9 | A stream drop left a gap until the next slot | Retry until the slot ends, with fallback URLs |
| 10 | Not under version control | This repo; cron file in `/etc/cron.d/radio-nashe` |
| 11 | Nothing reported failures | `radio-status --check` (email alerts on the backlog) |

## Decisions

- Cue files: **deleted** after tagging.
- Filenames, tags and slots: **Moscow time** (`CRON_TZ=Europe/Moscow`, `NAMING_TZ`).
- Layout: **flat** folder.
- Retention: only **`RETENTION_MAX_GB=30`** and **`RETENTION_MAX_FILES=260`** (≈ 30 GB of 2-hour recordings); the stricter wins.
- Song names: **own logger** (option B), stored as **comment tracklist, ID3 chapters and a timed `.lrc` file** (Plex Pass lyrics). No splitting.
- Backfill: **rename** existing files from Pacific to Moscow time.
- Email alerts: **backlog**.

## Built

See README.md for usage. Since rebuilt as a generic recorder: the code knows
nothing about NASHE; `stations/nashe.conf` (URL, Moscow time, tags, jingle
filter) and `cron/nashe.cron` hold everything station-specific. Pieces:

- `recorder.conf`: defaults for every station; `stations/NAME.conf` per station.
- `bin/radio-record`: streamripper + `lib/nowplaying.py` for one slot; retries; lock.
- `bin/radio-tag`: `lib/tagger.py tag` for finished recordings since the cutover; orphan cleanup; Plex refresh.
- `bin/radio-prune`: size and count limits, oldest first, never the file in progress.
- `bin/radio-status`: report, or `--check` for problems only.
- `bin/radio-backfill`: rename + tag recordings from before the cutover, then prune.
- `cron/nashe.cron`, `install.sh`, `tests/smoke.sh`.

Song timing: the logger times each song change by stream position (bytes of
audio received), not wall-clock time, because the server sends a burst of
buffered audio on connect. This lines the times up with offsets inside the
recording; `TRACKS_OFFSET_SECONDS` is there for fine-tuning.

## Migration checklist

Best done a few minutes before an even Moscow hour.

1. [ ] `./install.sh`
2. [ ] Old setup off: `sudo sed -i.bak '/nashe/ s/^/# /' /etc/crontab`
3. [ ] New setup on: `sudo install -m 644 -o root -g root cron/nashe.cron /etc/cron.d/radio-nashe`
4. [ ] After the first new recording starts, stop the old one:
       `pkill -u "$USER" -f '^streamripper .* -a %d -A -l 7200'`
5. [ ] `bin/radio-status` after the first slot
6. [ ] After the old setup's last recording finishes (≤ 2 h later):
       `bin/radio-backfill --from-tz America/Los_Angeles --dry-run`, then without `--dry-run`
       (old names are Pacific time; old recordings get basic tags only, their song names were never captured)
7. [ ] Plex: Music library on `/mnt/stuff/nashe`, sidecar lyrics on, empty trash after scan; optionally `PLEX_REFRESH`
8. [ ] Check chapters and lyrics in Plex and VLC; tune `TRACKS_OFFSET_SECONDS` in `stations/nashe.conf` if needed
9. [ ] Delete `~/nashe/uh.cil` and, if wanted, the July 2025 test files; `~/.local/state/nashe/` (from test runs before the rename)

## Backlog

- Email alerts (msmtp + SMTP account; `ALERT_EMAIL`).
- Split recordings into per-song files from `tracks.tsv`.
- systemd service instead of cron for the recorder.
- Move recordings off `/mnt/stuff` (disk at 100%).
