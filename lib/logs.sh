# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Log manager: size limits for containers, the system journal and log files
# ---------------------------------------------------------------------------
readonly LOGROTATE_CONF="$CONF_DIR/logrotate.conf"
readonly JOURNAL_CONF="/etc/systemd/journald.conf.d/server-manager.conf"
readonly DOCKER_LOG_FILES=3

log_limit() { # docker|journal|file -> for example 10M
  case $1 in
    docker) conf_get "$CONF_DIR/main.conf" LOG_DOCKER 10M ;;
    journal) conf_get "$CONF_DIR/main.conf" LOG_JOURNAL 500M ;;
    file) conf_get "$CONF_DIR/main.conf" LOG_FILE_SIZE 100M ;;
  esac
}
valid_log_size() { [[ $1 =~ ^[1-9][0-9]{0,4}[MG]$ ]]; }

do_limit_docker_logs() { # keeps all other daemon settings
  local f=/etc/docker/daemon.json tmp size live=true
  have jq || apt_install jq || return 1
  size=$(log_limit docker); size=${size,,}
  # Swarm refuses to start together with live-restore
  [[ $(docker info -f '{{.Swarm.LocalNodeState}}' 2>/dev/null) == active ]] && live=false
  mkdir -p /etc/docker; tmp=$(mktemp) || return 1
  if [[ -s $f ]]; then cp -p "$f" "$f.bak"; else echo '{}' >"$f"; fi
  jq --arg s "$size" --arg n "$DOCKER_LOG_FILES" --argjson live "$live" \
    '. + {"log-driver": "json-file", "log-opts": ((."log-opts" // {}) + {"max-size": $s, "max-file": $n})} | if $live then . + {"live-restore": true} else . end' "$f" >"$tmp" ||
    { rm -f "${tmp:?}"; err "$f is not valid JSON"; return 1; }
  dockerd --validate --config-file "$tmp" || { rm -f "${tmp:?}"; return 1; }
  if cmp -s "$tmp" "$f"; then rm -f "${tmp:?}"; return 0; fi
  install -m 644 "$tmp" "$f"; rm -f "${tmp:?}"
  systemctl reset-failed docker 2>/dev/null
  if ! systemctl restart docker; then
    if [[ -f $f.bak ]]; then cp -p "$f.bak" "$f"; else echo '{}' >"$f"; fi
    systemctl restart docker; return 1
  fi
  info "New containers keep at most $DOCKER_LOG_FILES x $size of logs"
}
# Containers whose own setting differs from the current limit: "NAME PROJECT LIMIT"
containers_without_limit() {
  local size; size=$(log_limit docker)
  have docker && docker ps -aq | xargs -r docker inspect -f '{{.Name}} {{or (index .Config.Labels "com.docker.compose.project") "-"}} {{or (index .HostConfig.LogConfig.Config "max-size") "none"}} {{.HostConfig.LogConfig.Type}}' |
    awk -v s="${size,,}" '$4 == "json-file" && $3 != s { sub("^/", "", $1); print $1, $2, $3 }'
}
do_recreate_for_logs() { # applies the limit to existing containers; data in volumes stays
  local p rc=0
  while read -r p; do
    info "Recreating $p"
    case $p in
      "$PG_BOX") dc_pg up -d --force-recreate </dev/null && pg_up </dev/null || rc=1 ;;
      sm-*) dc_tool "${p#sm-}" up -d --force-recreate </dev/null && app_wait_healthy "$p" || rc=1 ;;
      *) if app_exists "$p"; then dc "$p" up -d --force-recreate </dev/null && app_wait_healthy "$p" || rc=1
         else warn "$p was not created with this tool. Recreate it yourself to apply the limit."; fi ;;
    esac
  done < <(containers_without_limit | awk '{ print $2 }' | sort -u)
  return $rc
}
do_limit_journal() {
  mkdir -p "$(dirname "$JOURNAL_CONF")"
  printf '# Managed by server-manager\n[Journal]\nSystemMaxUse=%s\n' "$(log_limit journal)" >"$JOURNAL_CONF"
  systemctl restart systemd-journald && journalctl --vacuum-size="$(log_limit journal)"
}
# Ubuntu rotates these files once a day or week, whatever their size. This adds an
# hourly size check; with its own state file it does not disturb the normal schedule.
do_limit_files() {
  local size; size=$(log_limit file)
  have logrotate || apt_install logrotate || return 1
  install -d -m 700 "$CONF_DIR"
  cat >"$LOGROTATE_CONF" <<EOF
# Managed by server-manager
su root adm
size $size
missingok
notifempty
compress
delaycompress
sharedscripts

/var/log/nginx/*.log {
    rotate 14
    create 0640 www-data adm
    postrotate
        invoke-rc.d nginx rotate >/dev/null 2>&1 || true
    endscript
}
/var/log/syslog /var/log/auth.log /var/log/kern.log /var/log/ufw.log {
    rotate 4
    create 0640 syslog adm
    postrotate
        /usr/lib/rsyslog/rsyslog-rotate >/dev/null 2>&1 || true
    endscript
}
$LOG_FILE {
    rotate 4
    create 0640 root root
}
EOF
  chmod 644 "$LOGROTATE_CONF"
  cat >/etc/systemd/system/server-manager-logs.service <<EOF
[Unit]
Description=Limit the size of log files
[Service]
Type=oneshot
ExecStart=/usr/sbin/logrotate --state /var/lib/logrotate/server-manager.status $LOGROTATE_CONF
EOF
  cat >/etc/systemd/system/server-manager-logs.timer <<'EOF'
[Unit]
Description=Hourly log size check
[Timer]
OnCalendar=hourly
RandomizedDelaySec=300
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload && systemctl enable --now server-manager-logs.timer && systemctl start server-manager-logs.service
}
do_apply_log_limits() {
  info "Log files: rotate at $(log_limit file)"; do_limit_files || return 1
  info "System journal: at most $(log_limit journal)"; do_limit_journal || return 1
  if have dockerd; then info "Containers: $DOCKER_LOG_FILES x $(log_limit docker) each"; do_limit_docker_logs || return 1; fi
}
container_log_sizes() { # "BYTES NAME LIMIT", largest first
  local n p m b
  docker ps -aq | xargs -r docker inspect -f '{{.Name}} {{.LogPath}} {{or (index .HostConfig.LogConfig.Config "max-size") "none"}}' | while read -r n p m; do
    b=$(du -cb "$p"* 2>/dev/null | tail -n 1 | cut -f 1); echo "${b:-0} ${n#/} $m"
  done | sort -rn
}
log_report() {
  local b n m f
  echo "Limits"; printf '  %-18s %s\n' "Containers" "$DOCKER_LOG_FILES x $(log_limit docker) each" "System journal" "$(log_limit journal)  ($([[ -f $JOURNAL_CONF ]] && echo active || echo 'NOT SET'))" \
    "Log files" "$(log_limit file)  ($(systemctl is-active --quiet server-manager-logs.timer && echo 'checked hourly' || echo 'NOT SET'))"
  echo; echo "Used now"; echo "  System journal     $(journalctl --disk-usage 2>/dev/null | grep -oE '[0-9.]+[KMGT]' | head -n 1)"; echo "  /var/log in total  $(du -sh /var/log 2>/dev/null | cut -f1)"
  if have docker; then echo; echo "Containers                                   SIZE  LIMIT PER FILE"
    container_log_sizes | while read -r b n m; do printf '  %-38s %8s  %s\n' "$n" "$(human "$b")" "$m"; done; fi
  echo; echo "Largest log files"
  find /var/log -xdev -type f -not -path '/var/log/journal/*' -printf '%s %p\n' 2>/dev/null | sort -rn | head -n 12 | while read -r b f; do printf '  %8s  %s\n' "$(human "$b")" "$f"; done
}
do_empty_container_log() { # container ; Docker appends, so it keeps writing from the start
  local p; p=$(docker inspect -f '{{.LogPath}}' "$1"); [[ $p == /var/lib/docker/containers/*-json.log && -f $p ]] || { err "This container does not use a log file"; return 1; }
  truncate -s 0 "$p" && find "$(dirname "$p")" -maxdepth 1 -name "$(basename "$p").*" -type f -delete
}
wizard_log_limits() {
  local d j f
  d=$(ui_input "Containers" "Largest log file per container (10M, 1G). Docker keeps $DOCKER_LOG_FILES of them:" "$(log_limit docker)") || return
  j=$(ui_input "System journal" "Largest total size of the system journal:" "$(log_limit journal)") || return
  f=$(ui_input "Log files" "Rotate Nginx and system log files when they reach:" "$(log_limit file)") || return
  d=${d^^} j=${j^^} f=${f^^}
  valid_log_size "$d" && valid_log_size "$j" && valid_log_size "$f" || { ui_msg "Invalid" "Use a whole number followed by M or G, for example 50M."; return; }
  ui_yesno "Apply" "Containers:      $DOCKER_LOG_FILES x $d each\nSystem journal:  $j (older entries are deleted)\nLog files:       $f each\n\nDocker restarts if its limit changes, which can interrupt apps briefly. Continue?" yes || return
  conf_set "$CONF_DIR/main.conf" LOG_DOCKER "$d"; conf_set "$CONF_DIR/main.conf" LOG_JOURNAL "$j"; conf_set "$CONF_DIR/main.conf" LOG_FILE_SIZE "$f"
  run_screen "Apply log limits" do_apply_log_limits && offer_recreate
}
offer_recreate() {
  local l; l=$(containers_without_limit | awk '{ print "  " $1 }' | head -n 15)
  [[ -n $l ]] || return 0
  ui_yesno "Existing containers" "These containers still use their old log limit:\n\n$l\n\nRecreate them now? Each app is offline for a few seconds. Data in volumes is kept." && run_screen "Apply the limit to containers" do_recreate_for_logs
}
menu_logs() {
  local c n
  while c=$(ui_menu "Log Manager" "Containers $DOCKER_LOG_FILES x $(log_limit docker)   Journal $(log_limit journal)   Files $(log_limit file)" \
      usage "Show log sizes" limits "Set size limits" recreate "Apply the limit to existing containers" empty "Empty the log of a container" \
      shrink "Shrink the logs to the limits now" view "Read a log file"); do
    case $c in
      usage) clear; log_report | ui_text "Logs" ;;
      limits) wizard_log_limits ;;
      recreate) if [[ -n $(containers_without_limit) ]]; then offer_recreate; else ui_msg "Containers" "All containers already use the current limit."; fi ;;
      empty)
        need_docker || continue
        n=$(container_log_sizes | while read -r b n _; do printf '%s\t%s\n' "$n" "$(human "$b")"; done | ui_pick "Container logs" "Empty which log?") || continue
        ui_yesno "Empty" "Delete all log entries of $n? The container keeps running." && run_screen "Empty the log of $n" do_empty_container_log "$n" ;;
      shrink) if [[ -f $LOGROTATE_CONF ]]; then run_screen "Shrink logs" sh -c "journalctl --vacuum-size=$(log_limit journal); systemctl start server-manager-logs.service"; else ui_msg "Logs" "Set the size limits first."; fi ;;
      view)
        n=$(find /var/log -xdev -type f -size +0 -not -path '/var/log/journal/*' \( -name '*.log' -o -name syslog \) -printf '%p\t%s\n' 2>/dev/null | sort | while IFS=$'\t' read -r f b; do printf '%s\t%s\n' "$f" "$(human "$b")"; done | ui_pick "Log files" "Newest entries first") || continue
        tail -n 500 "$n" | tac | tr -d '\000-\010\013-\037' | ui_text "$(basename "$n")" ;;
    esac
  done
}
