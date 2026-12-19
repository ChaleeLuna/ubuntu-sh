# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Log Viewer: the logs an administrator reads, by topic, newest first.
# Everything is read-only, except turning sudo session recording on or off.
# ---------------------------------------------------------------------------
readonly SUDO_IO_CONF="/etc/sudoers.d/90-server-manager-iolog"
readonly SUDO_IO_DIR="/var/log/sudo-io"

log_period() { conf_get "$CONF_DIR/main.conf" LOG_PERIOD "24 hours"; }       # how far back the screens look
log_since() { echo "-$(log_period | awk '{ print $1 ($2 ~ /^hour/ ? "h" : "d") }')"; }
# Journal entries as table rows: "TIME<TAB>LEVEL<TAB>SOURCE<TAB>MESSAGE", in the display time zone
journal_rows() { # journalctl options...
  journalctl -q --since "$(log_since)" --no-pager -o json "$@" 2>/dev/null |
    TZ=$(ui_tz) jq -r 'def lv: ["EMERG","ALERT","CRIT","ERROR","WARN","NOTICE","INFO","DEBUG"][(.PRIORITY // "6" | tonumber)];
      [(.__REALTIME_TIMESTAMP | tonumber / 1000000 | floor | strflocaltime("%Y-%m-%d %H:%M:%S")), lv, (.SYSLOG_IDENTIFIER // ._COMM // (._SYSTEMD_UNIT // "-")),
       (.MESSAGE | if type == "array" then implode else tostring end | gsub("[\t\r\n]+"; " "))] | join("\t")' 2>/dev/null
}
# Shows rows as a table, newest first, and lets the reader narrow them down.
#   log_browser TITLE GENERATOR "COLUMN:WIDTH"...   (the last column gets the rest)
# The generator prints tab separated rows, oldest first; it runs again after each change.
log_browser() {
  local title=$1 gen=$2 c v data rows n text="" pick="" full=no; shift 2
  local -a cols=("$@")
  while :; do
    ui_size; clear; echo "Reading $title ..."
    data=$("$gen" | tail -n 20000)
    rows=$(awk -F'\t' -v t="${text,,}" -v p="$pick" 'NF && (t == "" || index(tolower($0), t)) && (p == "" || $2 == p)' <<<"$data")
    n=$(grep -c . <<<"$rows")
    { echo "Period: last $(log_period)   Rows: $n$([[ -n $text ]] && echo "   Contains: $text")$([[ -n $pick ]] && echo "   ${cols[1]%%:*}: $pick")"
      echo
      tac <<<"$rows" | head -n 3000 | awk -F'\t' -v spec="${cols[*]}" -v w="$(( UI_W - 6 ))" -v full="$full" '
        BEGIN { n = split(spec, c, " "); used = 0
          for (i = 1; i <= n; i++) { split(c[i], x, ":"); name[i] = x[1]; wd[i] = x[2] + 0; if (i < n) used += wd[i] + 1 }
          wd[n] = w - used; if (wd[n] < 20) wd[n] = 20
          for (i = 1; i <= n; i++) printf "%-*s%s", (i < n ? wd[i] : 0), name[i], (i < n ? " " : "\n")
          for (i = 1; i <= n; i++) { s = ""; for (k = 0; k < (i < n ? wd[i] : wd[n]); k++) s = s "-"; printf "%s%s", s, (i < n ? " " : "\n") } }
        NF { for (i = 1; i <= n; i++) { f = $i; if (i < n) printf "%-*s ", wd[i], substr(f, 1, wd[i]); else print (full == "yes" ? f : substr(f, 1, wd[n])) } }'
      (( n > 3000 )) && echo "... only the newest 3000 are shown; filter to see others"
    } | ui_text "$title"
    c=$(ui_menu "$title" "Rows: $n   Period: last $(log_period)$([[ -n $text$pick ]] && echo "   Filter: ${pick:+${cols[1]%%:*}=$pick }${text:+contains '$text'}")" \
        text "Only rows that contain a text" who "Only one ${cols[1]%%:*}" period "Change the period - $(log_period)" \
        full "Long messages: $([[ $full == yes ]] && echo "shown in full" || echo "cut to the screen width")" clear "Remove the filters" again "Show the table again") || return 0
    case $c in
      text) v=$(ui_input "Filter" "Show only rows that contain (not case sensitive):" "$text") && text=$v ;;
      who) v=$(awk -F'\t' 'NF { c[$2]++ } END { for (k in c) print k "\t" c[k] " rows" }' <<<"$data" | sort -t$'\t' -k2 -rn | ui_pick "${cols[1]%%:*}" "Show only rows of:") && pick=$v ;;
      period) pick_log_period ;;
      full) if [[ $full == yes ]]; then full=no; else full=yes; fi ;;
      clear) text="" pick="" ;;
    esac
  done
}
pick_log_period() { local v; v=$(ui_menu "Period" "How far back?" "1 hours" "Last hour" "24 hours" "Last 24 hours" "7 days" "Last 7 days" "30 days" "Last 30 days") && conf_set "$CONF_DIR/main.conf" LOG_PERIOD "$v"; }

# --- sudo --------------------------------------------------------------------
# "TIME<TAB>USER<TAB>AS<TAB>COMMAND<TAB>PWD" for each command run with sudo
sudo_entries() {
  journalctl -q --since "$(log_since)" _COMM=sudo --no-pager -o short-iso 2>/dev/null | perl -ne '
    next unless /^(\S+) \S+ sudo\[\d+\]:\s+(\S+) : (.*)$/; my ($t, $u, $r) = ($1, $2, $3);
    next unless $r =~ /COMMAND=(.*)$/; my $c = $1; next if $r =~ /incorrect password|NOT in sudoers|command not allowed/;
    my ($as) = $r =~ /USER=(\S+) ;/; my ($pwd) = $r =~ /PWD=(\S+) ;/;
    $t =~ s/T/ /; print substr($t, 0, 19), "\t$u\t", ($as // "root"), "\t$c\t", ($pwd // "-"), "\n";'
}
sudo_report() {
  local e; e=$(sudo_entries)
  echo "Commands run with sudo: $(grep -c . <<<"$e")"
  echo; echo "Per user:"; awk -F'\t' 'NF { c[$2]++ } END { for (u in c) printf "  %-20s %d\n", u, c[u] }' <<<"$e" | sort -k2 -rn
  echo; printf '%-19s  %-12s %-6s %s\n' TIME USER AS COMMAND
  awk -F'\t' 'NF { printf "%-19s  %-12s %-6s %s\n", $1, substr($2, 1, 12), substr($3, 1, 6), substr($4, 1, 200) }' <<<"$e" | tac
  echo; echo "'sudo -i' or 'sudo su' opens a root shell: what is typed in it is not listed here, unless session recording is on."
}
sudo_failures() { # TIME USER PROBLEM COMMAND
  journal_rows _COMM=sudo | awk -F'\t' '$4 ~ /incorrect password|NOT in sudoers|command not allowed|authentication failure/ {
    m = $4; u = m; sub(/ :.*/, "", u); gsub(/^ +/, "", u); if (m ~ /pam_unix/) { u = m; sub(/.*user=/, "", u); sub(/ .*/, "", u) }
    p = (m ~ /NOT in sudoers/) ? "not allowed to use sudo" : (m ~ /command not allowed/) ? "command not allowed" : (m ~ /incorrect password/) ? "wrong password" : "authentication failure"
    c = m; if (sub(/.*COMMAND=/, "", c) == 0) c = "-"; print $1 "\t" u "\t" p "\t" c }'
}
sudo_rows() { sudo_entries | awk -F'\t' '{ print $1 "\t" $2 "\t" $3 "\t" $4 "   (in " $5 ")" }'; }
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
  local c id
  while c=$(ui_menu "sudo history" "Who ran what as root. Period: $(log_period). Session recording: $(sudo_io_on && echo on || echo off)" \
      all "Commands run with sudo (table, filter by user or text)" summary "Count per user" failed "Wrong passwords and refused sudo" \
      sessions "Replay a recorded session" record "Record full sudo sessions - $(sudo_io_on && echo on || echo off)"); do
    case $c in
      all) log_browser "sudo history" sudo_rows "TIME:19" "USER:12" "AS:6" "COMMAND" ;;
      summary) clear; echo "Reading ..."; sudo_report | ui_text "sudo per user ($(log_period))" ;;
      failed) log_browser "Wrong passwords and refused sudo" sudo_failures "TIME:19" "USER:12" "PROBLEM:22" "COMMAND" ;;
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
logins_rows() { # TIME USER FROM METHOD
  journal_rows -t sshd -t sshd-session | awk -F'\t' '$4 ~ /^Accepted / { split($4, w, " "); print $1 "\t" w[4] "\t" w[6] "\t" w[2] }'
  # Console and other logins
  journal_rows -t login -t systemd-logind | awk -F'\t' '$4 ~ /New session .* of user/ { u = $4; sub(/.* of user /, "", u); gsub(/\047/, "", u); sub(/[ .].*/, "", u); print $1 "\t" u "\tthis server\tsession" }'
}
attempts_rows() { # TIME USER FROM
  local d; d=$(log_period | awk '{ print ($2 ~ /^hour/) ? 1 : $1 }')
  ssh_attempts "$d" | awk -v since="$(date -d "$(log_period) ago" '+%FT%T')" '$1 >= since { t = $1; sub("T", " ", t); print t "\t" $3 "\t" $4 }'
}
account_rows() { journal_rows -t useradd -t userdel -t usermod -t groupadd -t groupdel -t groupmod -t gpasswd -t passwd -t chpasswd -t chage -t chsh | cut -f1,3,4; }
fail2ban_rows() { # TIME ACTION ADDRESS JAIL
  zcat -f /var/log/fail2ban.log* 2>/dev/null | awk -v s="$(date -d "$(log_period) ago" '+%F %T')" '
    / (Ban|Unban|Restore Ban) / && substr($0, 1, 19) >= s { j = $0; sub(/.*\[/, "", j); sub(/\].*/, "", j); a = $NF; act = ($0 ~ /Unban/) ? "unban" : "ban"; print substr($0, 1, 19) "\t" act "\t" a "\t" j }' | sort
}
firewall_rows() { # TIME FROM PORT PROTO
  journal_rows -k | awk -F'\t' '$4 ~ /UFW BLOCK/ { m = $4; s = m; sub(/.*SRC=/, "", s); sub(/ .*/, "", s); p = "-"; if (m ~ /DPT=/) { p = m; sub(/.*DPT=/, "", p); sub(/ .*/, "", p) }
    pr = m; sub(/.*PROTO=/, "", pr); sub(/ .*/, "", pr); print $1 "\t" s "\t" p "\t" pr }'
}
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
kernel_rows() { journal_rows -k -p warning | awk -F'\t' '$4 !~ /UFW (BLOCK|ALLOW|AUDIT)/' | cut -f1,2,4; }
error_rows() { journal_rows -p err | cut -f1,3,4; }
package_rows() {
  local -a f; mapfile -t f < <(ls -tr /var/log/apt/history.log* 2>/dev/null)
  (( ${#f[@]} )) || return 0
  zcat -f "${f[@]}" 2>/dev/null | awk '
    /^Start-Date:/ { d = $2 " " $3 } /^Commandline:/ { sub(/^Commandline: /, ""); c = $0 } /^Requested-By:/ { sub(/^Requested-By: /, ""); r = $0 }
    /^(Install|Upgrade|Remove|Purge):/ { a = $1; sub(/:$/, "", a); sub(/^[A-Za-z]+: /, ""); gsub(/:[a-z0-9]+ \(/, " ("); printf "%s\t%s\t%s\t%s\n", d, a, (r == "" ? "automatic" : r), $0 }
    /^End-Date:/ { c = ""; r = "" }' | awk -F'\t' -v s="$(date -d "$(log_period) ago" '+%F %T')" '$1 >= s'
}
service_pick() {
  systemctl list-units --type=service --all --no-legend --plain 2>/dev/null | awk '$3 == "active" || $3 == "failed" { s = $3 == "failed" ? "FAILED " : ""; $1 = $1; u = $1; $1 = $2 = $3 = $4 = ""; print u "\t" s substr($0, 5) }' |
    ui_pick "Service log" "Which service? Failed ones are marked."
}

# --- network -----------------------------------------------------------------
network_rows() {
  { journal_rows -u systemd-networkd -u NetworkManager -u systemd-resolved -u chrony -u systemd-timesyncd
    journal_rows -k | awk -F'\t' 'tolower($4) ~ /link (is )?(up|down)|nic link|carrier/'; } | sort | cut -f1,3,4
}
web_error_rows() { # TIME SITE LEVEL MESSAGE
  local f s; for f in /var/log/nginx/*error.log; do
    [[ -s $f ]] || continue; s=$(basename "$f"); s=${s%.error.log}; [[ $s == error.log ]] && s="nginx (general)"
    tail -n 2000 "$f" | awk -v s="$s" -v since="$(date -d "$(log_period) ago" '+%Y/%m/%d %T')" 'substr($0, 1, 19) >= since {
      t = substr($0, 1, 19); gsub("/", "-", t); l = $3; gsub(/[][]/, "", l); m = $0; sub(/^[^:]*:[^:]*:[^:]*: (\*[0-9]+ )?/, "", m); print t "\t" s "\t" l "\t" m }'
  done | sort
}
tool_rows() { awk -v s="$(date -d "$(log_period) ago" '+%F %T')" 'substr($0, 1, 19) >= s { u = $3; gsub(/[][]/, "", u); m = $0; sub(/^[^]]*\] /, "", m); print substr($0, 1, 19) "\t" u "\t" m }' "$LOG_FILE" 2>/dev/null; }
# Docker writes UTC times; they are shown in the display time zone like the others
container_rows() {
  docker logs --timestamps --since "$(log_period | awk '{ print ($2 ~ /^hour/) ? $1 "h" : $1 * 24 "h" }')" "$LOG_CONTAINER" 2>&1 | tr -d '\000-\010\013-\037' |
    C=$LOG_CONTAINER TZ=$(ui_tz) perl -MTime::Local -ne 'next unless /^(\d+)-(\d+)-(\d+)T(\d+):(\d+):(\d+)\S*\s?(.*)$/; my @l = localtime(timegm($6, $5, $4, $3, $2 - 1, $1));
      printf "%04d-%02d-%02d %02d:%02d:%02d\t%s\t%s\n", $l[5] + 1900, $l[4] + 1, $l[3], $l[2], $l[1], $l[0], $ENV{C}, $7'
}
search_rows() { journal_rows --grep "$LOG_SEARCH" --case-sensitive=false | cut -f1,3,4; }
unit_rows() { journal_rows "${LOG_UNITS[@]}" | cut -f1,2,3,4; }

# --- the menu ----------------------------------------------------------------
pick_container() { docker ps -a --format '{{.Names}}\t{{.Status}}' 2>/dev/null | ui_pick "Container log" "Which container?"; }
LOG_CONTAINER="" LOG_SEARCH="" LOG_UNITS=()
menu_logview() {
  local c s v
  while c=$(ui_menu "Log Viewer" "Read-only. Every list is a table you can filter. Period: $(log_period)." \
      period "Change the period - $(log_period)" \
      sudo "SECURITY: sudo history - who ran what as root" logins "SECURITY: successful logins" attempts "SECURITY: failed SSH logins" \
      attackers "SECURITY: summary of failed logins (top addresses and user names)" accounts "SECURITY: users and groups created, changed, deleted" \
      fail2ban "SECURITY: addresses banned by fail2ban" firewall "SECURITY: connections blocked by the firewall" fwsummary "SECURITY: firewall summary (top addresses, ports)" \
      errors "SYSTEM: errors of all services" boots "SYSTEM: reboots, shutdowns and crashes" kernel "SYSTEM: kernel problems (disk, memory, hardware)" \
      service "SYSTEM: log of one service" packages "SYSTEM: programs installed, updated, removed" cron "SYSTEM: scheduled jobs that ran" updates "SYSTEM: automatic updates" \
      network "NETWORK: interfaces, DHCP, DNS, time sync" web "NETWORK: website errors (Nginx)" vpn "NETWORK: Tailscale and Cloudflare Tunnel" \
      container "APPS: log of a container" docker "APPS: Docker engine" tool "APPS: what was done with this tool" \
      search "Search all logs for a word" follow "Follow all new log lines live"); do
    case $c in
      period) pick_log_period ;;
      sudo) menu_sudo ;;
      logins) log_browser "Successful logins" logins_rows "TIME:19" "USER:14" "FROM:39" "METHOD" ;;
      attempts) log_browser "Failed SSH logins" attempts_rows "TIME:19" "USER:24" "FROM" ;;
      attackers) clear; echo "Reading ..."; attempts_report "$(log_period | awk '{ print ($2 ~ /^hour/) ? 1 : $1 }')" | ui_text "Failed SSH logins" ;;
      accounts) log_browser "Users and groups" account_rows "TIME:19" "PROGRAM:10" "CHANGE" ;;
      fail2ban) log_browser "fail2ban" fail2ban_rows "TIME:19" "ACTION:6" "ADDRESS:39" "JAIL" ;;
      firewall) log_browser "Blocked by the firewall" firewall_rows "TIME:19" "FROM:39" "PORT:6" "PROTO" ;;
      fwsummary) clear; echo "Reading ..."; firewall_report | ui_text "Firewall ($(log_period))" ;;
      errors) log_browser "Errors" error_rows "TIME:19" "SOURCE:18" "MESSAGE" ;;
      boots) boot_report | ui_text "Reboots" ;;
      kernel) log_browser "Kernel problems" kernel_rows "TIME:19" "LEVEL:6" "MESSAGE" ;;
      service) s=$(service_pick) && { LOG_UNITS=(-u "$s"); log_browser "$s" unit_rows "TIME:19" "LEVEL:6" "SOURCE:14" "MESSAGE"; } ;;
      packages) log_browser "Packages" package_rows "TIME:19" "ACTION:8" "BY:14" "PACKAGES" ;;
      cron) LOG_UNITS=(-u cron); log_browser "Scheduled jobs" unit_rows "TIME:19" "LEVEL:6" "SOURCE:10" "MESSAGE" ;;
      updates) LOG_UNITS=(-u apt-daily-upgrade -u unattended-upgrades -u apt-daily); log_browser "Automatic updates" unit_rows "TIME:19" "LEVEL:6" "SOURCE:20" "MESSAGE" ;;
      network) log_browser "Network" network_rows "TIME:19" "SOURCE:16" "MESSAGE" ;;
      web) log_browser "Website errors" web_error_rows "TIME:19" "SITE:22" "LEVEL:6" "MESSAGE" ;;
      vpn) LOG_UNITS=(-u tailscaled -u "$CF_UNIT"); log_browser "Tailscale and Cloudflare Tunnel" unit_rows "TIME:19" "LEVEL:6" "SOURCE:12" "MESSAGE" ;;
      container) have docker || { ui_msg "Docker" "Docker is not installed."; continue; }; LOG_CONTAINER=$(pick_container) && log_browser "Container $LOG_CONTAINER" container_rows "TIME:19" "CONTAINER:16" "MESSAGE" ;;
      docker) LOG_UNITS=(-u docker -u containerd); log_browser "Docker engine" unit_rows "TIME:19" "LEVEL:6" "SOURCE:12" "MESSAGE" ;;
      tool) log_browser "This tool" tool_rows "TIME:19" "USER:12" "ACTION" ;;
      search)
        v=$(ui_input "Search" "Word or text to find in the logs of all services (not case sensitive):") || continue
        [[ -n $v && ${#v} -le 100 ]] || continue
        LOG_SEARCH=$v; log_browser "Search: $v" search_rows "TIME:19" "SOURCE:16" "MESSAGE" ;;
      follow) ui_msg "Live log" "New lines of all services appear as they happen.\nCtrl+C: stop."; clear; journalctl -f -n 40 -o short-iso </dev/tty >/dev/tty 2>&1 ;;
    esac
  done
}
