# shellcheck shell=bash
# ---------------------------------------------------------------------------
# SSH access: hardening, port, users who may not log in, and login attempts
# ---------------------------------------------------------------------------
readonly SSH_PORT_FILE="/etc/ssh/sshd_config.d/01-server-manager-port.conf"
readonly SSH_PORT_PREV="$CONF_DIR/ssh-port.previous"
readonly SSH_DENY_FILE="/etc/ssh/sshd_config.d/02-server-manager-deny.conf"

sshd_value() { mkdir -p /run/sshd; sshd -T 2>/dev/null | awk -v k="$1" '$1 == k { print $2; exit }'; }
ssh_ports() {
  { mkdir -p /run/sshd; sshd -T 2>/dev/null | awk '$1 == "port" { print $2 }'
    ss -Hltnp 2>/dev/null | awk '/"sshd"/ { n = split($4, a, ":"); print a[n] }'; } | sort -un
}
ssh_hint() { # user ; the login command for this server
  local p; p=$(sshd_value port); [[ -n $p && $p != 22 ]] && p="-p $p " || p=""
  printf 'ssh %s%s@%s' "$p" "$1" "$(server_ip)"
}
# Newer Ubuntu releases let systemd listen (ssh.socket). Open sessions survive both ways.
# systemd refuses to start a unit that was restarted too often and then leaves SSH
# dead, so the counter is cleared first and the result is always checked.
restart_ssh_listener() {
  local port i unit=ssh.service
  mkdir -p /run/sshd; port=$(sshd_value port); [[ -n $port ]] || return 1
  systemctl daemon-reload
  if systemctl is-active --quiet ssh.socket || systemctl is-enabled --quiet ssh.socket 2>/dev/null; then unit=ssh.socket; fi
  for i in 1 2 3 4 5; do
    systemctl reset-failed ssh.socket ssh.service 2>/dev/null
    # The socket cannot restart while the service it started is still active
    [[ $unit == ssh.socket ]] && systemctl stop ssh.service 2>/dev/null
    systemctl restart "$unit"
    sleep 0.5; port_in_use "$port" && return 0
    sleep "$i"
  done
  err "SSH is not listening on port $port"; return 1
}
sync_fail2ban_port() {
  local f=/etc/fail2ban/jail.d/server-manager.local
  [[ -f $f ]] || return 0
  sed -i "s/^port = .*/port = $(sshd_value port)/" "$f" && systemctl try-restart fail2ban
}
do_set_ssh_port() { # port
  local other
  # "Port" lines add up across files, so another one would keep the old port open
  other=$(grep -lsiE '^[[:space:]]*(Port[[:space:]]|ListenAddress[[:space:]].*[]0-9]:[0-9]+[[:space:]]*$)' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf | grep -vxF "$SSH_PORT_FILE" | paste -sd' ')
  [[ -z $other ]] || { err "The SSH port is already set in: $other. Remove the Port line there first."; return 1; }
  if [[ -f $SSH_PORT_FILE ]]; then cp -p "$SSH_PORT_FILE" "$SSH_PORT_PREV"; else : >"$SSH_PORT_PREV"; fi
  if ufw_active; then ufw allow "$1/tcp" comment 'SSH' || return 1; fi
  printf '# Managed by server-manager\nPort %s\n' "$1" >"$SSH_PORT_FILE"; chmod 600 "$SSH_PORT_FILE"
  mkdir -p /run/sshd
  if sshd -t && restart_ssh_listener && port_in_use "$1"; then sync_fail2ban_port; return 0; fi
  err "SSH did not start on port $1. Going back to the previous port."
  do_undo_ssh_port; return 1
}
do_undo_ssh_port() {
  if [[ -s $SSH_PORT_PREV ]]; then cp -p "$SSH_PORT_PREV" "$SSH_PORT_FILE"; else rm -f "${SSH_PORT_FILE:?}"; fi
  restart_ssh_listener; sync_fail2ban_port
}
wizard_ssh_port() {
  local old new u
  old=$(sshd_value port); u=${SUDO_USER:-root}
  new=$(ui_input "SSH port" "Current port: $old\n\nNew port (1024 to 65535, or 22).\nAnother port keeps simple bots away; it does not replace keys and fail2ban:" "$old") || return
  [[ $new == "$old" ]] && return
  valid_port "$new" && { (( new >= 1024 )) || [[ $new == 22 ]]; } || { ui_msg "Invalid" "Enter 22 or a number from 1024 to 65535."; return; }
  port_in_use "$new" && { ui_msg "In use" "Port $new is already used by another service."; return; }
  ui_yesno "SSH port" "Change the SSH port from $old to $new?\n\nIf your provider has its own firewall (security group), open TCP port $new there FIRST.\n\nKeep this session open. If you do not confirm a working login within 5 minutes, the old port comes back automatically." || return
  guard_start srvmgr-port-rollback "$BIN_PATH ssh-port-undo" || { ui_msg "Error" "Could not schedule the automatic rollback. Nothing was changed."; return; }
  if ! run_screen "Change SSH port to $new" do_set_ssh_port "$new"; then guard_keep srvmgr-port-rollback; return; fi
  if ui_yesno "Test now" "Open a SECOND terminal and log in:\n\n  $(ssh_hint "$u")\n\nDid the login work?\nYes = keep port $new.   No = go back to port $old."; then
    if guard_keep srvmgr-port-rollback; then
      ufw_active && ufw delete allow "$old/tcp" >/dev/null 2>&1
      log "SSH port changed from $old to $new"
      ui_msg "Done" "SSH now uses port $new. From now on:\n\n  $(ssh_hint "$u")\n\nIn ~/.ssh/config on your computer change the line to:  Port $new\nCI jobs need the new port too."
    else ui_msg "Undone" "The 5 minutes had passed, so port $old is active again."; fi
  else
    guard_keep srvmgr-port-rollback; do_undo_ssh_port
    ufw_active && ufw delete allow "$new/tcp" >/dev/null 2>&1
    ui_msg "Undone" "SSH uses port $old again."
  fi
}

# --- users who may not use SSH -----------------------------------------------
ssh_denied_users() { [[ -f $SSH_DENY_FILE ]] && sed -n 's/^DenyUsers //p' "$SSH_DENY_FILE" | tr ' ' '\n'; return 0; }
ssh_is_denied() { ssh_denied_users | match -xF -- "$1"; }
do_ssh_deny() { # deny|allow user
  local list bak=""
  list=$(ssh_denied_users | grep -vxF -- "$2")
  [[ $1 == deny ]] && list+=$'\n'"$2"
  list=$(sed '/^$/d' <<<"$list" | sort -u | paste -sd' ')
  if [[ -f $SSH_DENY_FILE ]]; then bak=$(mktemp) && cp -p "$SSH_DENY_FILE" "$bak"; fi
  if [[ -n $list ]]; then printf '# Managed by server-manager\nDenyUsers %s\n' "$list" >"$SSH_DENY_FILE"; chmod 600 "$SSH_DENY_FILE"
  else rm -f "${SSH_DENY_FILE:?}"; fi
  mkdir -p /run/sshd
  if sshd -t && reload_sshd; then
    [[ -n $bak ]] && rm -f "${bak:?}"
    [[ $1 == deny ]] && loginctl terminate-user "$2" 2>/dev/null
    return 0
  fi
  if [[ -n $bak ]]; then mv -f "$bak" "$SSH_DENY_FILE"; else rm -f "${SSH_DENY_FILE:?}"; fi
  reload_sshd; return 1
}
wizard_ssh_users() {
  local u
  while u=$({ for u in root $(human_users); do
        if ssh_is_denied "$u"; then printf '%s\tBLOCKED from SSH\n' "$u"; else printf '%s\tallowed (%s SSH keys)\n' "$u" "$(key_count "$u")"; fi
      done; } | ui_pick "SSH access" "Select a user to block or allow. Blocked users can still use the server's console."); do
    if ssh_is_denied "$u"; then
      ui_yesno "Allow SSH" "Allow $u to log in over SSH again?" yes && run_screen "Allow SSH for $u" do_ssh_deny allow "$u"
      continue
    fi
    [[ $u == "${SUDO_USER:-}" ]] && { ui_msg "Refused" "You are logged in as $u. Use another administrator to block this account."; continue; }
    if [[ $u != root ]] && in_group "$u" sudo && [[ -z $(admins_with_keys | grep -vxF -- "$u") ]]; then
      ui_msg "Refused" "$u is the only administrator who can log in with an SSH key."; continue
    fi
    ui_yesno "Block SSH" "Block $u from SSH? Open sessions of $u are closed." && run_screen "Block SSH for $u" do_ssh_deny deny "$u"
  done
}

# --- login attempts ------------------------------------------------------------
# "TIME PID USER IP", one line per connection. The user name is chosen by the
# visitor and may contain anything, so the address is taken from the end.
ssh_attempts() { # days
  journalctl -q --since "-$1d" -t sshd -t sshd-session --no-pager -o short-iso 2>/dev/null | perl -ne '
    next unless /^(\S+) \S+ sshd(?:-session)?\[(\d+)\]: (.*)$/; my ($t, $p, $m) = ($1, $2, $3);
    next unless $m =~ /^(?:Invalid user|Failed \S+ for(?: invalid user)?|User|(?:Connection (?:closed|reset) by|Disconnected from) (?:authenticating|invalid) user) (.*?)(?: from)? ([0-9a-fA-F.:]+) (?:port \d+(?: ssh2?)?(?::.*)?(?: \[preauth\])?|not allowed because .*)$/;
    my ($u, $i) = ($1, $2); next if $seen{"$p $i"}++;
    $u =~ s/[^\x21-\x7e]+/_/g; $u = "(empty)" if $u eq ""; print substr($t, 0, 19), " $p ", substr($u, 0, 32), " $i\n";'
}
attempts_report() { # days
  local f; f=$(mktemp) || return 1
  ssh_attempts "$1" >"$f"
  echo "Rejected SSH logins in the last $1 days: $(wc -l <"$f")"
  echo "Addresses: $(awk '{ print $4 }' "$f" | sort -u | wc -l)    Blocked now by fail2ban: $(fail2ban-client get sshd banip 2>/dev/null | wc -w)"
  echo; echo "Most active addresses"; awk '{ c[$4]++; l[$4] = $1 } END { for (i in c) printf "%7d  %-39s last %s\n", c[i], i, l[i] }' "$f" | sort -rn | head -n 15
  echo; echo "Most tried user names";  awk '{ c[$3]++ } END { for (i in c) printf "%7d  %s\n", c[i], i }' "$f" | sort -rn | head -n 15
  echo; echo "Latest attempts"; tail -n 40 "$f" | tac | awk '{ printf "  %s  %-32s %s\n", $1, $3, $4 }'
  rm -f "${f:?}"
}
do_block_ip() { # address
  # The firewall only acts on new packets in order, so the rule must come first
  ufw prepend deny from "$1" comment 'Blocked by server-manager' || return 1
  ss -K dst "$1" >/dev/null 2>&1; return 0
}
wizard_block_ip() {
  local ip
  ufw_active || { ui_msg "Firewall" "Enable the firewall first (Security > Enable firewall)."; return; }
  ip=$({ ssh_attempts 7 | awk '{ c[$4]++ } END { for (i in c) print c[i], i }' | sort -rn | head -n 30 | awk '{ print $2 "\t" $1 " attempts in 7 days" }'
      printf 'other\tEnter an address\n'; } | ui_pick "Block an address" "It is blocked for good, on all ports") || return
  if [[ $ip == other ]]; then ip=$(ui_input "Block an address" "IP address or network (203.0.113.5 or 203.0.113.0/24):") || return; fi
  [[ $ip =~ ^[0-9a-fA-F:.]+(/[0-9]{1,3})?$ && $ip == *[.:]* && ! $ip =~ ^(0\.0\.0\.0|::)(/|$) ]] || { ui_msg "Invalid" "Invalid address."; return; }
  ss -Htn state established "( sport = :$(sshd_value port) )" 2>/dev/null | awk '{ print $4 }' | match -F "${ip%%/*}:" &&
    { ui_msg "Refused" "$ip has an open SSH session right now. It could be your own address."; return; }
  ui_yesno "Block" "Block $ip on all ports?\nTo undo it later: Security > Manage firewall rules > Delete a rule." && run_screen "Block $ip" do_block_ip "$ip"
}

# --- keys only, no root --------------------------------------------------------
# Administrators who could still get in and use sudo after hardening
admins_with_keys() {
  local u; for u in $(other_admins ""); do
    (( $(key_count "$u") > 0 )) || continue
    ssh_is_denied "$u" && continue
    [[ $(passwd -S "$u" | awk '{ print $2 }') == P ]] || sudo -l -U "$u" 2>/dev/null | match NOPASSWD || continue
    echo "$u"
  done
}
reload_sshd() { systemctl try-reload-or-restart ssh && sleep 0.5; }   # sshd re-executes itself
do_unharden_ssh() { rm -f "${SSH_DROPIN:?}"; reload_sshd; }
do_harden_ssh() {
  grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config || { err "sshd_config does not include sshd_config.d"; return 1; }
  cat >"$SSH_DROPIN" <<'EOF'
# Managed by server-manager
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
MaxAuthTries 4
X11Forwarding no
EOF
  chmod 600 "$SSH_DROPIN"; mkdir -p /run/sshd
  sshd -t && reload_sshd && return 0
  do_unharden_ssh; return 1
}
wizard_harden_ssh() {
  local a u seen=""
  a=$(admins_with_keys | paste -sd' ')
  if [[ -z $a ]]; then
    ui_msg "Not safe yet" "Hardening turns off root and password logins.\nNo administrator has both an SSH key and a working password for sudo, so you would be locked out.\n\nGo to Users & Groups > Create administrator first."; return
  fi
  for u in $a; do
    journalctl -q -t sshd -t sshd-session --no-pager 2>/dev/null | match "Accepted publickey for $u " && seen+="$u "
  done
  ui_yesno "Harden SSH" "This turns off root login and password login.\n\nAdministrators with a key: $a\nAlready logged in with a key: ${seen:-none seen}\n\nKeep this session open. If you do not confirm a working login within 5 minutes, the change is undone automatically. Continue?" || return
  guard_start srvmgr-ssh-rollback "$BIN_PATH ssh-undo" || { ui_msg "Error" "Could not schedule the automatic rollback. Nothing was changed."; return; }
  if ! run_screen "Harden SSH" do_harden_ssh; then guard_keep srvmgr-ssh-rollback; return; fi
  if ui_yesno "Test now" "Open a SECOND terminal and log in:\n\n  $(ssh_hint "${a%% *}")\n\nDid the login work?\nYes = keep the change.   No = undo it now."; then
    if guard_keep srvmgr-ssh-rollback; then ui_msg "Done" "SSH now accepts keys only, and root login is off."
    else ui_msg "Undone" "The 5 minutes had passed, so the change was already undone. Run it again."; fi
  else
    guard_keep srvmgr-ssh-rollback; do_unharden_ssh; ui_msg "Undone" "The previous SSH settings are active again."
  fi
}
recent_logins() {
  echo "Logged in now:"; who; echo; echo "Accepted SSH logins (7 days):"
  journalctl -q --since -7d -t sshd -t sshd-session --no-pager -o short 2>/dev/null | grep Accepted | tail -n 40 | tac
}
# --- root ----------------------------------------------------------------------
# Sorts before the hardening file, so this setting wins over it and over cloud-init.
readonly SSH_ROOT_FILE="/etc/ssh/sshd_config.d/00-server-manager-root.conf"
root_ssh_blocked() { [[ $(sshd_value permitrootlogin) == no ]]; }
root_password_state() { case $(passwd -S root 2>/dev/null | awk '{ print $2 }') in L) echo locked ;; P) echo set ;; NP) echo empty ;; *) echo unknown ;; esac; }
root_status() { echo "SSH login: $(root_ssh_blocked && echo blocked || echo "ALLOWED ($(sshd_value permitrootlogin))").  Password: $(root_password_state)"; }
do_root_ssh() { # block | keyonly | allow (= back to the system's own setting)
  case $1 in
    allow) rm -f "${SSH_ROOT_FILE:?}" ;;
    block) printf '# Managed by server-manager: root may not log in over SSH; administrators use sudo\nPermitRootLogin no\n' >"$SSH_ROOT_FILE" ;;
    keyonly) printf '# Managed by server-manager: root logs in with a key only\nPermitRootLogin prohibit-password\n' >"$SSH_ROOT_FILE" ;;
  esac
  [[ -f $SSH_ROOT_FILE ]] && chmod 600 "$SSH_ROOT_FILE"
  mkdir -p /run/sshd
  if sshd -t && reload_sshd; then info "Root login over SSH: $(sshd_value permitrootlogin)"; return 0; fi
  rm -f "${SSH_ROOT_FILE:?}"; reload_sshd; err "sshd rejected the change; it was undone"; return 1
}
do_root_password() { # lock|unlock
  if [[ $1 == lock ]]; then passwd -l root >/dev/null && info "The root password is locked: no 'su -' and no password login as root. sudo still works."; return; fi
  passwd -u root >/dev/null 2>&1
  if [[ $(root_password_state) == set ]]; then info "The root password works again."; return 0; fi
  err "root has no password to unlock. Set one with: sudo passwd root"; return 1
}
# Same safety net as hardening: someone else must be able to get in, and the change
# undoes itself unless a second login is confirmed within 5 minutes.
wizard_root_ssh() {
  local a
  if root_ssh_blocked; then
    ui_yesno "Allow root" "Allow root to log in over SSH again (with a key only, never with a password)?\n\nNot recommended: administrators should log in as themselves and use sudo." || return
    run_screen "Allow root login with a key" do_root_ssh keyonly
    return
  fi
  a=$(admins_with_keys | paste -sd' ')
  [[ -n $a ]] || { ui_msg "Not safe yet" "No administrator has both an SSH key and a password for sudo, so nobody could get in as an administrator after root is blocked.\n\nCreate one first: User & Group Management > Create administrator (sudo)."; return; }
  ui_yesno "Block root over SSH" "Root will no longer log in over SSH. Administrators log in as themselves and use sudo: $a\n\nKeep this session open. Unless you confirm a working login within 5 minutes, it is undone automatically. Continue?" || return
  guard_start srvmgr-root-rollback "rm -f $SSH_ROOT_FILE; systemctl try-reload-or-restart ssh" || { ui_msg "Error" "Could not schedule the automatic rollback. Nothing was changed."; return; }
  if ! run_screen "Block root login over SSH" do_root_ssh block; then guard_keep srvmgr-root-rollback; return; fi
  if ui_yesno "Test now" "Open a SECOND terminal and log in as an administrator, then run 'sudo -v':\n\n  $(ssh_hint "${a%% *}")\n\nDid the login and sudo work?\nYes = keep it.   No = undo now."; then
    if guard_keep srvmgr-root-rollback; then ui_msg "Done" "Root can no longer log in over SSH."; else ui_msg "Undone" "The 5 minutes had passed, so it was undone. Run it again."; fi
  else guard_keep srvmgr-root-rollback; do_root_ssh allow >/dev/null; ui_msg "Undone" "Root may log in over SSH as before."; fi
}
wizard_root_password() {
  local a
  if [[ $(root_password_state) == locked ]]; then
    ui_yesno "Unlock root password" "Allow the root password again ('su -' and the provider's web console)?" && run_screen "Unlock the root password" do_root_password unlock; return
  fi
  a=$(admins_with_keys | paste -sd' ')
  [[ -n $a ]] || { ui_msg "Not safe yet" "Create an administrator with an SSH key and a sudo password first (User & Group Management)."; return; }
  ui_yesno "Lock root password" "Nobody can log in as root with a password any more: not with 'su -', not on the provider's web console. Administrators ($a) keep using sudo.\n\nIf every administrator loses access, you need the provider's recovery mode. Continue?" && run_screen "Lock the root password" do_root_password lock
}
menu_root() {
  local c
  while c=$(ui_menu "Disable root" "$(root_status)" \
      ssh "Root login over SSH - $(root_ssh_blocked && echo "blocked (choose to allow)" || echo "allowed (choose to block)")" \
      password "Root password (su, web console) - $(root_password_state)$([[ $(root_password_state) == locked ]] && echo " (choose to unlock)" || echo " (choose to lock)")"); do
    case $c in ssh) wizard_root_ssh ;; password) wizard_root_password ;; esac
  done
}
menu_ssh() {
  local c u
  while c=$(ui_menu "SSH Management" "Port $(sshd_value port)   Root login: $(sshd_value permitrootlogin)   Passwords: $(sshd_value passwordauthentication)" \
      root     "Disable root: SSH login and password - $(root_ssh_blocked && echo "SSH blocked" || echo "SSH allowed")" \
      port     "Change the SSH port" \
      users    "Choose who may not log in over SSH" \
      key      "Add an SSH key to a user" \
      harden   "Harden SSH (keys only, no root)" \
      undo     "Undo SSH hardening"); do
    case $c in
      root) menu_root ;;
      port) wizard_ssh_port ;;
      users) wizard_ssh_users ;;
      key) u=$(pick_user) && wizard_key "$u" ;;
      harden) wizard_harden_ssh ;;
      undo) ui_yesno "Undo" "Remove the hardened SSH settings?" && run_screen "Undo SSH hardening" do_unharden_ssh ;;
    esac
  done
}
