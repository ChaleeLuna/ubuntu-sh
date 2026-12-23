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
bind_paths() { # directory ; resolved with the files found there. Fails if they do not resolve.
  local d=$1 l cfg; l=$(compose_files "$d" base 2>/dev/null) || return 0
  cfg=$( cd "$d" && COMPOSE_FILE=$l docker compose -p keep config --format json 2>/dev/null ) || return 1
  jq -r '.services[]?.volumes[]? | select(.type == "bind") | .source' <<<"$cfg" 2>/dev/null |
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
  # Without the resolved files the data folders are unknown, and --delete could remove them
  bind_paths "$d" >/dev/null || { err "The compose files of $a do not resolve (docker compose config fails), so its data folders are unknown. Fix them first. Nothing was copied."; return 1; }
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

# --- Menus ------------------------------------------------------------------------
app_links_all() { # app -> every address its ports are reachable at, on one line
  local p s f out=()
  for p in $(app_ports "$1"); do
    for s in $(sites_for_port "$p"); do
      f="$SITES_DIR/$s.conf"
      if [[ $(conf_get "$f" SSL) == yes || $(conf_get "$f" TUNNEL) == yes ]]; then out+=("https://$s"); else out+=("http://$s"); fi
    done
    if have tailscale && ts_is_shared "$p" 2>/dev/null; then out+=("$(ts_url "$p")"); fi
  done
  # shellcheck disable=SC2207
  out+=($(app_links "$1"))
  (( ${#out[@]} )) || return 0
  printf '%s\n' "${out[@]}" | awk 'NF && !s[$0]++' | paste -sd' '
}
webapp_standard_text() {
  cat <<EOF
The web app standard

Every web app is the folder $APPS_DIR/NAME. Its compose project is also NAME.

1. Files
   docker-compose.yml        the main file, from the app's repository
   docker-compose.prod.yml   optional, applied on top automatically
   .env                      settings and secrets, mode 600, kept on every deploy
   compose.override.yml      written by server-manager (memory, database, restart)

2. Port: each web service publishes only on this server:
     ports: ["127.0.0.1:\${APP_PORT}:3000"]
   with APP_PORT=3000 (or another free port) in .env. Never 0.0.0.0.

3. Restart: every service has  restart: unless-stopped

4. Health: the web service has a healthcheck, for example
     healthcheck:
       test: ["CMD", "wget", "-qO-", "http://127.0.0.1:3000/"]

5. Database: connect the app to PostgreSQL of this server with server-manager,
   and use host  postgres  in .env:
     DATABASE_URL=postgres://USER:PASSWORD@postgres:5432/DB
   The repository's compose files declare no database network of their own.

6. Deploy: GitHub Actions on this server's runner copies the code and builds it:
     sudo server-manager app deploy NAME "\$GITHUB_WORKSPACE"
   .env, compose.override.yml and the folders of bind mounts stay as they are.

7. Website: share 127.0.0.1:APP_PORT with Nginx, Cloudflare Tunnel or Tailscale
   from the app's page.

Check standard on the app's page tests these rules and fixes what it can.
EOF
}
pick_app_port() { # app
  local p; p=$(app_ports "$1")
  [[ -n $p ]] || { ui_msg "No port" "$1 publishes no port on this server, so it cannot be a website yet.\n\nIn the repository write  ports: [\"127.0.0.1:\${APP_PORT}:PORT\"]  and set APP_PORT in .env."; return 1; }
  if [[ $(wc -l <<<"$p") == 1 ]]; then printf '%s' "$p"; else sed 's/$/\tport on 127.0.0.1/' <<<"$p" | ui_pick "Port" "Which port of $1?"; fi
}
menu_app_website() { # app
  local a=$1 c p
  p=$(pick_app_port "$a") || return
  while c=$(ui_menu "Website: $a" "Port 127.0.0.1:$p\nNow: $(app_links_all "$a" | sed 's/^$/not shared yet/')" \
      nginx "Public website with your domain and SSL (Nginx)" cloudflare "Public through Cloudflare Tunnel, no open ports" \
      tailscale "Private, only your own devices (Tailscale)"); do
    case $c in
      nginx) need_nginx && wizard_add_site "127.0.0.1:$p" ;;
      cloudflare) wizard_cf_add "$p" ;;
      tailscale) need_tailscale && wizard_ts_share "$p" ;;
    esac
  done
}
menu_app_database() { # app
  local a=$1 c items=() d u pw
  if waiting_app "$a"; then
    [[ -n $(app_env "$a" DATABASE_URL) ]] && { ui_msg "Database" "$a has a DATABASE_URL in .env already. It is connected on the first deploy."; return; }
    pg_ready || { ui_msg "Database" "PostgreSQL is not running. Install it in Database Management first."; return; }
    ui_yesno "Database" "Create database and user $a now? It is connected on the first deploy." yes || return
    pw=$(random_password)
    run_screen "Create database $a" do_pg_create "$a" "$a" "$pw" || return
    printf 'DATABASE_URL=postgres://%s:%s@postgres:5432/%s\n' "$a" "$pw" "$a" >>"$APPS_DIR/$a/.env"; echo PG_CONNECT=yes >"$APPS_DIR/$a/$WAITING_MARK"
    ui_msg "Database" "DATABASE_URL is in .env of $a."; return
  fi
  while items=(); if pg_app_connected "$a"; then items+=(disconnect "Disconnect from PostgreSQL"); else items+=(connect "Connect to PostgreSQL of this server" create "Create a database and user, write DATABASE_URL, connect"); fi
      c=$(ui_menu "Database: $a" "$(pg_app_connected "$a" && echo "Connected: host postgres, port 5432" || echo "Not connected")" "${items[@]}" test "Test the connection"); do
    case $c in
      connect) pg_ready || { ui_msg "Database" "PostgreSQL is not running."; continue; }; run_screen "Connect $a" do_pg_connect_app "$a" ;;
      disconnect) ui_yesno "Disconnect" "Disconnect $a from PostgreSQL?" && run_screen "Disconnect $a" do_pg_disconnect_app "$a" ;;
      create)
        pg_ready || { ui_msg "Database" "PostgreSQL is not running."; continue; }
        d=$(ui_input "Database" "Name of the new database and user:" "${a//-/_}") || continue
        [[ $d =~ ^[a-z_][a-z0-9_]{0,30}$ ]] || { ui_msg "Invalid" "Use a-z, 0-9 and _ only."; continue; }
        u=$d; pw=$(random_password)
        run_screen "Create database $d" do_pg_create "$d" "$u" "$pw" || continue
        if [[ -n $(app_env "$a" DATABASE_URL) ]] && ! ui_yesno "DATABASE_URL" "$a has a DATABASE_URL already. Replace it?"; then pg_show_login "$d" "$u" "$pw"; continue; fi
        sed -i '/^[[:space:]]*DATABASE_URL=/d' "$APPS_DIR/$a/.env"
        ( umask 077; printf 'DATABASE_URL=postgres://%s:%s@postgres:5432/%s\n' "$u" "$pw" "$d" >>"$APPS_DIR/$a/.env" )
        run_screen "Connect $a" do_pg_connect_app "$a" ;;
      test) wizard_dbtest "$a" ;;
    esac
  done
}
menu_app_github() { # app
  local a=$1 t
  t="Put this file in the repository of $a as  .github/workflows/deploy.yml\nEvery push to main then deploys it on this server.\n"
  [[ -n $(runner_list 2>/dev/null) ]] || t+="\nThere is no GitHub Actions runner on this server yet: add one in GitHub Actions Runners first.\n"
  id -nG "$RUNNER_USER" 2>/dev/null | grep -qw "$DEPLOY_GROUP" || t+="\nThe runner may not deploy yet: GitHub Actions Runners > Let workflows deploy apps.\n"
  { printf '%b\n' "$t"; webapp_workflow "$a"; } | ui_text "GitHub Actions deploy: $a"
  if ui_yesno "Save a copy" "Save the file as $APPS_DIR/$a/deploy.yml.example too?" no; then
    webapp_workflow "$a" >"$APPS_DIR/$a/deploy.yml.example" && chmod 640 "$APPS_DIR/$a/deploy.yml.example"
  fi
}
menu_std_check() { # app
  local a=$1 r
  r=$(std_check "$a")
  { awk -F'\t' '{ printf "%-5s %-9s %s\n", $1, $2, $3 }' <<<"$r"; echo; echo "FIX = server-manager can fix it.  NOTE = change it in the app's repository."; } | ui_text "Check standard: $a"
  grep -q '^FIX' <<<"$r" || return 0
  ui_yesno "Fix" "Fix these now and restart $a once?\n\n$(awk -F'\t' '$1 == "FIX" { print "- " $3 }' <<<"$r")" yes && run_screen "Fix $a" do_std_fix "$a"
}
menu_waiting_app() { # app
  local a=$1 c
  while waiting_app "$a" && c=$(ui_menu "Web App: $a" "Waiting for its first deploy.\nPort: $(app_env "$a" APP_PORT)   Folder: $APPS_DIR/$a" \
      github "GitHub Actions deploy: workflow file and runner" env "Edit environment (.env)" database "Database: create, connected on the first deploy" remove "Remove"); do
    case $c in
      github) menu_app_github "$a" ;;
      env) edit_file "$APPS_DIR/$a/.env" ;;
      database) menu_app_database "$a" ;;
      remove) ui_type_to_confirm "$APPS_DIR/$a and its .env are deleted. A database stays in PostgreSQL." "$a" && rm -rf "${APPS_DIR:?}/$a" && log "Removed waiting app $a" && return ;;
    esac
  done
}
menu_webapp() { # app ; every action for one app
  local a=$1 c l f n
  waiting_app "$a" && { menu_waiting_app "$a"; return; }
  n=$(std_problems "$a")
  while app_exists "$a" && l=$(app_links_all "$a"); c=$(ui_menu "Web App: $a" "Status: $(project_state "$a")      Standard: $([[ $n == 0 ]] && echo OK || echo "$n to check")\nFiles: $(compose_files "$APPS_DIR/$a" | sed 's/:/ + /g')\nPort: $(app_ports "$a" | sed 's/^/127.0.0.1:/' | paste -sd' ')${l:+\nLinks: $l}" \
      deploy "Deploy: build and start the newest version" logs "Show logs" status "Show containers" start "Start" stop "Stop" restart "Restart" \
      website "Share as a website (Nginx, Cloudflare, Tailscale)" database "Database: connect, test connection" check "Check standard" \
      compose "Edit compose file" env "Edit environment (.env)" github "GitHub Actions deploy: workflow file and runner" remove "Uninstall"); do
    case $c in
      logs|status) clear; app_action "$c" "$a" 2>&1 | ui_text "$a: $c" ;;
      stop) ui_yesno "Stop" "Stop $a?" && run_screen "Stop $a" app_action stop "$a" ;;
      start|restart) run_screen "${c^} $a" app_action "$c" "$a" ;;
      deploy) run_screen "Deploy $a" do_app_deploy "$a" ;;
      website) menu_app_website "$a"; n=$(std_problems "$a") ;;
      database) menu_app_database "$a"; n=$(std_problems "$a") ;;
      check) menu_std_check "$a"; n=$(std_problems "$a") ;;
      compose) f=$(compose_files "$APPS_DIR/$a" base | tr ':' '\n' | sed 's/$/\tcompose file/' | ui_pick "Compose files" "Edit which file?") && edit_app_file "$a" "$f"; n=$(std_problems "$a") ;;
      env) edit_app_file "$a" .env; n=$(std_problems "$a") ;;
      github) menu_app_github "$a" ;;
      remove) wizard_uninstall app "$a" && return ;;
    esac
  done
}
menu_webapps() {
  local c a
  need_docker || return
  while c=$({ for a in $(list_web_apps); do
        if waiting_app "$a"; then printf '%s\twaiting for first deploy\n' "$a"; else printf '%s\t%-14s %s\n' "$a" "$(project_state "$a")" "$(app_links_all "$a")"; fi
      done
      printf '%s\t%s\n' "+add" "Add a web app" "+adopt" "Other compose projects on this server (adopt, start, stop)" \
        "+updates" "New versions of the images in use" "+backup" "Backup & restore: volumes and app files" \
        "+docker" "Docker engine: containers, ports, registry login, install/update" "+standard" "The web app standard (what Check standard tests)"
    } | ui_pick "Web Apps" "$(list_web_apps | wc -l) apps in $APPS_DIR. Choose an app, or an action below."); do
    case $c in
      +add) wizard_add_app ;;
      +adopt) menu_projects ;;
      +updates) menu_image_updates ;;
      +backup) menu_backup docker ;;
      +docker) menu_docker_engine ;;
      +standard) webapp_standard_text | ui_text "The web app standard" ;;
      *) menu_webapp "$c" ;;
    esac
  done
}
