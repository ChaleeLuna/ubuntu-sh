# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Services (systemctl) and reboot
# ---------------------------------------------------------------------------
# Stopping one of these can cut off access to the server
service_is_critical() { [[ $1 =~ ^(ssh|sshd|dbus|dbus-broker|polkit|networking|NetworkManager|systemd-.*|user@.*|getty@.*|serial-getty@.*|cloud-init.*)\.(service|socket)$ ]]; }
list_services() { # failed|running|all|TEXT -> "UNIT<TAB>STATE DESCRIPTION"
  local filter=()
  case $1 in failed) filter=(--state=failed) ;; running) filter=(--state=running) ;; *) filter=(--all) ;; esac
  systemctl list-units --type=service --no-legend --plain --no-pager "${filter[@]}" |
    awk -v q="$([[ $1 =~ ^(failed|running|all)$ ]] || printf '%s' "$1")" 'q == "" || index(tolower($0), tolower(q)) { u = $1; s = $4; $1 = $2 = $3 = $4 = ""; sub(/^ +/, ""); printf "%s\t%-8s %s\n", u, s, substr($0, 1, 50) }'
}
menu_service() { # unit
  local u=$1 c
  while c=$(ui_menu "$u" "State: $(systemctl is-active "$u")    Starts at boot: $(systemctl is-enabled "$u" 2>/dev/null)" \
      status "Show status" logs "Show logs" restart "Restart" start "Start" stop "Stop" enable "Start at boot: on" disable "Start at boot: off"); do
    case $c in
      status) systemctl status "$u" --no-pager -l -n 20 2>&1 | ui_text "$u" ;;
      logs) journalctl -u "$u" -n 300 -r --no-pager 2>/dev/null | ui_text "$u logs (newest first)" ;;
      stop|disable)
        service_is_critical "$u" && { ui_msg "Refused" "You could lose access to the server without $u."; continue; }
        ui_yesno "${c^}" "${c^} $u?" && run_screen "${c^} $u" systemctl "$c" "$u" ;;
      restart) ui_yesno "Restart" "Restart $u?" yes && run_screen "Restart $u" systemctl restart "$u" ;;
      *) run_screen "${c^} $u" systemctl "$c" "$u" ;;
    esac
  done
}
menu_services() {
  local c u
  while c=$(ui_menu "Services" "Failed services: $(list_services failed | wc -l)" \
      running "Running services" failed "Failed services" search "Find a service by name" all "All services" timers "Scheduled system timers"); do
    case $c in
      timers) systemctl list-timers --all --no-pager | ui_text "Timers"; continue ;;
      search) c=$(ui_input "Find a service" "Part of the name (nginx, docker, ssh):") && [[ -n $c ]] || continue ;;
    esac
    while u=$(list_services "$c" | ui_pick "Services" "Select a service to see its status or control it"); do menu_service "$u"; done
  done
}
scheduled_reboot() { # readable time of a planned reboot, empty if there is none
  local f=/run/systemd/shutdown/scheduled us
  [[ -f $f ]] || return 0
  us=$(sed -n 's/^USEC=//p' "$f"); [[ -n $us ]] && date -d "@$(( us / 1000000 ))" '+%F %H:%M'
}
menu_reboot() {
  local c v s
  while s=$(scheduled_reboot)
    c=$(ui_menu "Reboot" "Uptime: $(uptime -p | sed 's/^up //')\nReboot needed for updates: $([[ -f /run/reboot-required ]] && echo YES || echo no)\nPlanned reboot: ${s:-none}" \
      now "Reboot now" at "Reboot at a set time" cancel "Cancel the planned reboot"); do
    case $c in
      now) ui_yesno "Reboot" "Reboot the server now?\nSites are offline for about a minute. Containers with a restart policy come back by themselves." && { log "Reboot"; systemctl reboot; clear; exit 0; } ;;
      at)
        v=$(ui_input "Planned reboot" "Time in 24-hour format (04:00). If it has passed today, it runs tomorrow.\nServer time now: $(date '+%H:%M')" "04:00") || continue
        if [[ $v =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then run_screen "Plan reboot at $v" shutdown -r "$v"; else ui_msg "Invalid" "Use a time like 04:00."; fi ;;
      cancel) run_screen "Cancel the planned reboot" shutdown -c ;;
    esac
  done
}
