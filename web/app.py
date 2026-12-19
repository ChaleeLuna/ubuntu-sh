#!/usr/bin/env python3
"""Read-only web dashboard of server-manager.

It only serves files: the JSON snapshots that the root collector writes, and the
static page. There is no endpoint that runs a command or changes the server.
Runs as the unprivileged user srvmgr-web and listens on 127.0.0.1 only; Tailscale
Serve (HTTPS) or an SSH tunnel brings visitors to it.
"""
import hashlib
import hmac
import http.cookies
import http.server
import json
import os
import re
import secrets
import socketserver
import threading
import time
import urllib.parse

DATA = os.environ.get("SMWEB_DATA", "/var/lib/server-manager/web/data")
USERS = os.environ.get("SMWEB_USERS", "/var/lib/server-manager/web/users")
STATE = os.environ.get("SMWEB_STATE", "/var/lib/server-manager/web-state")
STATIC = os.environ.get("SMWEB_STATIC", "/usr/local/lib/server-manager/web")
PORT = int(os.environ.get("SMWEB_PORT", "8765"))
IDLE = int(os.environ.get("SMWEB_IDLE", "1800"))        # sign out after 30 minutes without use
MAX_AGE = int(os.environ.get("SMWEB_MAXAGE", "43200"))  # and after 12 hours at most
COOKIE = "sm_session"
STATIC_FILES = {"/": ("index.html", "text/html; charset=utf-8"),
                "/app.js": ("app.js", "text/javascript; charset=utf-8"),
                "/app.css": ("app.css", "text/css; charset=utf-8")}
NAME_RE = re.compile(r"^[a-z_]{1,32}$")

lock = threading.Lock()
sessions = {}   # sha256(token) -> {user, created, seen, ip, agent, via}
failures = {}   # "ip:..." or "user:..." -> [timestamps]


def now():
    return int(time.time())


def audit(event, user, ip, via="", agent=""):
    """One JSON line per sign-in event; the menu of server-manager shows them."""
    line = json.dumps({"time": now(), "event": event, "user": user, "ip": ip, "via": via,
                       "agent": agent[:160]}) + "\n"
    path = os.path.join(STATE, "audit.log")
    with lock:
        try:
            if os.path.exists(path) and os.path.getsize(path) > 2_000_000:
                os.replace(path, path + ".1")
            with open(path, "a", encoding="utf-8") as f:
                f.write(line)
        except OSError:
            pass


def save_sessions():
    path = os.path.join(STATE, "sessions.json")
    tmp = path + ".tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(sessions, f)
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except OSError:
        pass


def load_sessions():
    try:
        with open(os.path.join(STATE, "sessions.json"), encoding="utf-8") as f:
            sessions.update(json.load(f))
    except (OSError, ValueError):
        pass


def check_password(user, password):
    """users file: one line per account, user:pbkdf2_sha256$iterations$salt$hash.
    It is read on every sign-in, so changes made in the menu apply at once."""
    stored = None
    try:
        with open(USERS, encoding="utf-8") as f:
            for line in f:
                name, _, value = line.strip().partition(":")
                if name == user:
                    stored = value
    except OSError:
        return False
    if not stored:
        # Spend the same time as for a real account, so names cannot be guessed by timing
        hashlib.pbkdf2_hmac("sha256", password.encode(), b"0" * 16, 600000)
        return False
    try:
        algo, rounds, salt, digest = stored.split("$")
        if algo != "pbkdf2_sha256":
            return False
        test = hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(salt), int(rounds))
        return hmac.compare_digest(test.hex(), digest)
    except (ValueError, TypeError):
        return False


def too_many(key, limit, window=900):
    t = now()
    with lock:
        hits = [x for x in failures.get(key, []) if t - x < window]
        failures[key] = hits
        return len(hits) >= limit


def note_failure(*keys):
    t = now()
    with lock:
        for k in keys:
            failures.setdefault(k, []).append(t)


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "dashboard"
    sys_version = ""

    # --- helpers ---------------------------------------------------------
    def client_ip(self):
        peer = self.client_address[0]
        fwd = self.headers.get("X-Forwarded-For", "")
        # Only a proxy on this machine (Tailscale Serve) may say who the visitor is
        if peer in ("127.0.0.1", "::1") and fwd:
            return fwd.split(",")[0].strip()[:64]
        return peer

    def via(self):
        login = self.headers.get("Tailscale-User-Login", "")
        return ("tailscale:" + login[:80]) if login else ("https" if self.is_https() else "local")

    def is_https(self):
        return self.headers.get("X-Forwarded-Proto", "") == "https"

    def security_headers(self):
        self.send_header("Content-Security-Policy",
                         "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; "
                         "connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Cache-Control", "no-store")
        if self.is_https():
            self.send_header("Strict-Transport-Security", "max-age=31536000")

    def reply(self, code, body, ctype="application/json", extra=None):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.security_headers()
        for k, v in (extra or []):
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def log_message(self, fmt, *args):  # short access log in the journal, never with cookies
        print(f"{self.client_ip()} {self.command} {urllib.parse.urlsplit(self.path).path[:80]} {args[1] if len(args) > 1 else ''}", flush=True)

    def token(self):
        try:
            c = http.cookies.SimpleCookie(self.headers.get("Cookie", ""))
            return c[COOKIE].value if COOKIE in c else ""
        except http.cookies.CookieError:
            return ""

    def session(self):
        tok = self.token()
        if not tok:
            return None
        key = hashlib.sha256(tok.encode()).hexdigest()
        t = now()
        with lock:
            s = sessions.get(key)
            if not s:
                return None
            if t - s["seen"] > IDLE or t - s["created"] > MAX_AGE:
                del sessions[key]
                save_sessions()
                expired = s
            else:
                if t - s["seen"] > 30:
                    s["seen"] = t
                    save_sessions()
                return s
        audit("expired", expired["user"], self.client_ip(), expired.get("via", ""))
        return None

    def same_origin(self):
        origin = self.headers.get("Origin")
        if not origin:
            return True
        return urllib.parse.urlsplit(origin).netloc == self.headers.get("Host", "")

    # --- routes ----------------------------------------------------------
    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        if path in STATIC_FILES:
            name, ctype = STATIC_FILES[path]
            try:
                with open(os.path.join(STATIC, name), "rb") as f:
                    return self.reply(200, f.read(), ctype)
            except OSError:
                return self.reply(404, {"error": "missing file"})
        if not path.startswith("/api/"):
            return self.reply(404, {"error": "not found"})
        s = self.session()
        if path == "/api/me":
            if not s:
                return self.reply(401, {"error": "sign in"})
            return self.reply(200, {"user": s["user"], "idle": IDLE, "expires": s["created"] + MAX_AGE})
        if not s:
            return self.reply(401, {"error": "sign in"})
        if path == "/api/sessions":
            return self.reply(200, self.sessions_view())
        if path.startswith("/api/data/"):
            name = path[len("/api/data/"):]
            if not NAME_RE.match(name):
                return self.reply(404, {"error": "unknown"})
            try:
                with open(os.path.join(DATA, name + ".json"), "rb") as f:
                    return self.reply(200, f.read())
            except OSError:
                return self.reply(404, {"error": "not collected yet"})
        return self.reply(404, {"error": "not found"})

    def do_POST(self):
        path = urllib.parse.urlsplit(self.path).path
        if not self.same_origin():
            return self.reply(403, {"error": "wrong origin"})
        if path == "/api/login":
            return self.login()
        if path == "/api/logout":
            tok = self.token()
            if tok:
                key = hashlib.sha256(tok.encode()).hexdigest()
                with lock:
                    s = sessions.pop(key, None)
                    save_sessions()
                if s:
                    audit("logout", s["user"], self.client_ip(), s.get("via", ""))
            return self.reply(200, {"ok": True}, extra=[("Set-Cookie", f"{COOKIE}=; Path=/; Max-Age=0; HttpOnly; SameSite=Strict")])
        return self.reply(404, {"error": "not found"})

    def do_PUT(self):
        self.reply(405, {"error": "read-only"})

    do_DELETE = do_PATCH = do_PUT

    def login(self):
        ip, via, agent = self.client_ip(), self.via(), self.headers.get("User-Agent", "")
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length > 4096:
                raise ValueError
            body = json.loads(self.rfile.read(length) or b"{}")
            user = str(body.get("username", ""))[:64]
            password = str(body.get("password", ""))[:256]
        except (ValueError, TypeError):
            return self.reply(400, {"error": "bad request"})
        if too_many("ip:" + ip, 5) or too_many("user:" + user, 10):
            audit("blocked", user, ip, via, agent)
            return self.reply(429, {"error": "Too many wrong attempts. Wait 15 minutes, then try again."})
        if not user or not check_password(user, password):
            note_failure("ip:" + ip, "user:" + user)
            audit("login_failed", user, ip, via, agent)
            time.sleep(1)
            return self.reply(401, {"error": "Wrong username or password."})
        tok = secrets.token_urlsafe(32)
        t = now()
        with lock:
            sessions[hashlib.sha256(tok.encode()).hexdigest()] = {
                "user": user, "created": t, "seen": t, "ip": ip, "agent": agent[:160], "via": via}
            save_sessions()
        audit("login", user, ip, via, agent)
        cookie = f"{COOKIE}={tok}; Path=/; Max-Age={MAX_AGE}; HttpOnly; SameSite=Strict"
        if self.is_https():
            cookie += "; Secure"
        return self.reply(200, {"user": user}, extra=[("Set-Cookie", cookie)])

    def sessions_view(self):
        t = now()
        with lock:
            active = [{k: v for k, v in s.items()} for s in sessions.values()
                      if t - s["seen"] <= IDLE and t - s["created"] <= MAX_AGE]
        history = []
        try:
            with open(os.path.join(STATE, "audit.log"), encoding="utf-8") as f:
                history = [json.loads(x) for x in f.readlines()[-400:]]
        except (OSError, ValueError):
            pass
        return {"active": sorted(active, key=lambda s: -s["seen"]), "history": history[::-1], "now": t}


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


if __name__ == "__main__":
    load_sessions()
    Server(("127.0.0.1", PORT), Handler).serve_forever()
