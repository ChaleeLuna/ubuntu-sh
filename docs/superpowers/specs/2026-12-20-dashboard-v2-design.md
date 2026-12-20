# Web dashboard 2: easier on phones, remembered sign-in, SSH login alerts

Approved in conversation on 2026-12-20 ("ลุย"). The owner did not pick an account
option, so the recommended one (A) is used and marked as my call.

## Why

The owner uses the dashboard often on phone and desktop. It asks for a sign-in
too often, the phone tab bar is crowded, the desktop page looks too large at
100% (the owner zooms out to see more), small pills look out of proportion, and
nothing says in Thai what a page or card is for. The owner also wants to know at
once when someone enters the server over SSH, and to see the health facts that
matter without hunting.

## Goals

1. **Tab bar on phones:** 4 tabs: Overview, Docker, Security, More. "More" is a
   page listing Logs, Network, System, Sign-ins, Account, each with its Thai
   line. The desktop sidebar keeps every page plus Account.
2. **Remember me:** a checkbox on the sign-in form. Checked: the session lasts 30
   days and is not ended for being idle. Unchecked: as now (idle limit from the
   menu, 12 hours at most). Sign-ins shows which sessions are remembered.
3. **Account page (option A, my call):** the signed-in user can change their own
   password (current password, new one at least 12 characters, typed twice).
   Afterwards all other sessions of that user end. Adding and deleting accounts
   stays in the TUI menu. The page lists the user's own sessions with
   "Sign out" for each other device, and "Sign out everywhere else".
4. **Fits the screen:** at 100% zoom on a desktop (1366 to 1920 px wide) the page
   uses the width: base font 14px from 1200px up, main area not capped at
   1240px, cards in two or three columns where the content allows. Nothing may
   scroll sideways at 360px wide.
5. **Thai descriptions:** every page has a Thai sentence under its title and every
   card a Thai line under its title: what it shows and what to look for.
   Titles, labels and table headers stay English. `lang="th"` on those lines.
6. **Proportion:** the pills (Down, Up, Server time, Clock, Security updates, All
   updates, Automatic updates, Failed services) become stat tiles: a grid of
   equal cards with a small label, a large value and a Thai hint, same radius
   and border as other cards.
7. **SSH login alert:** each successful SSH sign-in sends an alert at once through
   the existing alert channels: user, IP, method (key or password), host, time.
   - Switch in the Alerts menu, on by default once alerts are set up.
   - Quiet lists in the menu: users and IP ranges (CIDR) that do not alert.
     Tailscale (100.64.0.0/10) is offered when the owner turns it on, not
     preset.
   - At most one alert per user+IP per 10 minutes (CI deploys log in often).
   - Never slows or blocks a login: PAM `session optional pam_exec.so`, a tiny
     script that hands the work to the background and always exits 0.
   - Removed again by the Uninstall menu.
8. **More monitoring**, shown where it belongs:
   - Overview "At a glance" tiles: uptime, load with a Thai verdict
     (load / cores: < 0.7 normal, < 1.0 busy, else overloaded), network down/up,
     server time, reboot needed, failed services, security updates, newest
     backup age, nearest certificate expiry.
   - Security: "On SSH now" table (user, from, since) from the logged-in sessions.
   - Docker: health and restart count per container.
   - System: a "Disks" table of every mount with space and inode use.

## Non-goals

- No changes to the server from the dashboard other than the user's own
  password and own sessions. It stays a monitor.
- No new alert channels; no alert for web dashboard sign-ins (audit log exists).
- No Thai for the TUI menus.

## Anti-goals

- An SSH alert that can lock anyone out or delay a login.
- A remembered session that cannot be ended from the TUI or the dashboard.
- Account writes that let one dashboard user touch another user's password.

## Constraints

- Web server stays Python stdlib, strict CSP ('self' only), no external fonts.
- The users file moves into the web service's own state directory (the only
  place its systemd sandbox may write), owned by the web service user, mode
  600, so it can write a new hash; root keeps editing it from the menu, and
  an install moves an old users file there. A compromised web
  process could already show anything to anyone, so this adds no reach outside
  the dashboard.
- Password change needs the current password and the same rate limit as sign-in.
- POSTs require `Content-Type: application/json` and the session cookie
  (SameSite=Strict) as today.
- Hash format unchanged: `pbkdf2_sha256$600000$salt$hash`.
- English UI text for labels; Thai only in the description lines.
- Tested on a temporary 24.04 multipass VM and headless Chrome (tests/webui-ui.mjs).

## Approaches considered

- **Accounts:** A, own password only (chosen, my call; low risk). B, full account
  management on the web (dashboard would stop being a monitor). C, list only.
- **SSH alert:** PAM hook (chosen: instant, knows the session) vs reading the
  journal every 5 minutes from the alert timer (late by up to 5 minutes) vs a
  journal follower service (one more always-running process).
- **Desktop fit:** denser layout and smaller base type on wide screens (chosen)
  vs CSS zoom (blurs, breaks sticky elements).

## Left to the builder

Icons for More and Account, exact tile order, Thai wording (short, plain), how
the SSH method is found (the "Accepted ... for USER from IP" journal line of
sshd), version bump to 2.6.0.
