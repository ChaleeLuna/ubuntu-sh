# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Backups
#
# One directory per run: /var/backups/server-manager/YYYYMMDD-HHMMSS
#   pg_globals.sql.gpg, pg_DB.dump.gpg, vol_NAME.tar.gz.gpg,
#   app_NAME.tar.gz.gpg, config.tar.gz.gpg, MANIFEST, SHA256SUMS
# A directory containing the file FAILED is incomplete. Each category makes its
# own backups; what a backup holds is seen from its files:
#   docker   vol_*, app_*          web      web.tar.gz.gpg
#   system   config.tar.gz.gpg     database pg_DB.dump.gpg (+ pg_globals)
# Backups from before version 2.0 hold everything at once and appear everywhere.
# ---------------------------------------------------------------------------
ts_epoch() { date -d "${1:0:8} ${1:9:2}:${1:11:2}:${1:13:2}" +%s; }
local_backups() { local d; for d in "$BACKUP_DIR"/*/; do d=$(basename "$d"); [[ $d =~ $TS_REGEX ]] && echo "$d"; done | sort -r; }
# File pattern of what a category saves
scope_files() { case $1 in docker) echo 'vol_*.gpg app_*.gpg' ;; web) echo 'web.tar.gz.gpg' ;; system) echo 'config.tar.gz.gpg' ;; db:*) echo "pg_${1#db:}.dump.gpg" ;; esac; }
scope_name() { case $1 in docker) echo Docker ;; web) echo Websites ;; system) echo "Server settings" ;; db:*) echo "Database ${1#db:}" ;; all) echo "Whole server" ;; esac; }   # short, for tables
scope_title() { case $1 in docker) echo "Docker (volumes and app files)" ;; web) echo "Websites (Nginx, certificates, website files)" ;; system) echo "Server settings" ;; db:*) echo "Database ${1#db:}" ;; all) echo "Whole server" ;; esac; }
backup_has() { # timestamp scope
  local f; for f in $(scope_files "$2"); do compgen -G "$BACKUP_DIR/$1/$f" >/dev/null && return 0; done; return 1
}
scope_backups() { local d; for d in $(local_backups); do [[ ! -f $BACKUP_DIR/$d/FAILED ]] && backup_has "$d" "$1" && echo "$d"; done; return 0; }   # newest first
latest_scope_backup() { scope_backups "$1" | awk 'NR == 1'; }
latest_good_backup() { local d; for d in $(local_backups); do [[ -f $BACKUP_DIR/$d/FAILED ]] || { echo "$d"; return; }; done; }
remote_base() { local r; r=$(conf_get "$BACKUP_CONF" REMOTE); [[ -n $r ]] && printf '%s/%s' "${r%/}" "$(hostname)"; }
encrypt_to()  { gpg --batch --yes --quiet --no-tty --pinentry-mode loopback --passphrase-file "$BACKUP_KEY" --symmetric --cipher-algo AES256 --compress-algo none -o "$1"; }
decrypt()     { gpg --batch --quiet --no-tty --pinentry-mode loopback --passphrase-file "$BACKUP_KEY" --decrypt "$1"; }
ensure_backup_setup() {
  have gpg || apt_install gnupg || return 1
  install -d -m 700 "$BACKUP_DIR" "$CONF_DIR"
  [[ -s $BACKUP_KEY ]] || ( umask 077; random_password 40 >"$BACKUP_KEY" )
  [[ -f $BACKUP_CONF ]] || { conf_set "$BACKUP_CONF" KEEP_DAYS 7; conf_set "$BACKUP_CONF" PAUSE yes; }
}
tar_encrypted() { # outfile tar-args... ; tar exit 1 = a file changed while reading
  local out=$1 st; shift
  tar --numeric-owner --xattrs --acls --warning=no-file-changed -czf - "$@" | encrypt_to "$out"
  st=("${PIPESTATUS[@]}"); (( st[0] <= 1 && st[1] == 0 ))
}
BK_WORK="" BK_PAUSED=() BK_ERRORS=()
bk_unpause() { (( ${#BK_PAUSED[@]} )) && docker unpause "${BK_PAUSED[@]}" >/dev/null 2>&1; BK_PAUSED=(); return 0; }
bk_error() { err "$*"; BK_ERRORS+=("$*"); }
backup_notify() { # up|down message [url] ; the URL goes through stdin because it is a secret
  local url; url=${3-$(conf_get "$BACKUP_CONF" PUSH_URL)}; [[ -n $url ]] || return 0
  printf 'url = "%s"\n' "${url%%\?*}" | curl -fsS -m 20 --retry 3 -G --data-urlencode "status=$1" --data-urlencode "msg=$2" -K - >/dev/null
}
bk_postgres() { # [database]
  local db owner
  pg_exec pg_dumpall --globals-only | encrypt_to "$BK_WORK/pg_globals.sql.gpg" || bk_error "PostgreSQL users"
  while read -r db; do
    [[ -n $db ]] || continue
    info "Database $db"; owner=$(pg_sql -c "select pg_get_userbyid(datdba) from pg_database where datname = '${db//\'/\'\'}'")
    if pg_exec pg_dump -Fc -- "$db" | encrypt_to "$BK_WORK/pg_$db.dump.gpg"; then
      printf 'pg\t%s\t%s\n' "$db" "$owner" >>"$BK_WORK/MANIFEST"
    else bk_error "database $db"; fi
  done < <(pg_dbs | awk -v d="${1:-}" 'd == "" || $0 == d')
}
bk_volumes() {
  local v mp
  while read -r v; do
    [[ $v =~ ^[0-9a-f]{64}$ ]] && continue    # anonymous volumes
    [[ $v == "${PG_BOX}_data" ]] && continue  # already saved as database dumps
    mp=$(docker volume inspect -f '{{if eq .Driver "local"}}{{.Mountpoint}}{{end}}' "$v")
    [[ -d $mp ]] || { warn "Skipping volume $v (not stored on this server)"; continue; }
    info "Volume $v"
    if [[ $(conf_get "$BACKUP_CONF" PAUSE yes) == yes ]]; then
      mapfile -t BK_PAUSED < <(docker ps -q --filter "volume=$v" --filter status=running)
      (( ${#BK_PAUSED[@]} )) && { docker pause "${BK_PAUSED[@]}" >/dev/null || warn "Could not pause every container using $v"; }
    fi
    if tar_encrypted "$BK_WORK/vol_$v.tar.gz.gpg" -C "$mp" .; then printf 'vol\t%s\t-\n' "$v" >>"$BK_WORK/MANIFEST"; else bk_error "volume $v"; fi
    bk_unpause
  done < <(docker volume ls -q)
}
bk_apps() {
  local a
  for a in $(list_apps); do
    info "App $a"
    if tar_encrypted "$BK_WORK/app_$a.tar.gz.gpg" -C "$APPS_DIR" "$a"; then printf 'app\t%s\t-\n' "$a" >>"$BK_WORK/MANIFEST"; else bk_error "app $a"; fi
  done
}
bk_tar() { # name title paths... ; only paths that exist
  local n=$1 t=$2 p list=(); shift 2
  for p in "$@"; do [[ -e /$p ]] && list+=("$p"); done
  (( ${#list[@]} )) || { info "$t: nothing to save"; return 0; }
  info "$t"
  # The encryption key must never be inside the backup it protects
  if tar_encrypted "$BK_WORK/$n.tar.gz.gpg" --exclude="${BACKUP_KEY#/}*" -C / "${list[@]}"; then printf '%s\t%s\t-\n' "$n" "$n" >>"$BK_WORK/MANIFEST"; else bk_error "$t"; fi
}
bk_web() { bk_tar web "Nginx, certificates and website files" etc/nginx etc/letsencrypt "${SITES_DIR#/}" var/www; }
bk_system() {
  bk_tar config "Server settings" etc/server-manager etc/docker/daemon.json etc/fail2ban/jail.d etc/ssh/sshd_config.d etc/cron.d etc/chrony/conf.d \
    etc/sysctl.d var/lib/server-manager/web-state/users usr/local/lib/server-manager opt/monitoring opt/postgres root/.config/rclone etc/systemd/system/server-manager-backup@.service
}
bk_retention() {
  local keep cutoff d newest base db sc; local -A safe=(); keep=$(conf_get "$BACKUP_CONF" KEEP_DAYS 7)
  [[ $keep =~ ^[1-9][0-9]*$ ]] || return 0
  cutoff=$(( EPOCHSECONDS - keep * 86400 )); newest=""
  # The last backup of each category and database stays, even if no new ones are made
  for db in "$BACKUP_DIR"/*/pg_*.dump.gpg; do [[ -f $db && ! -f ${db%/*}/FAILED ]] && safe["${db##*/}"]=$(basename "${db%/*}"); done
  for sc in docker web system; do d=$(latest_scope_backup "$sc"); [[ -n $d ]] && safe[$sc]=$d; done
  keep=" $newest ${safe[*]} "
  for d in $(local_backups); do
    if [[ $d =~ $TS_REGEX && $keep != *" $d "* ]] && (( $(ts_epoch "$d") < cutoff )); then
      info "Deleting old local backup $d"; rm -rf "${BACKUP_DIR:?}/${d:?}"
    fi
  done
  base=$(remote_base); [[ -n $base ]] || return 0
  while read -r d; do d=${d%/}
    if [[ $d =~ $TS_REGEX && $keep != *" $d "* ]] && (( $(ts_epoch "$d") < cutoff )); then
      info "Deleting old Google Drive backup $d"; rclone purge --drive-use-trash=false "$base/${d:?}" || return 1
    fi
  done < <(rclone lsf --dirs-only "$base/")
}
# shellcheck disable=SC2120   # the argument is passed through run_screen
backup_run() { # docker | web | system | db NAME | all (everything, as before version 2.0)
  local ts base failed db="" wait=(-w 3600) push="" scope=${1:-all}
  case $scope in docker|web|system|all) ;; db) db=$2; scope="db:$2" ;; *) err "Unknown backup: $1"; return 2 ;; esac
  [[ $scope == all ]] && push=$(conf_get "$BACKUP_CONF" PUSH_URL)      # from versions before 2.0; failures now go through Alerts
  [[ -t 1 ]] && wait=(-n)      # someone is watching: do not wait silently; schedules wait for each other
  ensure_backup_setup || return 1
  exec 9>/run/lock/server-manager-backup.lock
  flock "${wait[@]}" 9 || { err "Another backup or restore is running"; return 1; }
  BK_ERRORS=(); ts=$(date +%Y%m%d-%H%M%S)
  while [[ -e $BACKUP_DIR/$ts ]]; do sleep 1; ts=$(date +%Y%m%d-%H%M%S); done      # two backups in the same second
  BK_WORK="$BACKUP_DIR/$ts"
  trap 'bk_unpause' EXIT; trap 'bk_unpause; exit 130' INT TERM
  install -d -m 700 "$BK_WORK"; echo "Backup did not finish" >"$BK_WORK/FAILED"; : >"$BK_WORK/MANIFEST"
  if [[ $scope == all || -n $db ]] && pg_installed; then
    if ! pg_ready; then bk_error "PostgreSQL is not running"
    elif [[ -n $db ]] && ! pg_db_exists "$db"; then bk_error "database $db does not exist"
    else bk_postgres "$db"; fi
  fi
  if [[ $scope == all ]] && pg_native; then
    if ! pg_native_ready; then bk_error "PostgreSQL (apt) is not running"
    elif ! pg_installed; then PG_NATIVE=yes; bk_postgres; PG_NATIVE=no
    else # next to the Docker one, which may have databases with the same names
      info "PostgreSQL from apt, all databases"
      if PG_NATIVE=yes pg_exec pg_dumpall | encrypt_to "$BK_WORK/aptpg_all.sql.gpg"; then printf 'aptpg\tall\t-\n' >>"$BK_WORK/MANIFEST"; else bk_error "PostgreSQL (apt)"; fi
    fi
  fi
  if [[ $scope == all || $scope == docker ]] && have docker; then
    if docker info >/dev/null 2>&1; then bk_volumes; bk_apps; else bk_error "Docker is not running"; fi
  fi
  [[ $scope == all || $scope == web ]] && bk_web
  [[ $scope == all || $scope == system ]] && bk_system
  [[ $scope == all ]] || echo "$scope" >"$BK_WORK/SCOPE"
  ( cd "$BK_WORK" && sha256sum -- *.gpg MANIFEST >SHA256SUMS ) || bk_error "checksums"
  # An incomplete backup is uploaded together with its FAILED marker
  if (( ${#BK_ERRORS[@]} )); then printf '%s\n' "${BK_ERRORS[@]}" >"$BK_WORK/FAILED"; else rm -f "${BK_WORK:?}/FAILED"; fi
  base=$(remote_base)
  if [[ -n $base ]]; then
    info "Uploading to $base/$ts"
    rclone copy "$BK_WORK" "$base/$ts" || bk_error "upload to Google Drive"
  fi
  if (( ${#BK_ERRORS[@]} )); then
    failed=$(printf '%s; ' "${BK_ERRORS[@]}"); failed=${failed%; }
    echo "$failed" >"$BK_WORK/FAILED"
  else
    bk_retention || { failed="cleanup of old backups"; BK_ERRORS+=("$failed"); }
  fi
  trap - EXIT INT TERM; trap ':' INT; exec 9>&-
  if (( ${#BK_ERRORS[@]} )); then
    log "Backup $ts FAILED: $failed"; backup_notify down "Backup failed: $failed" "$push"
    if event_on backup_fail; then alert_send "BACKUP FAILED"$'\n'"- $(scope_title "$scope"): $failed" || warn "No alert was sent. Set up a channel in Alerts & Notifications."; fi
    err "Backup $ts has problems: $failed"; return 1
  fi
  log "Backup $ts ($scope) finished"; ok "Backup $ts of $(scope_title "$scope") ($(du -sh "$BK_WORK" | cut -f1))"
  if event_on backup_ok; then alert_send "BACKUP FINISHED"$'\n'"- $(scope_title "$scope"): $ts, $(du -sh "$BK_WORK" | cut -f1)" || true; fi
  backup_notify up "Backup $ts OK" "$push" || { err "Backup is fine, but the notification could not be sent"; return 1; }
}
do_schedule_backup() { # scope HH:MM|off ; one timer per category
  local u="server-manager-backup@$1"
  if [[ $2 == off ]]; then systemctl disable --now "$u.timer"; rm -f "/etc/systemd/system/$u.timer"; systemctl daemon-reload; return; fi
  cat >/etc/systemd/system/server-manager-backup@.service <<EOF
[Unit]
Description=Server Manager backup: %i
After=network-online.target docker.service
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$BIN_PATH backup %i
Nice=10
IOSchedulingClass=idle
EOF
  printf '[Unit]\nDescription=Daily backup: %s\n[Timer]\nOnCalendar=*-*-* %s:00\nPersistent=true\n[Install]\nWantedBy=timers.target\n' "$(scope_title "$1")" "$2" >"/etc/systemd/system/$u.timer"
  systemctl daemon-reload && systemctl enable "$u.timer" && systemctl restart "$u.timer" && systemctl list-timers "$u.timer" --no-pager | head -n 2
}
schedule_text() { # scope
  local t; t=$(sed -n 's/^OnCalendar=\*-\*-\* \(..:..\).*/\1/p' "/etc/systemd/system/server-manager-backup@$1.timer" 2>/dev/null)
  if [[ -n $t ]] && systemctl is-enabled --quiet "server-manager-backup@$1.timer" 2>/dev/null; then echo "daily at $t"; else echo off; fi
}
# --- restore ----------------------------------------------------------------
verify_backup() { ( cd "$1" && [[ -s SHA256SUMS ]] && sha256sum --quiet -c SHA256SUMS ); }
do_fetch_backup() { # timestamp
  install -d -m 700 "$BACKUP_DIR/$1" && rclone copy "$(remote_base)/$1" "$BACKUP_DIR/$1" && verify_backup "$BACKUP_DIR/$1"
}
# Restores into a new database first and swaps names only if that worked.
restore_pg() { # backup-dir database owner
  local db=$2 owner=$3 now st tmp old pub=revoke
  now=$(date +%y%m%d%H%M%S); tmp="${db:0:40}_new_$now"; old="${db:0:40}_old_$now"
  pg_ready || { err "PostgreSQL is not running"; return 1; }
  [[ $(pg_sql -c "select 1 from pg_roles where rolname = '$owner'") == 1 ]] || { err "User $owner does not exist. Restore 'PostgreSQL users' first."; return 1; }
  pg_db_exists "$db" && [[ $(pg_sql -c "select has_database_privilege('public', '$db', 'connect')") == t ]] && pub=keep
  pg_sql -c "create database \"$tmp\" owner \"$owner\" template template0" || return 1
  info "Loading the backup into $tmp"
  decrypt "$1/pg_$db.dump.gpg" | pg_exec_i pg_restore --exit-on-error -d "$tmp"; st=("${PIPESTATUS[@]}")
  if (( st[0] || st[1] )); then pg_sql -c "drop database \"$tmp\""; err "Restore failed. The existing database was not changed."; return 1; fi
  [[ $pub == revoke ]] && pg_sql -c "revoke connect, temporary on database \"$tmp\" from public"
  if pg_db_exists "$db"; then
    info "Switching databases"
    pg_sql -c "alter database \"$db\" allow_connections false" -c "select pg_terminate_backend(pid) from pg_stat_activity where datname = '$db'" >/dev/null && sleep 1
    pg_sql -c "alter database \"$db\" rename to \"$old\"" || { pg_sql -c "alter database \"$db\" allow_connections true"; return 1; }
    pg_sql -c "alter database \"$old\" allow_connections true"
    pg_sql -c "alter database \"$tmp\" rename to \"$db\"" || { pg_sql -c "alter database \"$old\" rename to \"$db\""; return 1; }
    info "The previous database was kept as $old. Delete it from Database Management when you no longer need it."
  else pg_sql -c "alter database \"$tmp\" rename to \"$db\""; fi
}
restore_pg_globals() { # backup-dir ; "already exists" messages are expected
  decrypt "$1/pg_globals.sql.gpg" | pg_exec_i psql -X -q 2>&1 | grep -v 'already exists'
  return "${PIPESTATUS[0]}"
}
restore_volume() { # backup-dir volume
  local v=$2 mp new old rc; local -a st run=()
  docker volume inspect "$v" >/dev/null 2>&1 || docker volume create "$v" >/dev/null || return 1
  mp=$(docker volume inspect -f '{{.Mountpoint}}' "$v"); [[ $mp == */_data && -d $mp ]] || { err "Unexpected volume location"; return 1; }
  new="${mp}.new-$(date +%s)"; old="${mp}.old-$(date +%Y%m%d-%H%M%S)"
  mkdir "$new" || return 1
  info "Unpacking the backup"
  decrypt "$1/vol_$v.tar.gz.gpg" | tar --numeric-owner --xattrs --acls -xpzf - -C "$new"; st=("${PIPESTATUS[@]}")
  if (( st[0] || st[1] )); then err "Restore failed. The volume was not changed. Partial files are in $new"; return 1; fi
  mapfile -t run < <(docker ps -q --filter "volume=$v")
  (( ${#run[@]} )) && { info "Stopping containers that use $v"; docker stop "${run[@]}" || return 1; }
  mv "$mp" "$old" && mv "$new" "$mp"; rc=$?
  (( ${#run[@]} )) && docker start "${run[@]}"
  info "The previous content was kept in $old. Delete it when you no longer need it."
  return "$rc"
}
restore_app() { # backup-dir app
  local a=$2 tmp st; valid_app "$a" || return 1
  install -d -m 750 "$APPS_DIR"; tmp=$(mktemp -d "$APPS_DIR/.restore-XXXXXX") || return 1
  decrypt "$1/app_$a.tar.gz.gpg" | tar --numeric-owner --xattrs --acls -xpzf - -C "$tmp"; st=("${PIPESTATUS[@]}")
  if (( st[0] || st[1] )) || [[ ! -d $tmp/$a ]]; then err "Restore failed. Nothing was changed."; return 1; fi
  if [[ -d $APPS_DIR/$a ]]; then
    install -d -m 700 "$BACKUP_DIR/replaced"; mv "$APPS_DIR/$a" "$BACKUP_DIR/replaced/$a-$(date +%Y%m%d-%H%M%S)" || return 1
    info "The previous files were moved to $BACKUP_DIR/replaced"
  fi
  mv "$tmp/$a" "$APPS_DIR/$a" && rmdir "$tmp" || return 1
  if pg_app_connected "$a"; then pg_join "$a" || warn "PostgreSQL is not running, so $a has no database yet"; fi
  app_action start "$a"
}
restore_config() { # backup-dir ; never overwrites live configuration
  local out st; out="$BACKUP_DIR/restored-config-$(date +%Y%m%d-%H%M%S)"; install -d -m 700 "$out"
  decrypt "$1/config.tar.gz.gpg" | tar --numeric-owner -xpzf - -C "$out"; st=("${PIPESTATUS[@]}")
  (( st[0] || st[1] )) && return 1
  info "Unpacked to $out. Copy back the files you need."
}
restore_aptpg() { # backup-dir ; only unpacks, because it would overwrite all databases at once
  local out; out="$BACKUP_DIR/restored-postgresql-apt-$(date +%Y%m%d-%H%M%S).sql"
  ( umask 077; decrypt "$1/aptpg_all.sql.gpg" >"$out" ) || { rm -f "${out:?}"; return 1; }
  info "Unpacked to $out"; info "Load it into an empty PostgreSQL with: sudo -u postgres psql < FILE"
}
restore_web() { # backup-dir ; puts Nginx, certificates and /var/www back, and keeps the current ones
  local tmp old p st
  tmp=$(mktemp -d "$BACKUP_DIR/.web-XXXXXX") || return 1
  decrypt "$1/web.tar.gz.gpg" | tar --numeric-owner -xpzf - -C "$tmp"; st=("${PIPESTATUS[@]}")
  (( st[0] || st[1] )) && { rm -rf "${tmp:?}"; err "The backup could not be unpacked. Nothing was changed."; return 1; }
  old="$BACKUP_DIR/replaced/web-$(date +%Y%m%d-%H%M%S)"; install -d -m 700 "$old"
  for p in etc/nginx etc/letsencrypt "${SITES_DIR#/}" var/www; do
    [[ -e $tmp/$p ]] || continue
    if [[ -e /$p ]]; then mkdir -p "$old/$(dirname "$p")" && mv "/$p" "$old/$p"; fi
    mkdir -p "/$(dirname "$p")" && mv "$tmp/$p" "/$p"
  done
  rm -rf "${tmp:?}"
  if have nginx && nginx -t; then systemctl reload nginx; info "Restored. The previous files are in $old"; return 0; fi
  err "Nginx rejects the restored settings, so the previous ones are put back"
  for p in etc/nginx etc/letsencrypt "${SITES_DIR#/}" var/www; do [[ -e $old/$p ]] && { rm -rf "/${p:?}"; mv "$old/$p" "/$p"; }; done
  have nginx && nginx -t && systemctl reload nginx; return 1
}
do_restore() { # dir kind name extra
  local rc
  exec 9>/run/lock/server-manager-backup.lock; flock -n 9 || { err "A backup is running. Try again later."; return 1; }
  case $2 in
    globals) restore_pg_globals "$1" ;; pg) restore_pg "$1" "$3" "$4" ;; vol) restore_volume "$1" "$3" ;;
    app) restore_app "$1" "$3" ;; web) restore_web "$1" ;; aptpg) restore_aptpg "$1" ;; config) restore_config "$1" ;; *) false ;;
  esac; rc=$?
  exec 9>&-; return $rc
}
backup_state() { # timestamp -> size and what it holds
  local w=""
  if [[ -f $BACKUP_DIR/$1/FAILED ]]; then echo INCOMPLETE; return; fi
  backup_has "$1" docker && w+="Docker "; backup_has "$1" web && w+="websites "; backup_has "$1" system && w+="settings "
  compgen -G "$BACKUP_DIR/$1/pg_*.dump.gpg" >/dev/null && w+="databases"
  echo "$(du -sh "$BACKUP_DIR/$1" | cut -f1), ${w:-empty}"
}
# The key is shown once, because without it nobody can restore anything.
need_backup_setup() { [[ -s $BACKUP_KEY ]] && return 0; run_screen "Prepare backups" ensure_backup_setup || return 1; show_backup_key; }
# Restores what belongs to one category from one of its backups
wizard_restore() { # docker | web | system
  local sc=$1 src ts dir line n o
  src=local
  if gd_connected && [[ -n $(remote_base) ]]; then src=$(ui_menu "Restore" "Where is the backup?" local "On this server" cloud "In Google Drive") || return; fi
  if [[ $src == cloud ]]; then
    clear; echo "Reading Google Drive ..."
    ts=$(rclone lsf -R --files-only "$(remote_base)/" 2>/dev/null | awk -F/ -v p="$(scope_files "$sc" | sed 's/\./[.]/g; s/\*/.*/g; s/ /|/g')" '$2 ~ "^(" p ")$" { print $1 }' | sort -ru | sed 's/$/\tin Google Drive/' |
      ui_pick "Google Drive backups" "Backups of: $(scope_title "$sc"). Choose one (year-month-day - time)") || return
    run_screen "Download backup $ts" do_fetch_backup "$ts" || return
  else
    ts=$(for n in $(scope_backups "$sc"); do printf '%s\t%s\n' "$n" "$(backup_state "$n")"; done | ui_pick "Backups" "Backups of: $(scope_title "$sc"). Choose one (year-month-day - time)") || return
  fi
  dir="$BACKUP_DIR/$ts"
  run_screen "Verify backup $ts" verify_backup "$dir" || return
  src=$(find "$dir" -maxdepth 1 -name '*.gpg' -size +0 -printf '%s %p\n' | sort -n | awk 'NR == 1 { sub(/^[0-9]+ /, ""); print }')
  decrypt "$src" >/dev/null 2>&1 || { ui_msg "Wrong key" "This backup was made with a different encryption key.\nUse 'Backup settings > Enter an existing encryption key' first."; return; }
  while line=$(awk -F'\t' -v sc="$sc" '
      sc == "docker" && $1 == "vol" { print $1 "|" $2 "|-\tVolume " $2 } sc == "docker" && $1 == "app" { print $1 "|" $2 "|-\tApp files " $2 }
      sc == "web" && $1 == "web" { print "web|-|-\tNginx, certificates and website files (put back; the current ones are kept aside)" }
      sc == "system" && $1 == "config" { print "config|-|-\tServer settings (unpacked to a separate folder to copy from)" }
      sc == "system" && $1 == "aptpg" { print "aptpg|-|-\tPostgreSQL from apt (to a separate file)" }' "$dir/MANIFEST" |
      ui_pick "Restore from $ts" "Choose what to restore. Current data is kept next to it."); do
    IFS='|' read -r src n o <<<"$line"
    case $src in
      vol) ui_type_to_confirm "The volume $n will be replaced by the backup. Containers using it stop for a moment." "$n" || continue ;;
      app) ui_type_to_confirm "The compose and .env files of $n will be replaced, and the app is started." "$n" || continue ;;
      web) ui_type_to_confirm "Nginx settings, certificates and /var/www are replaced by the backup of $ts.\nThe current ones are moved to $BACKUP_DIR/replaced." "web" || continue ;;
      *) ui_yesno "Restore" "Continue?" yes || continue ;;
    esac
    run_screen "Restore $src $n" do_restore "$dir" "$src" "$n" "$o"
  done
}
backup_report() { # scope
  local d r; r=$(remote_base)
  echo "What:          $(scope_title "$1")"
  echo "Schedule:      $(schedule_text "$1")"
  echo "Keep:          $(conf_get "$BACKUP_CONF" KEEP_DAYS 7) days (the newest one always stays)"
  echo "Google Drive:  ${r:-not connected}"
  echo "Failures sent: $(alert_channels) (Alerts & Notifications)"
  echo; echo "Backups in $BACKUP_DIR:"
  for d in $(local_backups); do backup_has "$d" "$1" || continue
    printf '  %s  %-7s %s\n' "$d" "$(du -sh "$BACKUP_DIR/$d" | cut -f1)" "$([[ -f $BACKUP_DIR/$d/FAILED ]] && echo "FAILED: $(cat "$BACKUP_DIR/$d/FAILED")" || echo OK)"; done
}
show_backup_key() {
  { echo "Encryption key of your backups:"; echo; cat "$BACKUP_KEY"; echo; echo
    echo "Store it in a password manager, outside this server."; echo "Without it, nobody can restore the backups."; } | ui_text "Backup encryption key"
}
# Settings shared by the backups of every category
menu_backup_settings() {
  local c v
  need_backup_setup || return
  while c=$(ui_menu "Backup settings" "Shared by the backups of Docker, databases, websites and server settings" \
      gdrive "Google Drive (rclone): copy backups to your Google account - $(gd_status | cut -d, -f1)" keep "Days backups are kept - $(conf_get "$BACKUP_CONF" KEEP_DAYS 7)" \
      pause "Pause apps while their data is copied - $(conf_get "$BACKUP_CONF" PAUSE yes)" showkey "Show the encryption key (needed to restore anywhere)" setkey "Enter an existing encryption key (on a new server)"); do
    case $c in
      gdrive) menu_gdrive ;;
      keep)
        v=$(ui_input "Keep backups" "Number of days, on this server and in Google Drive:" "$(conf_get "$BACKUP_CONF" KEEP_DAYS 7)") || continue
        if [[ $v =~ ^[1-9][0-9]{0,3}$ ]]; then conf_set "$BACKUP_CONF" KEEP_DAYS "$v"; else ui_msg "Invalid" "Enter a number of days."; fi ;;
      pause) if [[ $(conf_get "$BACKUP_CONF" PAUSE yes) == yes ]]; then v=no; else v=yes; fi
        conf_set "$BACKUP_CONF" PAUSE "$v"
        ui_msg "Pause apps: $v" "yes = apps freeze while their volumes are copied; the copy is consistent.\nno = no interruption, but files being written may be damaged in the copy." ;;
      showkey) show_backup_key ;;
      setkey)
        ui_yesno "Encryption key" "Use this on a new server to read old backups. The current key is kept as a .old file. Continue?" || continue
        v=$(ui_password "Encryption key" "Paste the key:") && [[ -n $v ]] || continue
        cp -p "$BACKUP_KEY" "$BACKUP_KEY.old-$(date +%s)"; ( umask 077; printf '%s' "$v" >"$BACKUP_KEY" ); log "Backup key replaced"; ui_msg "Saved" "The key was replaced." ;;
    esac
  done
}
backup_what() { # scope -> what the backup of a category contains
  case $1 in
    docker) echo "All Docker volumes (the data of apps and tools) and the files of the apps in $APPS_DIR. Databases have their own backup." ;;
    web) echo "Nginx settings, the sites of this tool, SSL certificates and the website files in /var/www." ;;
    system) echo "Settings of this server: this tool, Docker, fail2ban, SSH, cron, kernel settings, monitoring tools, rclone." ;;
  esac
}
menu_backup() { # docker | web | system
  local sc=$1 c v
  need_backup_setup || return
  while c=$(ui_menu "Backup: $(scope_title "$sc")" "WHAT: $(backup_what "$sc")
WHERE: encrypted, in $BACKUP_DIR$([[ -n $(remote_base) ]] && echo ", and a copy in your Google Drive" || echo ". No copy outside this server yet: 'gdrive'").
Last backup: $(latest_scope_backup "$sc" | grep . || echo none)   Schedule: $(schedule_text "$sc")" \
      run "Back up now" restore "Restore from a backup" schedule "Daily automatic backup - $(schedule_text "$sc")" list "List of backups" \
      gdrive "Google Drive (rclone): copy outside this server - $(gd_status | cut -d, -f1)" settings "Backup settings: days kept, encryption key"); do
    case $c in
      run) run_screen "Back up: $(scope_title "$sc")" backup_run "$sc" ;;
      restore) wizard_restore "$sc" ;;
      schedule)
        v=$(ui_input "Schedule" "Daily time in 24-hour format (03:00), or 'off'. Server time now: $(date '+%H:%M')" "03:00") || continue
        if [[ $v == off || $v =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then run_screen "Daily backup: $v" do_schedule_backup "$sc" "$v"; else ui_msg "Invalid" "Use a time like 03:00."; fi ;;
      list) backup_report "$sc" | ui_text "Backups: $(scope_title "$sc")" ;;
      gdrive) menu_gdrive ;;
      settings) menu_backup_settings ;;
    esac
  done
}