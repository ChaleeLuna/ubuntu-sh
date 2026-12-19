# Dashboard iOS 27 Redesign Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Restyle the read-only web dashboard to an iOS 27 look (pastel, transparent surfaces, clear borders) that refreshes every 5 seconds on every page.

**Architecture:** Same vanilla page (`web/index.html`, `web/app.css`, `web/app.js`), served by the unchanged `web/app.py`. New CSS tokens and hand-built iOS-like components in `app.js`. The collector in `lib/webui.sh` runs faster sections more often. `web/build.sh` embeds the files into `lib/webui_assets.sh`.

**Tech Stack:** Bash (collector), vanilla JS + CSS (no libraries, no build), Node + headless Chrome over CDP for UI tests, multipass VMs (Ubuntu 24.04 and 26.04).

**Spec:** `docs/superpowers/specs/2026-12-19-dashboard-ios-redesign-design.md`

## Global Constraints
- No external fonts, CDNs or libraries; CSP stays `default-src 'self'; script-src 'self'; style-src 'self'` (no inline style attributes: set sizes through `element.style` or classes).
- Surfaces: white at ~72% opacity over a pastel gradient; no `backdrop-filter` blur.
- Every surface has a visible 1px border; radius 20px for cards, 12px for controls.
- Colours: CPU blue, memory violet, disk mint, swap peach; status green / amber / coral; text contrast WCAG AA.
- Type: system font stack; Large Title 34px bold on phones, 28px section titles; tabular numbers for values.
- Page polls every 5 s on all pages, paused while the tab is hidden.
- Collector: system, containers, processes every 5 s; security, logs, websites, ports, problems every 15 s; maintenance every 5 min.
- Each section shows "updated … ago" from its JSON `generated` field.
- Works at 390px and 1366px wide, light and dark.

## Review Focus
- A refresh while the reader types in a filter: text, caret and focus stay; the list under it updates.
- A refresh while scrolled down a long list: the page does not jump to the top.
- A refresh on Containers with a log tab open, or Security with a sub-tab chosen: the choice stays.
- A section whose JSON is older than 3 minutes (collector stopped): the section says so instead of showing stale values as current.
- 390px wide with long values (image names, log lines, IPv6 addresses): nothing makes the page scroll sideways.

---

### Task 1: Collector runs the sections at the new rates

**Files:**
- Modify: `lib/webui.sh` (`web_collect`)
- Test: `tests/webui.sh`

**Interfaces:**
- Produces: `docker.json` and `top.json` rewritten every 5 s; `security.json`, `logs.json`, `container_logs.json`, `ports.json`, `websites.json`, `problems.json` every 15 s; `maintenance.json` every 300 s. Each keeps its `generated` epoch field.

- [ ] **Step 1: Write the failing test** — append to `tests/webui.sh`, after the 75 s wait:

```bash
age(){ echo $(( EPOCHSECONDS - $(jq .generated "$WEB_DIR/data/$1.json") )); }
sleep 20
echo "freshness: docker $(age docker)s (want <=7) security $(age security)s (want <=20)"
(( $(age docker) <= 7 && $(age security) <= 20 )) && echo "ok   freshness" || echo "FAIL freshness"
```

- [ ] **Step 2: Run it on a VM to see it fail**
Run: `multipass exec srvmgr-b -- sudo bash /home/ubuntu/webui.sh | grep freshness`
Expected: `FAIL freshness` (docker up to 10 s, security up to 30 s old).

- [ ] **Step 3: Change the loop in `web_collect`**: `web_docker; web_top` on every iteration; start the background `( web_net; web_security; web_logs )` when `n % 3 == 0` and the previous one has finished; `web_maintenance` stays at `n % 60`.

- [ ] **Step 4: Run the test again**
Expected: `ok   freshness`, and `collector cpu` below 10 % in the same run.

- [ ] **Step 5: Commit** `lib/webui.sh tests/webui.sh` — "web dashboard: collect containers every 5 s, logs every 15 s".

### Task 2: UI test that pins the new behaviour

**Files:**
- Create: `tests/webui-ui.mjs` (replaces `tests/webui-screenshots.mjs`; delete the old file)

**Interfaces:**
- Consumes: a dashboard reachable at `http://localhost:18765/` (SSH tunnel) with account `admin` / `Correct-horse-battery-9` and at least 2 containers.
- Produces: `node tests/webui-ui.mjs <outdir>` prints one `ok`/`FAIL` line per check, saves `desk-*.png` and `phone-*.png` (pages overview, containers, security, logs, network, system, sessions, login, and `desk-dark`), exits 1 if any check fails.

- [ ] **Step 1: Write the checks** (CDP over Node's global `WebSocket`, Chrome headless; listen to `Runtime.consoleAPICalled`, `Log.entryAdded` and `Runtime.exceptionThrown`):
  - `rings`: on overview, `document.querySelectorAll('.ring').length === 4`.
  - `no CSP or JS errors`: zero exceptions and zero log entries containing "Content Security Policy".
  - `no sideways scroll at 390`: for every page, `document.documentElement.scrollWidth <= 390`.
  - `tab bar floats`: at 390px, `getComputedStyle(document.querySelector('.nav')).position === 'fixed'` and its bounding box has a margin of at least 8px from the left, right and bottom edges.
  - `refresh keeps filter`: on Logs, type `kernel` into the first `input[type=search]`, focus it, wait 6 s; the input still has focus and value `kernel`, and the page made at least one new `/api/data/logs` request (count `Network.requestWillBeSent`).
  - `refresh keeps tab and scroll`: on Security pick the second segment, scroll to 400px, wait 6 s; the same segment has `aria-selected="true"` and `scrollY >= 380`.
  - `freshness labels`: every element `.fresh` matches `/updated \d+ (s|min) ago|just now/`.
  - `stale section`: through CDP `Fetch` interception, answer `/api/data/system` with `generated` set 600 s in the past; overview shows an element `.stale-note`.
  - `poll every 5 s on every page`: on Network, requests to `/api/data/` happen at least twice within 11 s.

- [ ] **Step 2: Run it against the current dashboard to see it fail**
Run: `node tests/webui-ui.mjs /tmp/ui` (tunnel to a VM with the current version installed)
Expected: `FAIL rings`, `FAIL tab bar floats`, `FAIL freshness labels`, `FAIL poll every 5 s on every page`.

- [ ] **Step 3: Commit** `tests/webui-ui.mjs` (and the deletion) — "tests: UI checks for the dashboard redesign".

### Task 3: Pastel tokens, frame and navigation

**Files:**
- Modify: `web/app.css` (rewrite), `web/index.html` (header markup)

**Interfaces:**
- Produces CSS classes used by Task 4: `.card` (surface with border and radius 20px), `.fresh` (freshness chip), `.pill`, `.list` / `.cell` / `.cell-main` / `.cell-sub` (inset grouped list), `.segmented` (with `button[aria-selected]`), `.search` (rounded field), `.ring` with `.ring-cpu`, `.ring-mem`, `.ring-disk`, `.ring-swap`, `.dot-ok`, `.dot-warn`, `.dot-bad`, `.stale-note`; layout classes `.app`, `.top`, `.nav`, `.main` stay.
- `index.html`: header gets `<span id="fresh" class="fresh"></span>` instead of `#updated`; the sign-out button stays `#logout`.

- [ ] **Step 1: Write the tokens and frame**: custom properties for the palette (light and dark, using `prefers-color-scheme` and `data-theme` as today), the fixed pastel gradient on `body`, surfaces `rgba(255,255,255,.72)` with 1px borders, the sidebar from 761px up, the floating pill tab bar at 760px and below (fixed, 12px from the sides, `env(safe-area-inset-bottom)` aware), Large Title sizes, focus rings, reduced motion, and the sign-in screen as a centered `.card` on the same background.

- [ ] **Step 2: Check the frame**
Run: `node tests/webui-ui.mjs /tmp/ui` after `web/build.sh` and reinstalling on the VM.
Expected: `ok tab bar floats`, `ok no sideways scroll at 390`; `rings` still fails.

- [ ] **Step 3: Commit** `web/app.css web/index.html` — "dashboard: pastel iOS frame and floating tab bar".

### Task 4: iOS-like components

**Files:**
- Modify: `web/app.js`

**Interfaces:**
- Consumes: the classes of Task 3.
- Produces (used by Task 5):
  - `ring(kind: "cpu"|"mem"|"disk"|"swap", pct: number|null, value: string, detail: string) -> HTMLElement` — SVG circle (r 42, stroke 10) with `stroke-dasharray` set through `element.style`; `pct` null shows an empty ring and "-".
  - `table(id: string, t: {columns, rows}, opts) -> HTMLElement` keeps today's options (`pick`, `state`, `mono`, `empty`) and today's filter state in `state.filters[id]`; at 760px and below each row renders as a `.cell` (first column bold in `.cell-main`, the others as `.cell-sub` lines); above, a bordered table in a `.card`.
  - `segmented(id: string, items: [{key, label, render}]) -> HTMLElement` replaces `tabbed`, same state in `state.tabs[id]`.
  - `fresh(generated: number) -> HTMLElement` — `.fresh` chip with "updated N s ago", "updated N min ago" or "just now".
  - `section(title: string, generated: number|null, ...children) -> HTMLElement` — a `.card` with the title and its `fresh` chip.

- [ ] **Step 1: Implement the components and rebuild the seven pages with them** (overview: four rings, facts as `.pill`s, problems as a `.list`, containers and websites as lists with status dots).

- [ ] **Step 2: Check**
Run: `node tests/webui-ui.mjs /tmp/ui`
Expected: `ok rings`, `ok freshness labels`, `ok no CSP or JS errors`, `ok stale section`.

- [ ] **Step 3: Commit** `web/app.js` — "dashboard: rings, lists, segmented controls".

### Task 5: Five-second refresh that keeps the reader's place

**Files:**
- Modify: `web/app.js` (`render`, `schedule`)

**Interfaces:**
- Consumes: `table`, `segmented` from Task 4.

- [ ] **Step 1: Implement**: `schedule()` polls every 5000 ms on every page. `render(false)` builds the new nodes off-screen, then before swapping records the focused filter (its table id, value, `selectionStart`/`selectionEnd`) and `scrollY`, swaps, restores focus and caret on the input with the same table id, and restores scroll. Remove today's "skip the refresh while typing".

- [ ] **Step 2: Check**
Run: `node tests/webui-ui.mjs /tmp/ui`
Expected: every line `ok`, exit code 0.

- [ ] **Step 3: Commit** `web/app.js` — "dashboard: refresh every 5 s without losing the reader's place".

### Task 6: Remove the dashboard cleanly, also an older version

The owner asked for this after the spec: servers may run an older dashboard, and
it must be removable from more than one place.

**Files:**
- Modify: `lib/webui.sh`, `lib/uninstall.sh`, `lib/cli.sh`
- Test: `tests/webui.sh`

**Interfaces:**
- Produces:
  - `web_leftovers() -> lines` — prints each part of a dashboard that exists, whatever version made it: the two unit files, `$WEB_LIB`, `$WEB_DIR`, `$WEB_STATE`, the user `srvmgr-web`, and a Tailscale HTTPS share on 443 that points to `127.0.0.1:$(web_port)`. Empty output means nothing is installed.
  - `do_web_uninstall(mode: keep|purge)` — stops and removes the units, the program files and the Tailscale share in both modes; `purge` also removes `$WEB_DIR`, `$WEB_STATE` and the user; `keep` leaves `$WEB_DIR/users` and `$WEB_STATE/audit.log` so a reinstall keeps the accounts and the history. Works when only some parts exist.
  - `$WEB_LIB/VERSION` written by `do_web_install` with `$SM_VERSION`; `web_version() -> string` reads it ("unknown" when missing, as for 2.3.0).
  - CLI: `server-manager web-uninstall [keep|purge]` (administrators only; default `keep`).
  - Uninstall menu: an entry `webui:dashboard` "Web dashboard (version X)" whenever `web_leftovers` is not empty, using the keep/purge choice and typed confirmation of the other uninstalls.
  - After `do_self_install` installs a new server-manager, an installed dashboard whose `web_version` differs is updated with `do_web_install` (no questions; accounts and sessions stay).

- [ ] **Step 1: Write the failing tests** in `tests/webui.sh`:
  - `keep`: after `do_web_uninstall keep`, `systemctl cat server-manager-web` fails, `$WEB_LIB` is gone, `$WEB_DIR/users` still contains `admin:`; after `do_web_install`, signing in as admin with the old password returns 200.
  - `purge`: after `do_web_uninstall purge`, `web_leftovers` prints nothing, `getent passwd srvmgr-web` fails, port 8765 is free.
  - `old version`: install, delete `$WEB_LIB/VERSION` (looks like 2.3.0), run `server-manager install` with the new bundle; `web_version` equals `$SM_VERSION` and the dashboard answers 200.
  - `leftovers only`: create just the user `srvmgr-web` and `$WEB_STATE`; `uninstall_list` contains `webui:dashboard`; `server-manager web-uninstall purge` removes both.
- [ ] **Step 2: Run them on a VM to see them fail** (Expected: `FAIL keep`, `FAIL old version`, `FAIL leftovers only`).
- [ ] **Step 3: Implement** the interfaces above; the Web Dashboard menu's "Remove the dashboard" asks keep or purge like the Uninstall menu.
- [ ] **Step 4: Run the tests again**. Expected: all four `ok`.
- [ ] **Step 5: Commit** `lib/webui.sh lib/uninstall.sh lib/cli.sh tests/webui.sh` — "dashboard: uninstall, also of older versions".

### Task 7: Build, install on both releases, and look

**Files:**
- Modify: `lib/webui_assets.sh` (generated), `lib/core.sh` (`SM_VERSION` to `2.4.0`), `tests/run.sh` (copy and run `tests/webui-ui.mjs` instructions in the header comment)

- [ ] **Step 1: Run** `web/build.sh` and `bash server-manager.sh bundle > /tmp/new.sh`; install on fresh 24.04 and 26.04 VMs with `do_web_install`.
- [ ] **Step 2: Run** `tests/webui.sh` on both VMs. Expected: same lines as before plus `ok   freshness`; `shellcheck clean`.
- [ ] **Step 3: Run** `node tests/webui-ui.mjs <scratch>` through a tunnel to each VM. Expected: all `ok`.
- [ ] **Step 4: Look at the screenshots** (desk and phone, all pages, dark): borders visible on every surface, nothing clipped, text readable on the pastel background. Fix and repeat Step 3 if not.
- [ ] **Step 5: Commit** `web/ lib/webui_assets.sh lib/core.sh tests/run.sh` — "dashboard 2.4.0: iOS 27 style".
