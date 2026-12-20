#!/usr/bin/env python3
"""Read-only web dashboard of server-manager.

It only serves files: the JSON snapshots that the root collector writes, and the
static page. There is no endpoint that runs a command or changes the server; a
signed-in user can only change their own dashboard password and end their own sessions.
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
REMEMBER = int(os.environ.get("SMWEB_REMEMBER", "2592000"))  # "Remember me": 30 days, no idle limit
MIN_PASSWORD = 12
COOKIE = "sm_session"
# path -> (file, type, cache). The page itself is never cached; the font and icons change only with an update
WEEK, DAY = "public, max-age=604800", "public, max-age=86400"
STATIC_FILES = {"/": ("index.html", "text/html; charset=utf-8", "no-store"),
                "/app.js": ("app.js", "text/javascript; charset=utf-8", "no-store"),
                "/app.css": ("app.css", "text/css; charset=utf-8", "no-store"),
                "/font/NotoSansThai.woff2": ("NotoSansThai.woff2", "font/woff2", WEEK),
                "/icon.svg": ("icon.svg", "image/svg+xml", WEEK),
                "/icon-192.png": ("icon-192.png", "image/png", WEEK),
                "/icon-512.png": ("icon-512.png", "image/png", WEEK),
                "/apple-touch-icon.png": ("apple-touch-icon.png", "image/png", WEEK),
                "/manifest.webmanifest": ("manifest.webmanifest", "application/manifest+json", DAY)}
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


def is_expired(s, t):
    if s.get("remember"):
        return t - s["created"] > REMEMBER
    return t - s["seen"] > IDLE or t - s["created"] > MAX_AGE


def hash_password(password):
    salt = secrets.token_bytes(16)
    digest = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, 600000)
    return "pbkdf2_sha256$600000$%s$%s" % (salt.hex(), digest.hex())


def set_password(user, password):
    """Replaces one line of the users file in one step; the other accounts stay as they are."""
    line = "%s:%s\n" % (user, hash_password(password))
    with lock:
        with open(USERS, encoding="utf-8") as f:
            lines = [x for x in f if x.partition(":")[0] != user]
        tmp = "%s.%s" % (USERS, secrets.token_hex(4))
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.writelines(lines + [line])
            os.replace(tmp, USERS)
        except OSError:
            os.unlink(tmp)
            raise


def session_id(key):
    return key[:16]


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

    def security_headers(self, cache="no-store"):
        self.send_header("Content-Security-Policy",
                         "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; "
                         "connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Cache-Control", cache)
        if self.is_https():
            self.send_header("Strict-Transport-Security", "max-age=31536000")

    def reply(self, code, body, ctype="application/json", extra=None, cache="no-store"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.security_headers(cache)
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
        self.skey = None
        tok = self.token()
        if not tok:
            return None
        key = hashlib.sha256(tok.encode()).hexdigest()
        t = now()
        with lock:
            s = sessions.get(key)
            if not s:
                return None
            if is_expired(s, t):
                del sessions[key]
                save_sessions()
                expired = s
            else:
                if t - s["seen"] > 30:
                    s["seen"] = t
                    save_sessions()
                self.skey = key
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
            name, ctype, cache = STATIC_FILES[path]
            try:
                with open(os.path.join(STATIC, name), "rb") as f:
                    return self.reply(200, f.read(), ctype, cache=cache)
            except OSError:
                return self.reply(404, {"error": "missing file"})
        if not path.startswith("/api/"):
            return self.reply(404, {"error": "not found"})
        s = self.session()
        if path == "/api/me":
            if not s:
                return self.reply(401, {"error": "sign in"})
            return self.reply(200, {"user": s["user"], "idle": 0 if s.get("remember") else IDLE,
                                    "expires": s["created"] + (REMEMBER if s.get("remember") else MAX_AGE)})
        if not s:
            return self.reply(401, {"error": "sign in"})
        if path == "/api/sessions":
            return self.reply(200, self.sessions_view())
        if path == "/api/account":
            return self.reply(200, {"user": s["user"], "sessions": self.own_sessions(s["user"])})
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
        if path in ("/api/password", "/api/sessions/end"):
            s = self.session()
            if not s:
                return self.reply(401, {"error": "sign in"})
            body = self.json_body()
            if body is None:
                return self.reply(400, {"error": "bad request"})
            if path == "/api/password":
                return self.change_password(s, body)
            return self.end_sessions(s, body)
        return self.reply(404, {"error": "not found"})

    # --- account (only the signed-in user's own password and sessions) ---
    def json_body(self, limit=4096):
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length > limit:
                return None
            body = json.loads(self.rfile.read(length) or b"{}")
            return body if isinstance(body, dict) else None
        except (ValueError, TypeError):
            return None

    def end_user_sessions(self, user, keep=None, only=None):
        """Ends sessions of one user, except `keep`; with `only`, just the session with that id."""
        with lock:
            gone = [k for k, x in sessions.items() if x["user"] == user and k != keep
                    and (only is None or session_id(k) == only)]
            for k in gone:
                del sessions[k]
            if gone:
                save_sessions()
        return len(gone)

    def change_password(self, s, body):
        ip, user = self.client_ip(), s["user"]
        current, new = str(body.get("current", ""))[:256], str(body.get("new", ""))[:256]
        if too_many("ip:" + ip, 5) or too_many("user:" + user, 10):
            audit("blocked", user, ip, self.via())
            return self.reply(429, {"error": "Too many wrong attempts. Wait 15 minutes, then try again."})
        if not check_password(user, current):
            note_failure("ip:" + ip, "user:" + user)
            audit("password_wrong", user, ip, self.via())
            time.sleep(1)
            return self.reply(403, {"error": "The current password is wrong."})
        if len(new) < MIN_PASSWORD:
            return self.reply(400, {"error": "The new password needs at least %d characters." % MIN_PASSWORD})
        try:
            set_password(user, new)
        except OSError:
            return self.reply(500, {"error": "The password could not be saved."})
        ended = self.end_user_sessions(user, keep=self.skey)
        audit("password_changed", user, ip, self.via())
        return self.reply(200, {"ok": True, "ended": ended})

    def end_sessions(self, s, body):
        if body.get("others") is True:
            ended = self.end_user_sessions(s["user"], keep=self.skey)
        else:
            sid = str(body.get("id", ""))
            ended = self.end_user_sessions(s["user"], keep=self.skey, only=sid) if re.fullmatch(r"[0-9a-f]{16}", sid) else 0
            if not ended:
                return self.reply(404, {"error": "No such session."})
        audit("ended_session", s["user"], self.client_ip(), self.via())
        return self.reply(200, {"ended": ended})

    def own_sessions(self, user):
        t = now()
        with lock:
            return sorted(({"id": session_id(k), "ip": x["ip"], "via": x.get("via", ""), "agent": x.get("agent", ""),
                            "created": x["created"], "seen": x["seen"], "remember": bool(x.get("remember")),
                            "current": k == self.skey}
                           for k, x in sessions.items() if x["user"] == user and not is_expired(x, t)),
                          key=lambda x: -x["seen"])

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
            remember = body.get("remember") is True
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
                "user": user, "created": t, "seen": t, "ip": ip, "agent": agent[:160], "via": via, "remember": remember}
            save_sessions()
        audit("login", user, ip, via, agent)
        cookie = f"{COOKIE}={tok}; Path=/; Max-Age={REMEMBER if remember else MAX_AGE}; HttpOnly; SameSite=Strict"
        if self.is_https():
            cookie += "; Secure"
        return self.reply(200, {"user": user}, extra=[("Set-Cookie", cookie)])

    def sessions_view(self):
        t = now()
        with lock:
            active = [dict(s, remember=bool(s.get("remember"))) for s in sessions.values() if not is_expired(s, t)]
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
