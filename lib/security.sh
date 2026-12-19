# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Security
# ---------------------------------------------------------------------------
ufw_active() { have ufw && ufw status 2>/dev/null | match '^Status: active'; }

# One line per published container port: "ADDRESS PORT PROTO CONTAINER"
docker_ports() {
  have docker || return 0
  local name ports p a b i; local -a list
  while IFS=$'\t' read -r name ports; do
    IFS=',' read -ra list <<<"$ports"
    for p in "${list[@]}"; do
      [[ ${p# } =~ ^(.*):([0-9]+)(-([0-9]+))?-\>.*/(tcp|udp)$ ]] || continue
      a=${BASH_REMATCH[2]} b=${BASH_REMATCH[4]:-${BASH_REMATCH[2]}}
      for (( i = a; i <= b; i++ )); do echo "${BASH_REMATCH[1]} $i ${BASH_REMATCH[5]} $name"; done
    done
  done < <(docker ps --format '{{.Names}}\t{{.Ports}}' 2>/dev/null)
}
exposure() { # address -> local | docker | tailnet | public
  case ${1//[\[\]]/} in
    127.*|::1|::ffff:127.*|*%lo) echo local ;;
    172.1[6-9].*|172.2[0-9].*|172.3[01].*)
      if ip -o -4 addr show 2>/dev/null | awk '$2 ~ /^(docker|br-)/ { print $4 }' | match -F "${1}/"; then echo docker; else echo public; fi ;;
    100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*|fd7a:115c:a1e0:*) if have tailscale; then echo tailnet; else echo public; fi ;;
    *) echo public ;;
  esac
}
# "PORT<TAB>FROM" per rule that lets traffic in, for example "22/tcp<TAB>Anywhere"
ufw_rules() { ufw status | awk '/ALLOW|LIMIT/ && !/ALLOW OUT|ALLOW FWD/' | sed -E 's/ +\(v6\)//g; s/ +(ALLOW|LIMIT)( IN)? +/\t/; s/ +#.*$//; s/ +$//' | sort -u; }
ufw_open() { ufw_rules | awk -F'\t' '$2 == "Anywhere" { sub(" .*", "", $1); print $1 }'; }   # open to everybody
ufw_allows() { # allowed-list port proto ; knows 80, 80/tcp, 80,443/tcp and 6000:6010/tcp
  local p x; local -a parts
  for p in $1; do
    case $p in Anywhere) return 0 ;; Nginx|OpenSSH) [[ $2 =~ ^(22|80|443)$ ]] && return 0; continue ;; esac
    [[ $p == */* && ${p#*/} != "$3" ]] && continue
    IFS=',' read -ra parts <<<"${p%/*}"
    for x in "${parts[@]}"; do
      [[ $x =~ ^[0-9]+(:[0-9]+)?$ ]] && (( $2 >= ${x%:*} && $2 <= ${x#*:} )) && return 0
    done
  done
  return 1
}
# One line per listening socket: "PROTO ADDRESS PORT SERVICE EXPOSURE"
port_table() {
  local proto addr port proc svc exp dp allowed="" active=no; local -A dmap=()
  while read -r _ port proto svc; do dmap[$proto/$port]=$svc; done < <(docker_ports)
  if ufw_active; then active=yes; allowed=$(ufw_open); fi
  while read -r proto _ _ _ addr _ proc; do
    port=${addr##*:}; addr=${addr%:*}
    svc=$(sed -n 's/^users:(("\([^"]*\)".*/\1/p' <<<"$proc"); svc=${svc:-kernel}; svc=${svc// /_}
    exp=$(exposure "$addr")
    dp=${dmap[$proto/$port]:-}
    if [[ -n $dp && $svc == docker-proxy ]]; then svc="$dp(docker)"
    elif [[ $exp == public && $active == yes ]] && ! ufw_allows "$allowed" "$port" "$proto"; then exp=firewalled; fi
    echo "$proto $addr $port $svc $exp"
  done < <(ss -Hltunp 2>/dev/null) | sort -k3,3n -k1,1 -u
}

A_PASS=0 A_WARN=0 A_FAIL=0
audit_line() { # level text
  local c=$C_0
  case $1 in
    PASS) c=$C_G; A_PASS=$((A_PASS+1)) ;; WARN) c=$C_Y; A_WARN=$((A_WARN+1)) ;;
    FAIL) c=$C_R; A_FAIL=$((A_FAIL+1)) ;; INFO) c=$C_B ;;
  esac
  printf '%s%-4s%s  %s\n' "$c" "$1" "$C_0" "$2"
}
security_audit() {
  local v p u n line days
  A_PASS=0 A_WARN=0 A_FAIL=0
  echo "Security audit of $(hostname), $(date '+%F %T')"; echo
  echo "[SSH]"
  v=$(sshd_value permitrootlogin)
  case $v in no) audit_line PASS "Root login over SSH is disabled" ;;
    yes) audit_line FAIL "Root can log in over SSH with a password -> SSH Management > Harden" ;;
    "") audit_line INFO "SSH server is not installed" ;;
    *) audit_line WARN "Root can log in over SSH with a key -> SSH Management > Harden" ;; esac
  if [[ -n $v ]]; then
    if [[ $(sshd_value passwordauthentication) == no && $(sshd_value kbdinteractiveauthentication) == no ]]; then
      audit_line PASS "SSH accepts keys only"; else audit_line FAIL "SSH accepts passwords -> SSH Management > Harden"; fi
    [[ $(sshd_value permitemptypasswords) == yes ]] && audit_line FAIL "SSH accepts empty passwords"
    n=$(ssh_attempts 1 | wc -l)
    audit_line INFO "$n rejected SSH logins in the last 24 hours -> Log Viewer > failed SSH logins"
  fi
  echo; echo "[Firewall and intrusion prevention]"
  if ufw_active; then
    audit_line PASS "UFW firewall is active"
    if ufw status verbose | match -E '(deny|reject) \(incoming\)'; then audit_line PASS "Incoming traffic is denied by default"
    else audit_line FAIL "UFW allows incoming traffic by default"; fi
  else audit_line FAIL "UFW firewall is not active -> Security > Enable firewall"; fi
  if systemctl is-active --quiet fail2ban; then
    if fail2ban-client status sshd >/dev/null 2>&1; then
      audit_line PASS "fail2ban protects SSH ($(fail2ban-client status sshd | sed -n 's/.*Currently banned:[[:space:]]*//p') banned now)"
    else audit_line WARN "fail2ban runs, but SSH is not protected -> Security > Install fail2ban"; fi
  else audit_line FAIL "fail2ban is not running -> Security > Install fail2ban"; fi
  echo; echo "[Open ports]"
  n=0
  while read -r p _ v u line; do
    [[ $line == public ]] || continue
    case $p/$v in tcp/80|tcp/443|udp/68|udp/546) continue ;; esac
    ssh_ports | match -x "$v" && continue
    [[ $p == udp && $u =~ ^(tailscaled|cloudflared)$ ]] && continue     # encrypted, answers only known devices
    n=$((n+1))
    if [[ $u == *"(docker)" ]]; then audit_line FAIL "Port $v/$p is public and bypasses UFW: $u. Bind it to 127.0.0.1"
    else audit_line WARN "Port $v/$p is reachable from outside: $u"; fi
  done < <(port_table | awk '!seen[$1 $3 $4 $5]++')
  (( n == 0 )) && audit_line PASS "Only SSH, HTTP and HTTPS are reachable from outside"
  echo; echo "[Accounts]"
  v=$(awk -F: '$3 == 0 && $1 != "root" { print $1 }' /etc/passwd | paste -sd' ')
  if [[ -z $v ]]; then audit_line PASS "No extra accounts with UID 0"; else audit_line FAIL "Extra root accounts: $v"; fi
  v=$(awk -F: '$2 == "" { print $1 }' /etc/shadow | paste -sd' ')
  if [[ -z $v ]]; then audit_line PASS "No accounts with an empty password"; else audit_line FAIL "Empty password: $v"; fi
  v=$(grep -rhsE '^[^#]*NOPASSWD:[[:space:]]*ALL' /etc/sudoers /etc/sudoers.d | awk '{ print $1 }' | sort -u | paste -sd' ')
  if [[ -z $v ]]; then audit_line PASS "No account has unrestricted passwordless sudo"; else audit_line WARN "Unrestricted passwordless sudo: $v"; fi
  v=$(getent group docker | cut -d: -f4)
  if [[ -z $v ]]; then audit_line PASS "The docker group is empty"; else audit_line WARN "In the docker group (equals root): $v"; fi
  echo; echo "[Updates]"
  n=$(pending_updates security)
  if (( n == 0 )); then audit_line PASS "No pending security updates"; else audit_line FAIL "$n security updates pending -> Security > Updates"; fi
  if apt-config dump 2>/dev/null | match 'APT::Periodic::Unattended-Upgrade "1"' && systemctl is-enabled --quiet unattended-upgrades 2>/dev/null; then
    audit_line PASS "Automatic security updates are on"; else audit_line WARN "Automatic security updates are off -> Security > Updates"; fi
  v=$(clock_offset)
  if [[ -n $v ]] && (( ${v#-} <= 60 )); then audit_line PASS "The server clock is correct"; else audit_line FAIL "The server clock is $(clock_text) (certificates and logins can fail) -> System Settings & Maintenance > Server clock"; fi
  if [[ -f /run/reboot-required ]]; then audit_line WARN "A reboot is required to finish updates"; else audit_line PASS "No reboot required"; fi
  if have docker; then
    echo; echo "[Docker]"
    if [[ $(docker info -f '{{.LoggingDriver}}' 2>/dev/null) == local ]] ||
       { have jq && jq -e '."log-opts"."max-size"' /etc/docker/daemon.json >/dev/null 2>&1; }; then
      audit_line PASS "Container logs have a size limit"; else audit_line WARN "Container logs can fill the disk -> Monitoring > Log Manager"; fi
    if ss -Hltnp 2>/dev/null | match '"dockerd"'; then audit_line FAIL "The Docker API listens on a network port"
    else audit_line PASS "The Docker API is not on the network"; fi
    v=$(docker ps -q | xargs -r docker inspect -f '{{if .HostConfig.Privileged}}{{.Name}}{{end}}' | tr -d / | xargs)
    if [[ -z $v ]]; then audit_line PASS "No privileged containers"; else audit_line WARN "Privileged containers: $v"; fi
    v=$(docker ps -q | xargs -r docker inspect -f '{{$n := .Name}}{{range .Mounts}}{{if eq .Source "/var/run/docker.sock"}}{{$n}}{{end}}{{end}}' | tr -d / | xargs)
    [[ -n $v ]] && audit_line INFO "Containers with Docker socket access (equals root): $v"
    v=$(find "$APPS_DIR" "$TOOLS_DIR" -maxdepth 2 -name '.env*' -perm /077 2>/dev/null | paste -sd' ')
    if [[ -z $v ]]; then audit_line PASS "App .env files are private"; else audit_line FAIL "Readable by other users: $v"; fi
  fi
  echo; echo "[Certificates, backups and disk]"
  for p in "$SITES_DIR"/*.conf; do
    [[ -f $p && $(conf_get "$p" SSL) == yes ]] || continue
    u=$(basename "$p" .conf); days=$(cert_days "$u")
    if [[ -z $days ]]; then audit_line FAIL "$u: certificate is missing"
    elif (( days < 14 )); then audit_line FAIL "$u: certificate expires in $days days"
    else audit_line PASS "$u: certificate valid for $days days"; fi
  done
  if [[ -n $(list_sites) ]]; then
    if systemctl is-active --quiet certbot.timer; then audit_line PASS "Certificates renew automatically"; else audit_line FAIL "Automatic certificate renewal is off -> Website & Domain Management > Nginx & SSL > Automatic renewal"; fi
  fi
  if systemctl is-active --quiet server-manager-logs.timer && [[ -f $JOURNAL_CONF ]]; then audit_line PASS "Log files and the journal have a size limit"; else audit_line WARN "Log files have no size limit -> Monitoring > Log Manager"; fi
  n=$(containers_without_limit | wc -l)
  (( n > 0 )) && audit_line WARN "$n containers do not use the current log limit -> Monitoring > Log Manager > Apply the limit"
  if [[ -n $(conf_get "$CF_CONF" TUNNEL) ]]; then
    if cf_online; then audit_line PASS "The Cloudflare Tunnel is connected"; else audit_line FAIL "The Cloudflare Tunnel is not connected -> Website & Domain Management > Cloudflare Tunnel"; fi
    audit_line INFO "Public through Cloudflare: $(cf_routes | cut -f1 | paste -sd' ' | grep . || echo nothing)"
  fi
  if have tailscale && ts_online; then
    days=$(ts_key_days); [[ -n $days ]] && (( days < 30 )) && audit_line WARN "The Tailscale login expires in $days days -> Website & Domain Management > Tailscale"
  fi
  v=$(latest_good_backup)
  if [[ -z $v ]]; then audit_line WARN "No successful backup found -> the Backup items of Docker, Database and Website menus"
  elif (( EPOCHSECONDS - $(ts_epoch "$v") > 172800 )); then audit_line WARN "The last good backup is older than 2 days: $v"
  else audit_line PASS "Last good backup: $v"; fi
  while read -r v p; do
    if (( ${v%\%} >= 90 )); then audit_line FAIL "Disk $p is $v full"; elif (( ${v%\%} >= 80 )); then audit_line WARN "Disk $p is $v full"; fi
  done < <(df --output=pcent,target -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs | tail -n +2)
  echo; echo "Result: $A_PASS passed, $A_WARN warnings, $A_FAIL failed"
}

do_enable_ufw() {
  local p
  have ufw || apt_install ufw || return 1
  for p in $(ssh_ports); do ufw allow "$p/tcp" comment 'SSH' || return 1; done
  ufw allow 80/tcp comment 'HTTP'; ufw allow 443/tcp comment 'HTTPS'
  ufw default deny incoming && ufw default allow outgoing && ufw --force enable
}
# Addresses fail2ban never bans: your own, so a few wrong logins cannot lock you out.
f2b_trusted() { conf_get "$CONF_DIR/main.conf" F2B_TRUSTED; }
# Where the SSH sessions open right now come from (usually you)
ssh_peers() {
  local p; for p in $(ssh_ports); do ss -Htn state established "( sport = :$p )" 2>/dev/null | awk '{ print $4 }'; done |
    sed -E 's/^\[?(::ffff:)?//; s/\]?:[0-9]+$//' | grep -vE '^(127\.|::1$)' | sort -u
}
valid_ip_or_net() { [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ || $1 =~ ^[0-9a-fA-F:]+(/[0-9]{1,3})?$ ]]; }
do_install_fail2ban() {
  local t ip; t=$(f2b_trusted)
  apt_install fail2ban || return 1
  cat >/etc/fail2ban/jail.d/server-manager.local <<EOF
# Managed by server-manager
[DEFAULT]
ignoreip = 127.0.0.1/8 ::1$(have tailscale && echo " 100.64.0.0/10 fd7a:115c:a1e0::/48")${t:+ $t}
bantime = 1h
findtime = 10m
maxretry = 5
bantime.increment = true
bantime.maxtime = 1w

[sshd]
enabled = true
backend = systemd
port = $(ssh_ports | paste -sd,)
EOF
  fail2ban-client -t || return 1
  systemctl enable fail2ban && systemctl restart fail2ban || return 1
  sleep 2
  # Bans from before (also from the first start right after the package was installed) are lifted for trusted addresses
  for ip in $t; do [[ $ip == */* ]] || fail2ban-client unban "$ip" >/dev/null 2>&1; done
  fail2ban-client status sshd; echo; echo "Never banned: 127.0.0.1 ::1$(have tailscale && echo " Tailscale devices")${t:+ $t}"
}
wizard_enable_ufw() {
  ui_yesno "Enable firewall" "Allow SSH ($(ssh_ports | paste -sd' ')), 80 and 443, and block all other incoming traffic?\n\nIf you do not confirm within 5 minutes, the firewall is switched off again.\n\nNote: ports published by Docker bypass UFW. Bind them to 127.0.0.1." yes || return
  guard_start srvmgr-ufw-rollback "ufw --force disable" || { ui_msg "Error" "Could not schedule the automatic rollback. Nothing was changed."; return; }
  if ! run_screen "Enable firewall" do_enable_ufw; then guard_keep srvmgr-ufw-rollback; return; fi
  if ui_yesno "Test now" "Open a SECOND terminal and log in over SSH.\n\nDid it work?\nYes = keep the firewall on.   No = switch it off now."; then
    guard_keep srvmgr-ufw-rollback || ui_msg "Undone" "The 5 minutes had passed, so the firewall was switched off again."
  else guard_keep srvmgr-ufw-rollback; ufw --force disable >/dev/null; ui_msg "Undone" "The firewall is off."; fi
}
menu_firewall() {
  local c v n
  have ufw || { ui_msg "Firewall" "UFW is not installed. Choose 'Enable firewall' first."; return; }
  while c=$(ui_menu "Firewall rules" "UFW is $(ufw_active && echo active || echo inactive)" \
      list "Show rules" unused "Compare the rules with real use" allow "Allow a port" from "Allow a port from one address only" delete "Delete a rule" off "Switch the firewall off"); do
    case $c in
      list) ufw status numbered | ui_text "Firewall rules" ;;
      unused) ports_rules_report | ui_text "Firewall rules and real use" ;;
      allow)
        v=$(ui_input "Allow port" "Port, optionally with protocol (8080 or 51820/udp):") || continue
        if valid_port "${v%/*}" && [[ $v =~ ^[0-9]+(/(tcp|udp))?$ ]]; then run_screen "Allow $v" ufw allow "$v"; else ui_msg "Invalid" "Invalid port."; fi ;;
      from)
        v=$(ui_input "Source" "IP address or network (203.0.113.5 or 10.0.0.0/8):") && n=$(ui_input "Port" "TCP port:") || continue
        if valid_port "$n" && [[ $v =~ ^[0-9a-fA-F:.]+(/[0-9]{1,3})?$ ]]; then run_screen "Allow $v to port $n" ufw allow from "$v" to any port "$n" proto tcp
        else ui_msg "Invalid" "Invalid address or port."; fi ;;
      delete)
        ufw_active || { ui_msg "Firewall" "The firewall is not active."; continue; }
        n=$(ufw status numbered | sed -n 's/^\[ *\([0-9]*\)\] *\(.*\)/\1\t\2/p' | ui_pick "Delete rule" "Deleting the SSH rule would lock you out") || continue
        v=$(ufw status numbered | sed -n "s/^\[ *$n\] *//p")
        if ssh_ports | match -x "$(awk '{ sub("/.*", "", $1); print $1 }' <<<"$v")"; then ui_type_to_confirm "This is the SSH rule. You could lose access." "delete-ssh" || continue; fi
        run_screen "Delete rule: $v" ufw --force delete "$n" ;;
      off) ui_yesno "Firewall" "Switch the firewall off?" && run_screen "Switch firewall off" ufw --force disable ;;
    esac
  done
}
wizard_fail2ban() {
  local p ip t
  p=$(ssh_peers); t=" $(f2b_trusted) "
  for ip in $p; do
    [[ $t == *" $ip "* ]] && continue
    ui_yesno "Your address" "You are connected from $ip.\n\nAdd it to the addresses fail2ban never bans, so a few wrong logins cannot lock you out?\n\n(If your internet provider changes your address, add the new one later in 'Addresses fail2ban never bans'.)" yes &&
      conf_set "$CONF_DIR/main.conf" F2B_TRUSTED "$(f2b_trusted | xargs) $ip"
  done
  run_screen "Set up fail2ban" do_install_fail2ban
}
menu_f2b_trusted() {
  local c v l
  while c=$(ui_menu "Never banned" "Trusted: $(f2b_trusted | grep . || echo none)$(have tailscale && echo ", Tailscale devices").  Connected now from: $(ssh_peers | paste -sd' ' | grep . || echo -)" \
      add "Add an address or network (for example 203.0.113.5 or 203.0.113.0/24)" me "Add the address I am connected from" remove "Remove one"); do
    case $c in
      add) v=$(ui_input "Trusted address" "IP address or network:") || continue
        valid_ip_or_net "$v" || { ui_msg "Invalid" "That is not an IP address or network."; continue; }
        conf_set "$CONF_DIR/main.conf" F2B_TRUSTED "$(f2b_trusted | xargs) $v" ;;
      me) v=$(ssh_peers | paste -sd' '); [[ -n $v ]] || { ui_msg "Not found" "No SSH session was found."; continue; }
        conf_set "$CONF_DIR/main.conf" F2B_TRUSTED "$(echo "$(f2b_trusted) $v" | tr ' ' '\n' | sed '/^$/d' | sort -u | paste -sd' ')" ;;
      remove) l=$(f2b_trusted | tr ' ' '\n' | sed '/^$/d; s/$/\ttrusted/') ; [[ -n $l ]] || continue
        v=$(ui_pick "Remove" "Ban this address again when it guesses wrong:" <<<"$l") || continue
        conf_set "$CONF_DIR/main.conf" F2B_TRUSTED "$(f2b_trusted | tr ' ' '\n' | grep -vxF "$v" | paste -sd' ')" ;;
    esac
    have fail2ban-client && [[ -f /etc/fail2ban/jail.d/server-manager.local ]] && run_screen "Apply to fail2ban" do_install_fail2ban
  done
}
menu_security() {
  local c ip
  while c=$(ui_menu "Security" "Run the audit first, then fix what it reports" \
      audit    "Run security audit" \
      ufw      "Enable firewall (UFW)" \
      rules    "Manage firewall rules" \
      fail2ban "Install or reset fail2ban for SSH" \
      banned   "Show and unban addresses blocked by fail2ban" \
      trusted  "Addresses fail2ban never bans (yours)" \
      blockip  "Block an address for good" \
      lynis    "Deep security check of the whole system (Lynis)" \
      lynisrep "Last Lynis report" \
      scan     "Scan app images for known security holes (Grype)" \
      updates  "Updates: security updates, automatic updates, reboot"); do
    case $c in
      audit) clear; echo "Checking..."; security_audit | sed 's/\x1b\[[0-9;]*m//g' | ui_text "Security audit" ;;
      ufw) wizard_enable_ufw ;;
      rules) menu_firewall ;;
      fail2ban) wizard_fail2ban ;;
      trusted) menu_f2b_trusted ;;
      banned)
        systemctl is-active --quiet fail2ban || { ui_msg "fail2ban" "fail2ban is not running."; continue; }
        ip=$(fail2ban-client get sshd banip 2>/dev/null | tr ' ' '\n' | sed '/^$/d; s/$/\tblocked/' | ui_pick "Blocked addresses" "Select one to unban") || continue
        run_screen "Unban $ip" fail2ban-client set sshd unbanip "$ip" ;;
      blockip) wizard_block_ip ;;
      lynis) need_pkg lynis lynis "Lynis (security auditing tool)" && run_screen "Lynis security check (1 to 3 minutes)" do_lynis && lynis_report | ui_text "Lynis" ;;
      lynisrep) lynis_report | ui_text "Lynis" ;;
      scan) menu_scan ;;
      updates) menu_updates ;;
    esac
  done
}
