#!/bin/bash
# Tests of the speedtest, run as root on a test VM next to new.sh: sudo bash speedtest.sh
# A fake speedtest-cli stands in for the real one, so no traffic is used.
cd /home/ubuntu || exit 1
. ./new.sh
install -m 755 new.sh "$BIN_PATH"
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
F=/tmp/fakebin; mkdir -p $F
good(){ printf '#!/bin/sh\necho '\''{"download": 93500000.5, "upload": 41200000.0, "ping": 12.3, "server": {"sponsor": "TestNet", "name": "Bangkok", "country": "Thailand"}, "client": {"isp": "Test ISP"}}'\''\n' >$F/speedtest-cli; chmod 755 $F/speedtest-cli; }
fail(){ printf '#!/bin/sh\necho "ERROR: HTTP Error 403: Forbidden" >&2\nexit 1\n' >$F/speedtest-cli; chmod 755 $F/speedtest-cli; }
export PATH="$F:$PATH"
rm -f "$SPEED_FILE"; good
do_speedtest >/dev/null 2>&1
tail -n 1 "$SPEED_FILE" | jq -e '.ok == true and .down == 93500000.5 and .up == 41200000 and .ping == 12.3 and (.server | test("TestNet")) and .isp == "Test ISP"' >/dev/null \
  && ok "record" || bad "record" "$(tail -n 1 "$SPEED_FILE")"
speedtest_on >/dev/null 2>&1; fail; do_speedtest >/dev/null 2>&1; r=$?
tail -n 1 "$SPEED_FILE" | jq -e '.ok == false and (.error | test("403"))' >/dev/null && [[ $r != 0 && $(systemctl is-enabled server-manager-speedtest.timer) == enabled ]] \
  && ok "failed run" || bad "failed run" "exit $r, $(tail -n 1 "$SPEED_FILE"), timer $(systemctl is-enabled server-manager-speedtest.timer 2>&1)"
# A failed test from the timer is in the history, and does not show up as a failed service (that would send a PROBLEM message)
install -d /etc/systemd/system/server-manager-speedtest.service.d
printf '[Service]\nEnvironment=PATH=%s:/usr/sbin:/usr/bin:/sbin:/bin\n' "$F" >/etc/systemd/system/server-manager-speedtest.service.d/test.conf
systemctl daemon-reload; n0=$(wc -l <"$SPEED_FILE"); systemctl start server-manager-speedtest.service; st=$(systemctl show -p Result --value server-manager-speedtest.service)
rm -rf /etc/systemd/system/server-manager-speedtest.service.d; systemctl daemon-reload; systemctl reset-failed server-manager-speedtest.service 2>/dev/null
[[ $st == success && $(wc -l <"$SPEED_FILE") -gt $n0 ]] && tail -n 1 "$SPEED_FILE" | jq -e '.ok == false' >/dev/null && ok "failed run is not a failed service" || bad "failed run is not a failed service" "result $st"
good; printf '{"time":%s,"ok":true,"down":1,"up":1,"ping":1}\n' $(( EPOCHSECONDS - 100 * 86400 )) | cat - "$SPEED_FILE" >/tmp/sp && mv /tmp/sp "$SPEED_FILE"
do_speedtest >/dev/null 2>&1; [[ $(jq -s "[.[] | select(.time < $(( EPOCHSECONDS - 90 * 86400 )))] | length" "$SPEED_FILE") == 0 ]] && ok "keep 90 days" || bad "keep 90 days"
c=$(systemctl show -p TimersCalendar --value server-manager-speedtest.timer); speedtest_off >/dev/null 2>&1
[[ $c == *04:00:00* && ! -e /etc/systemd/system/server-manager-speedtest.timer ]] && ok "timer" || bad "timer" "calendar $c"
sed -i '/^SPEEDTEST=/d' "$CONF_DIR/main.conf"; "$BIN_PATH" web-update >/dev/null 2>&1; a=$(systemctl is-active server-manager-speedtest.timer)
speedtest_off >/dev/null 2>&1; "$BIN_PATH" web-update >/dev/null 2>&1; b=$(systemctl is-active server-manager-speedtest.timer)
[[ $a == active && $b != active ]] && ok "on after update" || bad "on after update" "default $a, after off $b"
