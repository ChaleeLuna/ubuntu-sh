# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Optimization, one category at a time
#
# A category NAME consists of opt_rows_NAME (compares now with recommended),
# do_opt_NAME and do_unopt_NAME. The values from before are kept in OPT_DIR, so
# every category can be undone. Values that are already better are not lowered.
# ---------------------------------------------------------------------------
readonly OPT_DIR="$CONF_DIR/optimize"
readonly OPT_NGINX_HTTP="/etc/nginx/conf.d/server-manager-performance.conf"
readonly OPT_NGINX_MAIN="/etc/nginx/modules-enabled/99-server-manager-performance.conf"   # the only include at the top level
readonly OPT_CLEAN_UNIT="server-manager-docker-cleanup"
readonly OPT_APT_CONF="/etc/apt/apt.conf.d/52server-manager-autoclean"

ram_mb() { awk '/^MemTotal/ { print int($2 / 1024) }' /proc/meminfo; }
opt_title() {
  case $1 in memory) echo "Memory and file limits" ;; network) echo "Network" ;; nginx) echo "Nginx" ;; postgres) echo "PostgreSQL" ;;
    docker) echo "Docker cleanup" ;; disk) echo "Disk" ;; esac
}
opt_available() { case $1 in nginx) have nginx ;; postgres) pg_ready ;; docker) have docker ;; *) true ;; esac; }
opt_row() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4"; }      # setting now recommended ok|change
opt_state() { # "ok" or the number of settings to change
  local n; opt_available "$1" || { echo "not available"; return; }
  n=$("opt_rows_$1" | awk -F'\t' '$4 == "change"' | wc -l)
  if (( n == 0 )); then echo "optimized"; else echo "$n of $("opt_rows_$1" | wc -l) can be improved"; fi
}
opt_table() { { printf 'SETTING\tNOW\tRECOMMENDED\t\n'; "opt_rows_$1" | awk -F'\t' -v OFS='\t' '{ print $1, $2, $3, $4 == "ok" ? "ok" : "<- change" }'; } | column -t -s $'\t'; }

# --- kernel settings ---------------------------------------------------------
# "KEY MODE VALUE": set = exactly this, min = at least this
opt_sysctl() {
  case $1 in
    memory)
      # A value chosen in RAM Management > Swap wins
      grep -qs swappiness /etc/sysctl.d/99-server-manager.conf || echo "vm.swappiness set 10"
      echo "vm.vfs_cache_pressure set 50"
      echo "vm.dirty_background_ratio set 5"
      echo "vm.dirty_ratio set 15"
      echo "fs.inotify.max_user_instances min 1024"
      echo "fs.inotify.max_user_watches min 524288" ;;
    network)
      if [[ -e /sys/module/tcp_bbr ]] || modinfo tcp_bbr >/dev/null 2>&1; then
        echo "net.core.default_qdisc set fq"
        echo "net.ipv4.tcp_congestion_control set bbr"
      fi
      echo "net.core.somaxconn min 4096"
      echo "net.ipv4.tcp_max_syn_backlog min 4096"
      echo "net.ipv4.tcp_slow_start_after_idle set 0"
      echo "net.ipv4.tcp_fastopen set 3"
      echo "net.ipv4.tcp_mtu_probing set 1"
      echo "net.core.rmem_max min 7500000"
      echo "net.core.wmem_max min 7500000" ;;
  esac
}
opt_sysctl_rows() {
  local k m v now
  while read -r k m v; do
    now=$(sysctl -n "$k" 2>/dev/null) || continue
    if [[ $now == "$v" ]] || { [[ $m == min ]] && (( now >= v )); }; then opt_row "$k" "$now" "$now" ok; else opt_row "$k" "$now" "$v" change; fi
  done < <(opt_sysctl "$1")
}
do_sysctl_opt() { # category
  local f="/etc/sysctl.d/90-server-manager-$1.conf" k now v s
  install -d -m 700 "$OPT_DIR"
  [[ $1 == network ]] && modinfo tcp_bbr >/dev/null 2>&1 && { modprobe tcp_bbr; echo tcp_bbr >/etc/modules-load.d/server-manager.conf; }
  [[ -f $f ]] || printf '# Managed by server-manager (Optimization)\n' >"$f"
  while IFS=$'\t' read -r k now v s; do
    [[ $s == change ]] || continue
    [[ -n $(conf_get "$OPT_DIR/$1.before" "$k") ]] || conf_set "$OPT_DIR/$1.before" "$k" "$now"
    sed -i "/^${k//./\\.} = /d" "$f"; echo "$k = $v" >>"$f"
  done < <(opt_sysctl_rows "$1")
  sysctl -p "$f"
}
undo_sysctl_opt() { # category
  local k v
  rm -f "/etc/sysctl.d/90-server-manager-${1:?}.conf"; [[ $1 == network ]] && rm -f /etc/modules-load.d/server-manager.conf
  if [[ -f $OPT_DIR/$1.before ]]; then while IFS='=' read -r k v; do sysctl -w "$k=$v"; done <"$OPT_DIR/$1.before"; fi
  rm -f "${OPT_DIR:?}/$1.before"
}
opt_rows_memory() { opt_sysctl_rows memory; }
opt_rows_network() { opt_sysctl_rows network; }
do_opt_memory() { do_sysctl_opt memory; }
do_opt_network() { do_sysctl_opt network; }
do_unopt_memory() { undo_sysctl_opt memory; }
do_unopt_network() { undo_sysctl_opt network; }

# --- Nginx -------------------------------------------------------------------
opt_rows_nginx() {
  local c v
  c=$(nginx -T 2>/dev/null)
  v=$(sed -n 's/^[[:space:]]*worker_connections[[:space:]]*\([0-9]*\);.*/\1/p' <<<"$c" | head -n 1); v=${v:-512}
  if (( v >= 4096 )); then opt_row "Connections per worker" "$v" "$v" ok; else opt_row "Connections per worker" "$v" 4096 change; fi
  v=$(sed -n 's/^[[:space:]]*worker_rlimit_nofile[[:space:]]*\([0-9]*\);.*/\1/p' <<<"$c" | head -n 1)
  if (( ${v:-0} >= 8192 )); then opt_row "Open files per worker" "$v" "$v" ok; else opt_row "Open files per worker" "${v:-system default}" 16384 change; fi
  if match -E '^[[:space:]]*gzip_types.*(javascript|json)' <<<"$c"; then opt_row "Compress CSS, JS, JSON, SVG" yes yes ok; else opt_row "Compress CSS, JS, JSON, SVG" "HTML only" yes change; fi
}
do_opt_nginx() {
  local bak rc=0 v main=/etc/nginx/nginx.conf rows
  rows=$(opt_rows_nginx); bak=$(mktemp) || return 1; cp -p "$main" "$bak"
  install -d -m 700 "$OPT_DIR"
  if match -P '^Connections.*\tchange$' <<<"$rows"; then
    v=$(sed -n 's/^[[:space:]]*worker_connections[[:space:]]*\([0-9]*\);.*/\1/p' "$main" | head -n 1)
    if [[ -n $v ]]; then
      [[ -f $OPT_DIR/nginx.before ]] || conf_set "$OPT_DIR/nginx.before" worker_connections "$v"
      sed -i -E 's/^([[:space:]]*worker_connections[[:space:]]+)[0-9]+;/\14096;/' "$main"
    fi
  fi
  match -P '^Open files.*\tchange$' <<<"$rows" && printf '# Managed by server-manager (Optimization)\nworker_rlimit_nofile 16384;\n' >"$OPT_NGINX_MAIN"
  match -P '^Compress.*\tchange$' <<<"$rows" && cat >"$OPT_NGINX_HTTP" <<'EOF'
# Managed by server-manager (Optimization)
gzip_vary on;
gzip_proxied any;
gzip_comp_level 5;
gzip_min_length 1024;
gzip_types text/plain text/css text/xml text/javascript application/javascript application/json application/manifest+json application/xml application/rss+xml image/svg+xml font/ttf font/otf;
EOF
  nginx -t && systemctl reload nginx || rc=1
  if (( rc )); then mv -f "$bak" "$main"; rm -f "${OPT_NGINX_HTTP:?}" "${OPT_NGINX_MAIN:?}"; err "Nginx did not accept the settings, probably because you set some of them yourself. Everything was put back."; return 1; fi
  rm -f "${bak:?}"
}
do_unopt_nginx() {
  local v; v=$(conf_get "$OPT_DIR/nginx.before" worker_connections)
  rm -f "${OPT_NGINX_HTTP:?}" "${OPT_NGINX_MAIN:?}"
  [[ -z $v ]] || sed -i -E "s/^([[:space:]]*worker_connections[[:space:]]+)4096;/\1$v;/" /etc/nginx/nginx.conf
  rm -f "${OPT_DIR:?}/nginx.before"; nginx -t && systemctl reload nginx
}

# --- PostgreSQL --------------------------------------------------------------
clamp() { local v=$1; (( v < $2 )) && v=$2; (( v > $3 )) && v=$3; echo "$v"; }
opt_pg_values() { # "NAME VALUE", memory in MB; based on RAM and on what else runs here
  local ram shared; ram=$(ram_mb)
  if [[ $(conf_get "$CONF_DIR/main.conf" PG_PROFILE shared) == dedicated ]]; then
    shared=$(clamp $(( ram / 4 )) 128 16384); echo "effective_cache_size $(( ram * 3 / 4 ))MB"; echo "work_mem $(clamp $(( (ram - shared) / 200 )) 4 128)MB"
  else
    shared=$(clamp $(( ram / 8 )) 128 4096); echo "effective_cache_size $(( ram * 2 / 5 ))MB"; echo "work_mem $(clamp $(( (ram - shared) / 400 )) 4 64)MB"
  fi
  echo "shared_buffers ${shared}MB"
  echo "maintenance_work_mem $(clamp $(( ram / 16 )) 64 1024)MB"
  echo "max_wal_size $( (( $(df --output=avail -BM /var | tail -n1 | tr -dc '0-9') > 20480 )) && echo 2048MB || echo 1024MB)"
  echo "random_page_cost 1.1"            # SSD
  echo "effective_io_concurrency 200"    # SSD
  echo "wal_compression on"
}
opt_rows_postgres() {
  local k v now b
  while read -r k v; do
    now=$(pg_sql -c "show $k"); b=$v
    [[ $v == *MB ]] && b=$(( ${v%MB} * 1048576 ))
    if [[ $(pg_sql -c "select case when current_setting('$k') ~ '(kB|MB|GB|TB)\$' then pg_size_bytes(current_setting('$k'))::text else current_setting('$k') end") == "$b" || ( $k == wal_compression && $now != off ) ]]; then opt_row "$k" "$now" "$now" ok
    else opt_row "$k" "$now" "$v" change; fi
  done < <(opt_pg_values)
}
pg_auto_conf() { # where the settings file is on this server, outside the container
  docker inspect "$PG_BOX" -f '{{range .Mounts}}{{if eq .Type "volume"}}{{.Destination}} {{.Source}}{{"\n"}}{{end}}{{end}}' | awk -v d="$(pg_sql -c 'show data_directory')" '$1 != "" && index(d, $1) == 1 { print $2 substr(d, length($1) + 1) "/postgresql.auto.conf"; exit }'
}
pg_restart_wait() { local i; dc_pg restart || return 1; for i in {1..45}; do pg_ready && return 0; sleep 1; done; return 1; }
pg_change_settings() { # "NAME VALUE" lines on stdin; an empty value resets
  local f bak k v; f=$(pg_auto_conf); [[ -f $f ]] || { err "The settings file was not found"; return 1; }
  bak=$(mktemp) || return 1; cp -p "$f" "$bak"
  while read -r k v; do
    if [[ -n $v ]]; then pg_sql -c "alter system set $k = '$v'"; else pg_sql -c "alter system reset $k"; fi || { cat "$bak" >"$f"; rm -f "${bak:?}"; err "$k was not accepted"; return 1; }
  done
  info "Restarting PostgreSQL"
  if ! pg_restart_wait; then cat "$bak" >"$f"; pg_restart_wait; rm -f "${bak:?}"; err "PostgreSQL did not start with the new settings. The old ones are back."; return 1; fi
  rm -f "${bak:?}"
}
do_opt_postgres() {
  local k now v s old changes=""
  install -d -m 700 "$OPT_DIR"; touch "$OPT_DIR/postgres.before"
  while IFS=$'\t' read -r k now v s; do
    [[ $s == change ]] || continue
    old=$(pg_sql -c "select setting from pg_file_settings where name = '$k' and sourcefile like '%postgresql.auto.conf' order by seqno desc limit 1")
    grep -q "^$k=" "$OPT_DIR/postgres.before" || echo "$k=$old" >>"$OPT_DIR/postgres.before"
    changes+="$k $v"$'\n'
  done < <(opt_rows_postgres)
  [[ -n $changes ]] || { info "Nothing to change"; return 0; }
  printf '%s' "$changes" | pg_change_settings
}
do_unopt_postgres() {
  [[ -s $OPT_DIR/postgres.before ]] || { info "Nothing to undo"; return 0; }
  sed 's/=/ /' "$OPT_DIR/postgres.before" | pg_change_settings && rm -f "${OPT_DIR:?}/postgres.before"
}

# --- Docker and disk ---------------------------------------------------------
opt_rows_docker() {
  local s; s=$(docker system df --format '{{.Type}}: {{.Reclaimable}}' 2>/dev/null | grep -E '^(Images|Build)' | paste -sd' ')
  if systemctl is-enabled --quiet "$OPT_CLEAN_UNIT.timer" 2>/dev/null; then opt_row "Weekly cleanup" on on ok; else opt_row "Weekly cleanup" off on change; fi
  opt_row "Can be freed now" "${s:-unknown}" "-" ok
}
do_opt_docker() {
  cat >"/etc/systemd/system/$OPT_CLEAN_UNIT.service" <<EOF
[Unit]
Description=Delete Docker images and build cache that were not used for a week
[Service]
Type=oneshot
ExecStart=$(command -v docker) image prune -af --filter until=168h
ExecStart=$(command -v docker) builder prune -af --filter until=168h
EOF
  printf '[Unit]\nDescription=Weekly Docker cleanup\n[Timer]\nOnCalendar=Sun *-*-* 04:30:00\nRandomizedDelaySec=15m\nPersistent=true\n[Install]\nWantedBy=timers.target\n' >"/etc/systemd/system/$OPT_CLEAN_UNIT.timer"
  systemctl daemon-reload && systemctl enable --now "$OPT_CLEAN_UNIT.timer"
}
do_unopt_docker() { systemctl disable --now "$OPT_CLEAN_UNIT.timer"; rm -f "/etc/systemd/system/${OPT_CLEAN_UNIT:?}".{timer,service}; systemctl daemon-reload; }
opt_rows_disk() {
  if systemctl is-enabled --quiet fstrim.timer 2>/dev/null; then opt_row "Weekly TRIM for SSDs" on on ok; else opt_row "Weekly TRIM for SSDs" off on change; fi
  if apt-config dump 2>/dev/null | match -E 'APT::Periodic::AutocleanInterval "[1-9]'; then opt_row "Delete old package files" on on ok; else opt_row "Delete old package files" off weekly change; fi
}
do_opt_disk() {
  install -d -m 700 "$OPT_DIR"
  if ! systemctl is-enabled --quiet fstrim.timer; then conf_set "$OPT_DIR/disk.before" fstrim off; systemctl enable --now fstrim.timer || return 1; fi
  apt-config dump | match -E 'APT::Periodic::AutocleanInterval "[1-9]' || printf '// Managed by server-manager (Optimization)\nAPT::Periodic::AutocleanInterval "7";\n' >"$OPT_APT_CONF"
}
do_unopt_disk() {
  rm -f "${OPT_APT_CONF:?}"
  if [[ $(conf_get "$OPT_DIR/disk.before" fstrim) == off ]]; then systemctl disable --now fstrim.timer; fi
  rm -f "${OPT_DIR:?}/disk.before"
}

# --- services most servers do not need ---------------------------------------
opt_services() { # "UNIT<TAB>WHAT"
  printf '%s\t%s\n' ModemManager "Mobile modems" multipathd "Storage with several paths (SAN)" udisks2 "Mounting disks on a desktop" snapd "Snap packages" \
    avahi-daemon "Finding printers and devices" cups "Printing" bluetooth "Bluetooth" apport "Crash reports to Ubuntu" whoopsie "Crash reports to Ubuntu"
}
opt_service_needed() { # unit -> reason, if it must stay on
  case $1 in
    multipathd) have dmsetup && dmsetup ls --target multipath 2>/dev/null | match -v 'No devices' && echo "a disk uses it" ;;
    snapd) have snap && snap list 2>/dev/null | match -v '^Name' && echo "snaps are installed: $(snap list 2>/dev/null | awk 'NR > 1 { print $1 }' | paste -sd' ')" ;;
  esac
  return 0
}
opt_service_units() { local s; s=$(systemctl show -p TriggeredBy --value "$1.service" 2>/dev/null); echo "$1.service $s" | xargs; }
opt_service_list() { # only units that exist: "UNIT<TAB>STATE WHAT"
  local u w m s
  while IFS=$'\t' read -r u w; do
    [[ $(systemctl show -p LoadState --value "$u.service") == loaded ]] || continue
    s=off; m=""
    if systemctl is-active --quiet "$u.service" || systemctl is-enabled --quiet "$u.service" 2>/dev/null; then
      s=on; m=$(systemctl show -p MemoryCurrent --value "$u.service"); if [[ $m =~ ^[0-9]+$ ]]; then m=$(human "$m"); else m=""; fi
    fi
    printf '%s\t%-3s %6s  %s\n' "$u" "$s" "$m" "$w"
  done < <(opt_services)
}
do_opt_service() { # off|on unit
  local -a u; read -ra u <<<"$(opt_service_units "$2")"
  if [[ $1 == off ]]; then systemctl disable --now "${u[@]}"; else systemctl enable --now "${u[@]}"; fi
}
menu_opt_services() {
  local u r
  while u=$(opt_service_list | ui_pick "Unneeded services" "Most servers do not need these. Choose one to switch it off or on again."); do
    if systemctl is-active --quiet "$u.service" || systemctl is-enabled --quiet "$u.service" 2>/dev/null; then
      r=$(opt_service_needed "$u"); [[ -z $r ]] || { ui_msg "Needed" "$u must stay on: $r"; continue; }
      ui_yesno "Switch off" "Switch $u off, also after a reboot? You can switch it on again here." yes && run_screen "Switch off $u" do_opt_service off "$u"
    else run_screen "Switch on $u" do_opt_service on "$u"; fi
  done
}

# --- menus -------------------------------------------------------------------
opt_note() {
  case $1 in
    memory) echo "Keeps apps in RAM instead of swap and lets more apps watch files." ;;
    network) echo "Faster transfers on slow or distant connections (BBR) and more waiting connections." ;;
    nginx) echo "More visitors at the same time and smaller downloads. Nginx reloads without downtime." ;;
    postgres) echo "Fits the memory settings to this server ($(ram_mb) MB RAM). PostgreSQL restarts for a few seconds." ;;
    docker) echo "Every Sunday: deletes images and build cache that no container uses and that are older than a week.\nVolumes and containers are never touched." ;;
    disk) echo "Keeps SSDs fast and removes old package files." ;;
  esac
}
menu_opt_category() { # category
  local c k=$1 t v items; t=$(opt_title "$1")
  opt_available "$k" || { ui_msg "$t" "$t is not installed or not running."; return; }
  while :; do
    items=(show "Compare now with recommended" apply "Apply the recommended settings" undo "Undo: back to the settings from before")
    [[ $k == postgres ]] && items+=(profile "Database use: $(conf_get "$CONF_DIR/main.conf" PG_PROFILE shared) (shared or dedicated server)")
    [[ $k == docker ]] && items+=(now "Clean up now")
    c=$(ui_menu "Optimize: $t" "$(opt_state "$k")\n$(opt_note "$k")" "${items[@]}") || return
    case $c in
      show) opt_table "$k" | ui_text "$t" ;;
      apply) ui_yesno "$t" "$(opt_note "$k")\n\nApply the recommended settings?" yes && run_screen "Optimize: $t" "do_opt_$k" && log "Optimized $k" ;;
      undo) ui_yesno "Undo" "Put back the settings from before the optimization?" && run_screen "Undo: $t" "do_unopt_$k" && log "Optimization of $k undone" ;;
      profile) v=$(ui_menu "Database use" "What else runs on this server?" shared "Apps and the database together" dedicated "Almost only the database: gives it more memory") && conf_set "$CONF_DIR/main.conf" PG_PROFILE "$v" ;;
      now) ui_yesno "Clean up" "Delete all images that no container uses, and the build cache? They are downloaded or built again when needed." && run_screen "Clean up Docker" sh -c 'docker image prune -af && docker builder prune -af' ;;
    esac
  done
}
do_opt_safe() { # without any downtime
  local c rc=0
  for c in memory network disk nginx; do
    opt_available "$c" || continue
    info "$(opt_title "$c")"; "do_opt_$c" || rc=1
  done
  log "Optimized memory, network, disk and Nginx: exit $rc"; return $rc
}
opt_report() {
  local c
  for c in memory network nginx postgres docker disk; do
    echo "[$(opt_title "$c")]"; if opt_available "$c"; then opt_table "$c"; else echo "not installed or not running"; fi; echo
  done
}
menu_optimize() {
  local c
  while c=$(ui_menu "Performance Optimization" "Each category can be undone" \
      safe "Apply everything that needs no downtime" report "Compare all settings" \
      memory "Memory and file limits - $(opt_state memory)" network "Network - $(opt_state network)" nginx "Nginx - $(opt_state nginx)" \
      postgres "PostgreSQL - $(opt_state postgres)" docker "Docker cleanup - $(opt_state docker)" disk "Disk - $(opt_state disk)" \
      services "Unneeded services"); do
    case $c in
      safe) ui_yesno "Optimize" "Apply the recommended settings for memory, network, disk and Nginx?\n\nNothing is restarted. PostgreSQL, Docker cleanup and services stay as they are." yes && run_screen "Optimize" do_opt_safe ;;
      report) opt_report | ui_text "Optimization" ;;
      services) menu_opt_services ;;
      *) menu_opt_category "$c" ;;
    esac
  done
}
