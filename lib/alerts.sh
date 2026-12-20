# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Alerts: checks the server every 5 minutes and sends a message when a problem
# starts, a reminder while it lasts, and one when it is over.
# Channels: Telegram, LINE (Messaging API; LINE Notify closed in 2025), Discord, and an Uptime Kuma push monitor (a heartbeat, so
# Uptime Kuma also notices when this server stops answering at all).
# ---------------------------------------------------------------------------
readonly ALERT_CONF="$CONF_DIR/alerts.conf"
readonly ALERT_STATE="$CONF_DIR/alerts.state"     # KEY<TAB>SINCE<TAB>LAST_SENT<TAB>TEXT
readonly ALERT_UNIT="server-manager-alerts"
TG_API="https://api.telegram.org"
LINE_API="https://api.line.me"

alert_value() { # name -> setting or its default
  local d; case $1 in DISK) d=85 ;; RAM) d=90 ;; LOAD) d=2 ;; REMIND) d=6 ;; CERT) d=14 ;; UPDATES) d=yes ;; *) d="" ;; esac
  conf_get "$ALERT_CONF" "$1" "$d"
}
alert_channels() {
  local c=""
  [[ -n $(alert_value TG_TOKEN) && -n $(alert_value TG_CHAT) ]] && c+="Telegram "
  [[ -n $(alert_value LINE_TOKEN) ]] && c+="LINE "
  [[ -n $(alert_value DISCORD) ]] && c+="Discord "
  [[ -n $(alert_value PUSH) ]] && c+="Uptime-Kuma"
  echo "${c:-none}"
}
# One line per problem: "KEY<TAB>TEXT". A key starting with ! is an event: it is
# reported once and never "resolved".
alert_checks() {
  local p u t s d n a b l load cores
  while read -r p u t; do
    (( p >= $(alert_value DISK) )) && printf 'disk:%s\tDisk %s is %s%% full (%s free)\n' "$t" "$t" "$p" "$u"
  done < <(df --output=pcent,avail,target -h -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs 2>/dev/null | tail -n +2 | awk '$3 !~ /^\/(boot|snap)/ { sub("%", "", $1); print }')
  read -r a b < <(awk '/^MemTotal/ { t = $2 } /^MemAvailable/ { a = $2 } END { printf "%d %d\n", 100 - a * 100 / t, a / 1024 }' /proc/meminfo)
  (( a >= $(alert_value RAM) )) && printf 'ram\tRAM is %s%% in use, only %s MB left\n' "$a" "$b"
  load=$(cut -d' ' -f3 /proc/loadavg); cores=$(nproc)
  awk -v l="$load" -v m="$(( cores * $(alert_value LOAD) ))" 'BEGIN { exit !(l >= m) }' && printf 'load\tThe server is overloaded: load %s over 15 minutes on %s cores\n' "$load" "$cores"
  # Only what happened since the last check, so one event is reported once
  n=$(journalctl -k --since "@$(conf_get "$CONF_DIR/main.conf" ALERT_LAST $(( EPOCHSECONDS - 360 )))" --no-pager -q 2>/dev/null | grep -ciE 'out of memory|oom-kill')
  (( n > 0 )) && printf '!oom:%s\tThe kernel stopped a program because RAM ran out (%s times). See RAM Management\n' "$EPOCHSECONDS" "$n"
  if have docker && docker info >/dev/null 2>&1; then
    # Crashed, restarting in a loop, unhealthy, or stopped by a lack of memory. Stopping by hand gives code 0, 137 or 143.
    docker ps -a --format '{{.Names}}' | xargs -r docker inspect -f '{{.Name}} {{.State.Status}} {{.State.ExitCode}} {{.State.OOMKilled}} {{if .State.Health}}{{.State.Health.Status}}{{end}} {{.HostConfig.RestartPolicy.Name}}' |
      while read -r n s d u t l; do
        n=${n#/}
        if [[ $u == true ]]; then printf 'ctr:%s\tContainer %s was stopped: out of memory\n' "$n" "$n"
        elif [[ $s == restarting ]]; then printf 'ctr:%s\tContainer %s keeps crashing and restarting\n' "$n" "$n"
        elif [[ $t == unhealthy ]]; then printf 'ctr:%s\tContainer %s is unhealthy\n' "$n" "$n"
        elif [[ $s == exited && ! $d =~ ^(0|137|143)$ && $l != no ]]; then printf 'ctr:%s\tContainer %s crashed (exit code %s)\n' "$n" "$n" "$d"; fi
      done
  elif have docker; then printf 'docker\tDocker is not running\n'; fi
  # wait-online fails on many servers that have an unused network interface; it is harmless
  systemctl list-units --state=failed --no-legend --plain 2>/dev/null | awk '$1 !~ /^systemd-networkd-wait-online/ { print $1 }' | while read -r u; do printf 'unit:%s\tService %s has failed\n' "$u" "$u"; done
  for d in $(list_sites); do
    [[ $(conf_get "$SITES_DIR/$d.conf" SSL) == yes ]] || continue
    n=$(cert_days "$d"); [[ -n $n ]] && (( n < $(alert_value CERT) )) && printf 'cert:%s\tThe certificate of %s expires in %s days\n' "$d" "$d" "$n"
  done
  if have nginx && [[ -n $(list_sites) ]] && systemctl is-active --quiet nginx; then
    LIVE_DIR=$(mktemp -d) || return 0
    collect_sites | while read -r d s _; do [[ $s == DOWN || $s == 5* ]] && printf 'site:%s\tWebsite %s does not work (%s)\n' "$d" "$d" "$s"; done
    rm -rf "${LIVE_DIR:?}"; LIVE_DIR=""
  fi
  d=$(clock_offset); if [[ -z $d ]]; then printf 'clock\tThe server clock is not synchronized -> System Settings & Maintenance\n'
  elif (( ${d#-} > 60 )); then printf 'clock\tThe server clock is off by %s seconds -> System Settings & Maintenance > Server clock\n' "${d#-}"; fi
  if ! auto_updates_on; then n=$(pending_updates security); (( n > 0 )) && printf 'updates\t%s security updates are waiting (automatic updates are off)\n' "$n"; fi
  [[ -f /run/reboot-required ]] && [[ $(uu_value Automatic-Reboot) != true ]] && printf 'reboot\tA reboot is needed to finish updates: %s\n' "$(paste -sd' ' /run/reboot-required.pkgs 2>/dev/null | cut -c1-80)"
  [[ -n $(conf_get "$CF_CONF" TUNNEL) ]] && ! cf_online && printf 'tunnel\tThe Cloudflare Tunnel is not connected\n'
  if systemctl is-enabled --quiet server-manager-backup.timer 2>/dev/null; then   # whole server, from before version 2.0
    b=$(latest_good_backup); if [[ -z $b ]] || (( EPOCHSECONDS - $(ts_epoch "$b") > 93600 )); then printf 'backup\tNo good server backup in the last 26 hours\n'; fi
  fi
  for s in docker web system; do
    systemctl is-enabled --quiet "server-manager-backup@$s.timer" 2>/dev/null || continue
    b=$(latest_scope_backup "$s"); if [[ -z $b ]] || (( EPOCHSECONDS - $(ts_epoch "$b") > 93600 )); then printf 'backup:%s\tNo good backup of %s in the last 26 hours\n' "$s" "$(scope_title "$s")"; fi
  done
  while read -r d _; do
    b=$(db_backups "$d" | awk 'NR == 1'); if [[ -z $b ]] || (( EPOCHSECONDS - $(ts_epoch "$b") > 93600 )); then printf 'dbbackup:%s\tNo backup of database %s in the last 26 hours\n' "$d" "$d"; fi
  done < <(pg_auto_list)
  return 0
}
# Secrets go through stdin to curl, never into the process list.
alert_send() { # text
  local t c u r=0 h; h="$(hostname)"
  t=$(alert_value TG_TOKEN); c=$(alert_value TG_CHAT)
  if [[ -n $t && -n $c ]]; then
    printf 'url = "%s/bot%s/sendMessage"\n' "$TG_API" "$t" | curl -fsS -m 20 --retry 2 -K - --data-urlencode "chat_id=$c" --data-urlencode "text=[$h] $1" >/dev/null || { warn "Telegram did not accept the message"; r=1; }
  fi
  t=$(alert_value LINE_TOKEN); c=$(alert_value LINE_TO)
  if [[ -n $t ]]; then
    # Without a user ID the message goes to everyone who added the account as a friend
    if [[ -n $c ]]; then u=push; else u=broadcast; fi
    jq -n --arg to "$c" --arg t "[$h] $1" '{messages: [{type: "text", text: $t[0:4900]}]} + (if $to == "" then {} else {to: $to} end)' |
      curl -fsS -m 20 --retry 2 -K <(printf 'url = "%s/v2/bot/message/%s"\nheader = "Authorization: Bearer %s"\n' "$LINE_API" "$u" "$t") -H 'Content-Type: application/json' --data-binary @- >/dev/null ||
      { warn "LINE did not accept the message (check the token, or the monthly message limit of the free plan)"; r=1; }
  fi
  u=$(alert_value DISCORD)
  if [[ -n $u ]]; then
    jq -n --arg t "**[$h]** $1" '{content: $t}' | curl -fsS -m 20 --retry 2 -K <(printf 'url = "%s"\n' "$u") -H 'Content-Type: application/json' --data-binary @- >/dev/null || { warn "Discord did not accept the message"; r=1; }
  fi
  return $r
}
alert_heartbeat() { # up|down text
  local u; u=$(alert_value PUSH); [[ -n $u ]] || return 0
  backup_notify "$1" "$2" "$u"
}
alerts_check() { # runs from the timer; also prints what it found
  local now=$EPOCHSECONDS remind cur new="" still="" gone="" k t since last old boot tmp
  install -d -m 700 "$CONF_DIR"; touch "$ALERT_STATE"; chmod 600 "$ALERT_STATE"
  exec 7>/run/lock/server-manager-alerts.lock; flock -n 7 || return 0
  remind=$(( $(alert_value REMIND) * 3600 ))
  cur=$(alert_checks); conf_set "$CONF_DIR/main.conf" ALERT_LAST "$now"
  tmp=$(mktemp "$ALERT_STATE.XXXXXX") || return 1
  boot=$(cat /proc/sys/kernel/random/boot_id)
  old=$(conf_get "$CONF_DIR/main.conf" ALERT_BOOT)
  if [[ $old != "$boot" ]]; then
    conf_set "$CONF_DIR/main.conf" ALERT_BOOT "$boot"
    [[ -n $old ]] && new+="- The server was restarted ($(uptime -s))"$'\n'
  fi
  while IFS=$'\t' read -r k t; do
    [[ -n $k ]] || continue
    if [[ $k == '!'* ]]; then new+="- $t"$'\n'; continue; fi
    IFS=$'\t' read -r _ since last _ < <(awk -F'\t' -v k="$k" '$1 == k' "$ALERT_STATE")
    if [[ -z ${since:-} ]]; then since=$now last=$now; new+="- $t"$'\n'
    elif (( remind > 0 && now - last >= remind )); then last=$now; still+="- $t (since $(date -d "@$since" '+%a %H:%M'))"$'\n'; fi
    printf '%s\t%s\t%s\t%s\n' "$k" "$since" "$last" "$t" >>"$tmp"
    since="" last=""
  done <<<"$cur"
  while IFS=$'\t' read -r k since last t; do
    [[ -n $k ]] && ! awk -F'\t' -v k="$k" '$1 == k { f = 1 } END { exit !f }' <<<"$cur" && gone+="- $t"$'\n'
  done <"$ALERT_STATE"
  mv -f "$tmp" "$ALERT_STATE"
  [[ -n $new ]] && { alert_send "PROBLEM"$'\n'"$new" || true; log "Alert: ${new//$'\n'/ }"; }
  [[ -n $still ]] && alert_send "STILL A PROBLEM"$'\n'"$still"
  # New image versions: checked once a day, each one reported once
  if [[ $(alert_value UPDATES) == yes ]] && have docker && { [[ ! -f $IMG_CACHE ]] || (( now - $(stat -c %Y "$IMG_CACHE") > 86400 )); }; then
    images_check >/dev/null 2>&1; k=$(images_new_for_alert)
    [[ -n $k ]] && alert_send "NEW VERSIONS AVAILABLE (App Management > New versions)"$'\n'"$k"
  fi
  k=$(update_new_for_alert); [[ -n $k ]] && alert_send "NEW SERVER-MANAGER VERSION $k (System Settings & Maintenance > Updates of server-manager)"
  [[ -n $gone ]] && { alert_send "OK AGAIN"$'\n'"$gone"; log "Resolved: ${gone//$'\n'/ }"; }
  if [[ -n $(grep -v '^!' <<<"$cur" | grep .) ]]; then alert_heartbeat down "$(cut -f2 <<<"$cur" | paste -sd';')"; else alert_heartbeat up "All checks passed"; fi
  if [[ -n $cur ]]; then cut -f2 <<<"$cur"; else echo "All checks passed."; fi
  exec 7>&-
}
alerts_on() { # every 5 minutes, and soon after a boot
  cat >"/etc/systemd/system/$ALERT_UNIT.service" <<EOF
[Unit]
Description=Server Manager: check for problems and send alerts
After=network-online.target docker.service
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$BIN_PATH alerts check
EOF
  printf '[Unit]\nDescription=Server Manager alerts every 5 minutes\n[Timer]\nOnBootSec=2min\nOnUnitActiveSec=5min\n[Install]\nWantedBy=timers.target\n' >"/etc/systemd/system/$ALERT_UNIT.timer"
  systemctl daemon-reload && systemctl enable --now "$ALERT_UNIT.timer" && log "Alerts on"
  # SSH login messages come with the alerts, unless they were turned off on purpose
  [[ $(alert_value SSH_LOGIN) == no ]] || login_alert_on
}
alerts_off() { systemctl disable --now "$ALERT_UNIT.timer"; login_alert_remove; log "Alerts off"; }
alerts_active() { systemctl is-active --quiet "$ALERT_UNIT.timer"; }
do_tg_find_chat() { # token -> chat id of the newest message the bot received
  printf 'url = "%s/bot%s/getUpdates"\n' "$TG_API" "$1" | curl -fsS -m 20 -K - | jq -r '[.result[]? | (.message // .channel_post // .my_chat_member) | .chat | select(.id)] | last | "\(.id)\t\(.title // .first_name // .username // "")"'
}
wizard_telegram() {
  local t c
  ui_msg "Telegram" "1. In Telegram, open @BotFather, send /newbot and follow the questions.\n2. It gives you a token like 123456:ABC-DEF... Copy it.\n3. Open your new bot and send it any message (for a group: add the bot to the group and write a message there).\n\nThe chat is then found by itself."
  t=$(ui_password "Telegram" "Bot token$([[ -n $(alert_value TG_TOKEN) ]] && echo ' (empty = remove Telegram)'):") || return
  t=${t//[[:space:]]/}
  if [[ -z $t ]]; then conf_set "$ALERT_CONF" TG_TOKEN ""; conf_set "$ALERT_CONF" TG_CHAT ""; ui_msg "Telegram" "Telegram alerts are off."; return; fi
  [[ $t =~ ^[0-9]+:[A-Za-z0-9_-]{30,}$ ]] || { ui_msg "Invalid" "That is not a bot token."; return; }
  c=$(do_tg_find_chat "$t" 2>/dev/null)
  [[ $c == null* || -z $c ]] && { ui_msg "No message yet" "The bot has not received a message. Send it one, then try again."; return; }
  ui_yesno "Telegram" "Send alerts to: ${c#*$'\t'} (chat ${c%%$'\t'*})?" yes || return
  install -d -m 700 "$CONF_DIR"; conf_set "$ALERT_CONF" TG_TOKEN "$t"; conf_set "$ALERT_CONF" TG_CHAT "${c%%$'\t'*}"
  run_screen "Send a test message" alert_send "Test: alerts from this server reach you here." && { alerts_active || alerts_on; }
}
wizard_line() {
  local t u
  ui_msg "LINE" "LINE Notify was closed in 2025, so alerts use a free LINE Official Account:\n\n1. developers.line.biz > Log in > Create a provider.\n2. Create a channel of type 'Messaging API' (this also creates the Official Account).\n3. Messaging API tab: scan the QR code with your phone and add the account as a friend.\n4. Messaging API tab, at the bottom: Channel access token > Issue. Copy it.\n5. Basic settings tab, at the bottom: copy 'Your user ID' (starts with U).\n\nThe free plan sends a limited number of messages per month, enough for alerts."
  t=$(ui_password "LINE" "Channel access token$([[ -n $(alert_value LINE_TOKEN) ]] && echo ' (empty = remove LINE)'):") || return
  t=${t//[[:space:]]/}
  if [[ -z $t ]]; then conf_set "$ALERT_CONF" LINE_TOKEN ""; conf_set "$ALERT_CONF" LINE_TO ""; ui_msg "LINE" "LINE alerts are off."; return; fi
  [[ $t =~ ^[A-Za-z0-9+/=._-]{40,}$ ]] || { ui_msg "Invalid" "That is not a channel access token."; return; }
  u=$(ui_input "LINE" "Your user ID (U followed by 32 characters).\nLeave empty to send to everyone who added the account as a friend:" "$(alert_value LINE_TO)") || return
  u=${u//[[:space:]]/}
  [[ -z $u || $u =~ ^[UC][0-9a-f]{32}$ ]] || { ui_msg "Invalid" "A user ID starts with U and has 32 more letters and digits."; return; }
  install -d -m 700 "$CONF_DIR"; conf_set "$ALERT_CONF" LINE_TOKEN "$t"; conf_set "$ALERT_CONF" LINE_TO "$u"
  run_screen "Send a test message" alert_send "Test: alerts from this server reach you here." && { alerts_active || alerts_on; }
}
wizard_discord() {
  local u
  u=$(ui_input "Discord" "In Discord: Server settings > Integrations > Webhooks > New Webhook > Copy Webhook URL.\nPaste it here (empty = remove Discord):" "") || return
  if [[ -z $u ]]; then conf_set "$ALERT_CONF" DISCORD ""; ui_msg "Discord" "Discord alerts are off."; return; fi
  [[ $u =~ ^https://(discord\.com|discordapp\.com)/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$ ]] || { ui_msg "Invalid" "That is not a Discord webhook URL."; return; }
  install -d -m 700 "$CONF_DIR"; conf_set "$ALERT_CONF" DISCORD "$u"
  run_screen "Send a test message" alert_send "Test: alerts from this server reach you here." && { alerts_active || alerts_on; }
}
wizard_alert_push() {
  local u
  u=$(ui_input "Uptime Kuma heartbeat" "In Uptime Kuma add a monitor of type 'Push' with a heartbeat interval of 600 seconds, and paste its Push URL.\nIt turns red on a problem, and also when this server stops sending, for example when it is down.\nBest with Uptime Kuma on ANOTHER server. Empty = remove:" "$(alert_value PUSH)") || return
  [[ -z $u || $u =~ ^https?://[A-Za-z0-9.:_/?=\&%-]+$ ]] || { ui_msg "Invalid" "Invalid URL."; return; }
  install -d -m 700 "$CONF_DIR"; conf_set "$ALERT_CONF" PUSH "${u%%\?*}"
  [[ -n $u ]] && run_screen "Send a heartbeat" alert_heartbeat up "Test from $(hostname)" && { alerts_active || alerts_on; }
}
wizard_alert_limits() {
  local v k t
  for k in DISK RAM LOAD REMIND CERT; do
    case $k in DISK) t="Disk alert when it is this % full:" ;; RAM) t="RAM alert when this % is in use:" ;; LOAD) t="Overload alert when the 15-minute load is this many times the number of cores ($(nproc)):" ;;
      REMIND) t="Remind every so many hours while a problem lasts (0 = never):" ;; CERT) t="Certificate alert when it expires in fewer days than:" ;; esac
    v=$(ui_input "Thresholds" "$t" "$(alert_value $k)") || return
    [[ $v =~ ^[0-9]{1,3}$ ]] && { [[ $k != DISK && $k != RAM ]] || (( v >= 50 && v <= 99 )); } || { ui_msg "Invalid" "Enter a sensible number."; return; }
    conf_set "$ALERT_CONF" "$k" "$v"
  done
}
alert_report() {
  echo "Checks every 5 minutes: $(alerts_active && echo on || echo OFF)"
  echo "Send to:   $(alert_channels)"
  echo "Limits:    disk $(alert_value DISK)%, RAM $(alert_value RAM)%, load $(alert_value LOAD) x cores, certificates $(alert_value CERT) days, reminders every $(alert_value REMIND) h"
  echo; echo "Problems right now:"
  alert_checks | grep -v '^!' | cut -f2 | sed 's/^/  /' | grep . || echo "  none"
  echo; echo "Watched: disk space, RAM, overload, out-of-memory, crashed or unhealthy containers, failed services,"
  echo "websites, certificates, Cloudflare Tunnel, overdue backups, restarts of the server,"
  echo "and once a day new versions of the images in use ($(alert_value UPDATES))."
}
menu_alerts() {
  local c
  while c=$(ui_menu "Alerts & Notifications" "Sending to: $(alert_channels). Checks: $(alerts_active && echo "on, every 5 minutes" || echo off)" \
      status "Problems right now and settings" telegram "Telegram" line "LINE" discord "Discord" kuma "Uptime Kuma heartbeat (notices a dead server)" \
      limits "Thresholds" sshlogin "Message on every SSH login - $(login_alert_installed && echo on || echo off)" updates "Daily message about new app versions - $(alert_value UPDATES)" test "Send a test message" toggle "Turn the checks $(alerts_active && echo off || echo on)"); do
    case $c in
      status) clear; echo "Checking ..."; alert_report | ui_text "Alerts" ;;
      telegram) wizard_telegram ;;
      line) wizard_line ;;
      discord) wizard_discord ;;
      kuma) wizard_alert_push ;;
      limits) wizard_alert_limits ;;
      sshlogin) menu_login_alert ;;
      updates) if [[ $(alert_value UPDATES) == yes ]]; then conf_set "$ALERT_CONF" UPDATES no; else conf_set "$ALERT_CONF" UPDATES yes; fi ;;
      test) [[ $(alert_channels) == none ]] && { ui_msg "Alerts" "Add Telegram, LINE or Discord first."; continue; }; run_screen "Send a test message" alert_send "Test: alerts from this server reach you here." ;;
      toggle) if alerts_active; then alerts_off; else [[ $(alert_channels) == none ]] && ui_msg "No channel" "Checks run, but no message is sent until you add Telegram, LINE, Discord or Uptime Kuma."; alerts_on; fi ;;
    esac
  done
}
