# --- GitHub Actions runners ---------------------------------------------------
# Self-hosted runners in RUNNER_DIR/<name>, each a systemd service run as
# RUNNER_USER (the runner refuses root). Each setup downloads the newest release.
readonly RUNNER_DIR="/opt/action-runner"
readonly RUNNER_USER="github-runner"
readonly RUNNER_API="https://api.github.com/repos/actions/runner/releases/latest"

valid_runner_url() { [[ $1 =~ ^https://github\.com/[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)?$ ]]; }
valid_runner_token() { [[ $1 =~ ^[A-Za-z0-9_]{20,200}$ ]]; }
# Reads a bare token, or the "./config.sh --url URL --token TOKEN" line from GitHub.
# Sets RUNNER_PURL (empty for a bare token) and RUNNER_PTOKEN.
runner_parse() { # text
  local s=$1 w prev="" ws=(); RUNNER_PURL=""; RUNNER_PTOKEN=""
  s=${s//$'\r'/}; s=${s//$'\n'/ }
  read -ra ws <<<"$s"
  for w in "${ws[@]}"; do
    case $prev in --url) RUNNER_PURL=$w ;; --token) RUNNER_PTOKEN=$w ;; esac
    prev=$w
  done
  [[ $s == *--token* ]] || { s=${s#"${s%%[![:space:]]*}"}; RUNNER_PTOKEN=${s%"${s##*[![:space:]]}"}; }
  valid_runner_token "$RUNNER_PTOKEN" || return 1
  [[ -z $RUNNER_PURL ]] || valid_runner_url "$RUNNER_PURL"
}
runner_asset_name() { # release-json
  local a; a=$(arch_name x64 arm64) || return 1
  jq -r --arg r "^actions-runner-linux-$a-[0-9.]+\\.tar\\.gz$" '.assets[] | select(.name | test($r)) | .name' <<<"$1" | head -n 1
}
# The SHA-256 GitHub publishes: the asset digest, else the comment in the release notes.
runner_sha() { # release-json asset-name
  local s a
  s=$(jq -r --arg n "$2" '.assets[] | select(.name == $n) | .digest // empty' <<<"$1" | sed -n 's/^sha256://p')
  if [[ -z $s ]]; then
    a=${2#actions-runner-}; a=${a%-*}
    s=$(jq -r .body <<<"$1" | sed -n "s/.*<!-- BEGIN SHA $a -->\([0-9a-f]\{64\}\)<!-- END SHA $a -->.*/\1/p" | head -n 1)
  fi
  [[ $s =~ ^[0-9a-f]{64}$ ]] && echo "$s"
  return 0
}
# Downloads and unpacks the newest runner into DIR; prints its version.
runner_fetch() { # dir
  local rel name sha url f
  rel=$(curl -fsSL -m 30 -H 'Accept: application/vnd.github+json' "$RUNNER_API") || { err "GitHub cannot be reached"; return 1; }
  name=$(runner_asset_name "$rel"); [[ -n $name ]] || { err "No runner for this processor ($(dpkg --print-architecture))"; return 1; }
  sha=$(runner_sha "$rel" "$name"); [[ -n $sha ]] || { err "GitHub published no checksum for $name"; return 1; }
  url=$(jq -r --arg n "$name" '.assets[] | select(.name == $n) | .browser_download_url' <<<"$rel")
  f=$(mktemp) || return 1
  info "Downloading $name" >&2
  if ! curl -fsSL -m 600 -o "$f" "$url"; then rm -f "$f"; err "Download failed"; return 1; fi
  if ! echo "$sha  $f" | sha256sum -c --status; then rm -f "$f"; err "Checksum does not match. Nothing was installed."; return 1; fi
  tar -xzf "$f" -C "$1" || { rm -f "$f"; err "Cannot unpack $name"; return 1; }
  rm -f "$f"
  jq -r .tag_name <<<"$rel" | sed 's/^v//'
}
runner_list() { local d; for d in "$RUNNER_DIR"/*/; do [[ -f $d/.runner ]] && basename "$d"; done; return 0; }
runner_unit() { [[ -f $RUNNER_DIR/$1/.service ]] && head -n 1 "$RUNNER_DIR/$1/.service"; }
runner_info() { # name
  local d=$RUNNER_DIR/$1 u; u=$(runner_unit "$1")
  echo "Runner:   $1"
  echo "GitHub:   $(sed '1s/^\xEF\xBB\xBF//' "$d/.runner" 2>/dev/null | jq -r '.gitHubUrl // "-"' 2>/dev/null)"   # the runner writes a BOM
  echo "Version:  $(cat "$d/.version" 2>/dev/null || echo -)"
  echo "Folder:   $d"
  echo "Service:  ${u:--} ($( [[ -n $u ]] && systemctl is-active "$u" 2>/dev/null || echo missing))"
  echo "Runs as:  $RUNNER_USER"
}
runner_user() {
  id "$RUNNER_USER" >/dev/null 2>&1 || useradd --system --create-home --home-dir "/home/$RUNNER_USER" --shell /usr/sbin/nologin "$RUNNER_USER" || return 1
  if getent group docker >/dev/null; then usermod -aG docker "$RUNNER_USER" || return 1; fi
}
# Runs config.sh as RUNNER_USER; the token goes through the environment, never the process list.
runner_config() { # dir token args...
  local d=$1 t=$2; shift 2
  ( cd "$d" && ACTIONS_RUNNER_INPUT_TOKEN=$t runuser -u "$RUNNER_USER" -- ./config.sh "$@" )
}
do_runner_add() { # name url token
  local n=$1 url=$2 tok=$3 d v
  valid_app "$n" || { err "Invalid name: use a-z, 0-9, - and _"; return 2; }
  valid_runner_url "$url" || { err "Invalid GitHub URL: https://github.com/OWNER or https://github.com/OWNER/REPO"; return 2; }
  valid_runner_token "$tok" || { err "Invalid token"; return 2; }
  d=$RUNNER_DIR/$n
  [[ -e $d ]] && { err "A runner named $n already exists"; return 1; }
  need_space 1000 "the runner" || return 1
  runner_user || { err "Cannot create user $RUNNER_USER"; return 1; }
  runner_deploy_access >/dev/null || warn "Workflows cannot run server-manager app deploy yet"
  install -d -m 755 "$RUNNER_DIR" && install -d -m 750 -o "$RUNNER_USER" -g "$RUNNER_USER" "$d" || return 1
  if ! v=$(runner_fetch "$d"); then rm -rf "$d"; return 1; fi
  echo "$v" >"$d/.version"
  chown -R "$RUNNER_USER:$RUNNER_USER" "$d"
  info "Installing what the runner needs"
  "$d/bin/installdependencies.sh" >/dev/null 2>&1 || warn "Some packages for the runner could not be installed"
  info "Registering runner $n (version $v) with $url"
  if ! runner_config "$d" "$tok" --unattended --replace --url "$url" --name "$n" --work _work; then
    rm -rf "$d"; err "GitHub refused the registration. Tokens are valid for 1 hour: copy a new one."; return 1
  fi
  if ! ( cd "$d" && ./svc.sh install "$RUNNER_USER" && ./svc.sh start ) >/dev/null; then
    ( cd "$d" && ./svc.sh uninstall ) >/dev/null 2>&1
    runner_config "$d" "$tok" remove >/dev/null 2>&1
    rm -rf "$d"; err "Cannot start the runner service"; return 1
  fi
  conf_set "$CONF_DIR/main.conf" RUNNER_LAST_URL "$url"
  log "Added GitHub runner $n for $url"
  ok "Runner $n is running. It shows on GitHub under Settings > Actions > Runners."
}
do_runner_remove() { # name [removal-token]
  local n=$1 tok=${2:-} d
  valid_app "$n" && [[ -f $RUNNER_DIR/$n/.runner || -d $RUNNER_DIR/$n ]] || { err "No runner named $n"; return 1; }
  d=$RUNNER_DIR/$n
  ( cd "$d" && ./svc.sh stop; ./svc.sh uninstall ) >/dev/null 2>&1
  if [[ -n $tok ]]; then
    runner_config "$d" "$tok" remove || warn "GitHub did not accept the removal. Delete the runner on GitHub."
  else
    warn "Delete runner $n on GitHub too: Settings > Actions > Runners."
  fi
  rm -rf "$d"
  log "Removed GitHub runner $n"
  ok "Runner $n removed from this server"
}
wizard_runner_add() {
  local n in url def
  n=$(ui_input "New runner" "Name of the runner (a-z, 0-9, - and _).\nIt is shown on GitHub and used as the folder $RUNNER_DIR/NAME.") || return
  valid_app "$n" || { ui_msg "New runner" "Invalid name."; return; }
  [[ -e $RUNNER_DIR/$n ]] && { ui_msg "New runner" "A runner named $n already exists."; return; }
  in=$(ui_password "New runner" "On GitHub: Settings > Actions > Runners > New self-hosted runner.\nPaste the line './config.sh --url ... --token ...' or only the token:") || return
  runner_parse "$in" || { ui_msg "New runner" "That is not a token or a config line from GitHub."; return; }
  url=$RUNNER_PURL
  if [[ -z $url ]]; then
    def=$(conf_get "$CONF_DIR/main.conf" RUNNER_LAST_URL "https://github.com/")
    url=$(ui_input "New runner" "Repository or organization on GitHub:\nhttps://github.com/OWNER/REPO or https://github.com/OWNER" "$def") || return
    valid_runner_url "$url" || { ui_msg "New runner" "Invalid URL."; return; }
  fi
  getent group docker >/dev/null && { ui_yesno "New runner" "The runner runs as user $RUNNER_USER in the docker group, so workflows can use Docker.\n\nThat is the same as root on this server for anyone who can push workflows to $url. Use it only with your own repositories.\n\nContinue?" yes || return; }
  run_screen "Add runner $n" do_runner_add "$n" "$url" "$RUNNER_PTOKEN"
}
menu_runner() { # name
  local n=$1 c u t
  while u=$(runner_unit "$n"); c=$(ui_menu "Runner: $n" "$(runner_info "$n")" \
      start "Start" stop "Stop" restart "Restart" logs "Recent log" remove "Remove this runner"); do
    case $c in
      start|stop|restart) [[ -n $u ]] && systemctl "$c" "$u" ;;
      logs) [[ -n $u ]] && journalctl -u "$u" -n 300 --no-pager 2>&1 | ui_text "Log: $n" ;;
      remove)
        ui_type_to_confirm "Remove runner $n and its folder $RUNNER_DIR/$n?" "$n" || continue
        t=$(ui_password "Remove runner" "To remove it from GitHub too, paste the removal token\n(GitHub: Settings > Actions > Runners > $n > Remove).\nLeave empty to remove it only from this server.") || continue
        if [[ -n $t ]]; then runner_parse "$t" || { ui_msg "Remove runner" "That is not a token."; continue; }; t=$RUNNER_PTOKEN; fi
        run_screen "Remove runner $n" do_runner_remove "$n" "$t"; return ;;
    esac
  done
}
menu_runners() {
  local c n
  while c=$(ui_menu "GitHub Actions Runners" "Runners on this server: $(runner_list | wc -l). They live in $RUNNER_DIR." \
      add "Add a runner (name and token, newest version)" runners "Manage a runner: status, start, stop, logs, remove" \
      access "Let workflows deploy apps (sudo server-manager app deploy)"); do
    case $c in
      add) wizard_runner_add ;;
      access) run_screen "Workflow access" runner_deploy_access ;;
      runners) n=$(runner_list | while read -r r; do printf '%s\t%s\n' "$r" "$(systemctl is-active "$(runner_unit "$r")" 2>/dev/null)"; done | ui_pick "Runners" "Choose a runner:") && menu_runner "$n" ;;
    esac
  done
}
