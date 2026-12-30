#!/usr/bin/env python3
"""Checks that lib/nowplaying.py copes with a hostile server. Run by smoke.sh."""

import sys
import urllib.error
import urllib.request
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "lib"))
import nowplaying as np  # noqa: E402

# Control characters go, real titles stay.
assert np.parse_metadata(b"StreamTitle='A - \x1b]0;x\x07\x1b[31mred';") == "A - ]0;x[31mred"
assert np.parse_metadata("StreamTitle='Мара - Адмиралъ';".encode()) == "Мара - Адмиралъ"
assert np.parse_metadata("StreamTitle='Кино - Группа крови';".encode("cp1251")) == "Кино - Группа крови"
assert len(np.parse_metadata(b"StreamTitle='" + b"x" * 4000 + b"';")) == np.MAX_TITLE

# A flood is cut off after the burst.
np.log = lambda msg: None
limit = np.TitleLimit()
assert np.TITLE_BURST <= sum(limit.allow() for _ in range(10000)) <= np.TITLE_BURST + 1


def follow(old, new):
    try:
        return np.SafeRedirect().redirect_request(urllib.request.Request(old), None, 302, "", {}, new)
    except urllib.error.URLError:
        return None


assert follow("http://8.8.8.8/a", "http://127.0.0.1/b") is None
assert follow("http://8.8.8.8/a", "http://192.168.1.1/b") is None
assert follow("http://8.8.8.8/a", "http://[::1]/b") is None
assert follow("https://8.8.8.8/a", "http://8.8.8.8/b") is None
assert follow("http://8.8.8.8/a", "ftp://8.8.8.8/b") is None
assert follow("http://8.8.8.8/a", "https://1.1.1.1/b") is not None
assert follow("http://127.0.0.1/a", "http://127.0.0.1/b") is not None  # a station on this machine
