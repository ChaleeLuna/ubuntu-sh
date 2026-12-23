# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Users and groups
# ---------------------------------------------------------------------------
human_users() { getent passwd | awk -F: '$3 >= 1000 && $3 < 60000 { print $1 }'; }
in_group() { id -nG -- "$1" 2>/dev/null | tr ' ' '\n' | match -xF -- "$2"; }
user_home() { getent passwd "$1" | cut -d: -f6; }
user_locked() { local e; e=$(getent shadow "$1" | cut -d: -f8); [[ -n $e ]] && (( e * 86400 <= EPOCHSECONDS )); }
key_count() {
  local f; f="$(user_home "$1")/.ssh/authorized_keys"
  [[ -f $f ]] && grep -cE '^[^#]*(ssh-|ecdsa-|sk-)' "$f" || { [[ -f $f ]] || echo 0; }
}
other_admins() { # usable sudo users except $1
  local u; for u in $(human_users); do
    [[ $u != "$1" ]] && in_group "$u" sudo && ! user_locked "$u" && echo "$u"
  done
}
user_table() {
  local u r
  printf '%-18s %-8s %-9s %-5s %s\n' USER ROLE STATE KEYS GROUPS
  for u in $(human_users); do
    r="user"; in_group "$u" sudo && r="admin"; in_group "$u" "$DEPLOY_GROUP" && r="deploy"
    printf '%-18s %-8s %-9s %-5s %s\n' "$u" "$r" "$(if user_locked "$u"; then echo locked; elif ssh_is_denied "$u"; then echo no-ssh; else echo active; fi)" \
      "$(key_count "$u")" "$(id -nG "$u" | tr ' ' ',')"
  done
}
pick_user() {
  local u; for u in $(human_users); do
    printf '%s\t%s\n' "$u" "$(id -nG "$u")"
  done | ui_pick "Select user" "${1:-Choose a user}"
}
# What membership of a group allows. "!" marks groups that equal full control of the server.
group_info() { # group
  case $1 in
    sudo|admin|wheel) echo "! Full administrator: runs any command as root with sudo (asks for the user's password)." ;;
    docker)           echo "! Controls Docker. Can start a container that mounts the whole disk, so it equals root, without a password." ;;
    lxd|incus-admin|libvirt) echo "! Controls containers or virtual machines; equals root." ;;
    "$DEPLOY_GROUP")  echo "Deploy users of this tool: start, stop, restart, deploy and read the logs of the apps in $APPS_DIR, and see Live Status. No root shell, no Docker group." ;;
    adm)              echo "Reads the system logs in /var/log (auth.log, syslog, nginx). Useful for monitoring; no changes." ;;
    systemd-journal)  echo "Reads the whole system journal (journalctl) of all services." ;;
    www-data)         echo "The web server (Nginx) runs as this group. Members can read website files that belong to it." ;;
    shadow)           echo "! Reads password hashes in /etc/shadow." ;;
    ssl-cert)         echo "Reads private TLS keys in /etc/ssl/private." ;;
    staff)            echo "May write to /usr/local (old Debian rule); rarely used." ;;
    users)            echo "Normal users. No extra rights." ;;
    syslog)           echo "The log service (rsyslog) writes the logs as this group." ;;
    crontab)          echo "System group of cron; members get nothing extra." ;;
    postgres)         echo "PostgreSQL installed with apt: owns the database files." ;;
    dialout|plugdev|cdrom|floppy|audio|video|netdev|dip|lpadmin|sambashare|render|input|kvm|sgx) echo "Hardware or desktop access (serial ports, USB, sound, video). Not needed on a server." ;;
    *) echo "Made on this server. Gives no rights by itself: only files or sudo rules that name it do." ;;
  esac
}
group_report() {
  local g gid m r line
  echo "Groups with members, or important for this server. '!' = equals full control of the server."
  echo
  while IFS=: read -r g _ gid m; do
    # Primary members (users whose own group this is) are not listed in /etc/group
    r=$(getent passwd | awk -F: -v id="$gid" '$4 == id && $3 >= 1000 && $3 < 60000 { print $1 }' | paste -sd,)
    m=$(printf '%s\n%s\n' "${m//,/$'\n'}" "${r//,/$'\n'}" | sed '/^$/d' | sort -u | paste -sd' ')
    [[ -n $m || $g =~ ^(sudo|docker|adm|www-data|$DEPLOY_GROUP)$ ]] || continue
    # A user's own private group is not interesting unless someone else is in it
    [[ $gid -ge 1000 && $m == "$g" ]] && getent passwd "$g" >/dev/null && continue
    printf '%s  (%s)\n' "$g" "${m:-no members}"
    group_info "$g" | fold -s -w 90 | sed 's/^/    /'
    # Extra rights given to the group by a sudo rule
    grep -rhsE "^[[:space:]]*%${g}[[:space:]]" /etc/sudoers /etc/sudoers.d 2>/dev/null | sed 's/^[[:space:]]*/    sudo rule: /' | cut -c1-120
    echo
  done < <(getent group | sort -t: -k3,3n)
  echo "Each user's own group (same name as the user) is not shown: it only holds that user."
}
pick_group() {
  getent group | awk -F: '($3 >= 1000 && $3 < 60000) || $1 ~ /^(sudo|docker|adm|www-data)$/ { print $1 "\t" $4 }' |
    while IFS=$'\t' read -r g m; do printf '%s\t%s\n' "$g" "$(group_info "$g" | cut -c1-60)"; done | ui_pick "Select group" "${1:-Choose a group}"
}
do_create_user() {
  getent passwd "$1" >/dev/null && { err "User $1 already exists"; return 1; }
  adduser --disabled-password --gecos "" "$1" || return 1
  usermod -p '*' "$1"     # no password, but key login still works
}
set_password() { printf '%s:%s\n' "$1" "$2" | chpasswd; }
# Written as the user, so a symlink in their home cannot redirect a root write.
do_add_key() { # user key
  local home tmp; home=$(user_home "$1")
  [[ $2 =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-[a-z0-9-]+|sk-[a-z0-9@.-]+)\ [A-Za-z0-9+/=]+(\ .*)?$ ]] || { err "That is not a public SSH key"; return 1; }
  tmp=$(mktemp); printf '%s\n' "$2" >"$tmp"
  ssh-keygen -l -f "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; err "The SSH key is damaged"; return 1; }
  rm -f "$tmp"
  printf '%s\n' "$2" | runuser -u "$1" -- /bin/sh -c '
    umask 077; mkdir -p "$1/.ssh" && chmod 700 "$1/.ssh" || exit 1
    f="$1/.ssh/authorized_keys"; read -r k
    grep -qxF -- "$k" "$f" 2>/dev/null && exit 0
    [ -s "$f" ] && [ -n "$(tail -c1 "$f")" ] && echo >>"$f"
    printf "%s\n" "$k" >>"$f" && chmod 600 "$f"' sh "$home"
}
ensure_deploy_sudoers() { # the group and its one sudo rule
  local tmp
  getent group "$DEPLOY_GROUP" >/dev/null || groupadd --system "$DEPLOY_GROUP" || return 1
  tmp=$(mktemp) || return 1
  printf '# Managed by server-manager. The script itself limits what this group can do.\n%%%s ALL=(root) NOPASSWD: %s\n' \
    "$DEPLOY_GROUP" "$BIN_PATH" >"$tmp"
  visudo -cf "$tmp" >/dev/null || { rm -f "$tmp"; err "sudoers rule was rejected"; return 1; }
  install -o root -g root -m 440 "$tmp" "$DEPLOY_SUDOERS"; rm -f "$tmp"
}
do_setup_deploy_role() { # user
  in_group "$1" sudo && { err "$1 is an administrator. Use a separate account for deploy."; return 1; }
  [[ -x $BIN_PATH ]] || { err "Install this tool to $BIN_PATH first"; return 1; }
  ensure_deploy_sudoers || return 1
  usermod -aG "$DEPLOY_GROUP" "$1" || return 1
  if in_group "$1" docker; then gpasswd -d "$1" docker && warn "Removed $1 from the docker group (it equals root)"; fi
  return 0
}
do_lock_user() { # usermod -L alone would still allow SSH keys, so expire the account too
  usermod -L -e 1 "$1" && { loginctl terminate-user "$1" 2>/dev/null; return 0; }
}
do_unlock_user() {
  usermod -e '' "$1" || return 1
  [[ $(getent shadow "$1" | cut -d: -f2) == '!$'* ]] && usermod -U "$1"
  [[ $(getent shadow "$1" | cut -d: -f2) == '!*' ]] && usermod -p '*' "$1"
  return 0
}
do_delete_user() { # user remove_home(yes|no)
  loginctl terminate-user "$1" 2>/dev/null; pkill -KILL -u "$1" 2>/dev/null; sleep 1
  if [[ $2 == yes ]]; then userdel -r "$1"; else userdel "$1"; fi
}
protect_user() { # refuses actions that would lock the operator out
  [[ $1 == root || $1 == "${SUDO_USER:-}" ]] && { ui_msg "Refused" "You cannot do this to the account you are using."; return 1; }
  if in_group "$1" sudo && [[ -z $(other_admins "$1") ]]; then
    ui_msg "Refused" "$1 is the only working administrator. Create another one first."; return 1
  fi
}
show_password() { # user password
  printf 'User:      %s\nPassword:  %s\n\nSave it in a password manager now.\nIt is not stored and will not be shown again.\n' "$1" "$2" | ui_text "New password"
}
wizard_key() { # user
  local k
  while k=$(ui_input "SSH key for $1" "Paste the PUBLIC key (one line, starts with ssh-ed25519 or ssh-rsa).\nCancel to skip."); do
    if do_add_key "$1" "$k" 2>/dev/null; then ui_msg "SSH key" "Key saved for $1."; return 0; fi
    ui_msg "Invalid key" "That is not a valid public key. Paste the content of the .pub file."
  done
  return 1
}
wizard_create_user() { # admin|user|deploy
  local u p msg
  u=$(ui_input "Create $1 account" "Username:" "$([[ $1 == deploy ]] && echo deploy)") || return
  valid_user "$u" || { ui_msg "Invalid" "Use lowercase letters, digits, - and _ (start with a letter)."; return; }
  if getent passwd "$u" >/dev/null; then
    [[ $1 == deploy ]] && ui_yesno "User exists" "$u already exists. Give it the deploy role?" || { [[ $1 == deploy ]] || ui_msg "Exists" "User $u already exists."; return; }
    (( $(id -u "$u") >= 1000 )) || { ui_msg "Refused" "$u is a system account."; return; }
  else
    msg=$(do_create_user "$u" 2>&1) || { ui_msg "Error" "$msg"; return; }
  fi
  log "Created or updated $1 account $u"
  case $1 in
    admin)
      usermod -aG sudo "$u"; p=$(random_password); set_password "$u" "$p"
      wizard_key "$u"; show_password "$u" "$p"
      ui_msg "Administrator ready" "$u can now use:  sudo server-manager\n\nTest the login in a second terminal before you change SSH settings:\n  $(ssh_hint "$u")" ;;
    user)
      if ui_yesno "Password" "Generate a random password for $u?\n(Choose No for SSH key login only.)" yes; then
        p=$(random_password); set_password "$u" "$p"; show_password "$u" "$p"
      fi
      wizard_key "$u" ;;
    deploy)
      msg=$(do_setup_deploy_role "$u" 2>&1) || { ui_msg "Error" "$msg"; return; }
      wizard_key "$u"
      ui_msg "Deploy user ready" "$u can log in with an SSH key and run:\n  server-manager\n\nFrom CI:\n  $(ssh_hint "$u") \"sudo server-manager app deploy APP\"\n\n$u can control apps and view status, but cannot change configuration." ;;
  esac
}
menu_users() {
  local c u g p m
  while c=$(ui_menu "User & Group Management" "Accounts on this server" \
      list    "List users" \
      groups  "List groups and what each one allows" \
      admin   "Create administrator (sudo)" \
      deploy  "Create deploy user (apps only)" \
      user    "Create regular user" \
      key     "Add SSH key to a user" \
      passwd  "Set a new random password" \
      lock    "Lock or unlock a user" \
      sudo    "Grant or revoke sudo" \
      delete  "Delete a user" \
      gadd    "Create group" \
      gdel    "Delete group" \
      gjoin   "Add user to group" \
      gleave  "Remove user from group"); do
    case $c in
      list) user_table | ui_text "Users" ;;
      groups) group_report | ui_text "Groups" ;;
      admin|deploy|user) wizard_create_user "$c" ;;
      key) u=$(pick_user) && wizard_key "$u" ;;
      passwd)
        u=$(pick_user "Generate a new password for") || continue
        in_group "$u" "$DEPLOY_GROUP" && { ui_msg "Refused" "Deploy users log in with SSH keys only."; continue; }
        ui_yesno "New password" "Replace the password of $u?" || continue
        p=$(random_password)
        if set_password "$u" "$p"; then log "New password for $u"; show_password "$u" "$p"; else ui_msg "Error" "Could not set the password."; fi ;;
      lock)
        u=$(pick_user) || continue
        if user_locked "$u"; then ui_yesno "Unlock" "Unlock $u?" yes && run_screen "Unlock $u" do_unlock_user "$u"
        else protect_user "$u" && ui_yesno "Lock" "Lock $u? This blocks passwords and SSH keys and ends open sessions." && run_screen "Lock $u" do_lock_user "$u"; fi ;;
      sudo)
        u=$(pick_user) || continue
        if in_group "$u" sudo; then
          protect_user "$u" && ui_yesno "Revoke sudo" "Remove administrator rights from $u?" && run_screen "Revoke sudo from $u" gpasswd -d "$u" sudo
        elif in_group "$u" "$DEPLOY_GROUP"; then ui_msg "Refused" "$u is a deploy user. Use a separate account for administration."
        else
          ui_yesno "Grant sudo" "Give $u full administrator rights?" || continue
          run_screen "Grant sudo to $u" usermod -aG sudo "$u"
          [[ $(passwd -S "$u" | awk '{print $2}') == P ]] || ui_msg "Password needed" "$u has no password, and sudo asks for one. Use 'Set a new random password' next."
        fi ;;
      delete)
        u=$(pick_user "Delete which user?") || continue
        protect_user "$u" || continue
        ui_type_to_confirm "This deletes the account $u." "$u" || continue
        m=no; ui_yesno "Home directory" "Also delete $(user_home "$u") and everything in it?" && m=yes
        run_screen "Delete user $u" do_delete_user "$u" "$m" ;;
      gadd)
        g=$(ui_input "Create group" "Group name:") || continue
        if valid_user "$g"; then run_screen "Create group $g" groupadd "$g"; else ui_msg "Invalid" "Invalid group name."; fi ;;
      gdel)
        g=$(getent group | awk -F: '$3 >= 1000 && $3 < 60000 { print $1 "\t" $4 }' | ui_pick "Delete group" "Choose a group") || continue
        ui_yesno "Delete group" "Delete group $g?" && run_screen "Delete group $g" groupdel "$g" ;;
      gjoin)
        u=$(pick_user) && g=$(pick_group "Add $u to") || continue
        ui_yesno "Add $u to $g" "$g: $(group_info "$g" | sed 's/^! //')\n\nAdd $u to $g?" yes || continue
        if [[ $g == docker ]]; then ui_yesno "Root access" "Members of the docker group can become root without a password.\nAdd $u anyway?" || continue; fi
        if [[ $g =~ ^(sudo|docker)$ ]] && in_group "$u" "$DEPLOY_GROUP"; then ui_msg "Refused" "$u is a deploy user and must not get root access."; continue; fi
        run_screen "Add $u to $g" usermod -aG "$g" "$u" ;;
      gleave)
        u=$(pick_user) || continue
        g=$(id -nG "$u" | tr ' ' '\n' | grep -vxF "$(id -gn "$u")" | ui_pick "Remove from group" "Groups of $u") || continue
        if [[ $g == sudo ]]; then protect_user "$u" || continue; fi
        run_screen "Remove $u from $g" gpasswd -d "$u" "$g" ;;
    esac
  done
}
