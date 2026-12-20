# Dashboard 2 and SSH Login Alerts Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the web dashboard easier to use (4-tab phone bar, remembered sign-in, own-password page, fits the screen, Thai descriptions, stat tiles, more health facts) and alert at once on every SSH sign-in.

**Architecture:** `web/app.py` (stdlib server, runs as srvmgr-web) gains remembered sessions and three account endpoints; its users file moves into its own writable state dir. The root collector in `lib/webui.sh` adds health facts. `web/app.js|css|index.html` get the new navigation, Account and More pages, tiles and Thai lines; `web/build.sh` regenerates `lib/webui_assets.sh`. SSH alerts are a new module `lib/loginalert.sh` with a PAM `pam_exec` hook that hands work to `server-manager alerts ssh-login` in the background.

**Tech Stack:** bash (set -uo pipefail), Python 3 stdlib, vanilla JS/CSS, PAM pam_exec, systemd, multipass VMs, headless Chrome (CDP).

**Spec:** docs/superpowers/specs/2026-12-20-dashboard-v2-design.md

## Global Constraints

- Labels, titles, table headers, messages: English. Thai only in one description line per page and per card, with `lang="th"`.
- Web server: Python stdlib only; CSP stays `default-src 'self'` (no inline script/style, nothing external).
- Remembered session: 30 days (`SMWEB_REMEMBER`, default 2592000 s), no idle limit. Not remembered: idle limit from the menu, 12 hours max (as now).
- New password: at least 12 characters; hash `pbkdf2_sha256$600000$<32 hex salt>$<hex>`; the current password is required; failures count toward the same limits as sign-in (5 per IP, 10 per user, 15 minutes).
- After a password change every other session of that user ends; a dashboard user can only see and end their own sessions on the Account page.
- SSH alert: never delays or blocks a login (`session optional pam_exec.so`, script exits 0 at once); one alert per user+IP per 600 s; quiet users and quiet CIDRs; switch in Alerts menu; removed by uninstall of alerts and by the Uninstall menu's dashboard-independent cleanup.
- Load verdict: load1/cores < 0.7 "normal", < 1.0 "busy", else "overloaded".
- No horizontal scroll at 360 px; at 1440 px the main column is wider than 1240 px; base font 14px from 1200 px up.
- Version 2.6.0. Tests on a temporary 24.04 VM only (srvmgr-a), never `grounded-orangutan`.

## Review Focus

- Upgrade from 2.5.0: accounts in the old `$WEB_DIR/users` still sign in after the update (Task 2 test `users moved`).
- SSH login while server-manager is missing or broken: the login still succeeds (Task 5 test `login survives`).
- A remembered session after "sign out everywhere" in the TUI or a TUI password change: it ends (Task 2 test `revoke remembered`).
- Password change while another account exists: the other line is untouched, the file stays mode 600 (Task 1 test `others kept`).
- Thai lines on a 360 px phone: nothing scrolls sideways (Task 4 check `no sideways scroll`).

---

### Task 1: app.py: remembered sessions and the account endpoints

**Files:**
- Modify: `web/app.py`
- Create: `tests/webapp_test.py` (unittest, runs on the Mac: starts app.py as a subprocess on a free port with temp `SMWEB_*` dirs and a users file made with the hash format above)

**Interfaces:**
- Produces:
  - `POST /api/login` body `{username, password, remember: bool}`; session record gains `"remember": bool`; cookie `Max-Age` = 2592000 when remembered, else `MAX_AGE`.
  - `session()`: remembered → only `created + REMEMBER` limits it; else as now.
  - `GET /api/account` → `{user, sessions: [{id, ip, via, agent, created, seen, remember, current}]}` own sessions only; `id` = first 16 hex chars of the stored sha256 key.
  - `POST /api/password` body `{current, new}` → 200 `{ok: true, ended: N}`; 400 `{"error": "The new password needs at least 12 characters."}`; 403 `{"error": "The current password is wrong."}`; 429 as sign-in. Writes USERS atomically (temp file in the same dir + `os.replace`, mode 600), audit event `password_changed`.
  - `POST /api/sessions/end` body `{id}` or `{others: true}` → 200 `{ended: N}`; an id that is not the caller's → 404. Audit `ended_session`.
  - `/api/sessions` active rows gain `remember`.

- [ ] **Step 1: Write the failing tests** in `tests/webapp_test.py`:
  - `test_remember_cookie`: login with `remember: true` → Set-Cookie has `Max-Age=2592000`; without → `Max-Age=43200`.
  - `test_remember_no_idle`: start server with `SMWEB_IDLE=2`; remembered session still 200 on `/api/me` after 4 s; not-remembered → 401.
  - `test_password_change`: wrong current → 403; `new` of 11 chars → 400; good → 200, old password login → 401, new → 200; a second session of the same user (made before) → 401 on `/api/me`; the session that changed it → 200.
  - `test_others_kept`: users file with `admin` and `bob`; admin changes password; bob's line is byte-identical; file mode is 600.
  - `test_account_own_only`: admin and bob signed in; `/api/account` for admin lists only admin sessions with exactly one `current: true`; ending bob's id as admin → 404; `{others: true}` ends admin's second session only.
  - `test_password_rate_limit`: 5 wrong `current` → 6th returns 429.
  - `test_post_needs_session`: `/api/password` and `/api/sessions/end` without a cookie → 401.
- [ ] **Step 2: Run** `python3 -m unittest tests/webapp_test.py -v`. Expected: FAIL (404s, missing Max-Age).
- [ ] **Step 3: Implement** in `web/app.py`: `REMEMBER = int(os.environ.get("SMWEB_REMEMBER", "2592000"))`; `hash_password(password) -> str`; `set_password(user, password) -> None` (atomic, keeps other lines); `read_json_body(limit=4096) -> dict | None`; `own_sessions(user, current_key) -> list`; routes as in Interfaces. `sessions_view` filters with the same expiry rule as `session()`.
- [ ] **Step 4: Run** `python3 -m unittest tests/webapp_test.py -v`. Expected: all OK.
- [ ] **Step 5: Commit** `web/app.py tests/webapp_test.py` — "dashboard: remembered sign-in and own password".

### Task 2: lib/webui.sh: users file in the state dir, remembered sessions in the menu

**Files:**
- Modify: `lib/webui.sh`, `tests/webui.sh`

**Interfaces:**
- Consumes: Task 1 (`SMWEB_USERS` path is written by the web user; sessions carry `remember`).
- Produces: `WEB_USERS_FILE="$WEB_STATE/users"` (owner `$WEB_USER`, mode 600); `do_web_install` moves an old `$WEB_DIR/users` there when the new one does not exist; `do_web_user_set`, `do_web_user_del`, `web_users` use it; unit `Environment` gets `SMWEB_USERS=$WEB_USERS_FILE`; `web_session_rows` shows `remembered` for remembered sessions; uninstall `purge` removes it with the state dir.

- [ ] **Step 1: Write the failing tests** (new section `=== dashboard 2` at the end of `tests/webui.sh`):
  - `users moved`: put `admin` into old `$WEB_DIR/users` only, remove `$WEB_STATE/users`, run `do_web_install` → `$WEB_STATE/users` exists, `stat -c '%U %a'` = `srvmgr-web 600`, old file gone, login 200.
  - `menu user set`: `do_web_user_set bob` → line in `$WEB_STATE/users`, owner/mode unchanged.
  - `web password change`: through curl `/api/password` → 200 and the file's admin hash changed.
  - `revoke remembered`: remembered login, `web_revoke admin` → `/api/me` 401.
- [ ] **Step 2: Run** `.superpowers/sdd/2026-12-20-dashboard-v2/run-web.sh` (bundle, transfer, `sudo bash webui.sh` on srvmgr-a, pass when no FAIL). Expected: FAIL on the four new checks.
- [ ] **Step 3: Implement** as in Interfaces.
- [ ] **Step 4: Run** the same command. Expected: no FAIL.
- [ ] **Step 5: Commit** `lib/webui.sh tests/webui.sh` — "dashboard: users file the web service can update".

### Task 3: collector: health facts

**Files:**
- Modify: `lib/webui.sh`, `tests/webui.sh`

**Interfaces:**
- Produces (JSON the page reads):
  - `system.json`: `uptime` (seconds, int), `load_verdict` ("normal"|"busy"|"overloaded"), each `disks[]` item gains `inodes_pct` (int).
  - `maintenance.json` `facts`: `reboot` (bool), `newest_backup` (epoch or null), `cert_days_min` (int or null).
  - `security.json` `tables.ssh_now`: columns `USER FROM SINCE` from `who` (pts sessions), empty table when none.
  - `docker.json` table gains columns `HEALTH` ("healthy"|"unhealthy"|"starting"|"-") and `RESTARTS` (int) after the existing ones.

- [ ] **Step 1: Write the failing tests** (in `=== dashboard 2`): `jq -e` on each new field after one collector pass: `system uptime`, `load verdict` (one of the three), `inodes`, `maintenance facts` (keys present), `ssh now` (open `ssh -o StrictHostKeyChecking=no localhost sleep 30 &` as a test user with a key first, expect ≥ 1 row), `docker health` (container `crashy` has RESTARTS ≥ 1).
- [ ] **Step 2: Run** run-web.sh. Expected: FAIL on the new checks.
- [ ] **Step 3: Implement** in the collector functions; `newest_backup` is the newest epoch among the rows already built for the backups table; `cert_days_min` from `cert_days` of SSL sites; docker values from one `docker inspect` call for all containers.
- [ ] **Step 4: Run** run-web.sh. Expected: no FAIL.
- [ ] **Step 5: Commit** `lib/webui.sh tests/webui.sh` — "dashboard: health facts for tiles".

### Task 4: the page: navigation, Account, tiles, Thai lines, desktop fit

**Files:**
- Modify: `web/index.html`, `web/app.js`, `web/app.css`, `tests/webui-ui.mjs`; regenerate `lib/webui_assets.sh` with `bash web/build.sh`

**Interfaces:**
- Consumes: Task 1 endpoints, Task 3 fields.
- Produces:
  - Phone (< 760 px): tab bar with exactly `overview`, `containers`, `security`, `more`. Desktop: sidebar with every page plus `account`; `more` hidden there.
  - Page `#more`: list of Logs, Network, System, Sign-ins, Account, each with its Thai line.
  - Page `#account`: own sessions (Sign out per other device, "Sign out everywhere else"), password form (current, new, repeat; client checks ≥ 12 and equal; shows server error text).
  - Sign-in form: checkbox "Remember me on this device (30 days)".
  - `desc(text)` → `<p class="th" lang="th">`; `head()` and `section()` take a Thai line; a `TH` map in app.js holds every line.
  - `tiles(list)` replaces `.pills`: `.tiles` grid, `.tile` with `.tile-label`, `.tile-value`, `.tile-hint` (Thai). Overview tiles: Uptime, Load (+verdict), Down, Up, Server time, Reboot, Failed services, Security updates, Newest backup, Certificates. System keeps its four facts as tiles.
  - CSS: `@media (min-width: 1200px) { html { font-size: 14px } }` with rem-based sizes; `.main` max-width removed (cap 1680 px); `.grid-2` becomes 3 columns from 1500 px where a page has 3+ cards.
  - Sign-ins table gains a REMEMBERED column (yes/no).
  - Security page: "On SSH now" card; Docker table shows HEALTH and RESTARTS; System: "Disks" card.
- [ ] **Step 1: Write the failing checks** in `tests/webui-ui.mjs`:
  - `four tabs`: at 390×844 the visible tab bar has 4 links with `data-page` overview, containers, security, more.
  - `more page`: `#more` lists 5 links, each with a `.th[lang=th]`.
  - `thai lines`: on every page, the `h1` and every `.card-head h2` are followed by a `.th[lang=th]` with text.
  - `tiles`: Overview has ≥ 10 `.tile`; no `.pill` left anywhere; all tiles in one row have equal height.
  - `no sideways scroll`: at 360 px on every page `scrollWidth <= clientWidth`.
  - `desktop fit`: at 1440×900 `.main` width > 1240 and root font-size is 14px.
  - `remember me`: sign in with the box ticked → cookie `expires` ≥ 29 days ahead.
  - `account`: change the password to a new one and back (two submits), each shows "Password changed"; a short one shows the error text.
- [ ] **Step 2: Run** build, install on srvmgr-a, tunnel, `node tests/webui-ui.mjs /tmp/shots`. Expected: the new checks FAIL.
- [ ] **Step 3: Implement** as in Interfaces; Thai lines short and plain (what it shows, what to look for); look at the screenshots at 390 px and 1440 px, light and dark, and fix what looks off.
- [ ] **Step 4: Run** the same. Expected: all `ok`, no CSP errors.
- [ ] **Step 5: Commit** `web/ lib/webui_assets.sh tests/webui-ui.mjs` — "dashboard: 4 tabs, account page, tiles, Thai descriptions".

### Task 5: SSH login alerts

**Files:**
- Create: `lib/loginalert.sh` (add to `SM_MODULES` after `alerts`), `tests/loginalert.sh`
- Modify: `lib/alerts.sh` (menu entry), `lib/cli.sh` (`alerts ssh-login USER IP`), `lib/uninstall.sh` or the alerts off path (hook removal), `tests/run.sh` (add the test file)

**Interfaces:**
- Produces:
  - `LOGIN_HOOK=/usr/local/lib/server-manager/ssh-login-alert` (root 755, POSIX sh): exits 0 unless `PAM_TYPE=open_session` and the program is executable; then `setsid server-manager alerts ssh-login "$PAM_USER" "$PAM_RHOST" </dev/null >/dev/null 2>&1 &`; `exit 0`.
  - `login_alert_on` / `login_alert_off`: add / remove the line `session optional pam_exec.so quiet /usr/local/lib/server-manager/ssh-login-alert` in `/etc/pam.d/sshd` (once, marked by a comment `# server-manager ssh login alert`), write/remove the hook, `conf_set "$ALERT_CONF" SSH_LOGIN yes|no`.
  - `login_alert_quiet USER IP` → 0 when USER is in `SSH_QUIET_USERS` (space separated) or IP is inside a CIDR of `SSH_QUIET_NETS` (IPv4 and IPv6, python3 `ipaddress`).
  - `do_login_alert USER IP`: returns 0 silently when off, quiet, or same USER+IP alerted < 600 s ago (state `$CONF_DIR/sshlogin.last`, lines `USER IP EPOCH`); else finds the method from the newest `Accepted (\S+) for USER from IP` sshd journal line (wait up to 2 s; "unknown" if none) and calls `alert_send "SSH LOGIN: USER from IP (METHOD) at HH:MM:SS"`.
  - CLI `alerts ssh-login USER IP`: only for root without `SUDO_USER` from the deploy group (as other admin-only commands).
  - Alerts menu item `sshlogin "Alert on every SSH login - on|off"` with a submenu: toggle, quiet users, quiet networks (offers `100.64.0.0/10` when Tailscale is installed).
  - Turning alerts on with a channel for the first time turns SSH_LOGIN on; `alerts_off` and the uninstall of alerts remove the PAM line and the hook.
- [ ] **Step 1: Write the failing tests** in `tests/loginalert.sh` (root on srvmgr-a, mock_notify.py on 9888, a user `t1` with a key):
  - `alert on login`: `ssh t1@127.0.0.1 true` → within 5 s mock log has `SSH LOGIN: t1 from 127.0.0.1 (publickey)`.
  - `once per 10 minutes`: a second login → still one line.
  - `quiet user`: `SSH_QUIET_USERS=t1`, clear state → login → no new line.
  - `quiet network`: `SSH_QUIET_NETS=127.0.0.0/8` → no new line.
  - `off`: `login_alert_off` → PAM line gone, hook gone, login → no line.
  - `login survives`: on, then move the program away → `ssh t1@127.0.0.1 true` exits 0 within 5 s; put it back.
  - `fast login`: with the hook on, the login takes < 1.5 s more than with it off.
  - `deploy refused`: a deploy-role user running `sudo -n server-manager alerts ssh-login x 1.2.3.4` → non-zero, no message.
- [ ] **Step 2: Run** `.superpowers/sdd/2026-12-20-dashboard-v2/run-login.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** as in Interfaces.
- [ ] **Step 4: Run** the same. Expected: all `ok`; shellcheck clean.
- [ ] **Step 5: Commit** `lib/loginalert.sh lib/alerts.sh lib/cli.sh server-manager.sh tests/loginalert.sh tests/run.sh` (+ uninstall file if touched) — "alerts: message on every SSH login".

### Task 6: version 2.6.0 and release (owner present)

**Files:**
- Modify: `lib/core.sh` (`SM_VERSION="2.6.0"`)

- [ ] **Step 1: Bump**, `bash web/build.sh`, run every test file of this plan once more (webapp_test, run-web, webui-ui, run-login, selfupdate run), commit "server-manager 2.6.0: dashboard 2 and SSH login alerts".
- [ ] **Step 2: Stop and ask the owner** to merge into `main`, push, and run `./release.sh` (publishing is outward-facing).
- [ ] **Step 3: After the go-ahead**, run `PATH=/opt/homebrew/bin:$PATH ./release.sh`; verify on srvmgr-a that `server-manager update install` from 2.5.0 brings 2.6.0, the dashboard keeps its accounts, and the SSH alert works.
