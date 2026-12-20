# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Internet speed: speedtest-cli (Ubuntu package) every day at 04:00 and on demand.
# One JSON line per run in SPEED_FILE, kept 90 days; the dashboard shows them.
# A run moves about 100-500 MB.
# ---------------------------------------------------------------------------
SPEED_FILE="/var/lib/server-manager/speedtest.jsonl"
SPEED_UNIT="server-manager-speedtest"
SPEED_KEEP_DAYS=90

speedtest_active() { systemctl is-enabled --quiet "$SPEED_UNIT.timer" 2>/dev/null; }
do_speedtest() { # runs one test, stores it, prints a summary; 1 when it failed
  local out rc line
  install -d -m 755 "$(dirname "$SPEED_FILE")"
  have speedtest-cli || apt_install speedtest-cli >/dev/null 2>&1 || { line=$(jq -nc --argjson t "$EPOCHSECONDS" '{time: $t, ok: false, error: "speedtest-cli could not be installed"}'); }
  if [[ -z ${line:-} ]]; then
    info "Measuring the internet speed (about a minute)"
    out=$(timeout 180 speedtest-cli --json --secure 2>&1); rc=$?
    if (( rc == 0 )) && line=$(jq -ce --argjson t "$EPOCHSECONDS" '{time: $t, ok: true, down: .download, up: .upload, ping: .ping,
        server: ([.server.sponsor, .server.name, .server.country] | map(select(. != null and . != "")) | join(", ")), isp: (.client.isp // "")}' <<<"$out" 2>/dev/null); then :
    else
      line=$(jq -nc --argjson t "$EPOCHSECONDS" --arg e "$(tail -n 1 <<<"$out" | cut -c1-200)" '{time: $t, ok: false, error: (if $e == "" then "no answer" else $e end)}')
    fi
  fi
  # Keep 90 days
  { [[ -f $SPEED_FILE ]] && jq -c --argjson c "$(( EPOCHSECONDS - SPEED_KEEP_DAYS * 86400 ))" 'select(.time >= $c)' "$SPEED_FILE" 2>/dev/null; echo "$line"; } >"$SPEED_FILE.tmp" && mv -f "$SPEED_FILE.tmp" "$SPEED_FILE"
  chmod 644 "$SPEED_FILE"
  if jq -e '.ok' <<<"$line" >/dev/null; then
    ok "$(jq -r '"Download \(.down / 1e6 * 10 | round / 10) Mbit/s, upload \(.up / 1e6 * 10 | round / 10) Mbit/s, ping \(.ping | round) ms (\(.server))"' <<<"$line")"
    return 0
  fi
  err "Speed test failed: $(jq -r .error <<<"$line")"; return 1
}
speedtest_on() {
  printf '[Unit]\nDescription=Server Manager: internet speed test\nAfter=network-online.target\nWants=network-online.target\n[Service]\nType=oneshot\nExecStart=%s speedtest run\n# A failed test is kept in the history; the unit is not marked failed (that would be a PROBLEM message)\nSuccessExitStatus=1\n' "$BIN_PATH" >"/etc/systemd/system/$SPEED_UNIT.service"
  printf '[Unit]\nDescription=Server Manager: internet speed test every day at 04:00\n[Timer]\nOnCalendar=*-*-* 04:00:00\nRandomizedDelaySec=10min\nPersistent=false\n[Install]\nWantedBy=timers.target\n' >"/etc/systemd/system/$SPEED_UNIT.timer"
  systemctl daemon-reload && systemctl enable --now "$SPEED_UNIT.timer" >/dev/null 2>&1 && conf_set "$CONF_DIR/main.conf" SPEEDTEST on
}
speedtest_off() {
  systemctl disable --now "$SPEED_UNIT.timer" >/dev/null 2>&1
  rm -f "/etc/systemd/system/$SPEED_UNIT.service" "/etc/systemd/system/$SPEED_UNIT.timer"; systemctl daemon-reload
  conf_set "$CONF_DIR/main.conf" SPEEDTEST off
}
speedtest_ensure() { # on by default, unless it was turned off
  [[ $(conf_get "$CONF_DIR/main.conf" SPEEDTEST) == off ]] && return 0
  [[ -f /etc/systemd/system/$SPEED_UNIT.timer ]] || speedtest_on
}
speedtest_rows() { # TIME DOWN UP PING SERVER RESULT, newest first
  [[ -s $SPEED_FILE ]] || return 0
  TZ=$(ui_tz) jq -r '[(.time | strflocaltime("%Y-%m-%d %H:%M")),
      (if .ok then "\(.down / 1e6 * 10 | round / 10) Mbit/s" else "-" end), (if .ok then "\(.up / 1e6 * 10 | round / 10) Mbit/s" else "-" end),
      (if .ok then "\(.ping | round) ms" else "-" end), (.server // "-"), (if .ok then "ok" else "failed: \(.error)" end)] | join("\t")' "$SPEED_FILE" | tac
}
menu_speedtest() {
  local c
  while c=$(ui_menu "Internet speed" "Measured with speedtest-cli. Daily test at 04:00: $(speedtest_active && echo on || echo off). Each test moves about 100-500 MB." \
      run "Run a test now" history "History (90 days)" toggle "Turn the daily test $(speedtest_active && echo off || echo on)"); do
    case $c in
      run) run_screen "Speed test" do_speedtest ;;
      history) { printf 'TIME\tDOWN\tUP\tPING\tSERVER\tRESULT\n'; speedtest_rows; } | column -t -s $'\t' | ui_text "Internet speed" ;;
      toggle) if speedtest_active; then speedtest_off; else speedtest_on; fi ;;
    esac
  done
}
