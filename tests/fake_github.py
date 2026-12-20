#!/usr/bin/env python3
"""A tiny stand-in for the GitHub releases API, for tests/selfupdate.sh.
  fake_github.py PORT DIR
  /releases/latest  -> DIR/latest.json (403 when DIR/ratelimit exists)
  /assets/NAME      -> DIR/NAME (only the first half when DIR/half exists)"""
import http.server, os, sys
PORT, DIR = int(sys.argv[1]), sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, body, ctype="application/json"):
        self.send_response(code); self.send_header("Content-Type", ctype); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        if self.path.endswith("/releases/latest"):
            if os.path.exists(os.path.join(DIR, "ratelimit")):
                return self.send(403, b'{"message":"API rate limit exceeded"}')
            try:
                return self.send(200, open(os.path.join(DIR, "latest.json"), "rb").read())
            except OSError:
                return self.send(404, b'{"message":"Not Found"}')
        if self.path.startswith("/assets/"):
            name = os.path.basename(self.path)
            try:
                data = open(os.path.join(DIR, name), "rb").read()
            except OSError:
                return self.send(404, b"not found", "text/plain")
            if name == "server-manager" and os.path.exists(os.path.join(DIR, "half")):
                data = data[: len(data) // 2]
            return self.send(200, data, "application/octet-stream")
        self.send(404, b"{}")
http.server.HTTPServer(("127.0.0.1", PORT), H).serve_forever()
