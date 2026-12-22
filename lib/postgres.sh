# shellcheck shell=bash
# ---------------------------------------------------------------------------
# PostgreSQL (runs in Docker, files in /opt/postgres)
#
# The port is published on 127.0.0.1 only. Every connected app gets a private
# network (sm-db-APP) that it shares with the database alone, under the host name
# "postgres". One common network would let apps see each other, and equal service
# names such as "redis" would resolve to the wrong app.
# Administration uses the local socket inside the container, so no password
# ever appears on a command line.
# ---------------------------------------------------------------------------
readonly PG_DIR="/opt/postgres"
readonly PG_BOX="sm-postgres"          # container and Compose project
readonly PG_OVERRIDE_MARK="# Managed by server-manager: database network"

dc_pg()     { ( cd "$PG_DIR" && docker compose -p "$PG_BOX" "$@" ); }
PG_NATIVE=no      # yes: read from a PostgreSQL that was installed with apt (backup only)
pg_exec() { # leaves stdin alone, safe inside read loops
  if [[ $PG_NATIVE == yes ]]; then ( cd / && runuser -u postgres -- "$@" </dev/null ); else docker exec -u postgres "$PG_BOX" "$@"; fi
}
pg_exec_i() { docker exec -i -u postgres "$PG_BOX" "$@"; }    # passes stdin on
pg_sql()    { pg_exec psql -X -qAt -v ON_ERROR_STOP=1 "$@"; }
pg_sql_in() { pg_exec_i psql -X -qAt -v ON_ERROR_STOP=1; }
# The port on this server. Inside Docker networks it is always 5432.
pg_port() { local p; p=$(sed -n 's/^ *ports: .*"127\.0\.0\.1:\([0-9]*\):5432".*/\1/p' "$PG_DIR/compose.yml" 2>/dev/null); echo "${p:-5432}"; }
pg_installed() { [[ -f $PG_DIR/compose.yml ]]; }
pg_ready()  { pg_installed && pg_sql -c 'select 1' >/dev/null 2>&1; }
pg_version() { pg_sql -c 'show server_version' | awk '{ print $1 }'; }
pg_dbs()    { pg_sql -c "select datname from pg_database where not datistemplate and datname <> 'postgres' order by 1"; }
pg_roles()  { pg_sql -c "select rolname from pg_roles where rolname !~ '^pg_' and rolname <> 'postgres' order by 1"; }
pg_db_exists() { [[ $(pg_sql -c "select 1 from pg_database where datname = '$1'") == 1 ]]; }

# PostgreSQL from apt, for example from version 1.0 of this tool. It can be backed
# up and uninstalled here; everything else in this menu is for the Docker one.
pg_native_packages() { dpkg-query -W -f '${db:Status-Status} ${Package}\n' 'postgresql*' 2>/dev/null | awk '$1 == "installed" && $2 ~ /^postgresql(-contrib|-common|-[0-9]+.*)?$/ { print $2 }'; }
pg_native() { pg_native_packages | match -E '^postgresql-[0-9]+$'; }
pg_native_ready() { PG_NATIVE=yes pg_sql -c 'select 1' >/dev/null 2>&1; }
pg_native_report() { PG_NATIVE=yes pg_sql -F ' ' -c "select '  ' || datname, pg_size_pretty(pg_database_size(datname)), (select count(*) from pg_stat_activity a where a.datname = d.datname) || ' connections' from pg_database d where not datistemplate and datname <> 'postgres' order by 1" 2>/dev/null; }
do_uninstall_pg_native() { # keep|purge
  local -a pk; local v
  if [[ $1 == purge ]]; then
    info "Saving all databases first"
    backup_run || { err "The backup has a problem, so nothing was deleted"; return 1; }
  fi
  mapfile -t pk < <(pg_native_packages)
  if [[ $1 == purge ]]; then v=purge; else v=remove; fi
  systemctl stop postgresql
  apt-get -o DPkg::Lock::Timeout=180 -y "$v" "${pk[@]}" || return 1
  if [[ $1 == purge ]]; then
    rm -rf /var/lib/postgresql /etc/postgresql
    info "To use the databases again: install PostgreSQL in its menu, then choose 'Restore a database' there, once for each database."
  else info "The data is still in /var/lib/postgresql. 'apt install postgresql' brings it back."; fi
  log "Uninstalled PostgreSQL from apt ($1)"
}
wizard_uninstall_pg_native() {
  local m l
  l=$(pg_native_report); l=${l:-  none}
  pg_native_ready || l="  unknown, because it is not running"
  m=$(ui_menu "Uninstall PostgreSQL (apt)" "Databases:\n$l" keep "Remove the program, keep the data" purge "Back up all databases, then delete everything") || return 1
  if [[ $m == purge ]]; then
    pg_native_ready || { ui_msg "Not running" "It is not running, so its databases cannot be saved first. Start it in Monitoring > Services, or choose to keep the data."; return 1; }
    need_backup_setup || return 1
    ui_type_to_confirm "A full backup is made first. Then PostgreSQL from apt and these databases are deleted:\n\n$l" "postgresql" || return 1
  else ui_yesno "Uninstall" "Apps that use these databases stop working:\n\n$l\n\nContinue?" || return 1; fi
  run_screen "Uninstall PostgreSQL (apt)" do_uninstall_pg_native "$m"
}

do_install_postgres() { # major-version [port]
  local mount=/var/lib/postgresql port=${2:-5432}
  [[ $1 =~ ^1[4-9]$ ]] || { err "Unsupported version: $1"; return 1; }
  pg_installed && { err "PostgreSQL is already installed in $PG_DIR"; return 1; }
  port_in_use "$port" && { err "Port $port is already in use. Another PostgreSQL may be running on this server."; return 1; }
  # Data of an earlier installation only works with the same major version
  docker volume inspect "${PG_BOX}_data" >/dev/null 2>&1 && { err "The volume ${PG_BOX}_data from an earlier installation still exists. Move or delete it first."; return 1; }
  need_space 1024 "PostgreSQL" || return 1
  (( $1 < 18 )) && mount=/var/lib/postgresql/data     # the image changed its data path in version 18
  install -d -m 700 "$PG_DIR"
  ( umask 077; printf 'POSTGRES_PASSWORD=%s\n' "$(random_password 32)" >"$PG_DIR/postgres.env" )
  cat >"$PG_DIR/compose.yml" <<EOF
services:
  postgres:
    image: postgres:$1
    container_name: $PG_BOX
    restart: unless-stopped
    env_file: postgres.env
    ports: ["127.0.0.1:$port:5432"]
    volumes: ["data:$mount"]
    shm_size: 256m
    stop_grace_period: 60s
    healthcheck:
      # Over TCP, because the temporary server used during setup has no TCP port
      test: ["CMD", "pg_isready", "-h", "127.0.0.1", "-U", "postgres"]
      interval: 5s
      timeout: 5s
      retries: 10
volumes:
  data:
EOF
  if ! dc_pg pull; then
    rm -f "${PG_DIR:?}/compose.yml" "${PG_DIR:?}/postgres.env"; err "Could not download the image"; return 1
  fi
  pg_up
}
# A recreated container has lost the app networks, so always join them again.
pg_up() {
  local a
  dc_pg up -d && app_wait_healthy "$PG_BOX" && pg_ready || return 1
  for a in $(list_apps); do
    if pg_app_connected "$a"; then pg_join "$a" || return 1; fi
  done
  if [[ -f $TOOLS_DIR/adminer/compose.yml ]]; then pg_join adminer || return 1; fi
}
pg_net() { printf 'sm-db-%s' "$1"; }
pg_net_members() { docker network inspect -f '{{range .Containers}}{{.Name}} {{end}}' "$1" 2>/dev/null; }
pg_join() { # app ; creates its network and adds the database to it
  local n; n=$(pg_net "$1")
  docker network inspect "$n" >/dev/null 2>&1 || docker network create "$n" >/dev/null || return 1
  docker inspect "$PG_BOX" -f '{{range $k, $v := .NetworkSettings.Networks}}{{println $k}}{{end}}' 2>/dev/null | match -xF "$n" && return 0
  docker network connect --alias postgres "$n" "$PG_BOX"
}
pg_leave() { # app ; removes its network once the app has left it
  local n; n=$(pg_net "$1")
  docker network inspect "$n" >/dev/null 2>&1 || return 0
  if [[ " $(pg_net_members "$n")" == *" $PG_BOX "* ]]; then docker network disconnect "$n" "$PG_BOX" || return 1; fi
  docker network rm "$n" >/dev/null
}
do_pg_return() { mv "$PG_DIR/compose.yml.removed" "$PG_DIR/compose.yml" && pg_up && pg_auto_sync; }
do_pg_update() { dc_pg pull && pg_up && info "Now running version $(pg_version)"; }
do_pg_create() { # database role password
  [[ $(pg_sql -c "select 1 from pg_roles where rolname = '$2'") == 1 ]] && { err "User $2 already exists"; return 1; }
  pg_db_exists "$1" && { err "Database $1 already exists"; return 1; }
  pg_sql_in <<<"create role \"$2\" login password '$3'" &&
    pg_sql -c "create database \"$1\" owner \"$2\"" &&
    pg_sql -c "revoke connect, temporary on database \"$1\" from public"
}
do_pg_password() { pg_sql_in <<<"alter role \"$1\" login password '$2'"; } # role password

# Apps join the database network through a generated compose.override.yml,
# so the app's own compose file is never changed.
pg_app_override() { printf '%s/%s/compose.override.yml' "$APPS_DIR" "$1"; }
pg_app_connected() { grep -qsF "$PG_OVERRIDE_MARK" "$(pg_app_override "$1")"; }
do_pg_connect_app() { # app ; the network goes into the generated override (ram.sh)
  app_exists "$1" || { err "Unknown app: $1"; return 1; }
  pg_join "$1" || return 1
  OVERRIDE_PG=yes write_override "$APPS_DIR/$1" || return 1
  app_action start "$1"
}
do_pg_disconnect_app() { # app
  pg_app_connected "$1" || { err "$1 is not connected by this tool"; return 1; }
  OVERRIDE_PG=no write_override "$APPS_DIR/$1" && app_action start "$1" && pg_leave "$1"
}
pg_show_login() { # database role password
  printf 'Database:  %s\nUser:      %s\nPassword:  %s\n\nFrom an app container (use "Connect an app" first):\npostgresql://%s:%s@postgres:5432/%s\n\nFrom this server or through an SSH tunnel:\npostgresql://%s:%s@127.0.0.1:%s/%s\n\nSave the password now. It will not be shown again.\n' \
    "$1" "$2" "$3" "$2" "$3" "$1" "$2" "$3" "$(pg_port)" "$1" | ui_text "Database login"
}
pg_report() {
  local a
  echo "PostgreSQL $(pg_version), container $PG_BOX: $(project_state "$PG_BOX")"; echo
  pg_sql -F $'\t' -c "select datname, pg_get_userbyid(datdba), pg_size_pretty(pg_database_size(datname)), (select count(*) from pg_stat_activity a where a.datname = d.datname) from pg_database d where not datistemplate order by 1" |
    { printf 'DATABASE\tOWNER\tSIZE\tCONNECTIONS\n'; cat; } | column -t -s $'\t'
  echo; echo "Connected apps:"
  for a in $(list_apps); do pg_app_connected "$a" && echo "  $a"; done
  echo; echo "Reachable from this server on 127.0.0.1:$(pg_port) and for connected apps as postgres:5432."
}
pick_db() { pg_dbs | sed 's/$/\tdatabase/' | ui_pick "Databases" "${1:-Choose a database}"; }
pick_pg_role() { pg_roles | sed 's/$/\tuser/' | ui_pick "Database users" "$1"; }
pick_pg_app() { # yes|no (connected) text
  local a s; for a in $(list_apps); do
    if pg_app_connected "$a"; then s=yes; else s=no; fi
    if [[ $s == "$1" ]]; then printf '%s\t%s\n' "$a" "$(project_state "$a")"; fi
  done | ui_pick "Apps" "$2"
}
# App settings that still name the old port
pg_port_mentions() { grep -rlsE "(127\.0\.0\.1|localhost|host\.docker\.internal):$1([^0-9]|\$)" --include='.env*' --include='*.yml' --include='*.yaml' "$APPS_DIR" 2>/dev/null; }
do_pg_port() { # port
  local f="$PG_DIR/compose.yml" old bak shared=no l; old=$(pg_port)
  port_in_use "$1" && { err "Port $1 is already in use"; return 1; }
  if have tailscale && ts_is_shared "$old"; then shared=yes; fi
  bak=$(mktemp) || return 1; cp -p "$f" "$bak"
  sed -i "s/\"127\.0\.0\.1:[0-9]*:5432\"/\"127.0.0.1:$1:5432\"/" "$f"
  [[ $(pg_port) == "$1" ]] || { cat "$bak" >"$f"; rm -f "${bak:?}"; err "The port line in $f was changed by hand, so it cannot be edited here"; return 1; }
  if ! pg_up; then
    cat "$bak" >"$f"; rm -f "${bak:?}"; pg_up; err "PostgreSQL did not start on port $1. It uses port $old again."; return 1
  fi
  rm -f "${bak:?}"; log "PostgreSQL port changed from $old to $1"
  if [[ $shared == yes ]]; then do_ts_unshare "$old" && do_ts_share "$1"; fi
  info "PostgreSQL now listens on 127.0.0.1:$1. Apps connected through Docker keep using postgres:5432."
  l=$(pg_port_mentions "$old" | sed 's/^/  /'); [[ -z $l ]] || warn "These files still use port $old on this server. Change them and restart the app:"$'\n'"$l"
  return 0
}
ask_pg_port() { # text default -> port
  local v; v=$(ui_input "PostgreSQL port" "$1" "$2") || return 1
  valid_port "$v" && (( v >= 1024 )) || { ui_msg "Invalid" "Enter a number from 1024 to 65535." >/dev/tty; return 1; }
  [[ $(pg_installed && pg_port) == "$v" ]] && { ui_msg "Port" "PostgreSQL already uses port $v." >/dev/tty; return 1; }
  port_in_use "$v" && { ui_msg "In use" "Port $v is already in use by $(port_summary | awk -v p="$v" '$1 == p { print $3; exit }'). Choose another one." >/dev/tty; return 1; }
  echo "$v"
}
wizard_pg_port() {
  local v
  v=$(ask_pg_port "Now: $(pg_port). New port on this server (127.0.0.1 only):" "$(next_free_port 5433)") || return 1
  ui_yesno "Change port" "Change the port from $(pg_port) to $v?\n\nPostgreSQL restarts for a few seconds. Apps connected with 'Connect an app' do not need a change; programs that use 127.0.0.1:$(pg_port) do." yes && run_screen "Change the PostgreSQL port to $v" do_pg_port "$v"
}
wizard_install_postgres() {
  local v p=5432
  # Left by "Uninstall" with the data kept
  if [[ -f $PG_DIR/compose.yml.removed ]] && docker volume inspect "${PG_BOX}_data" >/dev/null 2>&1; then
    if ui_yesno "PostgreSQL" "The data of the earlier installation is still here. Bring it back?" yes; then run_screen "Bring PostgreSQL back" do_pg_return; return; fi
    ui_msg "Data exists" "A new installation needs the old data out of the way. Delete it only if you are sure:\n\n  docker volume rm ${PG_BOX}_data"; return 1
  fi
  v=$(ui_menu "Install PostgreSQL" "Which version? Use the one your apps were tested with." \
    18 "Recommended for new servers" 19 "Newest release" 17 "Older version" 16 "Older version" 15 "Older version") || return 1
  if port_in_use 5432; then p=$(ask_pg_port "Port 5432 is already in use on this server. Port for the new PostgreSQL:" "$(next_free_port 5433)") || return 1; fi
  run_screen "Install PostgreSQL $v" do_install_postgres "$v" "$p"
}
menu_postgres() {
  local c d u p
  need_docker || return
  if ! pg_installed && pg_native; then
    c=$(ui_menu "PostgreSQL from apt" "A PostgreSQL that was installed with apt is on this server. This menu manages only the Docker one.\n\nDatabases:\n$(pg_native_report | grep . || echo '  none')" \
      uninstall "Uninstall it (you choose what happens to the data)" beside "Keep it, and install the Docker one on another port") || return
    if [[ $c == uninstall ]]; then wizard_uninstall_pg_native || return; fi
  fi
  if ! pg_installed; then
    ui_yesno "PostgreSQL" "PostgreSQL is not installed. Install it as a Docker container now?" yes && wizard_install_postgres || return
  elif ! pg_ready && [[ $(docker inspect -f '{{.State.Running}}' "$PG_BOX" 2>/dev/null) != true ]] && port_in_use "$(pg_port)"; then
    ui_yesno "Port in use" "PostgreSQL cannot start, because port $(pg_port) is used by another program: $(port_summary | awk -v p="$(pg_port)" '$1 == p { print $3; exit }').\n\nChoose another port for PostgreSQL?" yes && wizard_pg_port || return
  elif ! pg_ready; then
    ui_yesno "PostgreSQL" "PostgreSQL is not running. Start it?" yes && run_screen "Start PostgreSQL" pg_up || return
  fi
  while c=$(ui_menu "Database Management (PostgreSQL)" "Version $(pg_version), running in Docker, port $(pg_port)" \
      status "Databases and connected apps" create "Create database and user" passwd "New random password for a user" \
      backup "Back up a database now" autobackup "Automatic backup, for each database" restore "Restore a database" gdrive "Google Drive (rclone) for backups" bsettings "Backup settings: days kept, encryption key" web "Browse the database in a web page (Adminer)" \
      connect "Connect an app to the database" dbtest "Test an app's database connection" disconnect "Disconnect an app" shell "Open SQL shell" logs "Show logs" port "Change the port" \
      drop "Delete a database" dropuser "Delete a user" update "Install the latest minor version" restart "Restart PostgreSQL" uninstall "Uninstall PostgreSQL"); do
    case $c in
      status) pg_report | ui_text "PostgreSQL" ;;
      create)
        d=$(ui_input "Create database" "Database name (lowercase letters, digits, _):") && u=$(ui_input "Create database" "User that owns it:" "$d") || continue
        valid_pgname "$d" && valid_pgname "$u" || { ui_msg "Invalid" "Use lowercase letters, digits and _ only."; continue; }
        p=$(random_password); run_screen "Create database $d" do_pg_create "$d" "$u" "$p" && pg_show_login "$d" "$u" "$p" ;;
      passwd)
        u=$(pick_pg_role "Choose a user") && ui_yesno "New password" "Apps using $u will fail until you update their password. Continue?" || continue
        p=$(random_password); run_screen "New password for $u" do_pg_password "$u" "$p" && printf 'User:      %s\nPassword:  %s\n\nSave it now. It will not be shown again.\n' "$u" "$p" | ui_text "New password" ;;
      backup) wizard_pg_backup ;;
      autobackup) menu_pg_auto ;;
      restore) wizard_pg_restore ;;
      web) menu_tool adminer ;;
      gdrive) need_backup_setup && menu_gdrive ;;
      bsettings) menu_backup_settings ;;
      connect) d=$(pick_pg_app no "Which app needs the database? Its containers are recreated.") && run_screen "Connect $d" do_pg_connect_app "$d" &&
          ui_msg "Connected" "$d can now reach the database at  postgres:5432\n\nPut the connection URL into its .env file:\n  App Management > Manage an app > $d > Edit environment" ;;
      dbtest) wizard_dbtest ;;
      disconnect) d=$(pick_pg_app yes "Which app should lose database access? Its containers are recreated.") && run_screen "Disconnect $d" do_pg_disconnect_app "$d" ;;
      shell) clear; echo "Type \\q to leave."; docker exec -it -u postgres "$PG_BOX" psql </dev/tty ;;
      logs) docker logs --tail 200 "$PG_BOX" 2>&1 | tr -d '\000-\010\013-\037' | ui_text "PostgreSQL logs" ;;
      port) wizard_pg_port ;;
      drop)
        d=$(pick_db "Delete which database?") && ui_type_to_confirm "This permanently deletes the database $d and ends its connections.\nMake a backup first." "$d" &&
          run_screen "Delete database $d" pg_sql -c "drop database \"$d\" with (force)" && [[ -n $(pg_auto_time "$d") ]] && do_pg_auto "$d" off ;;
      dropuser)
        u=$(pick_pg_role "Users who still own a database cannot be deleted") && ui_type_to_confirm "This deletes the database user $u." "$u" &&
          run_screen "Delete user $u" pg_sql -c "drop role \"$u\"" ;;
      update) ui_yesno "Update" "PostgreSQL restarts briefly. The major version stays the same. Continue?" && run_screen "Update PostgreSQL" do_pg_update ;;
      restart) ui_yesno "Restart" "Restart PostgreSQL? Connections are dropped." && run_screen "Restart PostgreSQL" dc_pg restart ;;
      uninstall) wizard_uninstall postgres postgres && return ;;
    esac
  done
}
