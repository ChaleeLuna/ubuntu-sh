# Event alerts you switch on and off, a read-only Config page, speedtest, icons and Thai font

Approved in conversation on 2026-12-20 ("ลุย speedtest วันละครั้งตอนตี 4").

## Why

The owner wants to choose which events send a message, see more of the server's
setup (not only logs) on the dashboard without being able to change it, know the
internet speed, and have a dashboard that reads better: icons on menus and cards,
a loopless Thai font, and an app icon for the phone's home screen.

## Goals

1. **Alerts & Notifications > Events**: one list of events, each on or off.
   Default in brackets.
   - SSH login [on] (the existing switch moves here; same PAM hook)
   - Someone tries to get in [on]: fail2ban banned an address, or 20 or more
     failed SSH logins in 5 minutes (one message per 30 minutes)
   - Backup failed, any category including PostgreSQL [on] (exists today)
   - Backup finished, any category including PostgreSQL [off]
   - Scheduled job (cron) failed [on]; job started [off]; job finished [off]
     (jobs made in server-manager's Scheduled jobs menu)
   - sudo used [off]
   - Server restarted [on] (exists today)
   - The problem checks, each its own switch [on]: disk almost full, RAM, load
     and out-of-memory, containers and Docker, failed services, certificates,
     websites down, clock, security updates waiting, reboot needed, Cloudflare
     Tunnel, missing backups.
   - New app versions [on] and new server-manager version [on] move here too.
2. **Read-only Config page** on the dashboard (desktop sidebar and phone More):
   cron jobs with schedule, user, on/off and last result; other cron entries;
   systemd timers; ufw rules; SSH settings; fail2ban jails; local users and
   their groups; nginx websites; Docker images, volumes, networks; PostgreSQL
   databases with sizes; Tailscale and Cloudflare Tunnel status.
3. **Speedtest**: every day at 04:00 and "Run now" in the TUI. Results kept 90
   days. Dashboard Network page shows the latest download, upload, ping, server
   and a history table. A switch turns the daily run off.
4. **Icons**: every page in the nav and More list, every card head and every tile
   has a simple line icon (inline SVG, no external files).
5. **Thai font without loops**: Noto Sans Thai (variable, OFL) served by the
   dashboard itself; Latin keeps the system font.
6. **App icon**: favicon, Apple touch icon and a web manifest, so "Add to Home
   Screen" shows the server-manager icon and opens full screen.

## Non-goals

- No running speedtest or changing anything from the dashboard.
- No events for cron entries made outside server-manager (their output is not
  captured); they are listed on the Config page.
- No new alert channels.

## Anti-goals

- An event that floods: every journal event has a rate limit.
- A missed event because the checker was down: it resumes from where it stopped
  (journal cursor), at most the last hour.

## Constraints

- English UI text; one Thai description line per card and page (as before).
- CSP stays 'self' only; the font and icons are files of the dashboard.
- Journal events are read by a timer every minute (`server-manager alerts events`),
  from a saved journal cursor. SSH login stays on the instant PAM hook.
- Speedtest uses Ubuntu's `speedtest-cli` package (`--json`), my call: no extra
  apt repository. About 100-500 MB of traffic per run.
- Existing settings keep working: SSH_LOGIN and UPDATES keep their meaning.

## Approaches considered

- Journal events: one-minute timer with a cursor (chosen: no always-running
  process, at most a minute late) vs a journal-following service (instant, one
  more process) vs the 5-minute alert timer (up to 5 minutes late).
- Speedtest tool: `speedtest-cli` from Ubuntu (chosen) vs Ookla's CLI (needs
  their apt repository and a license prompt) vs librespeed-cli (not packaged).
- Font: Noto Sans Thai variable, one file (chosen) vs IBM Plex Sans Thai (one
  file per weight, larger).

## Left to the builder

The icon drawings, the Thai wording, the order of cards on the Config page,
how the app icon PNGs are made, version 2.7.0.
