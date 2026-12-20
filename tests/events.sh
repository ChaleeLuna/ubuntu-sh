#!/bin/bash
# Tests of the event alerts, run as root on a test VM next to new.sh and mock_notify.py:
#   sudo bash events.sh
cd /home/ubuntu || exit 1
. ./new.sh
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
# shellcheck disable=SC2034  # used by the sourced program
TG_API="http://127.0.0.1:9888"
# The installed program sends Telegram messages to the mock on this machine
sed 's#^TG_API=.*#TG_API="http://127.0.0.1:9888"#' new.sh >/tmp/ev.sh; install -m 755 /tmp/ev.sh "$BIN_PATH"
pkill -f mock_notify.py; python3 mock_notify.py >/tmp/ev-mock.log 2>&1 & MOCK=$!; trap 'kill $MOCK 2>/dev/null' EXIT; sleep 1
install -d -m 700 "$CONF_DIR"; : >"$ALERT_CONF"; chmod 600 "$ALERT_CONF"
conf_set "$ALERT_CONF" TG_TOKEN 123:x; conf_set "$ALERT_CONF" TG_CHAT 1
has(){ grep -c "$1" /tmp/ev-mock.log; }
pamline(){ grep -c 'ssh-login-alert' /etc/pam.d/sshd; }

echo "=== switches"
event_on attack && ! event_on sudo && ok "defaults" || bad "defaults" "attack $(event_on attack; echo $?), sudo $(event_on sudo; echo $?)"
conf_set "$ALERT_CONF" SSH_LOGIN no; conf_set "$ALERT_CONF" UPDATES no
! event_on ssh && ! event_on app_versions && ok "old settings" || bad "old settings"
sed -i '/^SSH_LOGIN=\|^UPDATES=/d' "$ALERT_CONF"
event_set ssh on >/dev/null 2>&1; a=$(pamline); event_set ssh off >/dev/null 2>&1; b=$(pamline)
[[ $a == 1 && $b == 0 ]] && ok "switch ssh" || bad "switch ssh" "on $a, off $b"
# A fake set of problems; the real checks are replaced in this shell only
rm -f "$ALERT_STATE"; event_set disk off >/dev/null; : >/tmp/ev-mock.log
( alert_checks() { printf 'disk:/\tDisk / is 97%% full (1G free)\nram\tRAM is 95%% in use, only 90 MB left\n'; }; alerts_check >/dev/null 2>&1 ); sleep 1
[[ $(has 'RAM is 95') == 1 && $(has 'Disk / is 97') == 0 ]] && ok "problem filter" || bad "problem filter" "$(tail -2 /tmp/ev-mock.log)"
event_set disk on >/dev/null; rm -f "$ALERT_STATE"
: >/tmp/ev-mock.log; event_set backup_ok on >/dev/null; backup_run system >/dev/null 2>&1; sleep 1; n1=$(has 'BACKUP FINISHED')
event_set backup_ok off >/dev/null; backup_run system >/dev/null 2>&1; sleep 1; n2=$(has 'BACKUP FINISHED')
[[ $n1 == 1 && $n2 == 1 ]] && ok "backup ok event" || bad "backup ok event" "on $n1, after off $n2"
