#!/usr/bin/env python3
"""Fake Healthchecks.io for tests/smoke.sh. Appends '<path> leaked=<bool> <body>'
to WORK_DIR/pings for every ping; leaked says whether the secret part of the URL
was on any process's command line. Replies "OK (not found)" to unknown paths.

Usage: fake_healthcheck.py WORK_DIR   (needs cert.pem and key.pem there; writes hc.port)
"""

import glob
import http.server
import ssl
import sys

work = sys.argv[1]


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        leaked = False
        for p in glob.glob("/proc/[0-9]*/cmdline"):
            try:
                with open(p, "rb") as f:
                    leaked |= b"secret-id" in f.read()
            except OSError:
                pass
        with open(f"{work}/pings", "a") as f:
            f.write(f"{self.path} leaked={leaked} {body!r}\n")
        reply = b"OK" if self.path.startswith("/secret-id") else b"OK (not found)"
        self.send_response(200)
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(f"{work}/cert.pem", f"{work}/key.pem")
server.socket = ctx.wrap_socket(server.socket, server_side=True)
with open(f"{work}/hc.port", "w") as f:
    f.write(str(server.server_port))
server.serve_forever()
