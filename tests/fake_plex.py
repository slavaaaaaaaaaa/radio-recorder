#!/usr/bin/env python3
"""Fake Plex for tests/smoke.sh: answers one request, then writes
'<X-Plex-Token header> leaked=<True|False>' to WORK_DIR/plex.seen, where
leaked says whether the token was on any process's command line at that moment.

Usage: fake_plex.py WORK_DIR   (writes the port it listens on to WORK_DIR/plex.port)
"""

import glob
import http.server
import sys

work = sys.argv[1]
with open(f"{work}/plex.token") as f:
    token = f.read().strip().encode()


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        leaked = False
        for p in glob.glob("/proc/[0-9]*/cmdline"):
            try:
                with open(p, "rb") as f:
                    leaked |= token in f.read()
            except OSError:
                pass
        with open(f"{work}/plex.seen", "w") as f:
            f.write(f"{self.headers.get('X-Plex-Token')} leaked={leaked}\n")
        self.send_response(200)
        self.end_headers()

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(f"{work}/plex.port", "w") as f:
    f.write(str(server.server_port))
server.timeout = 30
server.handle_request()
