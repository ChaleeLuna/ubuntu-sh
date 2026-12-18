# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Updates: security updates now, all updates, and the automatic updates of
# Ubuntu (unattended-upgrades), with an optional reboot at a chosen time.
# ---------------------------------------------------------------------------
readonly UU_CONF="/etc/apt/apt.conf.d/52server-manager-unattended"
readonly UU_TIMER_DROPIN="/etc/systemd/system/apt-daily-upgrade.timer.d/server-manager.conf"

auto_updates_on() { apt-config dump 2>/dev/null | match 'APT::Periodic::Unattended-Upgrade "1"' && systemctl is-enabled --quiet unattended-upgrades 2>/dev/null; }
uu_value() { apt-config dump 2>/dev/null | sed -n "s/^Unattended-Upgrade::$1 \"\\(.*\\)\";/\\1/p" | tail -n 1; }
update_time() { if [[ -f $UU_TIMER_DROPIN ]]; then sed -n 's/^OnCalendar=\*-\*-\* \(..:..\).*/\1/p' "$UU_TIMER_DROPIN"; else echo "06:00-07:00 (Ubuntu default)"; fi; }
updates_list() { # security first
  local l; l=$(apt list --upgradable 2>/dev/null | grep '/')
  echo "SECURITY UPDATES:"; grep -- '-security' <<<"$l" | sed 's/^/  /; s/ \[upgradable from: / (from /; s/\]$/)/' | grep . || echo "  none"
  echo; echo "OTHER UPDATES:"; grep -v -- '-security' <<<"$l" | sed 's/^/  /; s/ \[upgradable from: / (from /; s/\]$/)/' | grep . || echo "  none"
  if [[ -f /run/reboot-required ]]; then echo; echo "A REBOOT IS REQUIRED for: $(paste -sd' ' /run/reboot-required.pkgs 2>/dev/null)"; fi
}
updates_report() {
  echo "Automatic security updates: $(auto_updates_on && echo on || echo OFF)"
  echo "Daily at:                   $(update_time)"
  echo "Reboot when needed:         $([[ $(uu_value Automatic-Reboot) == true ]] && echo "yes, at $(uu_value Automatic-Reboot-Time)" || echo no)"
  echo "Pending:                    $(pending_updates security) security, $(pending_updates) in total"
  echo; echo "Last automatic runs:"
  grep -hE 'Packages that (will be|are) upgraded|No packages found|All upgrades installed|Starting unattended' /var/log/unattended-upgrades/unattended-upgrades.log 2>/dev/null | tail -n 8 | sed 's/^/  /' | grep . || echo "  none yet"
}
do_security_updates() {
  have unattended-upgrade || apt_install unattended-upgrades || return 1
  apt-get -o DPkg::Lock::Timeout=180 -qq update || return 1
  info "$(pending_updates security) security updates"
  unattended-upgrade -v || return 1
  info "Left: $(pending_updates security) security updates"
  [[ -f /run/reboot-required ]] && warn "A reboot is needed to finish: $(paste -sd' ' /run/reboot-required.pkgs 2>/dev/null)"
  return 0
}
do_uu_settings() { # reboot(yes|no) reboot-time
  install -d "$(dirname "$UU_CONF")"
  cat >"$UU_CONF" <<EOF
// Managed by server-manager
Unattended-Upgrade::Automatic-Reboot "$([[ $1 == yes ]] && echo true || echo false)";
Unattended-Upgrade::Automatic-Reboot-Time "$2";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
EOF
}
do_update_time() { # HH:MM ; when the daily automatic update runs
  install -d "$(dirname "$UU_TIMER_DROPIN")"
  printf '# Managed by server-manager\n[Timer]\nOnCalendar=\nOnCalendar=*-*-* %s:00\nRandomizedDelaySec=10m\n' "$1" >"$UU_TIMER_DROPIN"
  systemctl daemon-reload && systemctl restart apt-daily-upgrade.timer && systemctl list-timers apt-daily-upgrade.timer --no-pager | head -n 2
}
menu_updates() {
  local c v t
  while c=$(ui_menu "Updates" "Automatic security updates: $(auto_updates_on && echo on || echo OFF).  Waiting: $(pending_updates security) security, $(pending_updates) in total$([[ -f /run/reboot-required ]] && echo '.  REBOOT REQUIRED')" \
      list "Show waiting updates (looks for new ones first)" security "Install security updates now" all "Install all updates now" \
      auto "Automatic security updates - $(auto_updates_on && echo on || echo off)" time "Time of the daily automatic update - $(update_time)" \
      reboot "Reboot automatically when an update needs it - $([[ $(uu_value Automatic-Reboot) == true ]] && echo "at $(uu_value Automatic-Reboot-Time)" || echo no)" \
      status "Settings and last automatic runs"); do
    case $c in
      list) clear; echo "Looking for updates ..."; apt-get -o DPkg::Lock::Timeout=180 -qq update 2>/dev/null; updates_list | ui_text "Updates" ;;
      security) run_screen "Install security updates" do_security_updates ;;
      all) ui_yesno "All updates" "Installs every update, also new versions of Docker and Nginx. Running apps may restart for a moment. Continue?" yes && run_screen "Install all updates" do_upgrade ;;
      auto)
        if auto_updates_on; then
          ui_yesno "Automatic updates" "Switch automatic security updates OFF? Security holes then stay open until you update by hand." || continue
          run_screen "Automatic updates off" sh -c 'printf "APT::Periodic::Update-Package-Lists \"1\";\nAPT::Periodic::Unattended-Upgrade \"0\";\n" >/etc/apt/apt.conf.d/20auto-upgrades'
        else run_screen "Automatic security updates on" do_auto_updates; fi ;;
      time)
        v=$(ui_input "Update time" "Daily time in 24-hour format. Server time now: $(date '+%H:%M %Z')" "04:00") || continue
        [[ $v =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { ui_msg "Invalid" "Use a time like 04:00."; continue; }
        run_screen "Daily update at $v" do_update_time "$v" ;;
      reboot)
        t=$(uu_value Automatic-Reboot-Time); t=${t:-04:30}
        v=$(ui_menu "Automatic reboot" "Some updates (the kernel, for example) only take effect after a reboot. Websites are offline for about a minute then." \
          no "Never; I reboot myself (Alerts and the main menu show when it is needed)" yes "Yes, at a fixed time") || continue
        if [[ $v == yes ]]; then
          t=$(ui_input "Reboot time" "Time with the fewest visitors (24-hour format):" "$t") || continue
          [[ $t =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { ui_msg "Invalid" "Use a time like 04:30."; continue; }
        fi
        do_uu_settings "$v" "$t" && log "Automatic reboot: $v $t" ;;
      status) updates_report | ui_text "Updates" ;;
    esac
  done
}
