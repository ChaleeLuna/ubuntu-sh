# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Events: which happenings send a message. Each one is on or off (EV_<NAME> in
# alerts.conf). The problem checks of alerts_check, the backups, the SSH login
# hook and the journal reader (every minute) all ask event_on first.
# ---------------------------------------------------------------------------
# name|default|title, in the order of the menu
EVENTS=(
  "ssh|on|Someone logs in over SSH"
  "attack|on|Someone tries to get in (fail2ban ban, many wrong passwords)"
  "sudo|off|Someone uses sudo"
  "backup_fail|on|A backup failed (any category, also PostgreSQL)"
  "backup_ok|off|A backup finished (any category, also PostgreSQL)"
  "cron_fail|on|A scheduled job failed"
  "cron_start|off|A scheduled job started"
  "cron_end|off|A scheduled job finished"
  "reboot|on|The server was restarted"
  "disk|on|A disk is almost full"
  "ram|on|RAM is almost full"
  "load|on|The server is overloaded or ran out of memory"
  "containers|on|A container crashed, is unhealthy or Docker stopped"
  "services|on|A service failed"
  "certs|on|A certificate expires soon"
  "websites|on|A website does not work"
  "clock|on|The server clock is wrong"
  "updates|on|Security updates are waiting"
  "reboot_needed|on|A reboot is needed after updates"
  "tunnel|on|The Cloudflare Tunnel is down"
  "backup_missing|on|No good backup in the last 26 hours"
  "app_versions|on|New versions of apps (once a day)"
  "sm_version|on|A new version of server-manager"
)
event_default() { local e; for e in "${EVENTS[@]}"; do [[ ${e%%|*} == "$1" ]] && { e=${e#*|}; echo "${e%%|*}"; return; }; done; echo off; }
event_title() { local e; for e in "${EVENTS[@]}"; do [[ ${e%%|*} == "$1" ]] && { echo "${e##*|}"; return; }; done; }
event_on() { # name -> 0 when it sends a message
  local k="EV_${1^^}" v
  v=$(conf_get "$ALERT_CONF" "$k")
  # Settings from before version 2.7.0
  if [[ -z $v ]]; then
    case $1 in
      ssh) v=$(conf_get "$ALERT_CONF" SSH_LOGIN); [[ $v == yes ]] && v=on; [[ $v == no ]] && v=off ;;
      app_versions) v=$(conf_get "$ALERT_CONF" UPDATES); [[ $v == yes ]] && v=on; [[ $v == no ]] && v=off ;;
    esac
  fi
  [[ ${v:-$(event_default "$1")} == on ]]
}
event_set() { # name on|off
  [[ $2 == on || $2 == off ]] || return 1
  conf_set "$ALERT_CONF" "EV_${1^^}" "$2"
  case $1 in
    ssh) conf_set "$ALERT_CONF" SSH_LOGIN "$([[ $2 == on ]] && echo yes || echo no)"
         if [[ $2 == on ]]; then login_alert_add; else login_alert_remove; fi ;;
    app_versions) conf_set "$ALERT_CONF" UPDATES "$([[ $2 == on ]] && echo yes || echo no)" ;;
  esac
  log "Event $1 $2"
}
event_of_check() { # key of a problem line -> event name
  local k=${1#!}; k=${k%%:*}
  case $k in
    disk) echo disk ;; ram) echo ram ;; load|oom) echo load ;; ctr|docker) echo containers ;; unit) echo services ;;
    cert) echo certs ;; site) echo websites ;; clock) echo clock ;; updates) echo updates ;; reboot) echo reboot_needed ;;
    tunnel) echo tunnel ;; backup) echo backup_missing ;; *) echo "" ;;
  esac
}
events_filter() { # problem lines on stdin -> only those whose event is on
  local k t e
  while IFS=$'\t' read -r k t; do
    [[ -n $k ]] || continue
    e=$(event_of_check "$k")
    [[ -z $e ]] || event_on "$e" || continue
    printf '%s\t%s\n' "$k" "$t"
  done
}

menu_events() {
  local c e n items
  while :; do
    items=()
    for e in "${EVENTS[@]}"; do n=${e%%|*}; items+=("$n" "[$(event_on "$n" && echo "on " || echo off)] ${e##*|}"); done
    c=$(ui_menu "Events" "Choose what sends a message to $(alert_channels). Select a line to turn it on or off." "${items[@]}") || return 0
    if event_on "$c"; then event_set "$c" off; else event_set "$c" on; fi
  done
}

# --- events from the journal and the fail2ban log, read every minute ---------
EVENTS_UNIT="server-manager-events"
EVENTS_ATTACK_SECS=1800     # one "someone tries to get in" message per 30 minutes
EVENTS_FAILS=20             # failed SSH logins in 5 minutes that count as an attack

events_timer_on() {
  printf '[Unit]\nDescription=Server Manager: messages about events in the logs\n[Service]\nType=oneshot\nExecStart=%s alerts events\n' "$BIN_PATH" >"/etc/systemd/system/$EVENTS_UNIT.service"
  printf '[Unit]\nDescription=Server Manager: read the logs for events every minute\n[Timer]\nOnBootSec=1min\nOnUnitActiveSec=1min\nAccuracySec=10s\n[Install]\nWantedBy=timers.target\n' >"/etc/systemd/system/$EVENTS_UNIT.timer"
  systemctl daemon-reload && systemctl enable --now "$EVENTS_UNIT.timer" >/dev/null 2>&1
}
events_timer_off() {
  systemctl disable --now "$EVENTS_UNIT.timer" >/dev/null 2>&1
  rm -f "/etc/systemd/system/$EVENTS_UNIT.service" "/etc/systemd/system/$EVENTS_UNIT.timer"; systemctl daemon-reload
}
# After an update or install: what a newer version expects to be in place
after_update() {
  if alerts_active; then
    [[ -f /etc/systemd/system/$EVENTS_UNIT.timer ]] || events_timer_on
    if event_on ssh && ! login_alert_installed; then login_alert_add; fi
  fi
  speedtest_ensure
  return 0
}
events_attack() { # message ; at most one in EVENTS_ATTACK_SECS
  local f="$CONF_DIR/events.attack" last
  event_on attack || return 0
  last=$(cat "$f" 2>/dev/null)
  [[ $last =~ ^[0-9]+$ ]] && (( EPOCHSECONDS - last < EVENTS_ATTACK_SECS )) && return 0
  echo "$EPOCHSECONDS" >"$f"
  alert_send "SOMEONE TRIES TO GET IN: $1"
}
events_fail2ban() { # new "Ban" lines of the fail2ban log since the last one seen
  local f="$CONF_DIR/events.f2b" last new
  [[ -r /var/log/fail2ban.log ]] || return 0
  last=$(cat "$f" 2>/dev/null)
  new=$(awk -v s="$last" '/ Ban / && substr($0, 1, 23) > s' /var/log/fail2ban.log)
  [[ -n $new ]] || return 0
  tail -n 1 <<<"$new" | cut -c1-23 >"$f"
  [[ -n $last ]] || return 0      # first run: only remember where we are
  awk '{ j = $0; sub(/.*\[/, "", j); sub(/\].*/, "", j); print $NF " (" j ")" }' <<<"$new" | sort -u | head -n 5 |
    while read -r a; do events_attack "fail2ban banned $a"; done
}
events_failed_logins() { # many wrong passwords in 5 minutes
  local n ip
  n=$(journalctl -t sshd -t sshd-session --since "-5min" --no-pager -o cat 2>/dev/null | grep -E 'Failed password|Invalid user' | tee /tmp/sm-events-fails.$$ | wc -l)
  if (( n >= EVENTS_FAILS )); then
    ip=$(tail -n 1 /tmp/sm-events-fails.$$ | grep -oE 'from [0-9a-fA-F.:]+' | cut -d' ' -f2)
    events_attack "$n failed SSH logins in 5 minutes, latest from ${ip:-unknown}"
  fi
  rm -f "/tmp/sm-events-fails.$$"
}
events_scan() { # from the timer: journal lines since the saved cursor
  local f="$CONF_DIR/events.cursor" cur out next lines
  install -d -m 700 "$CONF_DIR"
  exec 6>/run/lock/server-manager-events.lock; flock -n 6 || return 0
  cur=$(cat "$f" 2>/dev/null)
  if [[ -z $cur ]]; then
    # First run: start from now, so old lines send nothing
    journalctl -n 0 --show-cursor -q --no-pager 2>/dev/null | sed -n 's/^-- cursor: //p' >"$f"
    events_fail2ban; exec 6>&-; return 0
  fi
  # After a long pause (cursor older than an hour), only the last hour
  local from=(--after-cursor "$cur")
  (( EPOCHSECONDS - $(stat -c %Y "$f") > 3600 )) && from=(--since "-1h")
  out=$(journalctl "${from[@]}" --show-cursor --no-pager -o json --output-fields=SYSLOG_IDENTIFIER,MESSAGE 2>/dev/null)
  next=$(sed -n 's/^-- cursor: //p' <<<"$out" | tail -n 1)
  [[ -n $next ]] && echo "$next" >"$f"
  lines=$(grep -v '^-- cursor: ' <<<"$out" | jq -r 'select(.MESSAGE != null) | [(.SYSLOG_IDENTIFIER // ""), (.MESSAGE | if type == "array" then implode else . end)] | @tsv' 2>/dev/null)
  events_fail2ban
  events_failed_logins
  [[ -n $lines ]] || { exec 6>&-; return 0; }
  # Scheduled jobs of server-manager: started (cron) and finished (their own log tag)
  if event_on cron_start; then
    awk -F'\t' '$1 == "CRON" && $2 ~ /CMD \(flock -n \/usr\/local\/lib\/server-manager\/jobs\// { j = $2; sub(/.*jobs\//, "", j); sub(/ .*/, "", j); print j }' <<<"$lines" | sort -u |
      while read -r j; do alert_send "JOB STARTED: $j"; done
  fi
  awk -F'\t' '$1 ~ /^sm-job-/ && $2 ~ /^finished with exit code [0-9]+$/ { j = $1; sub(/^sm-job-/, "", j); c = $2; sub(/.* /, "", c); print j " " c }' <<<"$lines" | sort -u |
    while read -r j c; do
      if [[ $c == 0 ]]; then event_on cron_end && alert_send "JOB FINISHED: $j"
      else event_on cron_fail && alert_send "JOB FAILED: $j (exit code $c)"; fi
    done
  # sudo: one message per user and minute, with the first 5 commands
  if event_on sudo; then
    awk -F'\t' '$1 == "sudo" && $2 ~ /COMMAND=/ { u = $2; sub(/^ +/, "", u); sub(/ .*/, "", u); c = $2; sub(/.*COMMAND=/, "", c)
        if (!(u in n)) order[++k] = u
        if (++n[u] <= 5) list[u] = list[u] (n[u] > 1 ? "; " : "") substr(c, 1, 200) }
      END { for (i = 1; i <= k; i++) { u = order[i]; print u "\t" n[u] "\t" list[u] (n[u] > 5 ? "; and " n[u] - 5 " more" : "") } }' <<<"$lines" |
      while IFS=$'\t' read -r u n c; do
        if (( n == 1 )); then alert_send "SUDO: $u ran $c"; else alert_send "SUDO: $u ran $n commands: $c"; fi
      done
  fi
  exec 6>&-
}
