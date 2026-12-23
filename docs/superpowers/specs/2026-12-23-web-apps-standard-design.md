# Web Apps: one standard for every web app

Status: approved in conversation on 2026-12-23 ("ลุยเลย"). Target version 2.12.0.

## Why

Today the same web app can be reached through three menus with different buttons:

- **App Management** (`menu_app`) covers apps in /opt/apps. Its Redeploy pulls images but never builds.
- **Compose projects** (`menu_project`, found by the scan) can live anywhere. Their Update builds, but they have no .env editing and no database test.
- **Docker Management** (`menu_docker`) repeats the container and port lists, and holds the app backups.

Sharing an app as a website lives in a fourth place (Website & Domain Management). The app page only shows a Cloudflare link.

There are also two ways to reach the database:

- The tool's own way: network `sm-db-APP`, host `postgres`, written into the override.
- mygoal's own way: network `sm-postgres_default`, host `sm-postgres`.

On top of that, mygoal deploys through a GitHub workflow that bypasses the tool completely.

The owner wants one standard. Every web app should have the same files, be deployed the same way, be shared the same way, and be managed from one page.

## Goals

- One main menu entry, **Web Apps**, replaces "App Management" and "Docker Management".
- One app page with every action for that app, including making it a website.
- One deploy action that always builds when the compose file has `build:`. It is the same for the menu, the CLI, deploy users and GitHub Actions.
- A written standard, plus a **Check standard** screen that tests one app against it and fixes what is safe to fix.
- Projects found outside /opt/apps can be adopted into the standard, keeping their data.
- A new app can be created for GitHub Actions deploys. The tool writes the workflow file the repo needs.

## Non-goals

- No change to how Nginx, Cloudflare or Tailscale work inside. The app page calls their existing wizards.
- No git clone or pull by the tool, and no repository keys on the server. Code arrives through the GitHub Actions runner (owner's choice A).
- No editing of the files that come from the app's repository. Check standard only reports problems in those files.
- No per-app backup. The backup scopes stay as they are.

## Anti-goals (a failure even if it works)

- An adopt or deploy that loses volume data, or loses the `.env` file.
- A deploy user who gains root by supplying their own compose file.
- A deploy that breaks an existing app such as mygoal that does not follow the standard yet. Non-standard apps keep working and are only reported.

## The standard (written down, also shown in the tool)

An app is the folder `/opt/apps/NAME`, where NAME is `valid_app`. The compose project name is NAME.

1. **Files**
   - The main file is `docker-compose.yml`. `compose.yml` is also accepted.
   - A production overlay `docker-compose.prod.yml` is optional and is applied on top automatically (v2.11.0 behaviour).
   - Settings and secrets go in `.env`, with mode 600.
   - `compose.override.yml` belongs to the tool (memory limits, database network). Nobody edits it by hand.
2. **Port**
   - Each web service publishes `127.0.0.1:${APP_PORT}:<container port>`.
   - `APP_PORT` is set in `.env`.
   - Nothing is published on 0.0.0.0.
3. **Restart:** every service has `restart: unless-stopped`.
4. **Health:** the web service has a `healthcheck`.
5. **Database**
   - The app reaches PostgreSQL through the tool's connection, using network `sm-db-NAME` and host `postgres`.
   - `DATABASE_URL=postgres://USER:PASS@postgres:5432/DB` goes in `.env`.
   - The app's own compose files declare no database network.
6. **Deploy:** new code arrives through `server-manager app deploy NAME [SOURCE]`, usually called from GitHub Actions on this server's runner.
7. **Website:** the app is shared through the tool (Nginx site, Cloudflare Tunnel or Tailscale https) to `127.0.0.1:APP_PORT`.

## What the owner sees

### Main menu

Item 2 becomes "Web Apps (deploy, websites, databases)". Item 3, Docker Management, is removed. The items after it move up one number.

```
Web Apps                      3 apps
  mygoal        running 1/1   https://mygoal.example.com
  shop          stopped
  blog          waiting for first deploy
  ─────
  add       Add a web app
  adopt     Other compose projects on this server (adopt, start, stop)
  updates   New versions of the images in use
  backup    Backup & restore: volumes and app files
  docker    Docker engine: containers, ports, registry login, install/update
  standard  The web app standard (what Check standard tests)
```

Choosing an app opens the app page. "docker" opens what is left of the old Docker Management:

- all containers
- published ports
- lazydocker
- registry login
- install/update Docker
- Google Drive for backups

### App page

```
Web App: mygoal
Status: running 1/1        Standard: 2 problems (see Check standard)
Files: docker-compose.yml + docker-compose.prod.yml
Port: 127.0.0.1:3000       Links: https://mygoal.example.com
  deploy    Deploy: build and start the newest version
  logs / status / start / stop / restart
  website   Share as a website (Nginx, Cloudflare, Tailscale)
  database  Database: connect, test connection
  check     Check standard
  compose   Edit compose file
  env       Edit environment (.env)
  github    GitHub Actions deploy: workflow file and runner
  remove    Uninstall
```

- **Port** is the published 127.0.0.1 port or ports of the project.
- **Links** collects every way the port is reachable:
  - Nginx sites whose target is that port
  - Cloudflare routes (the existing `app_links`)
  - Tailscale URLs (`ts_url`)
- **website** offers the three ways for that port, without asking for the port again:
  - Nginx calls `wizard_add_site 127.0.0.1:PORT`
  - Cloudflare calls `wizard_cf_add PORT`
  - Tailscale calls `wizard_ts_share PORT`

  If the app publishes several ports, the owner picks one first. If it publishes none, the screen explains rule 2 of the standard.
- **database** offers:
  - Connect, and Create a database with user and connect (the existing `do_pg_create` + `do_pg_connect_app`)
  - Disconnect
  - Test connection (`wizard_dbtest`)
- **github** shows the workflow file (below). It can save a copy as `/opt/apps/NAME/deploy.yml.example`, and it warns when no runner is installed (link to the runner menu).

### Deploy

`app_action deploy NAME`:

- Takes the existing lock.
- Runs `pull --ignore-buildable`, then `up -d --build --remove-orphans`, then `app_wait_healthy`.
- `redeploy` stays as another name for `deploy`, so existing workflows and deploy users keep working. The label changes to "Deploy: build and start the newest version", including in the deploy-user menu.

`server-manager app deploy NAME SOURCE` also copies the code first:

- **Source location**
  - SOURCE must be a directory.
  - When called by the runner user, it must be below `/opt/action-runner/*/_work/`.
- **The copy:** `rsync -a --delete SOURCE/ /opt/apps/NAME/`. These are never deleted or overwritten:
  - `.env*`
  - `compose.override.yml`
  - `.git/`
  - every bind-mount source inside the app folder, read from the resolved compose config before the copy (so `./data` survives)
- **Ownership:** files end up owned by root, mode at most 750 for folders.
- **Then** it deploys as above. It fails cleanly if the copied folder has no compose file. On failure the old containers keep running.

Who may pass SOURCE (rule enforced in `cli_app`):

- Administrators may.
- The runner user `github-runner` may. It is in the docker group, so it already equals root, and this adds no new power.
- Other deploy users may not. They could otherwise supply a compose file that mounts `/` and become root. They keep start, stop, restart, logs, status and deploy without SOURCE.

Runner setup (`do_runner_add`, and once for existing runners from the runner menu) adds `github-runner` to the deploy group. That lets the workflow run `sudo server-manager ...` without a password, through the existing sudoers rule.

### Workflow file the tool writes

```yaml
name: Deploy
on:
  push:
    branches: [main]
  workflow_dispatch:
jobs:
  deploy:
    runs-on: [self-hosted, linux]
    steps:
      - uses: actions/checkout@v4
      - run: sudo server-manager app deploy NAME "$GITHUB_WORKSPACE"
```

### Add a web app

The add wizard asks how the app should be created:

- **"Deployed from GitHub (Actions)"**, the new and recommended way:
  1. Asks the name and the port (APP_PORT).
  2. Optionally creates a database and connects it.
  3. Creates `/opt/apps/NAME` with `.env` holding `APP_PORT`, plus `DATABASE_URL` when a database was made.
  4. Writes the workflow example.

  Until the first deploy the app appears with the status "waiting for first deploy". Builder's call: a marker file `.sm-waiting` in the folder, removed by the first deploy. `list_apps` must list such folders, and every caller that expects a compose file must handle them.
- **"From a Docker image"**, as today, but the generated file follows the standard:
  - `APP_PORT` in `.env`
  - a healthcheck is not possible for an unknown image, so Check standard shows it as a note
- **"From a compose file on this server"**, as today.

### Check standard

The screen lists each rule as `OK`, `FIX` (the tool can fix it) or `NOTE` (only the repository can fix it), with one line saying how. Checks:

| Rule | Test | Fix by the tool |
|---|---|---|
| Compose valid | `dc NAME config` succeeds | none |
| Port local | no published port without 127.0.0.1 or ::1 | NOTE with the line to write |
| APP_PORT | `.env` has APP_PORT and it equals a published port | NOTE |
| Restart | every service has a restart policy | FIX: `restart: unless-stopped` in the tool's override |
| Health | services that publish a port have a healthcheck | NOTE with an example |
| .env | exists, mode 600, owner root | FIX: create / chmod |
| Database | if DATABASE_URL names a postgres host: connected through the tool and host `postgres` | FIX: connect; NOTE when the compose files declare their own database network (mygoal), with how to drop it |
| Deploy | a runner exists and the workflow example was shown | NOTE |
| Website | the port is shared somewhere | NOTE with the website button |

"Fix all" applies every FIX after one confirmation, then restarts the app once. The app page shows the count of FIX and NOTE lines as "Standard: N problems".

The override fix:

- `write_override` gains a restart section. It stays the only writer of `compose.override.yml`.
- For services without a restart policy it writes `restart: unless-stopped`. This setting is not a memory limit, so the marker logic must keep the file when only this is present.

### Adopt (projects outside /opt/apps)

The scan list stays and keeps its start, stop and logs buttons. Projects not in /opt/apps get **adopt**:

1. Refuse if the project name is not `valid_app` or `/opt/apps/NAME` exists. Refuse if the folder holds more than the compose project (for example a home folder): the compose file must sit in its own folder below a SCAN_DIR, not directly in /home/USER or /root.
2. Show what will happen and ask to type the name to confirm. Volumes and networks keep their names because the project name stays the same. The folder moves, so anything else that uses the old path must change.
3. Stop the project (`docker compose stop`), then `mv` the folder to `/opt/apps/NAME`.
4. Set modes as for apps, then `app_action deploy NAME`. Show Check standard.
5. If start fails: move the folder back, start it again from there, and report.

## Constraints

- Bash under `set -uo pipefail`. Modules only define functions and `readonly` constants. Follow the UI helpers in place.
- UI text in English. Replies to the owner in Thai.
- Deploy users never get more than they have today. Everything new for them goes through `cli_app` checks that fail closed.
- Existing apps, including mygoal with its own database network and no healthcheck, keep working unchanged until the owner presses a fix.
- `server-manager app redeploy` keeps working.
- Web dashboard: no required change. If it shows the old menu names anywhere, rename them.
- Tests in the existing style (tests/*.sh on the srvmgr-a VM), plus shellcheck on the bundle.

## Approaches considered

1. **Rename and merge menus only.** Cheap, but leaves two button sets, no deploy path and no standard. It does not answer "one standard". Rejected.
2. **A standard folder layout plus a deploy command that GitHub Actions calls (chosen, option A).** The repository stays the source of truth. The tool owns `.env`, the override, the database and the website. It builds on the runner feature just shipped and on how mygoal already deploys.
3. **The tool pulls git itself (option B)** or **image-only (option C).**
   - B needs repository keys on the server and duplicates what Actions does.
   - C cannot handle apps that build from a Dockerfile, such as mygoal.
   - Not chosen.

## Left to the builder

- Exact function names and how `menu_apps` / `menu_app` are reshaped. The old `menu_docker` becomes the "docker" submenu.
- The exact Links lookup for an Nginx site's target port, reusing `sites_for_port` and `site_facts` where they fit.
- The renumbering of the main menu and any references to "App Management" or "Docker Management" in help texts and the deploy menu.
- Test design, as long as each table row in Check standard and each deploy rule (SOURCE permission, preserved files, failure keeps old containers) has a test.
