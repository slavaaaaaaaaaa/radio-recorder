#!/usr/bin/env python3
"""Fake https radio station for tests/smoke.sh: sends an MP3 file in a loop at
about 128 kbps to every client, over plain http if a third argument is given.
/redirect sends clients to /live.mp3 instead. Writes its port to WORK_DIR/stream.port.

Usage: fake_stream.py WORK_DIR MP3 [http]   (needs WORK_DIR/cert.pem and key.pem)
"""

import http.server
import ssl
import sys
import time

work, mp3, *plain = sys.argv[1:]
with open(mp3, "rb") as f:
    audio = f.read()


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", "/live.mp3")
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "audio/mpeg")
        self.end_headers()
        pos = 0
        try:
            while True:
                self.wfile.write(audio[pos:pos + 4000])
                pos = pos + 4000 if pos + 4000 < len(audio) else 0
                time.sleep(0.25)
        except OSError:
            pass

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
if not plain:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(f"{work}/cert.pem", f"{work}/key.pem")
    server.socket = ctx.wrap_socket(server.socket, server_side=True)
with open(f"{work}/{'http' if plain else 'stream'}.port", "w") as f:
    f.write(str(server.server_port))
server.serve_forever()
