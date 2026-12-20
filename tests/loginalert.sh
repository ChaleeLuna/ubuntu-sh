#!/bin/bash
# Tests of the SSH login alert, run as root on a test VM next to new.sh and mock_notify.py:
#   sudo bash loginalert.sh
cd /home/ubuntu || exit 1
. ./new.sh
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
# The installed program sends Telegram messages to the mock on this machine
sed 's#^TG_API=.*#TG_API="http://127.0.0.1:9888"#' new.sh >/tmp/la.sh; install -m 755 /tmp/la.sh "$BIN_PATH"
pkill -f mock_notify.py; python3 mock_notify.py >/tmp/la-mock.log 2>&1 & MOCK=$!; trap 'kill $MOCK 2>/dev/null' EXIT; sleep 1
conf_set "$ALERT_CONF" TG_TOKEN 123:x; conf_set "$ALERT_CONF" TG_CHAT 1
conf_set "$ALERT_CONF" SSH_QUIET_USERS ""; conf_set "$ALERT_CONF" SSH_QUIET_NETS ""
id t1 >/dev/null 2>&1 || useradd -m -s /bin/bash t1
[[ -f /root/t1key ]] || ssh-keygen -q -t ed25519 -N '' -f /root/t1key
install -d -m 700 -o t1 -g t1 /home/t1/.ssh; install -m 600 -o t1 -g t1 /root/t1key.pub /home/t1/.ssh/authorized_keys
sshl(){ timeout 20 ssh -i /root/t1key -o StrictHostKeyChecking=no -o BatchMode=yes t1@127.0.0.1 true >/dev/null 2>&1; }
cnt(){ grep -c "SSH LOGIN: ${1:-t1} from" /tmp/la-mock.log; }
fresh(){ rm -f "$CONF_DIR/sshlogin.last"; }
pamline(){ grep -c 'ssh-login-alert' /etc/pam.d/sshd; }

conf_del_ssh(){ sed -i '/^SSH_LOGIN=/d; /^EV_SSH=/d' "$ALERT_CONF"; }
conf_del_ssh; alerts_off >/dev/null 2>&1; alerts_on >/dev/null 2>&1; a=$(pamline); alerts_off >/dev/null 2>&1; b=$(pamline)
[[ $a == 1 && $b == 0 && $(event_on ssh; echo $?) == 0 ]] && ok "follows alerts switch" || bad "follows alerts switch" "after on $a, after off $b, event ssh $(event_on ssh; echo $?)"
login_alert_on >/dev/null 2>&1; fresh; sshl; sleep 5
grep -q 'SSH LOGIN: t1 from 127.0.0.1 (publickey)' /tmp/la-mock.log && ok "alert on login" || bad "alert on login" "$(tail -2 /tmp/la-mock.log)"
sshl; sleep 4; [[ $(cnt) == 1 ]] && ok "once per 10 minutes" || bad "once per 10 minutes" "$(cnt) messages"
fresh; conf_set "$ALERT_CONF" SSH_QUIET_USERS "nobody t1"; sshl; sleep 4; conf_set "$ALERT_CONF" SSH_QUIET_USERS ""
[[ $(cnt) == 1 ]] && ok "quiet user" || bad "quiet user" "$(cnt) messages"
fresh; conf_set "$ALERT_CONF" SSH_QUIET_NETS "10.0.0.0/8 127.0.0.0/8"; sshl; sleep 4; conf_set "$ALERT_CONF" SSH_QUIET_NETS ""
[[ $(cnt) == 1 ]] && ok "quiet network" || bad "quiet network" "$(cnt) messages"
login_alert_off >/dev/null 2>&1; fresh; sshl; sleep 4
[[ $(pamline) == 0 && ! -e /usr/local/lib/server-manager/ssh-login-alert && $(cnt) == 1 ]] && ok "off" || bad "off" "pam lines $(pamline), messages $(cnt)"
login_alert_on >/dev/null 2>&1; mv "$BIN_PATH" /tmp/la-away; t0=$(date +%s%N); sshl; r=$?; t1=$(( ($(date +%s%N) - t0) / 1000000 )); mv /tmp/la-away "$BIN_PATH"
[[ $r == 0 && $t1 -lt 5000 ]] && ok "login survives" || bad "login survives" "exit $r after ${t1} ms"
ms(){ local t0 _; t0=$(date +%s%N); for _ in 1 2 3; do fresh; sshl; done; echo $(( ($(date +%s%N) - t0) / 3000000 )); }
login_alert_off >/dev/null 2>&1; off=$(ms); login_alert_on >/dev/null 2>&1; on=$(ms)
(( on - off < 1500 )) && ok "fast login" || bad "fast login" "off ${off} ms, on ${on} ms"
id dep >/dev/null 2>&1 || useradd -m -s /bin/bash dep; do_setup_deploy_role dep >/dev/null 2>&1; fresh; sleep 4
su - dep -c "sudo -n $BIN_PATH alerts ssh-login x 1.2.3.4" >/dev/null 2>&1; d=$?; sleep 3
[[ $d != 0 && $(cnt x) == 0 ]] && ok "deploy refused" || bad "deploy refused" "exit $d, messages $(cnt x)"
login_alert_off >/dev/null 2>&1
