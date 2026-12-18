# shellcheck shell=bash
# ---------------------------------------------------------------------------
# System
# ---------------------------------------------------------------------------
system_overview() {
  local pk
  echo "Host:      $(hostname)"
  echo "OS:        $(os_value PRETTY_NAME), kernel $(uname -r), $(uname -m)"
  echo "Uptime:    $(uptime -p)"
  echo "Timezone:  $(timedatectl show -p Timezone --value 2>/dev/null)  ($(date '+%F %T'))"
  echo "Address:   $(server_ip)"
  echo "Updates:   $(pending_updates) pending, $(pending_updates security) security"
  if [[ -f /run/reboot-required ]]; then
    pk=$(sort -u /run/reboot-required.pkgs 2>/dev/null | paste -sd' ')
    echo "Reboot:    REQUIRED (${pk:-unknown packages})"
  else
    echo "Reboot:    not required"
  fi
  echo; df -h -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs
}
pending_updates() {
  local l; l=$(apt list --upgradable 2>/dev/null | grep '/')
  [[ ${1:-} == security ]] && l=$(grep -- '-security' <<<"$l")
  if [[ -z $l ]]; then echo 0; else wc -l <<<"$l"; fi
}
do_set_hostname() {
  hostnamectl set-hostname "$1" || return 1
  if grep -q '^127\.0\.1\.1' /etc/hosts; then
    sed -i "s/^127\.0\.1\.1.*/127.0.1.1 $1/" /etc/hosts
  else
    echo "127.0.1.1 $1" >>/etc/hosts
  fi
}
# Seconds the clock is off (negative = slow); empty if unknown
clock_offset() {
  if have chronyc && systemctl is-active --quiet chrony; then
    chronyc tracking 2>/dev/null | awk '/^System time/ { v = int($4 + 0.5); print ($6 == "slow" ? -v : v) }'
  elif [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null) == yes ]]; then echo 0; fi
}
clock_text() { local o; o=$(clock_offset); if [[ -z $o ]]; then echo "not synchronized"; elif (( ${o#-} <= 2 )); then echo "correct"; elif (( o < 0 )); then echo "${o#-} seconds SLOW"; else echo "$o seconds FAST"; fi; }
# A paused virtual machine wakes up with an old time. Ubuntu corrects a large
# difference only right after a boot, so allow it at any time.
do_fix_clock() {
  if have chronyc && systemctl is-active --quiet chrony; then
    install -d /etc/chrony/conf.d
    printf '# Managed by server-manager: correct the clock at once when it is off by more than 10 seconds\nmakestep 10 -1\n' >/etc/chrony/conf.d/server-manager.conf
    systemctl restart chrony && sleep 5 && chronyc makestep >/dev/null && sleep 2
  else
    timedatectl set-ntp true && systemctl restart systemd-timesyncd && sleep 5
  fi
  info "Clock: $(clock_text). Server time now: $(date '+%F %T %Z')"
}
do_set_timezone() { timedatectl set-timezone "$1" && { systemctl try-restart cron; date; }; }   # cron reads the zone at start
do_upgrade() {
  apt-get -o DPkg::Lock::Timeout=180 update &&
    apt-get -o DPkg::Lock::Timeout=180 -o Dpkg::Options::=--force-confold -y upgrade
}
do_auto_updates() {
  apt_install unattended-upgrades || return 1
  cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
  systemctl enable --now unattended-upgrades
}
disk_report() {
  df -h -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs
  echo; echo "Largest directories:"
  du -xh --max-depth=2 /var /opt /home /root 2>/dev/null | sort -rh | head -n 15
  if have docker; then echo; echo "Docker:"; docker system df 2>/dev/null; fi
}
do_cleanup() {
  info "APT cache and unused packages"; apt-get -y autoremove && apt-get clean
  info "System journal (keeping $(log_limit journal))"; journalctl --vacuum-size="$(log_limit journal)"
  if have docker; then
    info "Unused Docker images and build cache (volumes and containers are kept)"
    docker image prune -af && docker builder prune -af
  fi
  echo; df -h /
}
menu_system() {
  local c v
  while c=$(ui_menu "System Settings" "Base settings (updates are in Security > Updates)" \
      overview "System overview" \
      hostname "Set hostname" \
      timezone "Set timezone" \
      clock    "Time zone of the clock in the menus - $(ui_tz)" \
      sync     "Server clock - $(clock_text)" \
      log      "Activity log of this tool"); do
    case $c in
      overview) system_overview | ui_text "System overview" ;;
      hostname)
        v=$(ui_input "Hostname" "New hostname:" "$(hostname)") || continue
        if [[ $v =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]{0,61}[a-zA-Z0-9])?$ ]]; then run_screen "Set hostname" do_set_hostname "$v"
        else ui_msg "Invalid" "Use letters, digits, dots and hyphens only."; fi ;;
      sync) run_screen "Correct the server clock" do_fix_clock ;;
      clock)
        v=$(ui_input "Clock" "Time zone for the clock shown in the menus (the server itself keeps its own: $(timedatectl show -p Timezone --value)).\nFor example Asia/Bangkok:" "$(ui_tz)") || continue
        if [[ -e /usr/share/zoneinfo/$v && $v =~ ^[A-Za-z_/+-]+$ ]]; then conf_set "$CONF_DIR/main.conf" DISPLAY_TZ "$v"; else ui_msg "Invalid" "Unknown time zone: $v"; fi ;;
      timezone)
        v=$(ui_input "Timezone" "Timezone name, for example Asia/Bangkok or UTC:" \
          "$(timedatectl show -p Timezone --value)") || continue
        if timedatectl list-timezones | match -xF -- "$v" || [[ $v == UTC ]]; then
          run_screen "Set timezone to $v" do_set_timezone "$v"
        else ui_msg "Invalid" "Unknown timezone: $v"; fi ;;
      log) tail -n 300 "$LOG_FILE" 2>/dev/null | tac | ui_text "Activity log (newest first)" ;;
    esac
  done
}
