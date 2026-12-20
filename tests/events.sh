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

echo "=== journal events"
fails(){ local i; for i in $(seq "$1"); do logger -t sshd "Failed password for invalid user x$i from 10.9.9.9 port 4$i ssh2"; done; }
rm -f "$CONF_DIR"/events.*; : >/tmp/ev-mock.log; fails 30; events_scan; sleep 1
[[ -s $CONF_DIR/events.cursor && $(has 'SOMEONE TRIES') == 0 ]] && ok "first run quiet" || bad "first run quiet" "cursor $(wc -c <"$CONF_DIR/events.cursor" 2>&1), $(tail -1 /tmp/ev-mock.log)"
fails 25; events_scan; sleep 1; a=$(has 'SOMEONE TRIES TO GET IN'); fails 25; events_scan; sleep 1; b=$(has 'SOMEONE TRIES TO GET IN')
[[ $a == 1 && $b == 1 ]] && grep -q 'failed SSH logins in 5 minutes' /tmp/ev-mock.log && ok "attack" || bad "attack" "after first $a, after second $b"
rm -f "$CONF_DIR/events.attack"; touch /var/log/fail2ban.log
echo "$(date '+%F %T'),123 fail2ban.actions        [999]: NOTICE  [sshd] Ban 10.8.8.8" >>/var/log/fail2ban.log; events_scan; sleep 1
grep -q 'SOMEONE TRIES TO GET IN: fail2ban banned 10.8.8.8 (sshd)' /tmp/ev-mock.log && ok "fail2ban ban" || bad "fail2ban ban" "$(tail -1 /tmp/ev-mock.log)"
do_save_job t2 root "0 0 1 1 *" "exit 3" >/dev/null 2>&1; do_run_job t2 >/dev/null 2>&1; sleep 1; events_scan; sleep 1
grep -q 'JOB FAILED: t2 (exit code 3)' /tmp/ev-mock.log && ok "cron fail" || bad "cron fail" "$(tail -1 /tmp/ev-mock.log)"
logger -t CRON "(root) CMD (flock -n /usr/local/lib/server-manager/jobs/t2 /usr/local/lib/server-manager/jobs/t2 2>&1 | logger -t sm-job-t2)"; events_scan; sleep 1
[[ $(has 'JOB STARTED') == 0 ]] && ok "cron start off" || bad "cron start off"
event_set cron_start on >/dev/null; logger -t CRON "(root) CMD (flock -n /usr/local/lib/server-manager/jobs/t2 /usr/local/lib/server-manager/jobs/t2 2>&1 | logger -t sm-job-t2)"; events_scan; sleep 1; event_set cron_start off >/dev/null
[[ $(has 'JOB STARTED: t2') == 1 ]] && ok "cron start on" || bad "cron start on" "$(tail -1 /tmp/ev-mock.log)"
logger -t sudo "    root : TTY=pts/0 ; PWD=/root ; USER=root ; COMMAND=/usr/bin/true"; events_scan; sleep 1; s1=$(has 'SUDO:')
event_set sudo on >/dev/null; logger -t sudo "    root : TTY=pts/0 ; PWD=/root ; USER=root ; COMMAND=/usr/bin/true"; events_scan; sleep 1; event_set sudo off >/dev/null
[[ $s1 == 0 ]] && grep -q 'SUDO: root ran /usr/bin/true' /tmp/ev-mock.log && ok "sudo off by default" || bad "sudo off by default" "before $s1, $(tail -1 /tmp/ev-mock.log)"
# A burst of sudo commands from one user is one message a minute, with the commands in it
event_set sudo on >/dev/null; s1=$(has 'SUDO:')
for c in /usr/bin/id /usr/bin/uptime /usr/bin/date; do logger -t sudo "    root : TTY=pts/0 ; PWD=/root ; USER=root ; COMMAND=$c"; done
events_scan; sleep 1; event_set sudo off >/dev/null; s2=$(has 'SUDO:')
(( s2 - s1 == 1 )) && grep -q 'SUDO: root ran 3 commands: /usr/bin/id; /usr/bin/uptime; /usr/bin/date' /tmp/ev-mock.log && ok "sudo once per user" || bad "sudo once per user" "messages $((s2 - s1)), $(tail -1 /tmp/ev-mock.log)"
do_remove_job t2
alerts_on >/dev/null 2>&1; t1=$(systemctl is-active server-manager-events.timer); alerts_off >/dev/null 2>&1; t2=$(systemctl is-active server-manager-events.timer)
[[ $t1 == active && $t2 != active ]] && ok "timer" || bad "timer" "after on $t1, after off $t2"
event_set ssh on >/dev/null; alerts_on >/dev/null 2>&1; systemctl disable --now server-manager-events.timer >/dev/null 2>&1; rm -f /etc/systemd/system/server-manager-events.timer; login_alert_remove
"$BIN_PATH" web-update >/dev/null 2>&1
[[ $(systemctl is-active server-manager-events.timer) == active && $(pamline) == 1 ]] && ok "after update" || bad "after update" "timer $(systemctl is-active server-manager-events.timer), pam $(pamline)"
alerts_off >/dev/null 2>&1
