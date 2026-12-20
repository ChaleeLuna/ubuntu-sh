# Event Alerts, Config Page, Speedtest, Icons Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Per-event alert switches (including journal events read every minute), a read-only Config page, a daily speedtest, and a dashboard with icons, a loopless Thai font and an app icon.

**Architecture:** A new module `lib/events.sh` owns the event list, switches (`EV_<NAME>` in alerts.conf) and the one-minute journal reader; `alerts_check` filters its problem lines by switch. `lib/speedtest.sh` runs and stores speed tests. The root collector (`lib/webui.sh`) writes `config.json` and `speedtest.json`. The page gets a Config page, icons, font and manifest; `web/build.sh` embeds binary files as base64.

**Tech Stack:** bash, systemd timers, journalctl cursors, speedtest-cli, Python stdlib server, vanilla JS/CSS, multipass VM, headless Chrome.

**Spec:** docs/superpowers/specs/2026-12-20-events-config-design.md

## Global Constraints

- English UI text; Thai only in description lines (`lang="th"`).
- CSP stays `default-src 'self'`; font, icons, manifest are served by app.py.
- Event defaults: on — ssh, attack, backup_fail, cron_fail, reboot, disk, ram, load, containers, services, certs, websites, clock, updates, reboot_needed, tunnel, backup_missing, app_versions, sm_version; off — backup_ok, cron_start, cron_end, sudo.
- Rate limits: attack once per 30 min; cron and sudo events once per job/user per minute; journal read at most the last hour after a gap.
- Speedtest: daily 04:00 (`OnCalendar=*-*-* 04:00:00`, `RandomizedDelaySec=10min`), results 90 days in `/var/lib/server-manager/speedtest.jsonl`.
- Version 2.7.0. Tests on srvmgr-a (24.04) only.

## Review Focus

- Settings from 2.6.0 (`SSH_LOGIN=no`, `UPDATES=no`) are honoured as the new switches (Task 1 test `old settings`).
- Journal reader after a long gap or a first run: no flood of old events (Task 2 test `first run quiet`).
- speedtest-cli fails (no network, Ookla 403): a failed run is recorded and shown, the timer keeps going (Task 3 test `failed run`).
- Config collector on a server without ufw, docker, postgres, tailscale: tables are empty, the page still renders (Task 4 test `bare server` via missing commands).
- Font file and icons load under the CSP with no errors (Task 5 check `no CSP or JS errors`, `font loaded`).

---

### Task 1: events.sh: event list, switches, Events menu, problem filter

**Files:**
- Create: `lib/events.sh` (in `SM_MODULES` after `loginalert`), `tests/events.sh`
- Modify: `lib/alerts.sh` (filter, menu), `lib/loginalert.sh` (switch name), `lib/backup.sh` (backup_ok/backup_fail), `server-manager.sh`, `tests/run.sh`

**Interfaces:**
- Produces:
  - `EVENTS` table (bash array of `name|default|title`), names as in Global Constraints.
  - `event_on NAME` → 0 when on. Reads `EV_<NAME>` in `$ALERT_CONF`; `ssh` falls back to `SSH_LOGIN`, `app_versions` to `UPDATES`; else the default.
  - `event_set NAME on|off`; for `ssh` it also adds/removes the PAM hook (`login_alert_add/remove`).
  - `event_of_check KEY` → event name for a problem key prefix: `disk→disk ram→ram load|oom→load ctr|docker→containers unit→services cert→certs site→websites clock→clock updates→updates reboot→reboot_needed tunnel→tunnel backup→backup_missing`.
  - `alerts_check` drops lines whose event is off; "server restarted" only when `reboot` is on; images and sm version only when their events are on.
  - `backup.sh`: failure message only when `backup_fail` on; on success `alert_send "BACKUP FINISHED ..."` when `backup_ok` on.
  - Menu `menu_events` in Alerts (`events "Events: what sends a message"`), a checklist (`ui_checklist` if present, else a toggle list) of all events.
- [ ] **Step 1: Failing tests** in `tests/events.sh` (root on the VM, mock_notify on 9888, program sed-pointed at the mock as in loginalert.sh):
  - `defaults`: fresh alerts.conf → `event_on attack` 0, `event_on sudo` 1.
  - `old settings`: `SSH_LOGIN=no` → `event_on ssh` 1; `UPDATES=no` → `event_on app_versions` 1.
  - `switch ssh`: `event_set ssh on` adds the PAM line; `off` removes it.
  - `problem filter`: fake `alert_checks` output with `disk:/` and `ram` lines; `EV_DISK=off` → `alerts_check` message has the RAM line and not the disk line.
  - `backup ok event`: `EV_BACKUP_OK=on`, run a system-scope backup → mock has `BACKUP FINISHED`; off → no message.
- [ ] **Step 2: Run** `run-events.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** as in Interfaces.
- [ ] **Step 4: Run** the same. Expected: all ok; shellcheck clean.
- [ ] **Step 5: Commit** — "alerts: choose which events send a message".

### Task 2: journal events every minute

**Files:**
- Modify: `lib/events.sh`, `lib/cli.sh` (`alerts events`), `lib/alerts.sh` (timer install/remove with alerts on/off), `tests/events.sh`

**Interfaces:**
- Produces:
  - Units `server-manager-events.service|timer` (`OnBootSec=1min`, `OnUnitActiveSec=1min`), installed by `alerts_on`, removed by `alerts_off`.
  - `events_scan`: reads `journalctl --after-cursor "$(cat $CONF_DIR/events.cursor)" --show-cursor -o short-unix` (first run or cursor older than 1 hour: `--since -1min`); saves the new cursor.
  - Patterns: fail2ban `Ban <ip>` → attack "SOMEONE TRIES TO GET IN: fail2ban banned IP (jail)"; sshd `Failed password|Invalid user` counted over the last 5 minutes (state `$CONF_DIR/events.fails`), ≥ 20 → attack "... N failed SSH logins in 5 minutes, latest from IP"; attack at most once per 1800 s; cron `CRON[..]: (user) CMD (flock -n /usr/local/lib/server-manager/jobs/NAME` → cron_start "JOB STARTED: NAME"; tag `sm-job-NAME` `finished with exit code N` → cron_end "JOB FINISHED: NAME" (N = 0) or cron_fail "JOB FAILED: NAME (exit code N)"; `sudo:` lines with `COMMAND=` → sudo "SUDO: USER ran COMMAND" (command cut to 200 chars).
  - CLI `alerts events` (admin only, as `alerts check`).
  - `after_update` (called by the CLI `web-update`, which `update install` and `install` already run): when the alert timer is active, installs the events timer if missing and the SSH hook if `event_on ssh` and missing.
- [ ] **Step 1: Failing tests** (`=== journal events`):
  - `first run quiet`: remove the cursor, log 30 `logger -t sshd "Failed password for x from 10.9.9.9 port 1 ssh2"` lines, run `events_scan` → no message (a first run only saves the cursor), and the cursor file exists.
  - `attack`: 25 failed-password lines → `events_scan` → one "SOMEONE TRIES TO GET IN" message; 25 more → still one.
  - `cron fail`: a job made with `do_save_job t2 root "* * * * *" "exit 3"`, `do_run_job t2` → scan → "JOB FAILED: t2 (exit code 3)".
  - `cron start off`: with cron_start off, no "JOB STARTED".
  - `after update`: alerts on, events timer and PAM line removed by hand, `server-manager web-update` → both back.
  - `sudo off by default`: `sudo -u t1 true` as root... use `su - t1 -c 'sudo -n true'` failing is not a COMMAND line; instead `logger -t sudo "  root : TTY=pts/0 ; PWD=/ ; USER=root ; COMMAND=/usr/bin/true"` → no message; `EV_SUDO=on` → "SUDO: root ran /usr/bin/true".
  - `timer`: after `alerts_on`, `systemctl is-active server-manager-events.timer`; after `alerts_off` not active.
- [ ] **Step 2: Run.** Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run.** Expected: all ok.
- [ ] **Step 5: Commit** — "alerts: events from the journal every minute".

### Task 3: speedtest

**Files:**
- Create: `lib/speedtest.sh` (after `events` in `SM_MODULES`), `tests/speedtest.sh`
- Modify: `lib/cli.sh` (`speedtest run`), a menu entry in Monitoring (`speed "Internet speed (speedtest)"`), `tests/run.sh`

**Interfaces:**
- Produces:
  - `SPEED_FILE=/var/lib/server-manager/speedtest.jsonl`; one line per run: `{"time":EPOCH,"ok":true,"down":bits/s,"up":bits/s,"ping":ms,"server":"name, place","isp":"..."}` or `{"time":EPOCH,"ok":false,"error":"..."}`; lines older than 90 days dropped on each run.
  - `do_speedtest`: installs `speedtest-cli` when missing, runs `speedtest-cli --json --secure` with `timeout 180`, appends the line, prints a summary.
  - `speedtest_on` / `speedtest_off`: units `server-manager-speedtest.service|timer`, `OnCalendar=*-*-* 04:00:00`, `RandomizedDelaySec=10min`, `Persistent=false`; they set `SPEEDTEST=on|off` in main.conf.
  - On by default: `after_update` (Task 2) and `do_self_install` call `speedtest_on` when `SPEEDTEST` is not `off` and the timer is missing. `speedtest-cli` is installed at the first run, not before.
  - Menu: Run now, Daily at 04:00 on/off, History (table).
  - CLI `speedtest run`.
- [ ] **Step 1: Failing tests** (fake `speedtest-cli` put first in PATH printing a fixed JSON, then one exiting 1):
  - `record`: `do_speedtest` → last line has `ok:true`, down equals the fake value.
  - `failed run`: fake fails → line with `ok:false` and an error; exit status 1; the timer still enabled.
  - `keep 90 days`: a line dated 100 days back is gone after a run.
  - `on after update`: no SPEEDTEST setting, timer removed, `server-manager web-update` → timer active; with `SPEEDTEST=off` it stays off.
  - `timer`: `speedtest_on` → `systemctl show -p TimersCalendar` contains `04:00:00`; `speedtest_off` → unit gone.
- [ ] **Step 2–4:** run (FAIL), implement, run (ok).
- [ ] **Step 5: Commit** — "speedtest: daily at 04:00 and on demand".

### Task 4: collector: config.json and speedtest.json

**Files:**
- Modify: `lib/webui.sh`, `tests/dashboard2.sh` (new section `=== config`)

**Interfaces:**
- Produces `config.json` every 5 minutes: `{generated, tables: {jobs, cron_other, timers, ufw, ssh, jails, users, sites, images, volumes, networks, databases, tailscale, tunnel}}`, each `{columns, rows}` (empty rows when the tool is missing):
  - jobs: NAME SCHEDULE USER STATE LAST-RUN RESULT (last "finished with exit code" of tag sm-job-NAME in 7 days).
  - cron_other: SOURCE SCHEDULE USER COMMAND (/etc/crontab, /etc/cron.d/* except sm-*, `crontab -l -u` of users ≥ 1000 and root).
  - timers: TIMER NEXT LAST SERVICE (`systemctl list-timers --all`).
  - ufw: NUMBER TO ACTION FROM (`ufw status numbered`), plus `facts.ufw` active/inactive.
  - ssh: SETTING VALUE (`sshd -T`: port, permitrootlogin, passwordauthentication, pubkeyauthentication, maxauthtries, allowusers, allowgroups).
  - jails: JAIL BANNED "FAILED NOW" BANTIME MAXRETRY.
  - users: USER UID GROUPS SHELL "LAST LOGIN" (uid ≥ 1000 and root).
  - sites: WEBSITE TYPE TARGET SSL.
  - images: REPOSITORY TAG SIZE CREATED; volumes: NAME DRIVER SIZE; networks: NAME DRIVER SCOPE.
  - databases: DATABASE SIZE OWNER (Docker or apt PostgreSQL).
  - tailscale: NAME IP OS ONLINE (self first); tunnel: HOSTNAME SERVICE.
- `speedtest.json` from SPEED_FILE: `{generated, latest, table: TIME DOWN UP PING SERVER RESULT}` (Mbit/s with one decimal).
- [ ] **Step 1: Failing tests**: `jq -e` per table name present with the listed columns; `jobs` has job `t2`; `ufw` facts present; `users` has `t1`; `bare server`: `PATH` without docker/ufw/tailscale for one collector run → JSON still valid with empty rows; `speedtest json` latest equals the fake run.
- [ ] **Step 2–4:** run (FAIL), implement, run (ok).
- [ ] **Step 5: Commit** — "dashboard: config and speedtest data".

### Task 5: page: Config, speed, icons, Thai font, app icon

**Files:**
- Create: `web/font/NotoSansThai.woff2` (+ `web/font/OFL.txt`), `web/icon.svg`, `web/icon-192.png`, `web/icon-512.png`, `web/apple-touch-icon.png`, `web/manifest.webmanifest`
- Modify: `web/build.sh` (base64 for binary files), `web/app.py` (STATIC_FILES with types `font/woff2`, `image/png`, `image/svg+xml`, `application/manifest+json`; long cache for font and icons), `web/index.html` (links, Config nav), `web/app.js`, `web/app.css`, `tests/webui-ui.mjs`, `lib/webui_assets.sh`

**Interfaces:**
- Consumes Task 4 JSON.
- Produces: page `config` (sidebar + More), cards: Scheduled jobs (segmented: server-manager jobs, other cron, timers), Firewall (ufw), Access (segmented: SSH, fail2ban, users), Websites, Docker (segmented: images, volumes, networks), Databases, Remote access (segmented: Tailscale, Cloudflare Tunnel); each card with a Thai line. Network page: card "Internet speed" with 3 tiles (Down, Up, Ping) and the history table. `ICON` map in app.js (inline SVG paths) used by nav, More list, card heads (`.card-head svg`), tiles (`.tile svg`). `@font-face { font-family: "Noto Sans Thai Local"; src: url(/font/NotoSansThai.woff2) format("woff2"); font-weight: 100 900; unicode-range: U+0E00-0E7F, U+200C-200D, U+25CC; font-display: swap }` placed first in `--font`.
- [ ] **Step 1: Failing checks** in `tests/webui-ui.mjs`:
  - `config page`: `#config` has ≥ 7 cards, each with a Thai line, no "Not collected" text after 10 s.
  - `speed card`: Network page has a card "Internet speed" with 3 tiles.
  - `icons`: every `.nav a`, `.more-list a`, `.card-head`, `.tile` contains an `svg`.
  - `font loaded`: `document.fonts.check('16px "Noto Sans Thai Local"', 'ทดสอบ')` true after load and the font request returned 200.
  - `app icon`: `link[rel=icon]`, `link[rel=apple-touch-icon]`, `link[rel=manifest]` present; each URL returns 200 with the right content type; manifest JSON has `display: "standalone"` and icons.
  - existing `no CSP or JS errors` stays ok.
- [ ] **Step 2–4:** run (FAIL), implement, run (ok); review screenshots phone and desktop, light and dark.
- [ ] **Step 5: Commit** — "dashboard: Config page, speed, icons, Thai font, app icon".

### Task 6: version 2.7.0 and release (owner present)

- [ ] **Step 1:** `SM_VERSION="2.7.0"`, `bash web/build.sh`, run every suite of this and the previous plan once, commit "server-manager 2.7.0: event alerts, config page, speedtest".
- [ ] **Step 2: Stop and ask the owner** to merge, push and release.
- [ ] **Step 3:** after the go-ahead, `./release.sh`; on srvmgr-a update from 2.6.0 and check the events timer, the speedtest timer and the Config page.
