#!/usr/bin/env python3
"""Log song changes from an Icecast/Shoutcast stream's now-playing metadata.

Connects with "Icy-MetaData: 1", discards the audio and appends one row to
TRACKS_LOG every time StreamTitle changes, until the given end time.

Row format (tab-separated):  epoch  local_time  artist  title  raw
"""

import argparse
import fcntl
import os
import signal
import sys
import time
import urllib.request
from datetime import datetime
from zoneinfo import ZoneInfo

HEADER = "epoch\tlocal_time\tartist\ttitle\traw\n"
MAX_METAINT = 1024 * 1024  # real servers use 8-64 KiB; refuse anything that would eat memory


def log(msg):
    print(f"{datetime.now():%F %T} [nowplaying] {msg}", file=sys.stderr, flush=True)


def clean(s):
    return " ".join(s.replace("\t", " ").split())


def split_title(raw):
    if " - " in raw:
        artist, title = raw.split(" - ", 1)
        return clean(artist), clean(title)
    return "", clean(raw)


def parse_metadata(block):
    """Return the StreamTitle from an ICY metadata block, or None."""
    block = block.rstrip(b"\0")
    start = block.find(b"StreamTitle='")
    if start < 0:
        return None
    start += len(b"StreamTitle='")
    end = block.find(b"';", start)
    raw = block[start:end if end >= 0 else len(block)]
    for enc in ("utf-8", "cp1251"):
        try:
            return clean(raw.decode(enc))
        except UnicodeDecodeError:
            pass
    return clean(raw.decode("latin-1"))


def last_raw(path):
    """The raw title of the last row already in the log, so reconnects and
    overlapping slots don't write the same song twice."""
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            f.seek(max(0, f.tell() - 4096))
            lines = f.read().decode("utf-8", "replace").splitlines()
    except FileNotFoundError:
        return None
    for line in reversed(lines):
        parts = line.split("\t")
        if len(parts) >= 5 and parts[0].isdigit():
            return parts[4]
    return None


def append_row(path, tz, raw, dry_run, now):
    artist, title = split_title(raw)
    local = datetime.fromtimestamp(now, tz).strftime("%Y-%m-%d %H:%M:%S")
    row = f"{int(now)}\t{local}\t{artist}\t{title}\t{raw}\n"
    if dry_run:
        log(f"would log: {row.strip()}")
        return
    with open(path, "a", encoding="utf-8") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        if f.tell() == 0:
            f.write(HEADER)
        f.write(row)


def listen(url, user_agent, end, path, tz, dry_run, kbps):
    req = urllib.request.Request(url, headers={"Icy-MetaData": "1", "User-Agent": user_agent})
    with urllib.request.urlopen(req, timeout=20) as r:
        metaint = int(r.headers.get("icy-metaint") or 0)
        if not metaint:
            raise RuntimeError("stream sends no now-playing metadata (no icy-metaint)")
        if not 0 < metaint <= MAX_METAINT:
            raise RuntimeError(f"implausible icy-metaint {metaint}")
        br = r.headers.get("icy-br", "")
        rate = (int(br) if br.isdigit() else kbps) * 125  # bytes per second
        connected = time.time()
        audio = 0
        log(f"connected to {url} ({rate // 125} kbps)")
        while time.time() < end:
            audio += len(r.read(metaint))
            length = r.read(1)
            if not length:
                raise RuntimeError("stream closed")
            n = length[0] * 16
            if not n:
                continue
            raw = parse_metadata(r.read(n))
            if raw and raw != last_raw(path):
                # Time by stream position, not wall clock: the server sends a burst of
                # buffered audio on connect, so reading runs ahead of real time. A
                # recording that connected at the same moment got the same burst,
                # so this lines up with offsets inside the recorded file.
                append_row(path, tz, raw, dry_run, connected + audio / rate)
                log(f"now playing: {raw}")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--end", type=float, required=True, help="stop at this Unix time")
    p.add_argument("--url", action="append", required=True, help="stream URL (repeat for fallbacks)")
    p.add_argument("--user-agent", default="radio-recorder")
    p.add_argument("--log", required=True, help="tracks.tsv path")
    p.add_argument("--tz", default="UTC")
    p.add_argument("--retry-delay", type=float, default=30)
    p.add_argument("--kbps", type=int, default=128, help="used if the stream doesn't say")
    p.add_argument("--dry-run", action="store_true")
    a = p.parse_args()

    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    tz = ZoneInfo(a.tz)
    i = 0
    while time.time() < a.end:
        url = a.url[i % len(a.url)]
        try:
            listen(url, a.user_agent, a.end, a.log, tz, a.dry_run, a.kbps)
        except Exception as e:  # network errors, timeouts, bad responses
            log(f"error on {url}: {e}; retrying in {a.retry_delay:.0f}s")
            i += 1
            time.sleep(min(a.retry_delay, max(0, a.end - time.time())))
    log("slot over, stopping")


if __name__ == "__main__":
    main()
