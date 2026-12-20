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
