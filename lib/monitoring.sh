# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Monitoring tools
# ---------------------------------------------------------------------------
tool_port() { case $1 in uptime-kuma) echo 3001 ;; dozzle) echo 8888 ;; beszel) echo 8090 ;; adminer) echo 8081 ;; esac; }
do_install_tool() { # tool
  local d="$TOOLS_DIR/$1" port; port=$(tool_port "$1")
  if [[ ! -f $d/compose.yml ]] && port_in_use "$port"; then err "Port $port is already in use"; return 1; fi
  install -d -m 750 "$TOOLS_DIR" "$d"
  case $1 in
    uptime-kuma) cat >"$d/compose.yml" <<EOF
services:
  uptime-kuma:
    image: louislam/uptime-kuma:2
    restart: unless-stopped
    ports: ["127.0.0.1:$port:3001"]
    volumes: ["data:/app/data"]
    extra_hosts: ["host.docker.internal:host-gateway"]
volumes:
  data:
EOF
      ;;
    dozzle) cat >"$d/compose.yml" <<EOF
services:
  dozzle:
    image: amir20/dozzle:latest
    restart: unless-stopped
    ports: ["127.0.0.1:$port:8080"]
    volumes: ["/var/run/docker.sock:/var/run/docker.sock:ro"]
    environment:
      DOZZLE_NO_ANALYTICS: "true"
EOF
      ;;
    beszel) [[ -f $d/compose.yml ]] || write_beszel ;;
    adminer)
      # Reaches the database over a network of its own, like an app (see postgres.sh)
      pg_ready || { err "PostgreSQL is not running"; return 1; }
      pg_join adminer || return 1
      cat >"$d/compose.yml" <<EOF
services:
  adminer:
    image: adminer:latest
    restart: unless-stopped
    ports: ["127.0.0.1:$port:8080"]
    environment:
      ADMINER_DEFAULT_SERVER: postgres
    networks: [db]
networks:
  db:
    name: $(pg_net adminer)
    external: true
EOF
      ;;
  esac
  dc_tool "$1" pull && dc_tool "$1" up -d && app_wait_healthy "sm-$1"
}
write_beszel() { # [hub-public-key] ; the agent is added once the key is known
  local d="$TOOLS_DIR/beszel"
  cat >"$d/compose.yml" <<EOF
services:
  beszel:
    image: henrygd/beszel:latest
    restart: unless-stopped
    ports: ["127.0.0.1:$(tool_port beszel):8090"]
    volumes: ["data:/beszel_data", "socket:/beszel_socket"]
EOF
  if [[ -n ${1:-} ]]; then
    # Hub and agent talk over a shared socket file, so no extra port is opened
    ( umask 077; printf 'KEY=%s\n' "$1" >"$d/agent.env" )
    cat >>"$d/compose.yml" <<'EOF'
  beszel-agent:
    image: henrygd/beszel-agent:latest
    restart: unless-stopped
    network_mode: host
    volumes:
      - "agent:/var/lib/beszel-agent"
      - "socket:/beszel_socket"
      - "/var/run/docker.sock:/var/run/docker.sock:ro"
    env_file: agent.env
    environment:
      LISTEN: /beszel_socket/beszel.sock
volumes:
  data:
  socket:
  agent:
EOF
  else printf 'volumes:\n  data:\n  socket:\n' >>"$d/compose.yml"; fi
}
# JSON body on stdin, login token as an argument of this function only: neither
# reaches the process list.
bz_api() { # GET|POST path [token]
  local body=(); [[ $1 == POST ]] && body=(--data-binary @- -H 'Content-Type: application/json')
  curl -sS -m 15 --fail-with-body -X "$1" "${body[@]}" -K <([[ -n ${3:-} ]] && printf 'header = "Authorization: %s"\n' "$3") \
    "http://127.0.0.1:$(tool_port beszel)/api/$2"
}
bz_first_run() { [[ $(bz_api GET beszel/first-run </dev/null 2>/dev/null | jq -r .firstRun) == true ]]; }
bz_login() { # email password -> "TOKEN USERID"
  printf '%s\n' "$1" "$2" | jq -Rn '[inputs] | {identity: .[0], password: .[1]}' |
    bz_api POST collections/users/auth-with-password 2>/dev/null | jq -er 'select(.token) | .token + " " + .record.id'
}
# Creates the administrator if the hub has none, then connects this server.
do_beszel_connect() { # email password
  local i token="" uid="" key id sock=/beszel_socket/beszel.sock
  for (( i = 0; i < 30; i++ )); do bz_api GET beszel/first-run </dev/null >/dev/null 2>&1 && break; sleep 1; done
  if bz_first_run; then
    info "Creating the administrator $1"
    printf '%s\n' "$1" "$2" | jq -Rn '[inputs] | {email: .[0], password: .[1]}' | bz_api POST beszel/create-user >/dev/null || { err "Could not create the administrator"; return 1; }
  fi
  read -r token uid < <(bz_login "$1" "$2")
  [[ -n $token && -n $uid ]] || { err "Beszel did not accept this email and password"; return 1; }
  key=$(bz_api GET beszel/getkey "$token" </dev/null | jq -r '.key // empty')
  [[ $key == ssh-ed25519\ * ]] || { err "Could not read the key of the hub"; return 1; }
  info "Starting the agent"
  write_beszel "$key"; dc_tool beszel up -d && app_wait_healthy sm-beszel || return 1
  id=$(bz_api GET "collections/systems/records?perPage=200" "$token" </dev/null | jq -r --arg s "$sock" '[.items[]? | select(.host == $s) | .id][0] // empty')
  if [[ -z $id ]]; then
    info "Adding $(hostname) to the dashboard"
    id=$(jq -n --arg n "$(hostname)" --arg s "$sock" --arg u "$uid" '{name: $n, host: $s, port: "45876", users: [$u]}' |
      bz_api POST collections/systems/records "$token" | jq -r '.id // empty')
    [[ -n $id ]] || { err "Could not add this server"; return 1; }
  fi
  info "Waiting for the first data"
  for (( i = 0; i < 45; i++ )); do
    [[ $(bz_api GET "collections/systems/records/$id" "$token" </dev/null 2>/dev/null | jq -r .status) == up ]] && { ok "$(hostname) is online in Beszel"; return 0; }
    sleep 2
  done
  err "The agent did not come online. Check the logs of Beszel."; return 1
}
wizard_beszel() { # asks only for what cannot be generated
  local m p new=no
  if bz_first_run; then new=yes; fi
  m=$(ui_input "Beszel login" "$([[ $new == yes ]] && echo "Email for the new administrator account:" || echo "Beszel already has an account. Its email:")" "$(conf_get "$CONF_DIR/main.conf" ACME_EMAIL)") || return 1
  [[ $m =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || { ui_msg "Invalid" "Invalid email."; return 1; }
  if [[ $new == yes ]]; then p=$(random_password); else p=$(ui_password "Beszel login" "Password of $m:") || return 1; fi
  if ! run_screen "Connect this server to Beszel" do_beszel_connect "$m" "$p"; then
    # The account may exist already even if a later step failed
    [[ $new == yes ]] && ! bz_first_run && printf 'The account was created, but the setup did not finish.\n\nEmail:     %s\nPassword:  %s\n\nSave it, then choose "Connect this server" again.\n' "$m" "$p" | ui_text "Beszel login"
    return 1
  fi
  [[ $new == yes ]] && printf 'Email:     %s\nPassword:  %s\n\nSave it in a password manager now.\nIt will not be shown again.\n' "$m" "$p" | ui_text "Beszel login"
  return 0
}
tool_access() { # tool
  local p; p=$(tool_port "$1")
  ui_msg "Open $1" "$1 is only reachable from this server. Ways to open it:\n\n1. SSH tunnel: run this on your own computer, then open http://localhost:$p\n\n   $(ssh_hint "${SUDO_USER:-root}") -L $p:127.0.0.1:$p\n\n2. Choose 'Open privately with Tailscale' (recommended). Only your own devices can open it.$([[ $1 != adminer ]] && echo "\\n\\n3. Choose 'Publish on a domain' to open it to the internet through Nginx with SSL.")"
}
menu_tool() { # tool
  local t=$1 c items
  while :; do
    if [[ -f $TOOLS_DIR/$t/compose.yml ]]; then
      items=(open "How to open it" private "Open privately with Tailscale" publish "Publish on a domain (public)" tunnel "Publish with Cloudflare Tunnel (public, no open ports)" update "Update to the latest version" restart "Restart" logs "Show logs" remove "Uninstall")
      [[ $t == beszel ]] && items=(agent "Connect this server (again)" "${items[@]}")
      # A database login page belongs on private access only
      [[ $t == adminer ]] && items=(open "How to open it" private "Open privately with Tailscale" update "Update to the latest version" restart "Restart" logs "Show logs" remove "Uninstall")
    else items=(install "Install $t"); fi
    c=$(ui_menu "$t" "Status: $(project_state "sm-$t")" "${items[@]}") || return
    case $c in
      install)
        run_screen "Install $t" do_install_tool "$t" || continue
        case $t in
          beszel) wizard_beszel && tool_access "$t" ;;
          uptime-kuma) tool_access "$t"
            ui_msg "Create the login now" "The first visitor of $t creates the administrator account. Open it and do that before you publish it on a domain." ;;
          adminer) tool_access "$t"; ui_msg "Log in" "System: PostgreSQL.  Server: postgres.\nUse a database user and its password (Database Management > Create database and user)." ;;
          *) tool_access "$t" ;;
        esac ;;
      open) tool_access "$t" ;;
      private) need_tailscale && wizard_ts_share "$(tool_port "$t")" ;;
      publish) need_nginx && wizard_add_site "http://127.0.0.1:$(tool_port "$t")" "$([[ $t == dozzle ]] && echo yes)" ;;
      tunnel) wizard_cf_add "$(tool_port "$t")" ;;
      update) run_screen "Update $t" do_install_tool "$t" ;;
      restart) run_screen "Restart $t" dc_tool "$t" restart ;;
      logs) dc_tool "$t" logs --no-color --tail 200 2>&1 | tr -d '\000-\010\013-\037' | ui_text "$t logs" ;;
      agent) wizard_beszel ;;
      remove) wizard_uninstall tool "$t" ;;
    esac
  done
}
menu_tools() {
  local t
  need_docker || return
  while t=$(ui_menu "Monitoring Tools" "Web dashboards that run in Docker" \
      uptime-kuma "Uptime checks and alerts - $(project_state sm-uptime-kuma)" \
      beszel "Server and container history - $(project_state sm-beszel)" \
      dozzle "Live container logs - $(project_state sm-dozzle)"); do menu_tool "$t"; done
}
