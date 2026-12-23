# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Web Apps: one standard for every web app in /opt/apps/NAME
#
# The code comes from the app's repository, usually copied in by a GitHub
# Actions workflow on this server's runner ("server-manager app deploy NAME
# DIR"). This tool owns .env, compose.override.yml, the database connection
# and the website. The standard is in webapp_standard_text.
# ---------------------------------------------------------------------------
readonly WAITING_MARK=".sm-waiting"     # a new app that has had no deploy yet

waiting_app() { valid_app "$1" && [[ -f $APPS_DIR/$1/$WAITING_MARK ]]; }

# --- Deploy from a source folder ---------------------------------------------
# Deploy users may start, stop and deploy, but not bring their own files: a compose
# file can mount / and so give root. The runner is in the docker group (root
# already), and may copy from its own work folders only.
deploy_source_ok() { # dir
  local s
  [[ $ROLE != deploy ]] && return 0
  [[ ${SUDO_USER:-} == "$RUNNER_USER" ]] || return 1
  s=$(readlink -f -- "$1") || return 1
  [[ -d $s && $s =~ ^"$RUNNER_DIR"/[^/]+/_work/. ]]
}
# Bind-mount sources inside the folder, relative to it: their data must survive a copy
bind_paths() { # directory ; resolved with the files found there
  local d=$1 l; l=$(compose_files "$d" base 2>/dev/null) || return 0
  ( cd "$d" && COMPOSE_FILE=$l docker compose -p keep config --format json 2>/dev/null ) |
    jq -r '.services[]?.volumes[]? | select(.type == "bind") | .source' 2>/dev/null |
    while IFS= read -r p; do [[ $p == "$d"/* ]] && printf '%s\n' "${p#"$d"/}"; done
}
webapp_keep_paths() { # app [source]
  { printf '%s\n' '.env*' compose.override.yml .git "$WAITING_MARK"
    bind_paths "$APPS_DIR/$1"; [[ -n ${2:-} ]] && bind_paths "$(readlink -f -- "$2")"; } | awk 'NF && !s[$0]++'
}
do_app_sync() { # app source
  local a=$1 d=$APPS_DIR/$1 src p ex=()
  src=$(readlink -f -- "$2") && [[ -d $src ]] || { err "$2 is not a folder"; return 1; }
  [[ $src != "$d" ]] || { err "The source is the app folder itself"; return 1; }
  compose_file "$src" >/dev/null || { err "$src has no compose file (docker-compose.yml). Nothing was copied."; return 1; }
  have rsync || apt_install rsync || return 1
  while IFS= read -r p; do ex+=("--exclude=/$p"); done < <(webapp_keep_paths "$a" "$src")
  install -d -m 750 "$APPS_DIR" "$d" || return 1
  info "Copying $src to $d"
  rsync -a --delete --chown=root:root --chmod=o-rwx "${ex[@]}" "$src/" "$d/" || { err "Copying the code failed"; return 1; }
  chmod 750 "$d"; log "Copied the code of $a from $src"
}
do_app_deploy() { # app [source] ; copies the code first when a source is given
  local a=$1 d=$APPS_DIR/$1 pg=no rc
  exec 7>"/run/lock/server-manager-deploy-$a.lock"
  flock -w 600 7 || { err "Another deploy of $a is still running"; return 1; }
  if [[ -n ${2:-} ]]; then do_app_sync "$a" "$2" 7>&- || { exec 7>&-; return 1; }; fi
  app_exists "$a" || { exec 7>&-; err "$a has no compose file yet. Deploy it with its source folder."; return 1; }
  if waiting_app "$a"; then
    grep -qsx 'PG_CONNECT=yes' "$d/$WAITING_MARK" && pg=yes
    rm -f "${d:?}/$WAITING_MARK"
    if [[ $pg == yes ]]; then
      { pg_join "$a" && OVERRIDE_PG=yes write_override "$d"; } 7>&- || warn "$a could not be connected to the database. Use Database > Connect."
    fi
  fi
  app_action deploy "$a" 7>&-; rc=$?
  exec 7>&-; return "$rc"
}
# The runner may call "sudo server-manager app deploy" without a password
runner_deploy_access() {
  id "$RUNNER_USER" >/dev/null 2>&1 || { err "There is no runner on this server yet"; return 1; }
  ensure_deploy_sudoers && usermod -aG "$DEPLOY_GROUP" "$RUNNER_USER" || return 1
  log "$RUNNER_USER may deploy apps"; ok "Workflows on this server may now run: sudo server-manager app deploy NAME \"\$GITHUB_WORKSPACE\""
}

# --- The standard ---------------------------------------------------------------
app_cfg() { dc "$1" config --format json 2>/dev/null; }    # resolved, with the override
app_ports() { app_cfg "$1" | jq -r '.services[].ports[]?.published // empty' 2>/dev/null | sort -un; }
app_env() { # app key ; the last value in .env, without quotes or CR
  sed -n "s/^[[:space:]]*$2=//p" "$APPS_DIR/$1/.env" 2>/dev/null | tail -n 1 | tr -d '\r' | sed -E "s/^\"(.*)\"\$/\1/; s/^'(.*)'\$/\1/"
}
url_host() { sed -E 's#^[A-Za-z0-9+.-]+://([^@/]*@)?(\[[^]]*\]|[^:/?]+).*#\2#' <<<"$1"; }
app_shared() { # app ; is one of its ports a website somewhere?
  local p cf; cf=$(cf_port_links 2>/dev/null | cut -f1)
  for p in $(app_ports "$1"); do
    [[ -n $(sites_for_port "$p") ]] && return 0
    match -x "$p" <<<"$cf" && return 0
    have tailscale && ts_is_shared "$p" 2>/dev/null && return 0
  done; return 1
}
# One line per rule: STATE<TAB>RULE<TAB>TEXT; STATE is OK, FIX (this tool can fix it)
# or NOTE (only the app's repository can fix it)
std_line() { printf '%s\t%s\t%s\n' "$1" "$2" "$3"; }
std_check() { # app
  local a=$1 d=$APPS_DIR/$1 cfg v p u h
  if ! cfg=$(app_cfg "$a") || [[ -z $cfg ]]; then std_line NOTE compose "Docker Compose rejects the files. Open Edit compose file to see why."; return 0; fi
  std_line OK compose "The compose files are valid"
  v=$(jq -r '.services[] | .ports[]? | select((.host_ip // "0.0.0.0") | test("^(127\\.|::1)") | not) | "127.0.0.1:\(.published // .target):\(.target)"' <<<"$cfg" | paste -sd' ')
  p=$(app_ports "$a" | paste -sd' ')
  if [[ -n $v ]]; then std_line NOTE port "Open to the internet, past the firewall. In the repository write: $v"
  elif [[ -z $p ]]; then std_line NOTE port "Publishes no port. A website needs \"127.0.0.1:\${APP_PORT}:PORT\" in the compose file."
  else std_line OK port "Only on this server: $p"; fi
  v=$(app_env "$a" APP_PORT)
  if [[ -n $v && " $p " == *" $v "* ]]; then std_line OK appport "APP_PORT=$v"
  elif [[ -n $v ]]; then std_line NOTE appport "APP_PORT=$v in .env, but the app publishes ${p:-nothing}. Use \${APP_PORT} in the compose file."
  else std_line NOTE appport "Set APP_PORT in .env and use \"127.0.0.1:\${APP_PORT}:PORT\" in the compose file."; fi
  v=$(jq -r '.services | to_entries[] | select(.value.restart == null and .value.deploy.restart_policy == null) | .key' <<<"$cfg" | paste -sd' ')
  if [[ -n $v ]]; then std_line FIX restart "Stays off after a reboot: $v. Fix: add restart: unless-stopped"; else std_line OK restart "Starts again after a reboot"; fi
  v=""
  for u in $(jq -r '.services | to_entries[] | select((.value.ports // []) | length > 0) | select(.value.healthcheck == null or .value.healthcheck.disable == true) | .key' <<<"$cfg"); do
    h=$(docker ps -q --filter "label=com.docker.compose.project=$a" --filter "label=com.docker.compose.service=$u" | head -n 1)
    [[ -n $h && $(docker inspect -f '{{if .State.Health}}yes{{end}}' "$h" 2>/dev/null) == yes ]] || v+=${v:+ }$u
  done
  if [[ -n $v ]]; then std_line NOTE health "No health check: $v. In the repository add e.g. healthcheck: test: [\"CMD\", \"wget\", \"-qO-\", \"http://127.0.0.1:PORT/\"]"
  else std_line OK health "Health checks are set"; fi
  if [[ -f $d/.env && $(stat -c '%a %U' "$d/.env") == "600 root" ]]; then std_line OK env ".env is private"
  else std_line FIX env ".env is missing or readable by others. Fix: create it with mode 600"; fi
  u=$(app_env "$a" DATABASE_URL); h=$(url_host "$u")
  if [[ -z $u ]]; then std_line OK database "No DATABASE_URL in .env"
  elif [[ $u != postgres*://* ]]; then std_line OK database "Not PostgreSQL"
  elif v=$(jq -r '.networks // {} | to_entries[] | (.value.name // .key) | select(test("sm-postgres"))' <<<"$cfg" | head -n 1) && [[ -n $v ]]; then
    std_line NOTE database "The repository joins the database network $v itself. Remove that network from its compose file, then use Connect and host postgres."
  elif [[ $h == postgres || $h == "$PG_BOX" ]]; then
    if pg_app_connected "$a"; then std_line OK database "Connected to PostgreSQL of this server"
    elif pg_installed; then std_line FIX database "DATABASE_URL uses $h, but the app is not connected. Fix: connect it"
    else std_line NOTE database "DATABASE_URL uses $h, but PostgreSQL is not installed on this server"; fi
  else std_line OK database "External database at $h"; fi
  if [[ -n $(runner_list 2>/dev/null) ]]; then std_line OK deploy "A GitHub Actions runner is installed"
  else std_line NOTE deploy "No GitHub Actions runner yet. Add one, then use the workflow file of this app."; fi
  if app_shared "$a"; then std_line OK website "Shared as a website"; else std_line NOTE website "Not shared yet. Use Share as a website."; fi
}
std_problems() { std_check "$1" | grep -cv '^OK'; }
do_std_fix() { # app ; applies every FIX, then starts the app once
  local a=$1 d=$APPS_DIR/$1 r pg=""; r=$(std_check "$a" | awk -F'\t' '$1 == "FIX" { print $2 }')
  [[ -n $r ]] || { info "Nothing to fix"; return 0; }
  if match -x env <<<"$r"; then ( umask 077; touch "$d/.env" ) && chown root:root "$d/.env" && chmod 600 "$d/.env" || return 1; info "Fixed .env"; fi
  if match -x restart <<<"$r"; then install -d -m 700 "$LIMITS_DIR" && touch "$LIMITS_DIR/$a.restart" || return 1; fi
  if match -x database <<<"$r"; then pg_join "$a" || return 1; pg=yes; fi
  if match -x restart <<<"$r" || [[ $pg == yes ]]; then
    OVERRIDE_PG=${pg:-} write_override "$d" || { rm -f "$LIMITS_DIR/$a.restart"; return 1; }
  fi
  log "Fixed the standard of $a: $(paste -sd' ' <<<"$r")"
  app_action start "$a"
}

# --- New apps that GitHub Actions deploys -----------------------------------------
list_web_apps() { { list_apps; local d; for d in "$APPS_DIR"/*/; do [[ -f $d$WAITING_MARK ]] && basename "$d"; done; } | sort -u; }
do_webapp_new() { # app port [yes = create a database and user named like the app]
  local a=$1 p=$2 d=$APPS_DIR/$1 pw
  valid_app "$a" || { err "Invalid app name"; return 2; }
  [[ -e $d ]] && { err "$a already exists"; return 1; }
  valid_port "$p" || { err "Invalid port"; return 2; }
  port_in_use "$p" && { err "Port $p is already in use"; return 1; }
  if [[ ${3:-} == yes ]]; then pg_ready || { err "PostgreSQL is not running"; return 1; }; fi
  install -d -m 750 "$APPS_DIR" "$d" || return 1
  ( umask 077; printf '# Settings of %s, kept on every deploy. KEY=value, one per line\nAPP_PORT=%s\n' "$a" "$p" >"$d/.env"; : >"$d/$WAITING_MARK" )
  if [[ ${3:-} == yes ]]; then
    pw=$(random_password)
    do_pg_create "$a" "$a" "$pw" || { rm -rf "${d:?}"; return 1; }
    printf 'DATABASE_URL=postgres://%s:%s@postgres:5432/%s\n' "$a" "$pw" "$a" >>"$d/.env"
    echo PG_CONNECT=yes >"$d/$WAITING_MARK"
    info "Created database and user $a. DATABASE_URL is in .env."
  fi
  log "New web app $a on port $p, waiting for its first deploy"
}
webapp_workflow() { # app ; the file for .github/workflows/deploy.yml in its repository
  cat <<EOF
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
      - run: sudo server-manager app deploy $1 "\$GITHUB_WORKSPACE"
EOF
}

# --- Adopt: a compose project from elsewhere becomes a web app ----------------------
# The project name stays, so its volumes and networks stay too. Only the folder moves.
adopt_check() { # name file
  local n=$1 f d s; f=$(readlink -m -- "$2"); d=$(dirname "$f")
  valid_app "$n" || { err "'$n' cannot be an app name (a-z, 0-9, - and _)"; return 1; }
  [[ -f $f ]] || { err "$f does not exist"; return 1; }
  [[ -e $APPS_DIR/$n ]] && { err "$APPS_DIR/$n exists already"; return 1; }
  [[ $d == "$APPS_DIR"/* || $d == "$TOOLS_DIR"/* || $d == "$PG_DIR" ]] && { err "This project belongs to server-manager already"; return 1; }
  for s in / /root /home "${SCAN_DIRS[@]}"; do [[ $d == "$s" ]] && { err "$f is not in a folder of its own. Move it into one first."; return 1; }; done
  [[ $d =~ ^/home/[^/]+$ ]] && { err "$f is in a home folder. Move it into a folder of its own first."; return 1; }
  [[ $(compose_file "$d") == "$f" ]] || { err "Rename $(basename "$f") to docker-compose.yml first, so that it is the main file of the folder."; return 1; }
}
do_adopt() { # name file
  local n=$1 src dst=$APPS_DIR/$1
  adopt_check "$n" "$2" || return 1
  src=$(dirname "$(readlink -m -- "$2")")
  info "Stopping $n"; dc_name "$n" stop >/dev/null 2>&1
  install -d -m 750 "$APPS_DIR" && mv -- "$src" "$dst" || { err "Cannot move $src"; ( cd "$src" && docker compose -p "$n" up -d ); return 1; }
  chmod o-rwx "$dst"
  log "Adopted $n from $src"
  if app_action deploy "$n"; then ok "$n is a web app now: $dst"; return 0; fi
  err "$n did not start from $dst. Moving it back to $src"
  dc "$n" stop >/dev/null 2>&1
  mv -- "$dst" "$src" && ( cd "$src" && docker compose -p "$n" up -d ) || err "Check $src and start the project by hand"
  return 1
}
