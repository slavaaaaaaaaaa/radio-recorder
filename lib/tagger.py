#!/usr/bin/env python3
"""Tag a station's recordings, and rename old ones to NAMING_TZ time.

  tagger.py tag    [--force] [--cutover EPOCH] FILE...
  tagger.py rename --from-tz TZ FILE...

Settings come from the environment (exported by lib/common.sh from recorder.conf
and the station's file).
"""

import argparse
import os
import re
import sys
import time
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo

from mutagen.id3 import (
    CHAP, COMM, CTOC, ID3, SYLT, TALB, TCON, TDRC, TIT2, TPE1, TPE2, TRCK, TXXX,
    CTOCFlags, ID3NoHeaderError,
)
from mutagen.mp3 import MP3, HeaderNotFoundError

NAME_RE = re.compile(r"^(\d{4})_(\d\d)_(\d\d)_(\d\d)_(\d\d)_(\d\d)\.mp3$")
NO_OFFSET = 0xFFFFFFFF
LOOKBACK = 3 * 3600  # how far before a recording to look for the song already playing


def env(name, default=""):
    return os.environ.get(name, default)


DRY = env("DRY_RUN") == "yes"
TZ = ZoneInfo(env("NAMING_TZ", "UTC"))
STATION_NAME = env("STATION_NAME", "Radio")
LANG = env("TAG_LANG", "eng")
# ID3 TXXX markers this tool writes
TAGGED = "radio_tagged"  # when it was tagged
NAMED_TZ = "radio_tz"    # the zone its name is in (written before any rename)


def log(msg):
    print(f"[tagger] {msg}", file=sys.stderr, flush=True)


def start_of(path, tz=TZ):
    m = NAME_RE.match(path.name)
    if not m:
        return None
    return datetime(*map(int, m.groups()), tzinfo=tz)


def mmss(sec):
    sec = max(0, int(sec))
    return f"{sec // 60:02d}:{sec % 60:02d}"


# ---------- songs ----------

def load_tracks(path):
    rows = []
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                p = line.rstrip("\n").split("\t")
                if len(p) >= 5 and p[0].isdigit():
                    rows.append((int(p[0]), p[2], p[3]))
    except FileNotFoundError:
        pass
    return rows


def songs_from_log(rows, start, end):
    """(offset_seconds, artist, title) for one recording."""
    before = [r for r in rows if start - LOOKBACK <= r[0] <= start]
    inside = [r for r in rows if start < r[0] < end]
    songs = []
    if before:
        _, artist, title = before[-1]
        songs.append((0, artist, title))
    songs += [(e - start, a, t) for e, a, t in inside]
    return songs


def songs_from_cue(cue):
    """Fallback: songs from streamripper's .cue file, if its names are readable."""
    if not cue.exists():
        return []
    songs, cur = [], {}
    for raw in cue.read_bytes().splitlines():
        line = raw.strip()
        try:
            text = line.decode("utf-8")
        except UnicodeDecodeError:
            return []  # the broken UTF-16 names streamripper writes without a UTF-8 locale
        text = "".join(c for c in text if c.isprintable())  # no terminal escape codes
        if text.startswith("TRACK"):
            cur = {}
        elif m := re.match(r'(TITLE|PERFORMER) "(.*)"', text):
            cur[m.group(1)] = m.group(2)
        elif m := re.match(r"INDEX 01 (\d+):(\d\d):(\d\d)", text):
            off = int(m.group(1)) * 60 + int(m.group(2)) + int(m.group(3)) / 75
            songs.append((off, cur.get("PERFORMER", ""), cur.get("TITLE", "")))
    if not any(t for _, _, t in songs):
        return []
    return songs


def label(artist, title):
    return f"{artist} – {title}" if artist else title


# ---------- tagging ----------

def slot_end_of(start, chunk):
    """Unix time the slot this recording belongs to ends."""
    sod = start.hour * 3600 + start.minute * 60 + start.second
    return start.timestamp() - sod + ((sod + 60) // chunk + 1) * chunk


def recording_starts(folder):
    """Start times (Unix) of every recording in the folder, sorted."""
    starts = (start_of(p) for p in folder.iterdir() if NAME_RE.match(p.name))
    return sorted(s.timestamp() for s in starts if s)


def covered_span(start, chunk, starts):
    """Seconds this recording is responsible for: until the next recording starts
    (a retry after a stream drop), or until its slot ends if none follows."""
    t0 = start.timestamp()
    end = slot_end_of(start, chunk)
    nxt = next((t for t in starts if t > t0), end)
    return min(nxt, end) - t0


def write_new(path, text):
    """Replace path with a new file. Never writes through a symlink."""
    path.unlink(missing_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
    with open(fd, "w", encoding="utf-8") as f:
        f.write(text)


def remove(path):
    if path.exists():
        if DRY:
            log(f"would delete {path.name}")
        else:
            path.unlink()
            log(f"deleted {path.name}")


def is_tagged(path):
    try:
        return bool(ID3(path).getall(f"TXXX:{TAGGED}"))
    except (ID3NoHeaderError, FileNotFoundError):
        return False


JUNK_BYTES = 1024 * 1024  # a file this small with no MP3 frames is a failed connection


def tag_file(path, rows, starts, force=False):
    start = start_of(path)
    cue, lrc = path.with_suffix(".cue"), path.with_suffix(".lrc")
    chunk = int(env("CHUNK_SECONDS", "7200"))

    # Any other error reading the file propagates: cmd_tag reports it and the
    # file is left alone. Only a small file with no audio at all counts as empty.
    try:
        duration = MP3(path).info.length
    except HeaderNotFoundError:
        if path.stat().st_size >= JUNK_BYTES:
            raise RuntimeError("no MP3 frames found, but the file isn't small; leaving it alone")
        duration = 0

    # Partial = the audio covers too little of the time this file is responsible
    # for. Measured in seconds of audio, so the stream's bitrate doesn't matter,
    # and only up to the next recording, so a stream drop followed by a retry
    # keeps both halves.
    span = covered_span(start, chunk, starts)
    pct = 100 * duration / span if span > 0 else 100
    if duration == 0 or pct < int(env("MIN_FILE_PERCENT", "70")):
        what = f"{path.name}: partial ({mmss(duration)} of audio, {pct:.0f}% of its {mmss(span)})"
        if env("PARTIAL_ACTION", "delete") == "delete":
            log(f"{what}, deleting")
            for p in (path, cue, lrc):
                remove(p)
            return "deleted"
        log(f"{what}, keeping")
        if duration == 0:
            return "skipped"

    if env("TAG_ENABLED", "yes") != "yes":
        remove(cue)
        return "skipped"
    if is_tagged(path) and not force:
        remove(cue)
        return "already"

    t0 = start.timestamp()
    shift = int(env("TRACKS_OFFSET_SECONDS", "0"))
    songs = songs_from_log(rows, t0, t0 + duration)
    source = "tracks.tsv"
    if len(songs) <= 1:
        cue_songs = songs_from_cue(cue)
        if cue_songs:
            songs, source = cue_songs, "cue"
    songs = [(max(0, off + (shift if off else 0)), a, t) for off, a, t in songs]
    if songs and songs[0][0] < 30:
        songs[0] = (0, songs[0][1], songs[0][2])  # logger connects a moment after the recorder
    skip = re.compile(env("TRACKS_SKIP_REGEX") or r"(?!)", re.I)  # (?!) matches nothing
    shown = [s for s in songs if not skip.search(label(s[1], s[2]))]

    slots = 86400 // chunk
    slot = (start.hour * 3600 + start.minute * 60 + start.second + 60) // chunk % slots
    track_no = (start.day - 1) * slots + slot + 1

    try:
        tags = ID3(path)
    except ID3NoHeaderError:
        tags = ID3()
    for key in ("CHAP", "CTOC", "COMM", "SYLT"):
        tags.delall(key)
    artist = env("TAG_ARTIST") or STATION_NAME
    tags.setall("TPE1", [TPE1(encoding=3, text=artist)])
    tags.setall("TPE2", [TPE2(encoding=3, text=artist)])
    tags.setall("TALB", [TALB(encoding=3, text=start.strftime(env("TAG_ALBUM") or STATION_NAME.replace("%", "%%") + " %Y-%m"))])
    tags.setall("TIT2", [TIT2(encoding=3, text=start.strftime(env("TAG_TITLE") or "%Y-%m-%d %H:%M"))])
    tags.setall("TDRC", [TDRC(encoding=3, text=start.strftime("%Y-%m-%d"))])
    tags.setall("TCON", [TCON(encoding=3, text=env("TAG_GENRE", "Radio"))])
    tags.setall("TRCK", [TRCK(encoding=3, text=str(track_no))])

    if songs and env("TAG_TRACKLIST_COMMENT", "yes") == "yes":
        text = "\n".join(f"{mmss(o)} {label(a, t)}" for o, a, t in songs)
        tags.add(COMM(encoding=3, lang=LANG, desc="", text=text))

    if shown and env("TAG_CHAPTERS", "yes") == "yes":
        ids = []
        offsets = [o for o, _, _ in songs] + [duration]
        for i, (o, a, t) in enumerate(shown):
            nxt = next((x for x in offsets if x > o), duration)
            cid = f"ch{i:03d}"
            ids.append(cid)
            tags.add(CHAP(element_id=cid, start_time=int(o * 1000), end_time=int(nxt * 1000),
                          start_offset=NO_OFFSET, end_offset=NO_OFFSET,
                          sub_frames=[TIT2(encoding=3, text=label(a, t))]))
        tags.add(CTOC(element_id="toc", flags=CTOCFlags.TOP_LEVEL | CTOCFlags.ORDERED,
                      child_element_ids=ids, sub_frames=[TIT2(encoding=3, text="Songs")]))

    mode = env("LYRICS_MODE", "lrc")
    if shown and mode == "embedded":
        tags.add(SYLT(encoding=3, lang=LANG, format=2, type=1, desc="",
                      text=[(label(a, t), int(o * 1000)) for o, a, t in shown]))

    tags.add(TXXX(encoding=3, desc=TAGGED, text=datetime.now().isoformat(timespec="seconds")))
    tags.add(TXXX(encoding=3, desc=NAMED_TZ, text=str(TZ)))

    lrc_text = None
    if shown and mode == "lrc":
        lines = [f"[ar:{artist}]", f"[ti:{start.strftime(env('TAG_TITLE') or '%Y-%m-%d %H:%M')}]"]
        lines += [f"[{int(o) // 60:02d}:{o % 60:05.2f}]{label(a, t)}" for o, a, t in shown]
        lrc_text = "\n".join(lines) + "\n"

    summary = f"{path.name}: {len(songs)} songs from {source if songs else 'nowhere'}"
    if DRY:
        log(f"would tag {summary}")
    else:
        st = path.stat()
        tags.save(path, v2_version=4)
        os.utime(path, ns=(st.st_atime_ns, st.st_mtime_ns))  # mtime = when recording ended
        if lrc_text:
            write_new(lrc, lrc_text)
        elif lrc.exists():
            lrc.unlink()
        log(f"tagged {summary}")
    remove(cue)
    return "tagged"


def cmd_tag(a):
    rows = load_tracks(env("TRACKS_LOG"))
    counts = {}
    starts = {}
    for f in map(Path, a.files):
        start = start_of(f)
        if start is None or not f.exists():
            continue
        if a.cutover and start.timestamp() < a.cutover - 120:
            continue  # recorded under the old setup: radio-backfill handles it
        try:
            if f.parent not in starts:
                starts[f.parent] = recording_starts(f.parent)
            result = tag_file(f, rows, starts[f.parent], a.force)
        except Exception as e:
            log(f"ERROR tagging {f.name}: {e}")
            result = "error"
        counts[result] = counts.get(result, 0) + 1
    if counts:
        log("summary: " + ", ".join(f"{k} {v}" for k, v in sorted(counts.items())))
    return 1 if counts.get("error") else 0


def cmd_untagged(a):
    for f in map(Path, a.files):
        start = start_of(f)
        if start and f.exists() and start.timestamp() >= a.cutover - 120 and not is_tagged(f):
            print(f)
    return 0


def mark_renamed(path):
    """Write the radio_tz marker, keeping the file's mtime (= when it ended)."""
    try:
        tags = ID3(path)
    except ID3NoHeaderError:
        tags = ID3()
    tags.setall(f"TXXX:{NAMED_TZ}", [TXXX(encoding=3, desc=NAMED_TZ, text=str(TZ))])
    st = path.stat()
    tags.save(path, v2_version=4)
    os.utime(path, ns=(st.st_atime_ns, st.st_mtime_ns))


def cmd_rename(a):
    src_tz = ZoneInfo(a.from_tz)
    for f in map(Path, a.files):
        start = start_of(f, src_tz)
        if start is None or not f.exists():
            continue
        # radio_tz means the name is already in NAMING_TZ. It's written before the
        # rename, so a file is never renamed twice, whatever happens to tagging.
        try:
            tags = ID3(f)
            if tags.getall(f"TXXX:{NAMED_TZ}"):
                if not tags.getall(f"TXXX:{TAGGED}"):
                    print(f)  # an earlier run stopped before tagging it
                continue
        except ID3NoHeaderError:
            pass
        except Exception as e:
            log(f"WARNING: can't read tags of {f.name} ({e}), not renaming it")
            continue
        new = f.with_name(start.astimezone(TZ).strftime("%Y_%m_%d_%H_%M_%S") + ".mp3")
        if new == f:
            print(f)
            continue
        if new.exists():
            log(f"WARNING: {new.name} already exists, not renaming {f.name}")
            continue
        if DRY:
            log(f"would rename {f.name} -> {new.name}")
        else:
            try:
                mark_renamed(f)
            except Exception as e:
                log(f"WARNING: can't write tags to {f.name} ({e}), not renaming it")
                continue
            f.rename(new)
            cue = f.with_suffix(".cue")
            if cue.exists():
                cue.rename(new.with_suffix(".cue"))
            log(f"renamed {f.name} -> {new.name}")
        print(new if not DRY else f)
    return 0


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    t = sub.add_parser("tag")
    t.add_argument("--force", action="store_true", help="re-tag files that are already tagged")
    t.add_argument("--cutover", type=float, default=0, help="skip files that started before this Unix time")
    t.add_argument("files", nargs="*")
    r = sub.add_parser("rename")
    r.add_argument("--from-tz", required=True)
    r.add_argument("files", nargs="*")
    u = sub.add_parser("untagged", help="print recordings since the cutover that aren't tagged")
    u.add_argument("--cutover", type=float, default=0)
    u.add_argument("files", nargs="*")
    a = p.parse_args()
    sys.exit({"tag": cmd_tag, "rename": cmd_rename, "untagged": cmd_untagged}[a.cmd](a))


if __name__ == "__main__":
    main()
