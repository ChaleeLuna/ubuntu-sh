# Self-update from GitHub Releases Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Servers check GitHub releases of `ChaleeLuna/ubuntu-sh`, and install or roll back a signed new version from the menu or CLI; the Mac publishes a signed release with one command.

**Architecture:** New module `lib/selfupdate.sh` (check, verify, install, rollback, menu); hooks in `lib/cli.sh` (CLI and System menu) and `lib/alerts.sh` (daily check). `release.sh` at the repo root builds, signs with `ssh-keygen -Y sign`, tags and publishes with `gh`. Tests run on a VM against a local fake of the GitHub API.

**Tech Stack:** Bash, curl, jq, ssh-keygen (`-Y sign/verify`), `sort -V`, Python 3 `http.server` for the test fake, multipass VMs, `gh` on the Mac.

**Spec:** `docs/superpowers/specs/2026-12-20-self-update-design.md`

## Global Constraints
- Repository: `ChaleeLuna/ubuntu-sh`; API `https://api.github.com/repos/ChaleeLuna/ubuntu-sh/releases/latest`; no token.
- Assets: `server-manager` (the single bundled file) and `server-manager.sig`.
- Signature namespace `server-manager`; signer identity `release@server-manager`; the only allowed key is the owner's `~/.ssh/id_ed25519.pub` (fingerprint `SHA256:A/jzciIbKC2f4hMWjOqWQbbuwAFfhEacuWq6+s2xtWI`), built into the program.
- Tags `v` + `SM_VERSION` (e.g. `v2.5.0`); tags not matching `^v[0-9]+\.[0-9]+\.[0-9]+$` are ignored.
- Installed file `/usr/local/sbin/server-manager` (root, 755); previous version kept at `/usr/local/sbin/server-manager.previous`.
- Any failed check changes nothing and says why. Never installed automatically. Deploy users cannot update.
- Server needs no new packages.

## Review Focus
- Download cut off or disk full while downloading: nothing changes, and the message says the download failed.
- GitHub answers 403 (rate limit) or the network is down: a clear message, not a jq error.
- The menu is running while its own file is replaced: the running menu keeps working (replace with `mv`, never write into the file in place).
- Release notes containing control characters or very long text: shown cleaned and cut, not breaking the dialog.
- A release whose assets are missing (only the tag exists): "no files in this release", nothing installed.

---

### Task 1: Check for updates

**Files:**
- Create: `lib/selfupdate.sh`
- Modify: `server-manager.sh` (add `selfupdate` to `SM_MODULES` after `webui`)
- Test: `tests/selfupdate.sh`, `tests/fake_github.py`

**Interfaces:**
- Produces:
  - variables (plain, not read from the environment): `UPDATE_API` (the API URL above), `UPDATE_SIGNERS` (one line: `release@server-manager namespaces="server-manager" ssh-ed25519 AAAA…` — the owner's public key from `~/.ssh/id_ed25519.pub`).
  - `version_newer(a: "X.Y.Z", b: "X.Y.Z") -> status 0 if a is newer than b`.
  - `update_latest() -> status`; on success sets `UPD_TAG`, `UPD_VERSION`, `UPD_NOTES` (control characters removed, at most 3000 characters), `UPD_BIN_URL`, `UPD_SIG_URL`; on failure prints one line to stderr: `GitHub cannot be reached`, `GitHub refused the request (rate limit); try again in an hour`, `The latest release has no version tag`, or `The latest release has no server-manager files`.
  - `update_report() -> text` with lines `Installed: X`, `Latest:    Y (released …)`, then either `This is the newest version.` or `A newer version is available.` and the notes.
- `tests/fake_github.py PORT DIR`: serves `DIR/latest.json` at `/releases/latest` and files of `DIR/` at `/assets/<name>`; answers 403 when `DIR/ratelimit` exists.

- [ ] **Step 1: Write the failing tests** in `tests/selfupdate.sh` (runs as root on a VM next to `new.sh`; starts the fake on port 8999 and sets `UPDATE_API=http://127.0.0.1:8999/releases/latest` after sourcing):
  - `newer`: `version_newer 2.10.0 2.9.9` true; `version_newer 2.4.0 2.4.0` false; `version_newer 2.4.0 2.5.0` false.
  - `check newer`: fake release `v9.9.9` with both assets → `update_latest` sets `UPD_VERSION=9.9.9`, `update_report` contains `A newer version is available.`
  - `check same`: release `v$SM_VERSION` → report contains `This is the newest version.`
  - `bad tag`: release tag `prod-v.1.2.0` → status 1, message `The latest release has no version tag`.
  - `no assets`: release without assets → message `The latest release has no server-manager files`.
  - `rate limit`: `ratelimit` file present → message contains `rate limit`.
  - `offline`: `UPDATE_API=http://127.0.0.1:1/x` → message `GitHub cannot be reached`.
  - `notes cleaned`: notes containing `\x1b[31m` and 5000 characters → `UPD_NOTES` has no ESC and is ≤ 3000 characters.
- [ ] **Step 2: Run on a VM.** Run: `multipass exec srvmgr-a -- sudo bash /home/ubuntu/selfupdate.sh`. Expected: every check prints `FAIL` (functions missing).
- [ ] **Step 3: Implement** the interfaces above in `lib/selfupdate.sh` (curl `-fsS -m 20` with `-w '%{http_code}'` to tell 403 from network errors; `jq` to read `tag_name`, `body`, `published_at`, and the `browser_download_url` of the assets named exactly `server-manager` and `server-manager.sig`).
- [ ] **Step 4: Run again.** Expected: all Task 1 checks `ok`, `shellcheck clean`.
- [ ] **Step 5: Commit** `lib/selfupdate.sh server-manager.sh tests/selfupdate.sh tests/fake_github.py` — "self-update: check GitHub releases".

### Task 2: Install and roll back, verified

**Files:**
- Modify: `lib/selfupdate.sh`
- Test: `tests/selfupdate.sh`

**Interfaces:**
- Consumes: `update_latest`, `UPD_*`, `UPDATE_SIGNERS`, `version_newer` (Task 1).
- Produces:
  - `do_update_install() -> status` — installs the latest release if it is newer; prints `Already up to date (X).` and returns 0 when not newer.
  - `do_update_rollback() -> status` — puts `server-manager.previous` back (and keeps the replaced one as the new `.previous`); without a previous file prints `There is no earlier version to go back to.` and returns 1.
  - `bundle_version(file) -> "X.Y.Z"` — the `SM_VERSION` written in a bundled file.
  - CLI `server-manager web-update` (new): runs `do_web_install` when the web dashboard is installed and `web_version` differs from `SM_VERSION`. `do_update_install` calls the newly installed program with it, because only the new file carries the new dashboard.

- [ ] **Step 1: Write the failing tests** (the test makes its own signing key and puts its public key in `UPDATE_SIGNERS` after sourcing; it builds release files from `new.sh` with the version replaced by `9.9.9`):
  - `install`: signed `9.9.9` → `do_update_install` exits 0; `bundle_version /usr/local/sbin/server-manager` = `9.9.9`; `bundle_version …previous` = old version; file owner root, mode 755.
  - `tampered`: one byte changed after signing → exit 1, message contains `signature`, installed file unchanged (same sha256).
  - `other key`: signed with a second key → refused, unchanged.
  - `version mismatch`: tag `v9.9.9`, file says `9.9.8` → refused, unchanged.
  - `broken file`: signed file that fails `bash -n` → refused, unchanged.
  - `download cut`: the fake serves only half the file → refused with `download failed` or `signature`, unchanged.
  - `not newer`: release `v$SM_VERSION` → `Already up to date`, unchanged.
  - `rollback`: after `install`, `do_update_rollback` → installed version back to the old one.
  - `no previous`: without `.previous` → message `There is no earlier version to go back to.`, status 1.
  - `dashboard follows`: with the dashboard installed, after `install` the file `/usr/local/lib/server-manager/web/VERSION` says `9.9.9`.
  - `running menu survives`: start `/usr/local/sbin/server-manager version` in a loop in the background during `install`; it never prints an error.
- [ ] **Step 2: Run.** Expected: Task 2 checks `FAIL`, Task 1 checks still `ok`.
- [ ] **Step 3: Implement**: download both assets into `mktemp` files in `/usr/local/sbin` (same disk, so `mv` is one step); `ssh-keygen -Y verify -f <signers file> -I release@server-manager -n server-manager -s <sig> < <file>`; `bash -n`; `bundle_version` equals `UPD_VERSION`; `cp -p` current to `.previous`; `install -o root -g root -m 755` into a temp name, then `mv -f` over the program; run `"$BIN_PATH" web-update`; `log` the update; remove temp files on every path.
- [ ] **Step 4: Run.** Expected: all Task 1 and 2 checks `ok`.
- [ ] **Step 5: Commit** `lib/selfupdate.sh tests/selfupdate.sh` — "self-update: verified install and roll back".

### Task 3: Menu, CLI, daily alert

**Files:**
- Modify: `lib/selfupdate.sh` (menu), `lib/cli.sh` (CLI, usage, System category entry), `lib/alerts.sh` (daily check)
- Test: `tests/selfupdate.sh`

**Interfaces:**
- Consumes: `update_latest`, `update_report`, `do_update_install`, `do_update_rollback`.
- Produces:
  - `menu_selfupdate()` — "Updates of server-manager": `check` (report in a text window), `install` (shows the report, asks, runs in `run_screen`), `rollback` (asks, shows the version it goes back to).
  - CLI `server-manager update check|install|rollback` (administrators only): `check` exits 0 when up to date, 10 when a newer version exists, 1 on errors.
  - System Settings & Maintenance category gets `selfupdate menu_selfupdate "Updates of server-manager (version X)"`.
  - `update_new_for_alert() -> lines` — at most one GitHub call per day (cache `$CONF_DIR/update.cache`), each new version reported once (`$CONF_DIR/update.sent`); called from `alerts_check` like the image check and sent as `NEW SERVER-MANAGER VERSION X (System Settings & Maintenance > Updates of server-manager)`.

- [ ] **Step 1: Write the failing tests**:
  - `cli check`: newer release → exit 10; same → exit 0; offline → exit 1.
  - `cli install`/`cli rollback`: work as in Task 2 through `/usr/local/sbin/server-manager update …`.
  - `deploy refused`: as a member of `srvmgr-deploy`, `sudo server-manager update install` is refused and nothing changes.
  - `alert once`: with the mock Telegram of `tests/mock_notify.py`, three `alerts_check` runs with a newer release send exactly one `NEW SERVER-MANAGER VERSION` message; a second newer version sends one more.
  - `menu`: in tmux, System Settings & Maintenance shows the entry with the version; `check` shows `A newer version is available.`
- [ ] **Step 2: Run.** Expected: Task 3 checks `FAIL`.
- [ ] **Step 3: Implement** the interfaces above.
- [ ] **Step 4: Run.** Expected: all checks `ok` on 24.04.
- [ ] **Step 5: Commit** `lib/selfupdate.sh lib/cli.sh lib/alerts.sh tests/selfupdate.sh` — "self-update: menu, command and daily alert".

### Task 4: release.sh on the Mac

**Files:**
- Create: `release.sh`
- Test: `tests/release.sh`

**Interfaces:**
- Produces: `./release.sh [--dry-run]` — refuses (exit 1, one-line reason) when: the tree is not clean, the branch is not `main`, `main` is not pushed, tag `v$SM_VERSION` exists locally or on `origin`, `gh` is missing or not signed in (not checked with `--dry-run`). Builds `web/build.sh` then the bundle into `dist/server-manager`, signs it to `dist/server-manager.sig` with `ssh-keygen -Y sign -f ~/.ssh/id_ed25519 -n server-manager`. Without `--dry-run`: tags `v$SM_VERSION`, pushes the tag, `gh release create` with notes = commit subjects since the previous `v*` tag (or "First release"), and uploads both files. `dist/` is in `.gitignore`.

- [ ] **Step 1: Write the failing tests** in `tests/release.sh` (runs on the Mac in a temporary clone):
  - `dirty refused`: an uncommitted change → exit 1, message contains `not committed`.
  - `dry run`: clean clone → exit 0; `dist/server-manager` passes `bash -n`; `ssh-keygen -Y verify` with the `UPDATE_SIGNERS` line taken from `lib/selfupdate.sh` accepts `dist/server-manager.sig`.
  - `tag exists refused`: with tag `v$SM_VERSION` present → exit 1, message contains `already released`.
- [ ] **Step 2: Run** `bash tests/release.sh`. Expected: FAIL (no release.sh).
- [ ] **Step 3: Implement** `release.sh` as above; add `dist/` to `.gitignore`.
- [ ] **Step 4: Run** `bash tests/release.sh`. Expected: all `ok`.
- [ ] **Step 5: Commit** `release.sh tests/release.sh .gitignore` — "release.sh: signed GitHub releases".

### Task 5: First real release (owner present)

**Files:**
- Modify: `lib/core.sh` (`SM_VERSION` to `2.5.0`)

- [ ] **Step 1: Bump** `SM_VERSION` to `2.5.0`, run `web/build.sh`, commit "server-manager 2.5.0: updates from GitHub releases".
- [ ] **Step 2: Stop and ask the owner** to merge to `main`, push, and run `brew install gh && gh auth login` once (publishing is outward-facing).
- [ ] **Step 3: Run** `./release.sh` with the owner's go-ahead. Expected: release `v2.5.0` on GitHub with `server-manager` and `server-manager.sig`.
- [ ] **Step 4: Verify on a VM** with the real API: install 2.4.0 by hand, then `server-manager update check` → exit 0 after installing 2.5.0 with `server-manager update install`; before that, exit 10.
