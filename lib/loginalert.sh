# shellcheck shell=bash
# ---------------------------------------------------------------------------
# A message on every SSH login, sent at once through the alert channels
#
# sshd runs a tiny hook through PAM (session optional pam_exec.so). The hook hands
# the work to "server-manager alerts ssh-login USER IP" in the background and
# always ends at once with success, so a broken or missing server-manager can
# never slow down or stop a login.
# ---------------------------------------------------------------------------
LOGIN_HOOK="/usr/local/lib/server-manager/ssh-login-alert"
LOGIN_PAM="/etc/pam.d/sshd"
LOGIN_MARK="# server-manager ssh login alert"
LOGIN_QUIET_SECS=600     # one message per user and address in 10 minutes (deploy jobs log in often)

login_alert_installed() { grep -qF "$LOGIN_MARK" "$LOGIN_PAM" 2>/dev/null; }
login_alert_add() { # hook and PAM line, without touching the setting
  install -d -m 755 "$(dirname "$LOGIN_HOOK")" || return 1
  cat >"$LOGIN_HOOK" <<EOF || return 1
#!/bin/sh
# Called by PAM when an SSH session opens. Never fails and never waits.
[ "\${PAM_TYPE:-}" = open_session ] || exit 0
[ -x $BIN_PATH ] || exit 0
setsid $BIN_PATH alerts ssh-login "\${PAM_USER:-}" "\${PAM_RHOST:-}" </dev/null >/dev/null 2>&1 &
exit 0
EOF
  chown root:root "$LOGIN_HOOK"; chmod 755 "$LOGIN_HOOK"
  login_alert_installed || printf '%s\nsession optional pam_exec.so quiet %s\n' "$LOGIN_MARK" "$LOGIN_HOOK" >>"$LOGIN_PAM"
}
login_alert_remove() { # hook and PAM line, without touching the setting
  if login_alert_installed; then
    sed -i "\\|^${LOGIN_MARK}\$|d; \\|pam_exec.so quiet ${LOGIN_HOOK}\$|d" "$LOGIN_PAM"
  fi
  rm -f "$LOGIN_HOOK"
}
login_alert_on() { conf_set "$ALERT_CONF" SSH_LOGIN yes; login_alert_add && log "SSH login alerts on"; }
login_alert_off() { conf_set "$ALERT_CONF" SSH_LOGIN no; login_alert_remove; log "SSH login alerts off"; }

login_alert_quiet() { # user ip -> 0 when no message is wanted for them
  local u
  for u in $(alert_value SSH_QUIET_USERS); do [[ $u == "$1" ]] && return 0; done
  [[ -n $(alert_value SSH_QUIET_NETS) && -n $2 ]] || return 1
  # shellcheck disable=SC2046
  python3 -I -c 'import ipaddress, sys
ip = ipaddress.ip_address(sys.argv[1])
sys.exit(0 if any(ip in ipaddress.ip_network(n, strict=False) for n in sys.argv[2:]) else 1)' "$2" $(alert_value SSH_QUIET_NETS) 2>/dev/null
}
login_method() { # user ip -> publickey, password, keyboard-interactive ... from the newest sshd line
  local i m
  for i in 1 2 3 4; do
    m=$(journalctl -t sshd -t sshd-session --since "-2min" --no-pager -o cat 2>/dev/null |
      sed -n "s/^Accepted \([^ ]*\) for $1 from $2 port .*/\1/p" | tail -n 1)
    [[ -n $m ]] && { echo "$m"; return; }
    sleep .5
  done
  echo unknown
}
do_login_alert() { # user ip ; from the PAM hook
  local u=$1 ip=$2 f="$CONF_DIR/sshlogin.last" now last tmp
  [[ $u =~ ^[a-z_][a-z0-9_.-]*\$?$ && ${#u} -le 32 ]] || return 0
  [[ $ip =~ ^[0-9A-Fa-f.:]{2,45}$ ]] || ip="unknown"
  [[ $(alert_value SSH_LOGIN) == yes && $(alert_channels) != none ]] || return 0
  login_alert_quiet "$u" "$ip" && return 0
  now=$EPOCHSECONDS
  last=$(awk -v u="$u" -v a="$ip" '$1 == u && $2 == a { print $3 }' "$f" 2>/dev/null | tail -n 1)
  [[ -n $last ]] && (( now - last < LOGIN_QUIET_SECS )) && return 0
  tmp=$(mktemp "$f.XXXXXX") || return 1
  { awk -v u="$u" -v a="$ip" -v t="$now" '!($1 == u && $2 == a) && t - $3 < 86400' "$f" 2>/dev/null; echo "$u $ip $now"; } >"$tmp" && mv -f "$tmp" "$f"
  alert_send "SSH LOGIN: $u from $ip ($(login_method "$u" "$ip")) at $(TZ=$(ui_tz) date +%H:%M:%S)"
}

menu_login_alert() {
  local c v
  while c=$(ui_menu "SSH login alerts" "A message each time someone logs in over SSH: user, address and method. At most one per user and address in 10 minutes. Now: $(login_alert_installed && echo on || echo off)." \
      toggle "Turn $(login_alert_installed && echo off || echo on)" \
      users "Users without a message: $(alert_value SSH_QUIET_USERS | grep . || echo none)" \
      nets "Networks without a message: $(alert_value SSH_QUIET_NETS | grep . || echo none)"); do
    case $c in
      toggle)
        if login_alert_installed; then login_alert_off
        else [[ $(alert_channels) == none ]] && ui_msg "No channel" "Add Telegram, LINE or Discord first, or no message can be sent."; login_alert_on; fi ;;
      users)
        v=$(ui_input "Users without a message" "User names separated by spaces (empty: a message for everyone):" "$(alert_value SSH_QUIET_USERS)") || continue
        [[ $v =~ ^[a-z_0-9.\ -]*$ ]] || { ui_msg "Users" "Only user names separated by spaces."; continue; }
        conf_set "$ALERT_CONF" SSH_QUIET_USERS "$(echo $v)" ;;   # echo: one space between names
      nets)
        local hint=""; have tailscale && hint=" Tailscale devices are in 100.64.0.0/10."
        v=$(ui_input "Networks without a message" "Networks in CIDR form separated by spaces, like 192.168.1.0/24.$hint Empty: a message for every address:" "$(alert_value SSH_QUIET_NETS)") || continue
        if [[ -n $v ]] && ! python3 -I -c 'import ipaddress, sys; [ipaddress.ip_network(n, strict=False) for n in sys.argv[1:]]' $v 2>/dev/null; then
          ui_msg "Networks" "Write networks like 192.168.1.0/24 or 100.64.0.0/10."; continue
        fi
        conf_set "$ALERT_CONF" SSH_QUIET_NETS "$(echo $v)" ;;
    esac
  done
}
