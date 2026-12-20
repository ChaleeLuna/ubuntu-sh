"""Tests of web/app.py, run on the Mac:  python3 -m unittest tests/webapp_test.py -v
Each test starts its own app.py on a free port with temporary directories."""
import hashlib
import http.client
import json
import os
import secrets
import socket
import subprocess
import sys
import tempfile
import time
import unittest

APP = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "web", "app.py")
PW = "Correct-horse-battery-9"


def hashed(password):
    salt = secrets.token_bytes(16)
    return "pbkdf2_sha256$600000$%s$%s" % (salt.hex(), hashlib.pbkdf2_hmac("sha256", password.encode(), salt, 600000).hex())


class App:
    def __init__(self, users, idle=1800):
        self.dir = tempfile.mkdtemp(prefix="webapp-")
        for d in ("data", "state", "static"):
            os.mkdir(os.path.join(self.dir, d))
        self.users = os.path.join(self.dir, "state", "users")
        with open(self.users, "w") as f:
            f.write("".join("%s:%s\n" % (u, hashed(p)) for u, p in users.items()))
        os.chmod(self.users, 0o600)
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            self.port = s.getsockname()[1]
        env = dict(os.environ, SMWEB_PORT=str(self.port), SMWEB_IDLE=str(idle), SMWEB_USERS=self.users,
                   SMWEB_DATA=os.path.join(self.dir, "data"), SMWEB_STATE=os.path.join(self.dir, "state"),
                   SMWEB_STATIC=os.path.join(self.dir, "static"))
        self.proc = subprocess.Popen([sys.executable, "-I", APP], env=env, stderr=subprocess.DEVNULL)
        for _ in range(50):
            try:
                socket.create_connection(("127.0.0.1", self.port), 0.2).close()
                break
            except OSError:
                time.sleep(0.1)

    def stop(self):
        self.proc.kill()
        self.proc.wait()

    def call(self, method, path, body=None, cookie=None):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        h = {"Content-Type": "application/json"}
        if cookie:
            h["Cookie"] = cookie
        c.request(method, path, json.dumps(body) if body is not None else None, h)
        r = c.getresponse()
        data = r.read()
        try:
            j = json.loads(data or b"{}")
        except ValueError:
            j = {}
        return r.status, j, r.getheader("Set-Cookie") or ""

    def login(self, user="admin", password=PW, remember=False):
        st, _, sc = self.call("POST", "/api/login", {"username": user, "password": password, "remember": remember})
        return st, sc.split(";")[0] if st == 200 else None, sc

    def me(self, cookie):
        return self.call("GET", "/api/me", cookie=cookie)[0]


class AppTest(unittest.TestCase):
    def start(self, users=None, idle=1800):
        app = App(users or {"admin": PW}, idle)
        self.addCleanup(app.stop)
        return app

    def test_static_font_and_icons(self):
        a = self.start()
        files = {"NotoSansThai.woff2": b"wOF2", "icon.svg": b"<svg/>", "icon-192.png": b"\x89PNG", "manifest.webmanifest": b"{}", "index.html": b"<!doctype html>"}
        for n, b in files.items():
            with open(os.path.join(a.dir, "static", n), "wb") as f:
                f.write(b)
        for path, ctype, cache in [("/font/NotoSansThai.woff2", "font/woff2", "max-age=604800"), ("/icon.svg", "image/svg+xml", "max-age=604800"),
                                   ("/icon-192.png", "image/png", "max-age=604800"), ("/manifest.webmanifest", "application/manifest+json", "max-age=86400"),
                                   ("/", "text/html; charset=utf-8", "no-store")]:
            c = http.client.HTTPConnection("127.0.0.1", a.port, timeout=30)
            c.request("GET", path)
            r = c.getresponse()
            r.read()
            self.assertEqual((r.status, r.getheader("Content-Type")), (200, ctype), path)
            self.assertIn(cache, r.getheader("Cache-Control"), path)
            self.assertEqual(len(r.headers.get_all("Cache-Control")), 1, path)
        self.assertEqual(a.call("GET", "/font/other.woff2")[0], 404)

    def test_remember_cookie(self):
        a = self.start()
        _, _, sc = a.login(remember=True)
        self.assertIn("Max-Age=2592000", sc)
        _, _, sc = a.login(remember=False)
        self.assertIn("Max-Age=43200", sc)

    def test_remember_no_idle(self):
        a = self.start(idle=2)
        _, kept, _ = a.login(remember=True)
        _, short, _ = a.login(remember=False)
        time.sleep(4)
        self.assertEqual(a.me(kept), 200)
        self.assertEqual(a.me(short), 401)

    def test_password_change(self):
        a = self.start()
        _, other, _ = a.login()
        _, mine, _ = a.login()
        st, j, _ = a.call("POST", "/api/password", {"current": "wrong-password-1", "new": "Another-good-pass-1"}, mine)
        self.assertEqual((st, j.get("error")), (403, "The current password is wrong."))
        st, j, _ = a.call("POST", "/api/password", {"current": PW, "new": "short-pass1"}, mine)
        self.assertEqual((st, j.get("error")), (400, "The new password needs at least 12 characters."))
        st, j, _ = a.call("POST", "/api/password", {"current": PW, "new": "Another-good-pass-1"}, mine)
        self.assertEqual(st, 200)
        self.assertEqual(j.get("ended"), 1)
        self.assertEqual(a.login()[0], 401)
        self.assertEqual(a.login(password="Another-good-pass-1")[0], 200)
        self.assertEqual(a.me(other), 401)
        self.assertEqual(a.me(mine), 200)

    def test_others_kept(self):
        a = self.start({"admin": PW, "bob": PW})
        bob = [x for x in open(a.users).read().splitlines() if x.startswith("bob:")][0]
        _, mine, _ = a.login()
        self.assertEqual(a.call("POST", "/api/password", {"current": PW, "new": "Another-good-pass-1"}, mine)[0], 200)
        lines = open(a.users).read().splitlines()
        self.assertIn(bob, lines)
        self.assertEqual(len(lines), 2)
        self.assertEqual(os.stat(a.users).st_mode & 0o777, 0o600)

    def test_account_own_only(self):
        a = self.start({"admin": PW, "bob": PW})
        _, mine, _ = a.login()
        _, second, _ = a.login()
        _, bob, _ = a.login("bob")
        st, j, _ = a.call("GET", "/api/account", cookie=mine)
        self.assertEqual(st, 200)
        self.assertEqual(j["user"], "admin")
        self.assertEqual(len(j["sessions"]), 2)
        self.assertEqual(sum(1 for s in j["sessions"] if s["current"]), 1)
        bob_id = a.call("GET", "/api/account", cookie=bob)[1]["sessions"][0]["id"]
        self.assertEqual(a.call("POST", "/api/sessions/end", {"id": bob_id}, mine)[0], 404)
        st, j, _ = a.call("POST", "/api/sessions/end", {"others": True}, mine)
        self.assertEqual((st, j.get("ended")), (200, 1))
        self.assertEqual((a.me(mine), a.me(second), a.me(bob)), (200, 401, 200))

    def test_password_rate_limit(self):
        a = self.start()
        _, mine, _ = a.login()
        for _ in range(5):
            a.call("POST", "/api/password", {"current": "wrong-password-1", "new": "Another-good-pass-1"}, mine)
        self.assertEqual(a.call("POST", "/api/password", {"current": PW, "new": "Another-good-pass-1"}, mine)[0], 429)

    def test_post_needs_session(self):
        a = self.start()
        self.assertEqual(a.call("POST", "/api/password", {"current": PW, "new": "Another-good-pass-1"})[0], 401)
        self.assertEqual(a.call("POST", "/api/sessions/end", {"others": True})[0], 401)


if __name__ == "__main__":
    unittest.main()
