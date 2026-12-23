# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Entry points
# ---------------------------------------------------------------------------
usage() {
  cat <<EOF
$TITLE $SM_VERSION

  server-manager                      Open the menu
  server-manager live                 Live status
  server-manager app list             List apps
  server-manager app status APP       Also: logs, start, stop, restart
  server-manager app deploy APP [DIR] Build and start the newest version (DIR: copy the code from there first)

Administrators only:
  server-manager audit                Security audit
  server-manager backup docker        Back up Docker volumes and apps (also: web, system, all)
  server-manager backup db NAME       Back up one database now
  server-manager alerts check         Check for problems and send alerts
  server-manager speedtest run        Measure the internet speed now
  server-manager web-uninstall [keep|purge]  Remove the web dashboard
  server-manager update check         Is there a newer version? (exit 10 = yes)
  server-manager update install       Install the newest version (signed) from GitHub
  server-manager update rollback      Go back to the version before
  server-manager install              Install or update $BIN_PATH

For developers:
  server-manager bundle               Print the program as one file
EOF
}
cli_app() { # runs as root
  case ${1:-} in
    list) app_list ;;
    status|logs|start|stop|restart|redeploy)
      [[ $# -eq 2 ]] || { usage >&2; return 2; }
      valid_app "$2" || { err "Invalid app name"; return 2; }
      app_action "$1" "$2" ;;
    deploy)
      [[ $# -eq 2 || $# -eq 3 ]] || { usage >&2; return 2; }
      valid_app "$2" || { err "Invalid app name"; return 2; }
      if [[ $# -eq 3 ]]; then
        deploy_source_ok "$3" || { err "Only administrators and the GitHub runner may deploy from a folder"; return 2; }
        app_exists "$2" || waiting_app "$2" || { err "Unknown app: $2"; return 2; }
        do_app_deploy "$2" "$3"
      else
        app_exists "$2" || { err "Unknown app: $2"; return 2; }
        do_app_deploy "$2"
      fi ;;
    *) usage >&2; return 2 ;;
  esac
}
as_root() { if [[ $EUID -eq 0 ]]; then "$BIN_PATH" "$@"; else sudo -n "$BIN_PATH" "$@"; fi; }
menu_deploy() {
  local c a st
  while c=$({ printf 'live\tLive status\n'; as_root app list 2>/dev/null | tail -n +2 | awk '{ n = $1; $1 = ""; print n "\t" $0 }'; } | ui_pick "Apps (deploy)" "Choose an app"); do
    [[ $c == live ]] && { as_root live; continue; }
    a=$c
    while st=$(as_root app list | awk -v a="$a" '$1 == a { $1 = ""; print }')
      c=$(ui_menu "App: $a" "Status:$st" status "Show containers" logs "Show logs" start "Start" stop "Stop" restart "Restart" deploy "Deploy: build and start the newest version"); do
      case $c in
        status|logs) clear; as_root app "$c" "$a" 2>&1 | ui_text "$a: $c" ;;
        stop) ui_yesno "Stop" "Stop $a?" && run_screen "Stop $a" as_root app stop "$a" ;;
        *) run_screen "${c^} $a" as_root app "$c" "$a" ;;
      esac
    done
  done
}
# Prints the whole program as one file. Works without root, also on macOS.
make_bundle() {
  local line m skip=no
  if [[ $SM_BUNDLED == yes ]]; then cat "$(readlink -f "$0")"; return; fi
  while IFS= read -r line; do
    case $line in
      "# BEGIN MODULES"*)
        skip=yes; printf '# Generated from the files in lib/. Edit those, not this file.\nSM_BUNDLED=yes\n'
        for m in "${SM_MODULES[@]}"; do echo; cat "$SM_DIR/lib/$m.sh" || return 1; done ;;
      "# END MODULES"*) skip=no ;;
      *) [[ $skip == yes ]] || printf '%s\n' "$line" ;;
    esac
  done <"$SM_DIR/server-manager.sh"
}
do_self_install() {
  local tmp rc=0
  [[ $(readlink -f "$0") == "$BIN_PATH" ]] && return 0
  tmp=$(mktemp) || return 1
  if make_bundle >"$tmp" && [[ -s $tmp ]] && bash -n "$tmp"; then
    install -o root -g root -m 755 "$tmp" "$BIN_PATH" && log "Installed version $SM_VERSION" || rc=1
    # An installed dashboard of another version is updated along; accounts and sessions stay
    if (( rc == 0 )) && web_installed && [[ $(web_version) != "$SM_VERSION" ]]; then info "Updating the web dashboard to $SM_VERSION"; do_web_install >/dev/null || warn "The web dashboard could not be updated"; fi
    (( rc == 0 )) && after_update
  else err "Could not build the installable file"; rc=1; fi
  rm -f "${tmp:?}"; return "$rc"
}
install_is_current() { make_bundle | cmp -s - "$BIN_PATH"; }
# One main menu entry per module; a category opens the menus that belong together.
cat_menu() { # title text tag function description [tag function description...]
  local t=$1 x=$2 c i; shift 2; local -a fn=() items=()
  while (( $# )); do items+=("$1" "$3"); fn+=("$1=$2"); shift 3; done
  while c=$(ui_menu "$t" "$x" "${items[@]}"); do
    for i in "${fn[@]}"; do [[ ${i%%=*} == "$c" ]] && "${i#*=}"; done
  done
  return 0
}
menu_cat_web() { cat_menu "Website & Domain Management" "How people and you reach the apps" \
  nginx menu_nginx "Nginx & SSL: domains, certificates, visitor report" \
  cloudflare menu_cloudflare "Cloudflare Tunnel: public, without open ports" \
  tailscale menu_tailscale "Tailscale: private, only your own devices" \
  backup menu_backup_web "Backup & restore: Nginx, certificates, website files"; }
menu_backup_web() { menu_backup web; }
menu_backup_system() { menu_backup system; }
menu_cat_monitor() { cat_menu "Monitoring" "Watch what happens on the server" \
  live live_status "Live status" \
  tools menu_tools "Dashboards: Uptime Kuma, Beszel, Dozzle" \
  logs menu_logs "Log Manager: sizes and limits" \
  services menu_services "Services (systemctl)" \
  speed menu_speedtest "Internet speed (speedtest, daily at 04:00)"; }
menu_cat_system() { cat_menu "System Settings & Maintenance" "Base settings and maintenance" \
  settings menu_system "Hostname, timezone, activity log" \
  selfupdate menu_selfupdate "Updates of server-manager (version $SM_VERSION)" \
  cron menu_cron "Scheduled jobs (cron)" \
  backup menu_backup_system "Backup & restore: server settings" \
  bsettings menu_backup_settings "Backup settings: Google Drive (rclone), days kept, encryption key" \
  uninstall menu_uninstall "Uninstall programs and apps" \
  reboot menu_reboot "Reboot"; }
menu_main() {
  local c
  while c=$(ui_menu "$TITLE" "Logged in as ${SUDO_USER:-root}$([[ -f /run/reboot-required ]] && echo '   *** REBOOT REQUIRED ***')" \
      1 "Live Status (CPU, RAM, websites right now)" 2 "App Management" 3 "Docker Management" 4 "Database Management (PostgreSQL)" \
      5 "Website & Domain Management (Nginx, Cloudflare, Tailscale)" 6 "Network Tests (DNS, speed, route, certificates)" 7 "Port Management" \
      8 "Security (firewall, updates, scans)" 9 "SSH Management" 10 "User & Group Management" 11 "Monitoring (dashboards, log sizes, services)" \
      12 "Web Dashboard (read-only, phone and PC)" 13 "Log Viewer (sudo history, logins, errors, network, apps)" 14 "Alerts & Notifications" \
      15 "Disk Management" 16 "RAM Management" 17 "Performance Optimization" 18 "System Settings & Maintenance" 19 "GitHub Actions Runners"); do
    case $c in
      1) live_status ;; 2) menu_apps ;; 3) menu_docker ;; 4) menu_postgres ;; 5) menu_cat_web ;; 6) menu_network ;; 7) menu_ports ;; 8) menu_security ;; 9) menu_ssh ;;
      10) menu_users ;; 11) menu_cat_monitor ;; 12) menu_web ;; 13) menu_logview ;; 14) menu_alerts ;; 15) menu_disk ;; 16) menu_ram ;; 17) menu_optimize ;; 18) menu_cat_system ;; 19) menu_runners ;;
    esac
  done
  clear
}
main() {
  # Restricted role: decided by the account that called sudo, and fails closed
  if [[ $EUID -eq 0 && -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then
    id "$SUDO_USER" >/dev/null 2>&1 || die "Unknown user"
    if in_group "$SUDO_USER" "$DEPLOY_GROUP"; then ROLE=deploy; fi
  fi
  case ${1:-} in help|-h|--help) usage; return ;; version|--version) echo "$SM_VERSION"; return ;; bundle) make_bundle; return ;; esac

  if [[ $EUID -ne 0 ]]; then
    if in_group "$(id -un)" "$DEPLOY_GROUP"; then
      if [[ $# -gt 0 ]]; then as_root "$@"; return; fi
      [[ -t 0 && -t 1 ]] || die "The menu needs a terminal. Run 'server-manager help' for commands."
      trap ':' INT; menu_deploy; clear; return
    fi
    exec sudo -- /bin/bash "$(readlink -f "$0")" "$@"
  fi

  if [[ $ROLE == deploy ]]; then
    case ${1:-} in
      "") trap ':' INT; menu_deploy ;;
      app) shift; cli_app "$@" ;;
      live) live_status ;;
      *) log "Refused for deploy user: ${1//[^a-z-]/}"; die "Not allowed for deploy users" ;;
    esac
    return
  fi

  grep -qi '^ID=ubuntu' /etc/os-release || die "This tool supports Ubuntu only"
  case ${1:-} in
    app) shift; cli_app "$@"; return ;;
    live) live_status; return ;;
    audit) security_audit; (( A_FAIL == 0 )); return ;;
    backup)
      case ${2:-} in run|all) backup_run all ;; docker|web|system) backup_run "$2" ;; db) [[ ${3:-} =~ $DB_FILE_REGEX ]] || { usage >&2; return 2; }; backup_run db "$3" ;; *) usage >&2; return 2 ;; esac
      return ;;
    install) do_self_install; return ;;
    web-collect) web_collect; return ;;
    update)
      case ${2:-} in
        check) update_latest || return 1; update_report; if version_newer "$UPD_VERSION" "$SM_VERSION"; then return 10; fi; return 0 ;;
        install) do_update_install; return ;;
        rollback) do_update_rollback; return ;;
        *) usage >&2; return 2 ;;
      esac ;;
    speedtest) [[ ${2:-} == run ]] || { usage >&2; return 2; }; do_speedtest; return ;;
    web-update) after_update; if web_installed && [[ $(web_version) != "$SM_VERSION" ]]; then do_web_install >/dev/null; fi; return ;;
    web-uninstall) [[ ${2:-keep} =~ ^(keep|purge)$ ]] || { usage >&2; return 2; }; do_web_uninstall "${2:-keep}"; return ;;
    alerts)
      case ${2:-} in
        check) alerts_check; return ;;
        events) events_scan; return ;;      # from its timer, every minute
        ssh-login) do_login_alert "${3:-}" "${4:-}"; return ;;   # from the PAM hook
        *) usage >&2; return 2 ;;
      esac ;;
    ssh-undo) do_unharden_ssh; return ;;
    ssh-port-undo) do_undo_ssh_port; return ;;
    "") ;;
    *) usage >&2; return 2 ;;
  esac
  [[ -t 0 && -t 1 ]] || die "The menu needs a terminal. Run 'server-manager help' for commands."
  have whiptail || apt_install whiptail || die "Could not install whiptail"
  install -d -m 700 "$CONF_DIR" "$SITES_DIR"
  if ! install_is_current; then
    if [[ ! -e $BIN_PATH ]] || ui_yesno "Update" "Replace the installed server-manager with this version ($SM_VERSION)?" yes; then do_self_install || die "Could not install $BIN_PATH"; fi
  fi
  trap ':' INT
  menu_main
}
