# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Backup, automatic backup and restore of single databases
# (the backup of the whole server is in backup.sh and contains all databases)
# ---------------------------------------------------------------------------
readonly PG_AUTO_CONF="$CONF_DIR/pg-auto.conf"     # DATABASE.TIME=HH:MM
readonly PG_AUTO_UNIT="server-manager-db"          # server-manager-db@DATABASE.timer
readonly DB_FILE_REGEX='^[A-Za-z0-9_-]{1,63}$'     # names that are safe in unit and file names

pg_auto_time() { conf_get "$PG_AUTO_CONF" "$1.TIME"; }
pg_auto_list() { [[ -f $PG_AUTO_CONF ]] && sed -n 's/^\(.*\)\.TIME=\(..*\)$/\1 \2/p' "$PG_AUTO_CONF"; return 0; }   # "DATABASE HH:MM"
db_backups() { local d; for d in $(local_backups); do [[ -f $BACKUP_DIR/$d/pg_$1.dump.gpg && ! -f $BACKUP_DIR/$d/FAILED ]] && echo "$d"; done; return 0; }   # newest first
ts_text() { echo "${1:0:4}-${1:4:2}-${1:6:2} ${1:9:2}:${1:11:2}"; }
db_last_backup() { local d; d=$(db_backups "$1" | awk 'NR == 1'); if [[ -n $d ]]; then ts_text "$d"; else echo never; fi; }

# Writes the timers that the settings ask for and removes all others.
pg_auto_sync() { # [off] ; off = stop all, the settings stay
  local f db t
  for f in /etc/systemd/system/"$PG_AUTO_UNIT"@*.timer; do
    [[ -f $f ]] || continue
    db=${f##*@}; db=${db%.timer}
    if [[ ${1:-} == off || -z $(pg_auto_time "$db") ]]; then systemctl disable --now "$PG_AUTO_UNIT@$db.timer" 2>/dev/null; rm -f "${f:?}"; fi
  done
  if [[ ${1:-} != off ]]; then
    cat >"/etc/systemd/system/$PG_AUTO_UNIT@.service" <<EOF
[Unit]
Description=Backup of database %i
After=network-online.target docker.service
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$BIN_PATH backup db %i
Nice=10
IOSchedulingClass=idle
EOF
    while read -r db t; do
      printf '[Unit]\nDescription=Daily backup of database %s\n[Timer]\nOnCalendar=*-*-* %s:00\nPersistent=true\n[Install]\nWantedBy=timers.target\n' "$db" "$t" >"/etc/systemd/system/$PG_AUTO_UNIT@$db.timer"
      systemctl daemon-reload; systemctl enable "$PG_AUTO_UNIT@$db.timer" && systemctl restart "$PG_AUTO_UNIT@$db.timer" || return 1
    done < <(pg_auto_list)
  fi
  systemctl daemon-reload
}
do_pg_auto() { # database HH:MM|off
  install -d -m 700 "$CONF_DIR"
  if [[ $2 == off ]]; then conf_set "$PG_AUTO_CONF" "$1.TIME" ""; conf_set "$PG_AUTO_CONF" "$1.PUSH" ""; else conf_set "$PG_AUTO_CONF" "$1.TIME" "$2"; fi
  pg_auto_sync && log "Automatic backup of database $1: $2"
}
wizard_pg_backup() {
  local d
  d=$(for d in $(pg_dbs); do printf '%s\tlast backup: %s\n' "$d" "$(db_last_backup "$d")"; done | ui_pick "Back up a database" "Which database should be saved now?") || return
  need_backup_setup && run_screen "Back up database $d" backup_run db "$d"
}
menu_pg_auto() {
  local d c v t
  while d=$(for d in $(pg_dbs); do t=$(pg_auto_time "$d"); printf '%s\t%-13s last backup: %s\n' "$d" "${t:+daily $t}$([[ -z $t ]] && echo off)" "$(db_last_backup "$d")"; done |
      ui_pick "Automatic backup" "Every database has its own schedule. Google Drive: $(gd_status). Failures are sent by Alerts & Notifications."); do
    [[ $d =~ $DB_FILE_REGEX ]] || { ui_msg "Name" "Automatic backup supports names with letters, digits, _ and - only."; continue; }
    while t=$(pg_auto_time "$d"); c=$(ui_menu "Automatic backup: $d" "$([[ -n $t ]] && echo "Every day at $t" || echo "Off")\nLast backup: $(db_last_backup "$d")" \
        time "Turn on, or change the time" off "Turn off"); do
      case $c in
        time)
          v=$(ui_input "Time" "Daily time in 24-hour format. Server time now: $(date '+%H:%M %Z')" "${t:-03:00}") || continue
          [[ $v =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { ui_msg "Invalid" "Use a time like 03:00."; continue; }
          need_backup_setup && run_screen "Back up $d every day at $v" do_pg_auto "$d" "$v" ;;
        off) [[ -z $t ]] || { ui_yesno "Turn off" "Stop the automatic backup of $d? Existing backups are kept." && run_screen "Turn off the backup of $d" do_pg_auto "$d" off; } ;;
      esac
    done
  done
}

# --- restore -----------------------------------------------------------------
# Only the files of one database are downloaded; a server backup can be large.
do_fetch_db() { # timestamp database directory
  install -d -m 700 "$3" && rclone copy --include "/pg_$2.dump.gpg" --include /pg_globals.sql.gpg --include /MANIFEST --include /SHA256SUMS "$(remote_base)/$1" "$3" && verify_db "$3" "$2"
}
verify_db() { # directory database
  local f
  for f in "pg_$2.dump.gpg" pg_globals.sql.gpg MANIFEST; do
    grep -F "  $f" "$1/SHA256SUMS" | ( cd "$1" && sha256sum --quiet -c - ) || { err "$f is missing or damaged"; return 1; }
  done
}
# Creates the owner from the backup if it is gone. Existing users keep their password.
restore_owner() { # directory owner
  local sql
  [[ $(pg_sql -c "select 1 from pg_roles where rolname = '$2'") == 1 ]] && return 0
  info "Creating the user $2 with its old password"
  sql=$(decrypt "$1/pg_globals.sql.gpg" | awk -v o="$2" '($1 == "CREATE" || $1 == "ALTER") && $2 == "ROLE" { n = $3; gsub(/[";]/, "", n); if (n == o) print }')
  [[ -n $sql ]] || { err "The backup does not contain the user $2"; return 1; }
  pg_sql_in <<<"$sql"
}
do_restore_db() { # directory database owner
  local rc
  exec 9>/run/lock/server-manager-backup.lock; flock -n 9 || { err "A backup is running. Try again later."; return 1; }
  restore_owner "$1" "$3" && restore_pg "$1" "$2" "$3"; rc=$?
  exec 9>&-; return $rc
}
wizard_pg_restore() {
  local src db ts dir list owner tmp=""
  need_backup_setup || return
  rm -rf "${BACKUP_DIR:?}"/fetched-*      # left by a download that was interrupted
  src=local
  if gd_connected && [[ -n $(remote_base) ]]; then
    src=$(ui_menu "Restore a database" "Where is the backup?" local "On this server" cloud "In Google Drive") || return
  fi
  # "TIMESTAMP DATABASE" of every saved database
  if [[ $src == cloud ]]; then
    clear; echo "Reading Google Drive ..."
    list=$(rclone lsf -R --files-only --include 'pg_*.dump.gpg' "$(remote_base)/" 2>/dev/null | sed -nE 's#^([0-9]{8}-[0-9]{6})/pg_(.*)\.dump\.gpg$#\1 \2#p')
  else
    list=$(cd "$BACKUP_DIR" && for ts in $(local_backups); do for db in "$ts"/pg_*.dump.gpg; do if [[ -f $db && ! -s $ts/FAILED ]]; then db=${db#*/pg_}; echo "$ts ${db%.dump.gpg}"; fi; done; done)
  fi
  list=$(sort -r <<<"$list" | sed '/^$/d')
  db=$(awk '{ ts = $1; sub(/^[^ ]* /, ""); n[$0]++; if (!($0 in last)) last[$0] = ts } END { for (d in n) { t = last[d]; printf "%s\t%d backups, newest %s-%s-%s %s:%s\n", d, n[d], substr(t,1,4), substr(t,5,2), substr(t,7,2), substr(t,10,2), substr(t,12,2) } }' <<<"$list" | sort |
    ui_pick "Restore a database" "Which database?") || return
  ts=$(awk -v d="$db" '{ ts = $1; sub(/^[^ ]* /, ""); if ($0 == d) print ts }' <<<"$list" | while read -r ts; do printf '%s\t%s\n' "$ts" "$(ts_text "$ts")$([[ $src == local ]] && echo "   $(du -h "$BACKUP_DIR/$ts/pg_$db.dump.gpg" | cut -f1)")"; done |
    ui_pick "Restore $db" "Which backup of $db?") || return
  if [[ $src == cloud ]]; then
    tmp=$(mktemp -d "$BACKUP_DIR/fetched-XXXXXX") || return; dir=$tmp
    run_screen "Download $db" do_fetch_db "$ts" "$db" "$dir" || { rm -rf "${tmp:?}"; return; }
  else dir="$BACKUP_DIR/$ts"; run_screen "Verify the backup" verify_db "$dir" "$db" || return; fi
  owner=$(awk -F'\t' -v d="$db" '$1 == "pg" && $2 == d { print $3 }' "$dir/MANIFEST")
  if ! decrypt "$dir/pg_globals.sql.gpg" >/dev/null 2>&1; then
    ui_msg "Wrong key" "This backup was made with a different encryption key.\nEnter it in Backup settings > Enter an existing encryption key."
  elif if pg_db_exists "$db"; then ui_type_to_confirm "The database $db will be replaced by the backup of $(ts_text "$ts").\nIts connections are closed. The current one is kept under another name." "$db"
       else ui_yesno "Restore" "Create the database $db from the backup of $(ts_text "$ts")?" yes; fi; then
    run_screen "Restore database $db" do_restore_db "$dir" "$db" "$owner"
  fi
  [[ -z $tmp ]] || rm -rf "${tmp:?}"
}
