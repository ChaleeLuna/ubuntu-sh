# Web Apps Standard Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace App Management and Docker Management with one Web Apps menu built on a written standard: a deploy command for GitHub Actions, Check standard with fixes, adopting outside projects, and new apps waiting for their first deploy.

**Architecture:**
- A new module `lib/webapps.sh` holds:
  - the standard checks
  - deploy from a source folder
  - waiting apps
  - adopt
  - the new menus
- `lib/docker.sh` keeps the compose helpers. Its `app_action` gains `deploy`.
- `lib/ram.sh` `write_override` gains a restart section.
- `lib/cli.sh` routes `app deploy` and renumbers the main menu.

**Tech Stack:** bash 5 (`set -uo pipefail`), whiptail UI helpers, docker compose v2, jq, rsync.

**Spec:** docs/superpowers/specs/2026-12-23-web-apps-standard-design.md

## Global Constraints

- **Code layout:** modules only define functions and `readonly` constants. Add `webapps` to SM_MODULES after `runner`.
- **Text:** UI text is English.
- **Deploy users never gain power:** SOURCE is allowed only for administrators and `$RUNNER_USER` (github-runner). For the runner, SOURCE must resolve below `/opt/action-runner/*/_work/`.
- **Preserved on copy:** `.env*`, `compose.override.yml`, `.git/`, `.sm-waiting`, and every bind-mount source inside the app folder.
- **Existing behaviour:** `server-manager app redeploy` keeps working and does the same as `deploy`.
- **Version:** 2.12.0.
- **Tests:** `tests/<name>.sh` run as root on srvmgr-a next to `new.sh`, printing `ok   name` / `FAIL name: detail`. Each new file is added to tests/run.sh (transfer list and loop). `shellcheck -S warning new.sh` stays clean.

## Review Focus

1. **A source folder with a symlink** pointing outside it (e.g. `data -> /etc`): the copy must not follow it into the app folder as a real tree. Use rsync `-a` (keeps links as links). The test lives in Task 1.
2. **An app name or SOURCE containing spaces or `..`:**
   - Refused by `valid_app` and by `readlink -f` plus the prefix check (Task 1 test).
3. **Deploy while another action holds the lock:**
   - Waits on the existing flock, as `app_action` does.
   - Covered by reusing `app_action deploy`.
4. **Adopting a project whose compose file sits directly in /root or /home/USER:**
   - Refused (Task 4 test).
5. **A `.env` with CRLF line endings** when reading APP_PORT and DATABASE_URL in Check standard:
   - Strip `\r` (Task 2 test).

---

### Task 1: Deploy action and `app deploy NAME [SOURCE]`

**Files:**
- Create: `lib/webapps.sh`
- Modify:
  - `lib/docker.sh` (app_action)
  - `lib/cli.sh` (cli_app, usage, menu_deploy label)
  - `lib/runner.sh` (do_runner_add, runner menu)
  - `server-manager.sh` (SM_MODULES)
- Test: `tests/webdeploy.sh`

**Interfaces:**
- Produces:
  - `app_action deploy APP`: pull --ignore-buildable, then `up -d --build --remove-orphans`, then app_wait_healthy. `redeploy` maps to `deploy`.
  - `webapp_keep_paths APP [DIR]`: relative paths to preserve, one per line.
  - `do_app_sync APP SOURCE`: rsync into `$APPS_DIR/APP`. Returns 1 if the result has no compose file.
  - `do_app_deploy APP [SOURCE]`: sync when SOURCE is given, then removes `.sm-waiting` (connecting the database first if the marker says `PG_CONNECT=yes`), then `app_action deploy`.
  - `deploy_source_ok SOURCE`: return 0 when the caller may use this SOURCE.
  - `runner_deploy_access`: adds `$RUNNER_USER` to `$DEPLOY_GROUP` and makes sure the sudoers rule exists.
  - `waiting_app APP`: true when `$APPS_DIR/APP/.sm-waiting` exists.

- [ ] **Step 1: Write the failing tests**

  Each test runs on a temp app `wd-a` with an nginx:alpine image built from a one-line Dockerfile (`FROM nginx:alpine`) and a bind mount `./data:/data`.

  | Test | Checks |
  |---|---|
  | `deploy builds` | after changing the Dockerfile (adds `LABEL v=2`), `app_action deploy` gives a container whose image carries label v=2 |
  | `redeploy = deploy` | `app_action redeploy` also builds |
  | `sync copies code` | a new file `src/new.txt` in SOURCE appears in the app |
  | `sync deletes removed files` | a file removed from SOURCE disappears from the app |
  | `sync keeps .env` | `.env` in the app is unchanged when SOURCE has a different `.env` |
  | `sync keeps bind data` | `data/x` stays although SOURCE has no `data/` |
  | `sync keeps override` | the app keeps `compose.override.yml` |
  | `symlink stays a link` | SOURCE `lnk -> /etc` arrives as a symlink |
  | `owner root` | `stat -c %U` of a copied file is root, and no file is world-readable |
  | `no compose refused` | `do_app_sync` from a folder without a compose file returns non-zero, and the app's old compose file is still there |
  | `failed build keeps old` | a Dockerfile with `RUN false`: deploy fails and the old container is still running |
  | `runner source ok` | `ROLE=deploy SUDO_USER=github-runner deploy_source_ok /opt/action-runner/r1/_work/x/x` → 0 |
  | `runner other source refused` | `ROLE=deploy SUDO_USER=github-runner deploy_source_ok /tmp/x` → non-zero |
  | `runner dotdot refused` | the same with `/opt/action-runner/r1/_work/../../etc` → non-zero |
  | `deploy user refused` | `ROLE=deploy SUDO_USER=bob deploy_source_ok /opt/action-runner/r1/_work/x` → non-zero |
  | `admin ok` | `ROLE=admin deploy_source_ok /tmp/x` → 0 |
  | `cli refuses deploy user` | `ROLE=deploy SUDO_USER=bob cli_app deploy wd-a /tmp/x` → exit 2, and nothing is copied |
  | `runner joins deploy group` | after `runner_deploy_access`, `id -nG github-runner` contains the deploy group, and `$DEPLOY_SUDOERS` exists |

- [ ] **Step 2: Run on the VM and verify it fails**

  Run: `sudo bash /home/ubuntu/webdeploy.sh`

  Expected: FAIL lines (unknown action deploy, missing functions).

- [ ] **Step 3: Implement**

  - **`app_action`:** accepts `deploy`; `redeploy` runs the same branch.
  - **`deploy_source_ok`**
    - `ROLE != deploy` → ok.
    - `SUDO_USER == RUNNER_USER` → ok, when `readlink -f` matches `^/opt/action-runner/[^/]+/_work/` and is a directory.
    - Anything else → refused.
  - **`do_app_sync`**
    - `apt_install rsync` if it is missing.
    - Keep paths come from `webapp_keep_paths`. Read them from the current config and from SOURCE's config. Bind sources under the app dir become relative paths.
    - Copy into a staging check first: the result must have a compose file. Builder's call how; a `--dry-run` listing or checking SOURCE for a compose file before the copy both work.
    - Then `rsync -a --delete --chown=root:root --chmod=o-rwx` with `--exclude` for each keep path.
  - **`cli_app`**
    - `deploy APP [SOURCE]` validates the app: `app_exists`, or `waiting_app` when SOURCE is given.
    - `deploy_source_ok` failure → `err` + `return 2`.
    - Then `do_app_deploy`.
    - Usage line: `server-manager app deploy APP [DIR]  Build and start the newest version (DIR: copy code from there first)`.
  - **Menus and runner**
    - `menu_deploy` and menu_app label: "Deploy: build and start the newest version". Tag `deploy`.
    - `do_runner_add` calls `runner_deploy_access` after `runner_user`.
    - The runner menu gets the item `access "Let workflows deploy apps (sudo server-manager app deploy)"` for runners that exist already.
  - **`runner_deploy_access`** reuses the sudoers writing in `do_setup_deploy_role`. Split that out as `ensure_deploy_sudoers`. It must not remove the runner from the docker group.

- [ ] **Step 4: Run tests and verify they pass**

  Run: `sudo bash /home/ubuntu/webdeploy.sh; sudo bash /home/ubuntu/composeprod.sh; sudo bash /home/ubuntu/runner.sh`

  Expected: all `ok`.

- [ ] **Step 5: Commit** `Apps: deploy builds, deploy from a source folder for GitHub Actions`

### Task 2: Check standard and fixes

**Files:**
- Modify: `lib/webapps.sh`, `lib/ram.sh` (write_override)
- Test: `tests/webstd.sh`

**Interfaces:**
- Consumes: `dc`, `compose_files`, `pg_app_connected`, `runner_list`, `sites_for_port`, `ts_is_shared`, `cf_port_links`.
- Produces:
  - `app_ports APP`: the published host ports of the project, from the resolved config, one per line.
  - `app_env APP KEY`: a value from `.env`, unquoted, with `\r` stripped.
  - `std_check APP`: lines `STATE<TAB>RULE<TAB>TEXT`.
    - STATE is one of OK, FIX, NOTE.
    - RULE is one of `compose port appport restart health env database deploy website`.
  - `std_problems APP`: the count of FIX and NOTE lines.
  - `do_std_fix APP`: applies every FIX, then `app_action start` once.
  - `write_override` with `OVERRIDE_RESTART=yes`, or a restart conf already saved, writes `restart: unless-stopped` for services without a policy.

- [ ] **Step 1: Write the failing tests**

  Temp app `ws-a`: one service with `ports: ["3000:80"]`, no restart, no healthcheck, `.env` mode 644 with CRLF and `DATABASE_URL=postgres://u:p@sm-postgres:5432/x`.

  | Test | Checks |
  |---|---|
  | `compose ok` | rule compose is OK |
  | `port public` | port → NOTE, and the text contains `127.0.0.1:3000:80` |
  | `appport missing` | appport → NOTE |
  | `restart fix` | restart → FIX |
  | `health note` | health → NOTE |
  | `env fix` | env → FIX |
  | `database fix` | database → FIX (DATABASE_URL names a postgres host and the app is not connected). Skip if PostgreSQL is not installed. |
  | `crlf` | `app_env ws-a DATABASE_URL` has no `\r` |
  | `fix restart` | after `do_std_fix`, the containers' RestartPolicy is `unless-stopped`, and restart becomes OK |
  | `fix env` | `.env` is mode 600 and owned by root |
  | `override kept with only restart` | with no limits and no database, `compose.override.yml` still exists and holds `restart: unless-stopped` |
  | `limit still works` | `do_set_limit ws-a web 64M` keeps the restart line |
  | `clean app` | app `ws-b` that follows the standard has no FIX lines (deploy, database and website may be NOTE/OK) |
  | `own db network note` | app `ws-c` with an external network named `sm-postgres_default` → database NOTE mentioning `sm-postgres_default` |
  | `problems count` | `std_problems ws-a` equals the number of FIX+NOTE lines |

- [ ] **Step 2: Run and verify it fails**

  Run: `sudo bash /home/ubuntu/webstd.sh`

  Expected: FAIL.

- [ ] **Step 3: Implement**

  - **Saving the restart setting:** save `RESTART=yes` in `$LIMITS_DIR/APP.restart`. Builder's call on the file name; it must survive later `write_override` calls from ram/postgres.
  - **`write_override`**
    - It must not delete the file when only restart is set.
    - Add a mark line `# Managed by server-manager: restart`, and accept it in the "written by hand" check.
  - **Database rule**
    - The host is read from DATABASE_URL.
    - Host `postgres` or `sm-postgres`, with the app not connected → FIX (connect).
    - The compose files declare a network whose name matches `sm-postgres` → NOTE: "Remove the shared-db network from the repository's compose file and use host postgres".
  - **Deploy rule:** OK when `runner_list` is non-empty, else NOTE.
  - **Website rule:** OK when a port has `sites_for_port`, a tailscale share or a cloudflare link, else NOTE.

- [ ] **Step 4: Run tests and verify they pass**

  Run: `sudo bash /home/ubuntu/webstd.sh; sudo bash /home/ubuntu/composeprod.sh`

  Expected: all ok.

- [ ] **Step 5: Commit** `Web apps: Check standard with fixes`

### Task 3: New app for GitHub Actions (waiting apps) and the workflow file

**Files:**
- Modify: `lib/webapps.sh`, `lib/docker.sh` (do_create_app writes APP_PORT)
- Test: `tests/webnew.sh`

**Interfaces:**
- Produces:
  - `do_webapp_new APP PORT [DB]`: creates the folder with `.env` (`APP_PORT=PORT`) and `.sm-waiting`.
    - With DB=yes and PostgreSQL ready, it creates database and user APP (`do_pg_create APP APP <random>`), writes `DATABASE_URL=postgres://APP:PASS@postgres:5432/APP` and `PG_CONNECT=yes` into the marker.
  - `list_web_apps`: `list_apps` plus the waiting apps, sorted and unique.
  - `webapp_workflow APP`: prints the YAML from the spec with NAME replaced.
  - `do_create_app`: generated compose uses `127.0.0.1:${APP_PORT}:CP`, and `.env` gets `APP_PORT=HP`.

- [ ] **Step 1: Write the failing tests**

  | Test | Checks |
  |---|---|
  | `new creates waiting` | `do_webapp_new wn-a 18111` → `waiting_app wn-a`, `.env` has `APP_PORT=18111`, mode 600 |
  | `listed` | `list_web_apps` contains wn-a, and `list_apps` does not |
  | `workflow` | `webapp_workflow wn-a` contains `sudo server-manager app deploy wn-a "$GITHUB_WORKSPACE"` and `runs-on: [self-hosted, linux]` |
  | `first deploy` | `do_app_deploy wn-a SRC`, with a SRC holding a compose file using `127.0.0.1:${APP_PORT}:80` → marker gone, app running, port 18111 answers |
  | `db on first deploy` | (when PostgreSQL is installed) `do_webapp_new wn-b 18112 yes`, then deploy → `pg_app_connected wn-b`, and `.env` DATABASE_URL host is `postgres` |
  | `image app APP_PORT` | `do_create_app wn-c nginx:alpine 80 18113` → `.env` has `APP_PORT=18113`, the compose file contains `${APP_PORT}` |
  | `refuse existing` | `do_webapp_new wn-a 18111` again → non-zero |

- [ ] **Step 2: Run and verify it fails**

  Run: `sudo bash /home/ubuntu/webnew.sh`

  Expected: FAIL.

- [ ] **Step 3: Implement as in Interfaces.** A port that is already in use is refused (`port_in_use`).

- [ ] **Step 4: Run tests and verify they pass**

  Run: `sudo bash /home/ubuntu/webnew.sh; sudo bash /home/ubuntu/webdeploy.sh`

  Expected: all ok.

- [ ] **Step 5: Commit** `Web apps: new app deployed by GitHub Actions`

### Task 4: Adopt outside projects

**Files:**
- Modify: `lib/webapps.sh`, `lib/projects.sh` (menu_project gets `adopt`)
- Test: `tests/adopt.sh`

**Interfaces:**
- Produces:
  - `adopt_check NAME FILE`: 0 or an error message on stderr.
  - `do_adopt NAME FILE`: stop, mv, chmod, `app_action deploy`. On failure it moves back and starts again.

- [ ] **Step 1: Write the failing tests**

  The project `ad-p` lives in `/srv/ad-p/docker-compose.yml`, with a named volume holding the file `keep`, started with `docker compose -p ad-p up -d`.

  | Test | Checks |
  |---|---|
  | `adopt moves` | `do_adopt ad-p /srv/ad-p/docker-compose.yml` → `/opt/apps/ad-p` exists, /srv/ad-p does not, `app_exists ad-p` |
  | `volume kept` | the volume still has `keep` |
  | `running` | `project_state ad-p` starts with running |
  | `refuse home root` | `adopt_check x /root/docker-compose.yml` → non-zero |
  | `refuse existing` | `adopt_check ad-p FILE` when /opt/apps/ad-p exists → non-zero |
  | `refuse bad name` | `adopt_check 'Bad Name' FILE` → non-zero |
  | `rollback` | project `ad-q` whose compose file is valid in its folder but fails to start after the move (it depends on a relative `../ad-q-extra.env` env_file) → do_adopt fails, `/srv/ad-q` is back and running, `/opt/apps/ad-q` does not exist |

- [ ] **Step 2: Run and verify it fails**

  Run: `sudo bash /home/ubuntu/adopt.sh`

  Expected: FAIL.

- [ ] **Step 3: Implement**

  - **`adopt_check`** refuses when:
    - the parent folder of FILE is `/root`, `/home/*` (exactly one level), or any SCAN_DIR itself
    - the name fails `valid_app`
    - `/opt/apps/NAME` exists
  - **Menu:** menu_project item `adopt "Adopt into Web Apps (moves the folder to /opt/apps)"`, shown when the file's folder is not in APPS_DIR. It confirms with `ui_type_to_confirm`, then calls `do_adopt`. On success it opens `menu_app`.

- [ ] **Step 4: Run tests and verify they pass**

  Run: `sudo bash /home/ubuntu/adopt.sh`

  Expected: all ok.

- [ ] **Step 5: Commit** `Web apps: adopt compose projects from elsewhere`

### Task 5: Web Apps menus, app page, links, main menu

**Files:**
- Modify:
  - `lib/webapps.sh`: `menu_webapps`, `menu_webapp`, `app_links_all`, `menu_app_website`, `menu_app_database`, `menu_app_github`, `menu_docker_engine`, `webapp_standard_text`
  - `lib/docker.sh`: remove menu_apps / menu_app bodies, or keep `menu_app` as a wrapper calling `menu_webapp`, so `open_project` and other callers keep working
  - `lib/cli.sh`: main menu
  - `lib/core.sh`: version 2.12.0
  - `tests/run.sh`
- Test: `tests/webmenu.sh`

**Interfaces:**
- Consumes: everything above. Also `wizard_add_site TARGET`, `wizard_cf_add PORT`, `wizard_ts_share PORT`, `wizard_dbtest APP`, `do_pg_connect_app`, `do_pg_disconnect_app`.
- Produces:
  - `app_links_all APP`: unique URLs, space separated. Built from:
    - `https://SITE` for each `sites_for_port` of each app port
    - the existing `app_links`
    - `ts_url PORT` when `ts_is_shared PORT`
  - `menu_webapps`: called from main menu item 2.

- [ ] **Step 1: Write the failing tests** (no UI in tests)

  | Test | Checks |
  |---|---|
  | `links nginx` | app `wm-a` on 127.0.0.1:18121, plus an nginx site conf in SITES_DIR with TARGET `http://127.0.0.1:18121`, ENABLED yes → `app_links_all wm-a` contains `https://wm.example.test` |
  | `links none` | an app without shares → empty output, exit 0 |
  | `main menu` | `declare -f menu_main` contains `menu_webapps` and not `menu_docker ;;` |
  | `standard text` | `webapp_standard_text` mentions `127.0.0.1`, `unless-stopped`, `healthcheck`, `DATABASE_URL`, `server-manager app deploy` |
  | `bundle shellcheck` | `shellcheck -S warning new.sh` exits 0 (run in the test when shellcheck is installed) |

- [ ] **Step 2: Run and verify it fails**

  Run: `sudo bash /home/ubuntu/webmenu.sh`

  Expected: FAIL.

- [ ] **Step 3: Implement the menus exactly as drawn in the spec ("What the owner sees")**

  - **Web Apps list**
    - Built with `ui_pick`: apps first (`NAME<TAB>STATE  LINKS`), then the action rows `add adopt updates backup docker standard`.
    - Waiting apps show `waiting for first deploy`. Their page offers only `github env database remove`.
      - Their database item creates and writes `.env` as in Task 3.
      - Their remove asks `ui_type_to_confirm`, then deletes the folder.
  - **Add:** `wizard_add_app` gains the first option `github "Deployed from GitHub (Actions), recommended"`. It asks for the name, the port, and "Create a database?" (only when `pg_ready`). It calls `do_webapp_new`, then shows `menu_app_github`.
  - **App page header:** `Standard: N problems` comes from `std_problems`. It is cached per page open, not per redraw, because compose config is slow.
  - **docker submenu:** the old menu_docker items. Main menu: item 3 is removed and the items after it are renumbered.
  - **Labels:** usage and the deploy menu use "Deploy".
  - **Version:** `readonly SM_VERSION="2.12.0"`.
  - **tests/run.sh:** gains `webdeploy webstd webnew adopt webmenu`.

- [ ] **Step 4: Run every test file and shellcheck**

  Run on the VM: `for t in webdeploy webstd webnew adopt webmenu composeprod dbtest runner tshttps; do sudo bash /home/ubuntu/$t.sh; done; shellcheck -S warning new.sh`

  Expected: all ok, and shellcheck has no output.

- [ ] **Step 5: Commit** `server-manager 2.12.0: Web Apps menu and standard`
