# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Log Viewer: the logs an administrator reads, by topic, newest first.
# Everything is read-only, except turning sudo session recording on or off.
# ---------------------------------------------------------------------------
readonly SUDO_IO_CONF="/etc/sudoers.d/90-server-manager-iolog"
readonly SUDO_IO_DIR="/var/log/sudo-io"

log_period() { conf_get "$CONF_DIR/main.conf" LOG_PERIOD "24 hours"; }       # how far back the screens look
log_since() { echo "-$(log_period | awk '{ print $1 ($2 ~ /^hour/ ? "h" : "d") }')"; }
show_log() { # title ; text on stdin, shown newest first and cut to the last 2000 lines
  tail -n 2000 | tac | ui_text "$1 (newest first, last $(log_period))"
}

# --- sudo --------------------------------------------------------------------
# "TIME<TAB>USER<TAB>AS<TAB>COMMAND<TAB>PWD" for each command run with sudo
sudo_entries() {
  journalctl -q --since "$(log_since)" _COMM=sudo --no-pager -o short-iso 2>/dev/null | perl -ne '
    next unless /^(\S+) \S+ sudo\[\d+\]:\s+(\S+) : (.*)$/; my ($t, $u, $r) = ($1, $2, $3);
    next unless $r =~ /COMMAND=(.*)$/; my $c = $1; next if $r =~ /incorrect password|NOT in sudoers|command not allowed/;
    my ($as) = $r =~ /USER=(\S+) ;/; my ($pwd) = $r =~ /PWD=(\S+) ;/;
    $t =~ s/T/ /; print substr($t, 0, 19), "\t$u\t", ($as // "root"), "\t$c\t", ($pwd // "-"), "\n";'
}
sudo_report() { # [user]
  local e; e=$(sudo_entries | awk -F'\t' -v u="${1:-}" 'u == "" || $2 == u')
  echo "Commands run with sudo$([[ -n ${1:-} ]] && echo " by $1"): $(grep -c . <<<"$e")"
  echo; echo "Per user:"; awk -F'\t' 'NF { c[$2]++ } END { for (u in c) printf "  %-20s %d\n", u, c[u] }' <<<"$e" | sort -k2 -rn
  echo; printf '%-19s  %-12s %-6s %s\n' TIME USER AS COMMAND
  awk -F'\t' 'NF { printf "%-19s  %-12s %-6s %s\n", $1, substr($2, 1, 12), substr($3, 1, 6), substr($4, 1, 200) }' <<<"$e" | tac
  echo; echo "'sudo -i' or 'sudo su' opens a root shell: what is typed in it is not listed here, unless session recording is on."
}
sudo_failures() {
  journalctl -q --since "$(log_since)" _COMM=sudo --no-pager -o short-iso 2>/dev/null | grep -E 'incorrect password|NOT in sudoers|command not allowed|authentication failure' |
    sed -E 's/^(\S+)T(\S{8})\S* \S+ sudo\[[0-9]+\]:/\1 \2/'
}
sudo_io_on() { [[ -f $SUDO_IO_CONF ]]; }
do_sudo_io() { # on|off ; records everything shown and typed in sudo sessions
  if [[ $1 == off ]]; then rm -f "${SUDO_IO_CONF:?}"; info "Recording is off. Recorded sessions stay in $SUDO_IO_DIR until they are 30 days old."; return; fi
  local tmp; tmp=$(mktemp) || return 1
  cat >"$tmp" <<EOF
# Managed by server-manager: record sudo sessions (replay: Log Viewer > sudo sessions)
Defaults log_output
Defaults iolog_dir=$SUDO_IO_DIR/%{user}
# The menus of this tool would only fill the disk
Defaults!$BIN_PATH !log_output
Defaults!/usr/bin/sudoreplay !log_output
EOF
  visudo -cqf "$tmp" || { rm -f "${tmp:?}"; err "sudo rejected the setting. Nothing was changed."; return 1; }
  install -m 440 -o root -g root "$tmp" "$SUDO_IO_CONF"; rm -f "${tmp:?}"
  install -d -m 700 "$SUDO_IO_DIR"
  printf '# Managed by server-manager: delete recorded sudo sessions after 30 days\ne %s - - - 30d\n' "$SUDO_IO_DIR" >/etc/tmpfiles.d/server-manager-sudo-io.conf
  info "Recording is on for new sudo commands. Sessions are kept for 30 days in $SUDO_IO_DIR."
}
menu_sudo() {
  local c u id
  while c=$(ui_menu "sudo history" "Who ran what as root. Period: $(log_period). Session recording: $(sudo_io_on && echo on || echo off)" \
      all "All commands run with sudo" user "Commands of one user" failed "Wrong passwords and refused sudo" \
      sessions "Replay a recorded session" record "Record full sudo sessions - $(sudo_io_on && echo on || echo off)"); do
    case $c in
      all) clear; echo "Reading ..."; sudo_report | ui_text "sudo history ($(log_period))" ;;
      user) u=$(sudo_entries | cut -f2 | sort | uniq -c | awk '{ print $2 "\t" $1 " commands" }' | ui_pick "sudo history" "Which user?") && sudo_report "$u" | ui_text "sudo history of $u ($(log_period))" ;;
      failed) sudo_failures | show_log "Wrong passwords and refused sudo" ;;
      sessions)
        sudo_io_on || compgen -G "$SUDO_IO_DIR/*" >/dev/null || { ui_msg "Not recorded" "Session recording is off. Turn it on with 'Record full sudo sessions'."; continue; }
        id=$(sudoreplay -d "$SUDO_IO_DIR" -l 2>/dev/null | tail -n 200 | tac | sed -nE 's/^([A-Z][a-z]{2} [A-Z][a-z]{2} +[0-9]+ [0-9:]+ [0-9]{4}) : ([^ ]+) : .*TSID=([^ ;]+) ; COMMAND=(.*)$/\3\t\1  \2  \4/p' | cut -c1-120 |
          ui_pick "Recorded sessions" "Choose one to replay. While it plays: space = pause, < > = slower/faster, Ctrl+C = stop.") || continue
        clear; sudoreplay -d "$SUDO_IO_DIR" "$id" </dev/tty >/dev/tty 2>&1; read -rsp $'\nEnd. Press Enter...' _ </dev/tty ;;
      record)
        if sudo_io_on; then run_screen "Stop recording sudo sessions" do_sudo_io off
        else ui_yesno "Record sessions" "Everything typed and shown in sudo commands is recorded, also inside 'sudo -i' shells, so you can replay what was done.\n\nPasswords typed into programs inside such a session are recorded too. Recordings are kept 30 days, readable by root only.\n\nTurn it on?" && run_screen "Record sudo sessions" do_sudo_io on; fi ;;
    esac
  done
}

# --- security ----------------------------------------------------------------
logins_log() { journalctl -q --since "$(log_since)" -t sshd -t sshd-session --no-pager -o short-iso 2>/dev/null | grep -E 'Accepted|session opened for user .* by' | grep -v 'sudo:'; }
account_changes() {
  journalctl -q --since "$(log_since)" -t useradd -t userdel -t usermod -t groupadd -t groupdel -t groupmod -t gpasswd -t passwd -t chpasswd -t chage -t chsh --no-pager -o short-iso 2>/dev/null
}
fail2ban_log() { zcat -f /var/log/fail2ban.log* 2>/dev/null | grep -E ' (Ban|Unban|Restore Ban) ' | sort | awk -v s="$(date -d "$(log_period) ago" '+%F %T')" 'substr($0, 1, 19) >= s'; }
firewall_report() {
  local f; f=$(mktemp) || return 1
  journalctl -q -k --since "$(log_since)" --grep 'UFW BLOCK' --no-pager -o short-iso 2>/dev/null >"$f"
  if [[ ! -s $f ]]; then
    echo "No blocked connections were logged in the last $(log_period)."
    ufw status verbose 2>/dev/null | grep -q '^Logging: on' || echo "Firewall logging is off. Turn it on with: ufw logging low"
    rm -f "${f:?}"; return
  fi
  echo "Blocked by the firewall: $(wc -l <"$f") packets"
  echo; echo "Most blocked addresses:"; grep -o 'SRC=[^ ]*' "$f" | cut -d= -f2 | sort | uniq -c | sort -rn | head -n 15 | awk '{ printf "  %7d  %s\n", $1, $2 }'
  echo; echo "Most tried ports:"; grep -o 'DPT=[0-9]*' "$f" | cut -d= -f2 | sort | uniq -c | sort -rn | head -n 15 | while read -r n p; do printf '  %7d  %-6s %s\n' "$n" "$p" "$(getent services "$p" | awk '{ print $1 }')"; done
  echo; echo "Latest:"; tail -n 30 "$f" | tac | sed -E 's/^(\S+)T(\S{8})\S*.*SRC=(\S+).*PROTO=(\S+)(.*DPT=([0-9]+))?.*/  \1 \2  \3  \4 \6/'
  rm -f "${f:?}"
}

# --- system ------------------------------------------------------------------
boot_report() {
  echo "Boots (newest last):"; journalctl --list-boots --no-pager 2>/dev/null | tail -n 10
  echo; echo "Reboots and shutdowns (\"crash\" = it stopped without a clean shutdown):"; last -x reboot shutdown 2>/dev/null | head -n 20
  echo; echo "Up since: $(uptime -s)"
}
kernel_problems() {
  journalctl -q -k --since "$(log_since)" -p warning --no-pager -o short-iso 2>/dev/null | grep -vE 'UFW (BLOCK|ALLOW|AUDIT)'
}
package_history() {
  zcat -f $(ls -tr /var/log/apt/history.log* 2>/dev/null) 2>/dev/null | awk '
    /^Start-Date:/ { d = $2 " " $3 } /^Commandline:/ { sub(/^Commandline: /, ""); c = $0 } /^Requested-By:/ { sub(/^Requested-By: /, ""); r = $0 }
    /^(Install|Upgrade|Remove|Purge):/ { a = $1; sub(/:$/, "", a); sub(/^[A-Za-z]+: /, ""); n = gsub(/\), /, "), "); printf "%s  %-8s %-14s %s\n", d, a, (r == "" ? "automatic" : substr(r, 1, 14)), substr($0, 1, 160) }
    /^End-Date:/ { c = ""; r = "" }'
}
service_pick() {
  systemctl list-units --type=service --all --no-legend --plain 2>/dev/null | awk '$3 == "active" || $3 == "failed" { s = $3 == "failed" ? "FAILED " : ""; $1 = $1; u = $1; $1 = $2 = $3 = $4 = ""; print u "\t" s substr($0, 5) }' |
    ui_pick "Service log" "Which service? Failed ones are marked."
}

# --- network -----------------------------------------------------------------
network_events() {
  journalctl -q --since "$(log_since)" -u systemd-networkd -u NetworkManager -u systemd-resolved -u netplan-ovs-cleanup -u chrony -u systemd-timesyncd --no-pager -o short-iso 2>/dev/null
  journalctl -q -k --since "$(log_since)" --grep 'link (is )?(up|down)|NIC Link|carrier' --no-pager -o short-iso 2>/dev/null
}
web_errors() { local f; for f in /var/log/nginx/*error.log; do [[ -s $f ]] && tail -n 300 "$f" | sed "s|^|$(basename "$f" .error.log): |"; done | sort -k2,3; }

# --- the menu ----------------------------------------------------------------
pick_container() { docker ps -a --format '{{.Names}}\t{{.Status}}' 2>/dev/null | ui_pick "Container log" "Which container?"; }
search_logs() { # word
  echo "Journal (all services and the kernel):"
  journalctl -q --since "$(log_since)" --grep "$1" --case-sensitive=false --no-pager -o short-iso 2>/dev/null | tail -n 400
  echo; echo "Files in /var/log:"
  grep -rIias --exclude-dir=journal --exclude-dir=sudo-io -- "$1" /var/log 2>/dev/null | tail -n 200
}
menu_logview() {
  local c s v
  while c=$(ui_menu "Log Viewer" "Read-only. Period: $(log_period) (change with 'period')." \
      period "Change the period - $(log_period)" \
      sudo "SECURITY: sudo history - who ran what as root" logins "SECURITY: successful logins" attempts "SECURITY: failed SSH logins and who tried" \
      accounts "SECURITY: users and groups created, changed, deleted" fail2ban "SECURITY: addresses banned by fail2ban" firewall "SECURITY: connections blocked by the firewall" \
      errors "SYSTEM: errors of all services" boots "SYSTEM: reboots, shutdowns and crashes" kernel "SYSTEM: kernel problems (disk, memory, hardware)" \
      service "SYSTEM: log of one service" packages "SYSTEM: programs installed, updated, removed" cron "SYSTEM: scheduled jobs that ran" updates "SYSTEM: automatic updates" \
      network "NETWORK: interfaces, DHCP, DNS, time sync" web "NETWORK: website errors (Nginx)" vpn "NETWORK: Tailscale and Cloudflare Tunnel" \
      container "APPS: log of a container" docker "APPS: Docker engine" tool "APPS: what was done with this tool" \
      search "Search all logs for a word" follow "Follow all new log lines live"); do
    case $c in
      period) v=$(ui_menu "Period" "How far back?" "1 hours" "Last hour" "24 hours" "Last 24 hours" "7 days" "Last 7 days" "30 days" "Last 30 days") && conf_set "$CONF_DIR/main.conf" LOG_PERIOD "$v" ;;
      sudo) menu_sudo ;;
      logins) { logins_log; echo; echo "Logged in now:"; who; } | ui_text "Logins (last $(log_period))" ;;
      attempts) clear; echo "Reading ..."; attempts_report "$(( $(log_period | awk '{ print ($2 ~ /^hour/) ? 1 : $1 }') ))" | ui_text "Failed SSH logins" ;;
      accounts) account_changes | show_log "Users and groups" ;;
      fail2ban) fail2ban_log | show_log "fail2ban" ;;
      firewall) clear; echo "Reading ..."; firewall_report | ui_text "Firewall ($(log_period))" ;;
      errors) journalctl -q --since "$(log_since)" -p err --no-pager -o short-iso 2>/dev/null | show_log "Errors" ;;
      boots) boot_report | ui_text "Reboots" ;;
      kernel) kernel_problems | show_log "Kernel" ;;
      service) s=$(service_pick) && journalctl -q --since "$(log_since)" -u "$s" --no-pager -o short-iso 2>/dev/null | show_log "$s" ;;
      packages) package_history | awk -v s="$(date -d "$(log_period) ago" '+%F %T')" 'substr($0, 1, 19) >= s' | show_log "Packages" ;;
      cron) journalctl -q --since "$(log_since)" -u cron --no-pager -o short-iso 2>/dev/null | grep -v 'pam_unix' | show_log "Scheduled jobs" ;;
      updates) { journalctl -q --since "$(log_since)" -u apt-daily-upgrade -u unattended-upgrades --no-pager -o short-iso 2>/dev/null; zcat -f /var/log/unattended-upgrades/unattended-upgrades.log* 2>/dev/null | sort | tail -n 300; } | show_log "Automatic updates" ;;
      network) network_events | sort | show_log "Network" ;;
      web) web_errors | show_log "Website errors" ;;
      vpn) journalctl -q --since "$(log_since)" -u tailscaled -u "$CF_UNIT" --no-pager -o short-iso 2>/dev/null | show_log "Tailscale and Cloudflare Tunnel" ;;
      container) have docker || { ui_msg "Docker" "Docker is not installed."; continue; }; s=$(pick_container) && docker logs --timestamps --since "$(log_since | tr -d -)" "$s" 2>&1 | tr -d '\000-\010\013-\037' | show_log "$s" ;;
      docker) journalctl -q --since "$(log_since)" -u docker -u containerd --no-pager -o short-iso 2>/dev/null | show_log "Docker engine" ;;
      tool) tail -n 2000 "$LOG_FILE" 2>/dev/null | show_log "This tool" ;;
      search)
        v=$(ui_input "Search" "Word or text to find (not case sensitive):") || continue
        [[ -n $v && ${#v} -le 100 ]] || continue
        clear; echo "Searching ..."; search_logs "$v" | ui_text "Search: $v ($(log_period))" ;;
      follow) ui_msg "Live log" "New lines of all services appear as they happen.\nCtrl+C: stop."; clear; journalctl -f -n 40 -o short-iso </dev/tty >/dev/tty 2>&1 ;;
    esac
  done
}
