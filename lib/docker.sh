# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Docker and Compose apps (/opt/apps/NAME/compose.yml)
# ---------------------------------------------------------------------------
docker_complete() { have docker && have dockerd && docker compose version >/dev/null 2>&1; }
do_install_docker() {
  local codename arch; codename=$(os_value VERSION_CODENAME); arch=$(dpkg --print-architecture)
  # The client alone is not enough: an interrupted install can leave only that
  if ! docker_complete; then need_space 1024 "Docker" || return 1; fi
  apt_install ca-certificates curl jq || return 1
  if ! docker_complete; then
    if curl -fsI "https://download.docker.com/linux/ubuntu/dists/$codename/Release" >/dev/null; then
      install -d -m 755 /etc/apt/keyrings
      curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc || return 1
      chmod 644 /etc/apt/keyrings/docker.asc
      echo "deb [arch=$arch signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $codename stable" >/etc/apt/sources.list.d/docker.list
      apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin || return 1
    else
      warn "Docker has no packages for $codename yet, using the Ubuntu packages"
      apt_install docker.io docker-compose-v2 || return 1
    fi
  fi
  install -d -m 750 "$APPS_DIR" "$TOOLS_DIR"
  systemctl enable --now docker && do_limit_docker_logs
}
# The compose files of a directory, joined with ":" as COMPOSE_FILE expects:
# COMPOSE_FILE from its .env if set; else the main file (compose.yml ...) and a
# production file (docker-compose.prod.yml ...) on top, or either one alone;
# then the override this tool writes, unless "base" is given.
compose_files() { # directory [base]
  local d=$1 f b="" p="" o="" l
  l=$(sed -n 's/^[[:space:]]*COMPOSE_FILE=//p' "$d/.env" 2>/dev/null | tail -n 1 | tr -d "\"'\r")
  if [[ -n $l ]]; then
    [[ ${2:-} != base && -f $d/compose.override.yml && :$l: != *:compose.override.yml:* ]] && l+=:compose.override.yml
    printf '%s' "$l"; return 0
  fi
  for f in compose.yml compose.yaml docker-compose.yml docker-compose.yaml; do [[ -f $d/$f ]] && { b=$f; break; }; done
  for f in {compose,docker-compose}{.,-}{prod,production}.{yml,yaml}; do [[ -f $d/$f ]] && { p=$f; break; }; done
  [[ -n $b || -n $p ]] || return 1
  if [[ ${2:-} != base ]]; then
    for f in {compose,docker-compose}.override.{yml,yaml}; do [[ -f $d/$f ]] && { o=$f; break; }; done
  fi
  l=""; for f in "$b" "$p" "$o"; do [[ -n $f ]] && l+=${l:+:}$f; done
  printf '%s' "$l"
}
compose_file() { local l; l=$(compose_files "$1" base) || return 1; printf '%s/%s' "$1" "${l%%:*}"; }   # the main one
dc()      { ( cd "$APPS_DIR/$1" && shift && COMPOSE_FILE=$(compose_files "$PWD") docker compose -p "$(basename "$PWD")" "$@" ); }
dc_tool() { ( cd "$TOOLS_DIR/$1" && shift && docker compose -p "sm-$(basename "$PWD")" "$@" ); }
list_apps() { local d; for d in "$APPS_DIR"/*/; do [[ -d $d ]] && compose_file "${d%/}" >/dev/null && basename "$d"; done; }
app_exists() { valid_app "$1" && compose_file "$APPS_DIR/$1" >/dev/null; }
project_state() { # compose project -> "running 2/2"
  local s run all
  s=$(docker ps -a --filter "label=com.docker.compose.project=$1" --format '{{.State}}' 2>/dev/null)
  [[ -z $s ]] && { echo "not created"; return; }
  all=$(wc -l <<<"$s"); run=$(grep -c '^running$' <<<"$s")
  if (( run == all )); then echo "running $run/$all"; elif (( run == 0 )); then echo "stopped"; else echo "PARTIAL $run/$all"; fi
}
app_list() {
  local a; printf '%-24s %s\n' APP STATUS
  for a in $(list_apps); do printf '%-24s %s\n' "$a" "$(project_state "$a")"; done
}
# Waits until containers settle; fails on crash loops and failed health checks.
app_links() { # compose project -> the Cloudflare Tunnel URLs of its containers, on one line
  local c; c=$(docker ps -a --filter "label=com.docker.compose.project=$1" --format '{{.Names}}' 2>/dev/null); [[ -n $c ]] || return 0
  cf_container_links | awk -F'\t' -v c="$c" 'BEGIN { n = split(c, a, "\n"); for (i = 1; i <= n; i++) w[a[i]] = 1 } $1 in w { print $2 }' |
    tr ' ' '\n' | awk 'NF && !s[$0]++' | paste -sd' '
}
app_wait_healthy() { # compose project
  local i s=""
  for (( i = 0; i < 45; i++ )); do
    sleep 2
    s=$(docker ps -a --filter "label=com.docker.compose.project=$1" --format '{{.State}} {{.Status}}')
    [[ -n $s ]] || return 1
    grep -q 'health: starting' <<<"$s" && continue
    (( i >= 3 )) && break
  done
  if grep -qE '^restarting|^dead|\(unhealthy\)|health: starting|Exited \(([1-9]|[1-9][0-9]+)\)' <<<"$s"; then return 1; fi
}
app_action() { # action app [tail]
  local a=$2 rc=0
  case $1 in status|logs|start|stop|restart|deploy|redeploy) ;; *) err "Unknown action: $1"; return 2 ;; esac
  app_exists "$a" || { err "Unknown app: $a"; return 2; }
  case $1 in
    status) echo "$a: $(project_state "$a")"; dc "$a" ps -a ;;
    logs) dc "$a" logs --no-color --tail "${3:-200}" 2>&1 | tr -d '\000-\010\013-\037' ;;
    *)
      exec 8>"/run/lock/server-manager-app-$a.lock"
      flock -w 300 8 || { err "Another action on $a is still running"; return 1; }
      case $1 in
        start)   dc "$a" up -d 8>&- && app_wait_healthy "$a" ;;
        stop)    dc "$a" stop 8>&- ;;
        restart) dc "$a" up -d 8>&- && dc "$a" restart 8>&- && app_wait_healthy "$a" ;;
        deploy|redeploy) dc "$a" pull --ignore-buildable 8>&- && dc "$a" up -d --build --remove-orphans 8>&- && app_wait_healthy "$a" ;;
      esac; rc=$?
      exec 8>&-
      log "app $1 $a: exit $rc"
      dc "$a" ps -a
      (( rc == 0 )) || err "$1 of $a did not finish cleanly. Check the logs of this app."
      return $rc ;;
  esac
}
check_app_config() { # app ; also warns about public ports and missing restart policies
  local cfg; cfg=$(dc "$1" config --format json) || return 1
  compose_warnings <<<"$cfg"
}
compose_warnings() { # resolved configuration as JSON on stdin
  local cfg p; cfg=$(cat); [[ -n $cfg ]] || return 1
  p=$(jq -r '.services[].ports[]? | select((.host_ip // "0.0.0.0") | test("^(127\\.|::1)") | not) | .published // "random"' <<<"$cfg" | paste -sd' ')
  [[ -z $p ]] || warn "These ports are open to the internet and bypass UFW: $p. Use \"127.0.0.1:PORT:PORT\" and an Nginx site instead."
  p=$(jq -r '.services | to_entries[] | select(.value.restart == null and .value.deploy.restart_policy == null) | .key' <<<"$cfg" | paste -sd' ')
  [[ -z $p ]] || warn "These services stay off after a reboot: $p. Add \"restart: unless-stopped\" to them."
  return 0
}
do_create_app() { # name image container_port host_port
  local d="$APPS_DIR/$1"
  install -d -m 750 "$APPS_DIR" "$d"
  ( umask 077; [[ -f $d/.env ]] || printf '# KEY=value, one per line\nAPP_PORT=%s\n' "$4" >"$d/.env" )
  cat >"$d/compose.yml" <<EOF
services:
  app:
    image: "$2"
    restart: unless-stopped
    env_file: .env
    ports:
      - "127.0.0.1:\${APP_PORT}:$3"
EOF
  chmod 640 "$d/compose.yml"; check_app_config "$1"
}
do_import_app() { # name source-file
  local d="$APPS_DIR/$1" src; src=$(dirname "$2")
  install -d -m 750 "$APPS_DIR" "$d"
  install -m 640 "$2" "$d/compose.yml"
  if [[ -f $src/.env ]]; then install -m 600 "$src/.env" "$d/.env"; else install -m 600 /dev/null "$d/.env"; fi
  check_app_config "$1"
}
edit_app_file() { # app file ; restores the old content when compose rejects it
  local f="$APPS_DIR/$1/$2" bak; [[ -f $f ]] || install -m 600 /dev/null "$f"
  bak=$(mktemp) || return 1; cp -p "$f" "$bak"; edit_file "$f"
  if cmp -s "$f" "$bak"; then rm -f "${bak:?}"; return 0; fi
  if run_screen "Check configuration of $1" check_app_config "$1"; then
    rm -f "${bak:?}"; log "Edited $2 of $1"
    ui_yesno "Apply" "Apply the change to $1 now?" yes && run_screen "Apply $1" app_action start "$1"
  elif ui_yesno "Invalid configuration" "Docker Compose rejected the file. Restore the previous version?" yes; then mv -f "$bak" "$f"
  else rm -f "${bak:?}"; fi
}
pick_app() { local a; for a in $(list_apps); do printf '%s\t%s\n' "$a" "$(project_state "$a")"; done | ui_pick "Apps" "Choose an app"; }
wizard_add_app() {
  local n m img cp hp f
  n=$(ui_input "Add app" "Short name (lowercase letters, digits, - and _):") || return
  valid_app "$n" || { ui_msg "Invalid" "Invalid app name."; return; }
  [[ -e $APPS_DIR/$n ]] && { ui_msg "Exists" "$n already exists."; return; }
  m=$(ui_menu "Add $n" "How should the app be created?" image "From a Docker image" import "From an existing compose file on this server") || return
  if [[ $m == image ]]; then
    img=$(ui_input "Image" "Image name with tag (ghcr.io/company/app:latest):") || return
    [[ $img =~ ^[A-Za-z0-9][A-Za-z0-9._/:@-]*$ ]] || { ui_msg "Invalid" "Invalid image name."; return; }
    cp=$(ui_input "Container port" "Port the app listens on inside the container:" 3000) || return
    hp=$(ui_input "Server port" "Port on 127.0.0.1 of this server (used by Nginx):" "$cp") || return
    valid_port "$cp" && valid_port "$hp" || { ui_msg "Invalid" "Invalid port."; return; }
    port_in_use "$hp" && { ui_msg "In use" "Port $hp is already in use. Choose another one."; return; }
    run_screen "Create $n" do_create_app "$n" "$img" "$cp" "$hp" || return
    ui_yesno "Environment" "Edit the environment variables (.env) now?" && edit_file "$APPS_DIR/$n/.env"
  else
    f=$(ui_input "Compose file" "Full path of the compose file.\nIt is copied together with the .env file next to it:") || return
    [[ -f $f ]] || { ui_msg "Not found" "$f does not exist."; return; }
    run_screen "Import $n" do_import_app "$n" "$f" || { ui_msg "Check the file" "The app was imported, but Compose reported a problem. Use 'Edit compose file' to fix it."; return; }
  fi
  ui_yesno "Start" "Start $n now?" yes && run_screen "Start $n" app_action deploy "$n"
}
menu_app() { # app ; admin view
  local a=$1 c l f
  while l=$(app_links "$a"); c=$(ui_menu "App: $a" "Status: $(project_state "$a")\nFiles: $(compose_files "$APPS_DIR/$a" | sed 's/:/ + /g')${l:+\nLink: $l}" \
      logs "Show logs" status "Show containers" start "Start" stop "Stop" restart "Restart" \
      deploy "Deploy: build and start the newest version" compose "Edit compose file" env "Edit environment (.env)" \
      dbtest "Test database connection" remove "Uninstall"); do
    case $c in
      logs|status) clear; app_action "$c" "$a" 2>&1 | ui_text "$a: $c" ;;
      stop) ui_yesno "Stop" "Stop $a?" && run_screen "Stop $a" app_action stop "$a" ;;
      start|restart|deploy) run_screen "${c^} $a" app_action "$c" "$a" ;;
      compose) f=$(compose_files "$APPS_DIR/$a" base | tr ':' '\n' | sed 's/$/\tcompose file/' | ui_pick "Compose files" "Edit which file?") && edit_app_file "$a" "$f" ;;
      env) edit_app_file "$a" .env ;;
      dbtest) wizard_dbtest "$a" ;;
      remove) wizard_uninstall app "$a" && return ;;
    esac
  done
}
docker_login() {
  local r u p
  r=$(ui_input "Registry" "Registry address:" "ghcr.io") && u=$(ui_input "Registry" "Username:") && p=$(ui_password "Registry" "Access token or password:") || return
  [[ $r =~ ^[A-Za-z0-9.:/-]+$ ]] || { ui_msg "Invalid" "Invalid registry."; return; }
  if r=$(printf '%s' "$p" | docker login "$r" -u "$u" --password-stdin 2>&1); then ui_msg "Registry" "Login saved. Deploy users can now deploy private images."; else ui_msg "Login failed" "$r"; fi
}
need_docker() {
  have docker && docker info >/dev/null 2>&1 && return 0
  ui_yesno "Docker" "Docker is not running or not installed. Set it up now?" yes && run_screen "Install Docker" do_install_docker
}
menu_apps() { # the apps themselves
  local c a
  need_docker || return
  while c=$(ui_menu "App Management" "Apps in $APPS_DIR: $(list_apps | wc -l).  Apps of deploy users live here too." \
      apps "Manage an app: start, stop, logs, deploy, settings" add "Add an app (from an image or a compose file)" \
      scan "Find compose files elsewhere on this server (start, stop)" updates "New versions of the images in use"); do
    case $c in
      apps) a=$(pick_app) && menu_app "$a" ;;
      add) wizard_add_app ;;
      scan) menu_projects ;;
      updates) menu_image_updates ;;
    esac
  done
}
menu_docker() { # the engine below the apps
  local c
  need_docker || return
  while c=$(ui_menu "Docker Management" "$(docker ps -q 2>/dev/null | wc -l) containers running. Docker $(docker version -f '{{.Server.Version}}' 2>/dev/null)" \
      ps "Show all containers" ports "Show published ports" lazy "Full-screen Docker viewer (lazydocker)" \
      login "Log in to a private registry" upgrade "Install or update Docker" \
      backup "Backup & restore: volumes and app files (Docker only)" gdrive "Google Drive (rclone) for backups"); do
    case $c in
      lazy) open_lazydocker ;;
      backup) menu_backup docker ;;
      gdrive) need_backup_setup && menu_gdrive ;;
      login) docker_login ;;
      ps) docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}' | ui_text "Containers" ;;
      ports) { echo "ADDRESS PORT PROTO CONTAINER"; docker_ports; } | column -t | ui_text "Published ports (0.0.0.0 and [::] are public)" ;;
      upgrade) run_screen "Install or update Docker" sh -c "apt-get update -qq; apt-get install -y --only-upgrade docker-ce docker-ce-cli containerd.io docker-compose-plugin docker-buildx-plugin || apt-get install -y --only-upgrade docker.io docker-compose-v2" ;;
    esac
  done
}
