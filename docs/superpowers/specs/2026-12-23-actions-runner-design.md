# GitHub Actions runners (short design)

Approved in conversation on 2026-12-23.

## Intent
Set up GitHub Actions self-hosted runners from the menu with as little typing as
possible: a name, and the token (or the whole `./config.sh --url ... --token ...`
line copied from GitHub). Each setup downloads the newest runner release.

## Decisions
- New module `lib/runner.sh`, main menu item 19 "GitHub Actions Runners":
  `add` and `runners` (status, start, stop, restart, logs, remove).
- Runners live in `/opt/action-runner/<name>/`, one folder per runner.
- Input: the name (`valid_app` rules), then one box that takes either the
  config line (URL and token are read from it) or a bare token, in which case
  the URL is asked with the last used URL (`RUNNER_LAST_URL` in main.conf) as default.
- Download: newest release of actions/runner for x64 or arm64, checked against
  the SHA-256 GitHub publishes (asset `digest`, else the SHA comment in the release notes).
- Runs as system user `github-runner` (the runner refuses root). It joins the
  docker group when Docker is installed; the add screen warns that this is
  root-equivalent for anyone who can push workflows.
- Registration: `config.sh --unattended --replace`, the token passed through
  the environment (`ACTIONS_RUNNER_INPUT_TOKEN`) so it stays out of the process list;
  then `svc.sh install github-runner` and `svc.sh start` (systemd, starts on boot).
- Remove: an optional removal token unregisters it from GitHub; without one the
  runner is removed locally and the user is told to delete it on GitHub.
- A failed add leaves nothing behind (folder and service removed).

## Approaches considered
1. Paste the config line or a token (chosen): one box, matches GitHub's page.
2. Three separate boxes (name, URL, token): more typing.

## Tests (tests/runner.sh on a VM)
Parsing input, validation, real download and checksum, a failed registration
with a fake token cleans up, a full add/remove with a stub config.sh inside
the real release (service installed, enabled, token passed by environment as
github-runner, removed again).
