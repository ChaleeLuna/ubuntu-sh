# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Web Dashboard: a read-only view of this server for phone and PC
#
# Two parts with different rights:
#   collector  root, runs fixed commands only and writes JSON files to WEB_DIR/data
#   web server the unprivileged user srvmgr-web (web/app.py); it serves those files
#              and the page, and has no way to run commands or change anything
# It listens on 127.0.0.1 only. Tailscale Serve gives it HTTPS with a real
# certificate; an SSH tunnel works too. The files of the page are in web/ and are
# embedded by web/build.sh into webui_assets.sh.
# ---------------------------------------------------------------------------
readonly WEB_LIB="/usr/local/lib/server-manager/web"
readonly WEB_DIR="/var/lib/server-manager/web"          # data/: written by root, read by the web user
readonly WEB_STATE="/var/lib/server-manager/web-state"  # sessions, sign-in log and accounts: written by the web user
# Accounts: here, so a signed-in user can change their own password (the service may write nowhere else)
readonly WEB_USERS_FILE="$WEB_STATE/users"
readonly WEB_USER="srvmgr-web"
readonly WEB_UNIT="server-manager-web"
readonly WEB_COLLECT_UNIT="server-manager-web-collect"

web_port() { conf_get "$CONF_DIR/main.conf" WEB_PORT 8765; }
web_idle() { conf_get "$CONF_DIR/main.conf" WEB_IDLE 30; }      # minutes
web_installed() { [[ -f /etc/systemd/system/$WEB_UNIT.service ]]; }
web_running() { systemctl is-active --quiet "$WEB_UNIT" && systemctl is-active --quiet "$WEB_COLLECT_UNIT"; }
web_ts_on() { have tailscale && tailscale serve status --json 2>/dev/null | jq -e '.Web // {} | keys | map(select(endswith(":443"))) | length > 0' >/dev/null 2>&1; }
web_ts_url() { local n; n=$(ts_name); [[ -n $n ]] && echo "https://$n/"; }
web_users() { [[ -f $WEB_USERS_FILE ]] && cut -d: -f1 "$WEB_USERS_FILE" | sed '/^$/d'; return 0; }

# --- collector -------------------------------------------------------------
web_put() { # name ; JSON on stdin, replaced in one step so the page never reads half a file
  local f="$WEB_DIR/data/$1.json" tmp
  tmp=$(mktemp "$f.XXXXXX") || return 1
  if jq -c . >"$tmp" 2>/dev/null && [[ -s $tmp ]]; then chgrp "$WEB_USER" "$tmp" && chmod 640 "$tmp" && mv -f "$tmp" "$f"
  else rm -f "${tmp:?}"; fi
}
# Tab separated rows on stdin -> {"columns": [...], "rows": [[...]]}. Logs come oldest
# first and are turned around (WEB_KEEP_ORDER=yes keeps the order), at most 1000 rows.
tsv_table() {
  local cols; cols=$(printf '%s\n' "$@" | jq -R . | jq -sc .)
  if [[ ${WEB_KEEP_ORDER:-no} == yes ]]; then cat; else tac; fi | head -n 1000 |
    jq -R -s -c --argjson c "$cols" '{columns: $c, rows: (split("\n") | map(select(length > 0) | split("\t")))}'
}
web_sys() {
  local mt ma st sf up disks
  cpu_percent; net_rate
  read -r mt ma st sf < <(awk '/^MemTotal/ {a=$2} /^MemAvailable/ {b=$2} /^SwapTotal/ {c=$2} /^SwapFree/ {d=$2} END {print a*1024, b*1024, c*1024, d*1024}' /proc/meminfo)
  up=$(cut -d. -f1 /proc/uptime)
  # Inodes: "-" on file systems without a fixed number of them (btrfs), then null
  disks=$(df -B1 --output=target,size,used,pcent,ipcent -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs 2>/dev/null | awk 'NR > 1 && $1 !~ /^\/(boot|snap)/ { sub("%", "", $4); sub("%", "", $5); print $1 "\t" $2 "\t" $3 "\t" $4 "\t" $5 }' |
    jq -R -s -c 'split("\n") | map(select(length > 0) | split("\t") | {mount: .[0], size: (.[1] | tonumber), used: (.[2] | tonumber), pct: (.[3] | tonumber),
      inodes_pct: (.[4] | tonumber? // null)})')
  jq -n --arg host "$(hostname)" --arg os "$(os_value PRETTY_NAME)" --arg kernel "$(uname -r)" --arg time "$(ui_now)" --arg clock "$(clock_text)" \
    --argjson up "$up" --argjson cpu "$CPU_PCT" --argjson cores "$(nproc)" --argjson mt "$mt" --argjson ma "$ma" --argjson st "$st" --argjson sf "$sf" \
    --argjson rx "${NET_RX:-0}" --argjson tx "${NET_TX:-0}" --argjson disks "$disks" --argjson reboot "$([[ -f /run/reboot-required ]] && echo true || echo false)" \
    --arg load "$(cut -d' ' -f1-3 /proc/loadavg)" \
    --arg tz "$(ui_tz)" \
    '{generated: now | floor, tz: $tz, host: $host, os: $os, kernel: $kernel, time: $time, clock: $clock, uptime: $up, cpu: $cpu, cores: $cores,
      load: ($load | split(" ")), mem: {total: $mt, used: ($mt - $ma), avail: $ma}, swap: {total: $st, used: ($st - $sf)},
      disks: $disks, net: {rx: $rx, tx: $tx}, reboot: $reboot,
      load_verdict: (($load | split(" ")[0] | tonumber) / $cores | if . < 0.7 then "normal" elif . < 1 then "busy" else "overloaded" end)}' | web_put system
}
web_docker() {
  local stats limits links
  if ! have docker || ! docker info >/dev/null 2>&1; then jq -n '{generated: now | floor, installed: false}' | web_put docker; return; fi
  stats=$(docker stats --no-stream --format '{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' 2>/dev/null)
  limits=$(docker ps -aq | xargs -r docker inspect -f '{{.Name}} {{.HostConfig.Memory}} {{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}} {{.RestartCount}}' 2>/dev/null)
  links=$(cf_container_links)
  docker ps -a --format '{{.Names}}\t{{.State}}\t{{.Image}}\t{{.Label "com.docker.compose.project"}}\t{{.Status}}' 2>/dev/null | sort |
    awk -F'\t' -v s="$stats" -v l="$limits" -v k="$links" 'BEGIN { n = split(s, a, "\n"); for (i = 1; i <= n; i++) { split(a[i], f, "\t"); c[f[1]] = f[2]; m = f[3]; sub(/ \/.*/, "", m); u[f[1]] = m }
        n = split(l, b, "\n"); for (i = 1; i <= n; i++) { split(b[i], g, " "); x = g[1]; sub("^/", "", x); lim[x] = (g[2] > 0) ? sprintf("%d MB", g[2] / 1048576) : "none"; hl[x] = g[3]; rs[x] = g[4] }
        n = split(k, d, "\n"); for (i = 1; i <= n; i++) { split(d[i], e, "\t"); lk[e[1]] = e[2] } }
      { print $1 "\t" $2 "\t" (c[$1] ? c[$1] : "-") "\t" (u[$1] ? u[$1] : "-") "\t" lim[$1] "\t" $3 "\t" ($4 ? $4 : "-") "\t" $5 "\t" (hl[$1] ? hl[$1] : "-") "\t" (rs[$1] ? rs[$1] : 0) "\t" (lk[$1] ? lk[$1] : "-") }' |
    WEB_KEEP_ORDER=yes tsv_table NAME STATE CPU MEMORY LIMIT IMAGE PROJECT STATUS HEALTH RESTARTS LINK | jq -c '{generated: now | floor, installed: true, table: .}' | web_put docker
}
web_top() {
  ps -eo comm,user:16,pcpu,rss,pid --sort=-pcpu --no-headers | head -n 40 | awk '{ printf "%s\t%s\t%s%%\t%d MB\t%s\n", $1, $2, $3, $4 / 1024, $5 }' |
    WEB_KEEP_ORDER=yes tsv_table PROCESS USER CPU MEMORY PID | jq -c '{generated: now | floor, table: .}' | web_put top
}
site_via() { # name -> how visitors reach it
  local f="$SITES_DIR/$1.conf" s
  if [[ -f $f ]]; then if [[ $(conf_get "$f" TUNNEL) == yes ]]; then echo "Nginx, Cloudflare"; else echo Nginx; fi; return; fi
  cf_routes | cut -f1 | grep -qxF -- "$1" && { echo Cloudflare; return; }
  s=$(docker_sites | awk -F'\t' -v h="$1" '$1 == h { print $2; exit }')
  if [[ -n $s ]]; then if [[ $s == - ]]; then echo "Docker nginx"; else echo "Docker, Cloudflare"; fi; return; fi
  echo Nginx
}
site_facts() { # the tiles of the Websites page, as JSON
  local ng tu ts=none tn="" imgs j
  imgs=$(docker ps --format '{{.Image}}' 2>/dev/null)
  if have nginx; then if systemctl is-active --quiet nginx; then ng=running; else ng=stopped; fi
  elif grep -qE 'nginx|openresty' <<<"$imgs"; then ng="in Docker"; else ng=none; fi
  if cf_configured; then if cf_online; then tu=connected; else tu="not connected"; fi
  elif grep -q cloudflared <<<"$imgs"; then tu="in Docker"; else tu=none; fi
  if have tailscale; then
    j=$(tailscale status --json 2>/dev/null)
    if [[ $(jq -r '.BackendState // ""' <<<"$j" 2>/dev/null) == Running ]]; then ts=online; tn=$(jq -r '(.Self.DNSName // "" | rtrimstr(".")) as $d | if $d == "" then (.Self.HostName // "") else $d end' <<<"$j"); else ts=offline; fi
  fi
  jq -n -c --arg ng "$ng" --arg tu "$tu" --arg ts "$ts" --arg tn "$tn" '{nginx: $ng, tunnel: $tu, tailscale: $ts, tailscale_name: (if $tn == "" then null else $tn end)}'
}
web_net() {
  port_summary | while read -r port p svc e; do printf '%s\t%s\t%s\t%s\n' "$port" "$p" "$svc" "$(exposure_text "$e")"; done |
    WEB_KEEP_ORDER=yes tsv_table PORT PROTOCOL "USED BY" "REACHABLE FROM" | jq -c '{generated: now | floor, table: .}' | web_put ports
  { if have nginx || [[ -s $CF_ROUTES || -n $(docker_sites) ]]; then LIVE_DIR=$(mktemp -d) && { collect_sites; rm -rf "${LIVE_DIR:?}"; LIVE_DIR=""; }; fi; } |
    awk '{ print $1 "\t" $2 "\t" $3 "\t" ($4 == "-" ? "-" : $4 " days") "\t" $5 "\t" $6 "\t" $7 }' |
    while IFS=$'\t' read -r d rest; do printf '%s\t%s\t%s\n' "$d" "$rest" "$(site_via "$d")"; done |
    WEB_KEEP_ORDER=yes tsv_table WEBSITE HTTP "ANSWER TIME" CERTIFICATE "REQUESTS/MIN" 4XX 5XX VIA |
    jq -c --argjson f "$(site_facts)" '{generated: now | floor, facts: $f, table: .}' | web_put websites
  alert_checks | grep -v '^!' | cut -f2 | jq -R -s -c '{generated: now | floor, items: (split("\n") | map(select(length > 0)))}' | web_put problems
}
web_security() { # tables of the last 24 hours, built in files and joined at the end
  local d f; d=$(mktemp -d) || return 1
  { have fail2ban-client && fail2ban-client status sshd 2>/dev/null | sed -n 's/.*Banned IP list:[[:space:]]*//p' | tr ' ' '\n' | sed '/^$/d; s/$/\tsshd/'; } | WEB_KEEP_ORDER=yes tsv_table ADDRESS JAIL >"$d/banned"
  fail2ban_rows | tsv_table TIME ACTION ADDRESS JAIL >"$d/f2b"
  attempts_rows | tsv_table TIME USER FROM >"$d/failed"
  logins_rows | sort | tsv_table TIME USER FROM METHOD >"$d/logins"
  sudo_rows | tsv_table TIME USER AS COMMAND >"$d/sudo"
  sudo_failures | tsv_table TIME USER PROBLEM COMMAND >"$d/sudo_failed"
  firewall_rows | tsv_table TIME FROM PORT PROTOCOL >"$d/firewall"
  account_rows | tsv_table TIME PROGRAM CHANGE >"$d/accounts"
  ssh_now_rows | WEB_KEEP_ORDER=yes tsv_table USER FROM SINCE >"$d/ssh_now"
  # The full audit takes a few seconds; it is renewed every 10 minutes
  if [[ ! -s $WEB_DIR/audit.cache ]] || (( EPOCHSECONDS - $(stat -c %Y "$WEB_DIR/audit.cache") > 600 )); then
    security_audit 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | awk '/^(PASS|WARN|FAIL|INFO) / { l = $1; $1 = ""; sub(/^ +/, ""); print l "\t" $0 }' | WEB_KEEP_ORDER=yes tsv_table RESULT CHECK >"$WEB_DIR/audit.cache"
  fi
  cp "$WEB_DIR/audit.cache" "$d/audit"
  for f in "$d"/*; do [[ -s $f ]] || echo '{"columns":["-"],"rows":[]}' >"$f"; done
  jq -n -c '{generated: now | floor, tables: ($ARGS.named | with_entries(select(.value | type == "array")) | map_values(.[0]))}' \
    --slurpfile banned "$d/banned" --slurpfile f2b "$d/f2b" --slurpfile failed "$d/failed" --slurpfile logins "$d/logins" --slurpfile sudo "$d/sudo" \
    --slurpfile sudo_failed "$d/sudo_failed" --slurpfile firewall "$d/firewall" --slurpfile accounts "$d/accounts" --slurpfile audit "$d/audit" --slurpfile ssh_now "$d/ssh_now" | web_put security
  rm -rf "${d:?}"
}
ssh_now_rows() { # USER FROM SINCE of open SSH sessions, from logind (works with and without utmp)
  local id k v name host svc ts state
  loginctl list-sessions --no-legend 2>/dev/null | awk '{ print $1 }' | while read -r id; do
    name="" host="" svc="" ts="" state=""
    while IFS='=' read -r k v; do
      case $k in Name) name=$v ;; RemoteHost) host=$v ;; Service) svc=$v ;; Timestamp) ts=$v ;; State) state=$v ;; esac
    done < <(loginctl show-session "$id" -p Name -p RemoteHost -p Service -p Timestamp -p State 2>/dev/null)
    [[ $svc == sshd* && $state != closing ]] || continue
    printf '%s\t%s\t%s\n' "$name" "${host:--}" "$(TZ=$(ui_tz) date -d "$ts" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$ts")"
  done
}
web_logs() {
  local d f; d=$(mktemp -d) || return 1
  error_rows | tsv_table TIME SOURCE MESSAGE >"$d/errors"
  kernel_rows | tsv_table TIME LEVEL MESSAGE >"$d/kernel"
  web_error_rows | tsv_table TIME SITE LEVEL MESSAGE >"$d/web"
  LOG_UNITS=(-u docker -u containerd); unit_rows | tsv_table TIME LEVEL SOURCE MESSAGE >"$d/docker"
  LOG_UNITS=(-u apt-daily-upgrade -u unattended-upgrades -u apt-daily); unit_rows | tsv_table TIME LEVEL SOURCE MESSAGE >"$d/updates"
  tool_rows | tsv_table TIME USER ACTION >"$d/tool"
  for f in "$d"/*; do [[ -s $f ]] || echo '{"columns":["-"],"rows":[]}' >"$f"; done
  jq -n -c '{generated: now | floor, tables: ($ARGS.named | with_entries(select(.value | type == "array")) | map_values(.[0]))}' --slurpfile errors "$d/errors" --slurpfile kernel "$d/kernel" \
    --slurpfile web "$d/web" --slurpfile docker "$d/docker" --slurpfile updates "$d/updates" --slurpfile tool "$d/tool" | web_put logs
  # The last lines of each container (at most 30 containers)
  if have docker && docker info >/dev/null 2>&1; then
    : >"$d/containers"
    for f in $(docker ps -a --format '{{.Names}}' | head -n 30); do
      LOG_CONTAINER=$f; container_rows | tail -n 200 | cut -f1,3 | tsv_table TIME MESSAGE | jq -c --arg n "$f" '{($n): .}' >>"$d/containers"
    done
    jq -s -c '{generated: now | floor, logs: (add // {})}' "$d/containers" | web_put container_logs
  fi
  rm -rf "${d:?}"
}
web_maintenance() {
  local d f s b; d=$(mktemp -d) || return 1
  apt list --upgradable 2>/dev/null | grep / | awk '{ split($1, p, "/"); old = $0; sub(/.*from: /, "", old); sub(/\]$/, "", old); print p[1] "\t" $2 "\t" old "\t" p[2] }' |
    WEB_KEEP_ORDER=yes tsv_table PACKAGE NEW CURRENT SOURCE >"$d/updates"
  systemctl list-units --state=failed --no-legend --plain 2>/dev/null | awk '{ u = $1; $1 = $2 = $3 = $4 = ""; sub(/^ +/, ""); print u "\t" $0 }' | WEB_KEEP_ORDER=yes tsv_table SERVICE DESCRIPTION >"$d/failed"
  for s in $(list_sites); do [[ $(conf_get "$SITES_DIR/$s.conf" SSL) == yes ]] && b=$(cert_days "$s") && [[ -n $b ]] && echo "$b" >>"$d/certdays" && printf '%s\t%s\n' "$s" "$b days left"; done | WEB_KEEP_ORDER=yes tsv_table WEBSITE CERTIFICATE >"$d/certificates"
  # Fact for the tiles: the certificate that ends first (days); null when there is none
  local certmin
  certmin=$(sort -n "$d/certdays" 2>/dev/null | head -n 1); rm -f "$d/certdays"
  journalctl --list-boots --no-pager 2>/dev/null | awk 'NR > 1 { print $1 "\t" $4 " " $5 "\t" $8 " " $9 }' | tail -n 20 | tsv_table BOOT STARTED "LAST ENTRY" >"$d/boots"
  log_period() { echo "30 days"; }; package_rows | tsv_table TIME ACTION BY PACKAGES >"$d/packages"
  for f in "$d"/*; do [[ -s $f ]] || echo '{"columns":["-"],"rows":[]}' >"$f"; done
  jq -n -c --arg os "$(os_value PRETTY_NAME)" --arg us "$(pending_updates security)" --arg ua "$(pending_updates)" \
    --arg auto "$(auto_updates_on && echo on || echo off)" --arg fu "$(systemctl list-units --state=failed --no-legend 2>/dev/null | grep -c .)" \
    --argjson certmin "${certmin:-null}" \
    '{generated: now | floor, facts: {os: $os, updates_security: $us, updates_total: $ua, auto_updates: $auto, failed_units: $fu, cert_days_min: $certmin}, tables: ($ARGS.named | with_entries(select(.value | type == "array")) | map_values(.[0]))}' \
    --slurpfile updates "$d/updates" --slurpfile failed "$d/failed" --slurpfile certificates "$d/certificates" \
    --slurpfile boots "$d/boots" --slurpfile packages "$d/packages" | web_put maintenance
  rm -rf "${d:?}"
}
# --- backups: each category, the last 30 backups and where they are kept ----------
web_backups() {
  local d s t b ts f res c n=0 running=no used gd; local -a w
  d=$(mktemp -d) || return 1
  { for s in docker web system; do b=$(latest_scope_backup "$s"); printf '%s\t%s\t%s\n' "$(scope_name "$s")" "${b:+$(ts_epoch "$b")}" "$(schedule_text "$s")"; done
    while read -r s t; do b=$(db_backups "$s" | head -n 1); printf 'Database %s\t%s\tdaily at %s\n' "$s" "${b:+$(ts_epoch "$b")}" "$t"; done < <(pg_auto_list)
  } | jq -R -s -c '[split("\n")[] | select(length > 0) | split("\t") | {name: .[0], last: (if .[1] == "" then null else (.[1] | tonumber) end), schedule: .[2]}]' >"$d/cats"
  # A backup that is still being written holds the lock and carries the FAILED marker until it ends
  flock -n /run/lock/server-manager-backup.lock true 2>/dev/null || running=yes
  for ts in $(local_backups | head -n 30); do
    w=(); for s in docker web system; do backup_has "$ts" "$s" && w+=("$(scope_name "$s")"); done
    for f in "$BACKUP_DIR/$ts"/pg_*.dump.gpg; do [[ -e $f ]] && { f=${f##*/pg_}; w+=("Database ${f%.dump.gpg}"); }; done
    [[ -e $BACKUP_DIR/$ts/aptpg_all.sql.gpg ]] && w+=("PostgreSQL (apt)")
    c=""; for f in "${w[@]}"; do c+="${c:+, }$f"; done
    if [[ ! -f $BACKUP_DIR/$ts/FAILED ]]; then res=ok
    elif (( n == 0 )) && [[ $running == yes ]]; then res=running
    else res="failed: $(head -n 1 "$BACKUP_DIR/$ts/FAILED")"; fi
    printf '%s\t%s\t%s\t%s\n' "$(ts_text "$ts")" "${c:--}" "$(du -sh "$BACKUP_DIR/$ts" | cut -f1)" "$res"; n=$((n + 1))
  done | WEB_KEEP_ORDER=yes tsv_table TIME CONTENTS SIZE RESULT >"$d/history"
  [[ -s $d/history ]] || echo '{"columns":["TIME","CONTENTS","SIZE","RESULT"],"rows":[]}' >"$d/history"
  used=$(du -sb "$BACKUP_DIR" 2>/dev/null | cut -f1); gd=$(remote_base)
  jq -n -c --slurpfile cats "$d/cats" --slurpfile history "$d/history" --arg dir "$BACKUP_DIR" --argjson used "${used:-0}" \
    --argjson keep "$(conf_get "$BACKUP_CONF" KEEP_DAYS 7)" --arg gd "$gd" \
    '{generated: now | floor, categories: $cats[0], history: $history[0], store: {dir: $dir, used: $used, keep_days: $keep, gdrive: (if $gd == "" then null else $gd end)}}' | web_put backups
  rm -rf "${d:?}"
}
# --- config: the server's setup, read only, every 5 minutes -----------------------
cfg_jobs() { # NAME SCHEDULE USER STATE LAST-RUN RESULT
  local n line t c
  for n in $(list_jobs); do
    line=$(journalctl -t "sm-job-$n" --since "-7d" --no-pager -o short-iso 2>/dev/null | grep 'finished with exit code' | tail -n 1)
    t=$(cut -d' ' -f1 <<<"$line" | sed 's/T/ /; s/:[0-9][0-9][+-].*//'); c=$(sed -n 's/.*finished with exit code \([0-9]*\)$/\1/p' <<<"$line")
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$(job_schedule "$n")" "$(job_user "$n")" "$(job_off "$n" && echo off || echo on)" "${t:--}" \
      "$( [[ -z $c ]] && echo "-" || { [[ $c == 0 ]] && echo ok || echo "failed (exit $c)"; })"
  done
}
cfg_cron_other() { # SOURCE SCHEDULE USER COMMAND ; cron entries not made by server-manager
  local f u
  for f in /etc/crontab /etc/cron.d/*; do
    [[ -f $f && $(basename "$f") != sm-* ]] || continue
    awk -v s="$(basename "$f")" '/^[[:space:]]*(#|$)/ || /^[A-Za-z_]+=/ { next }
      $1 ~ /^@/ { u = $2; $1 = $1; c = $0; sub(/^[^ ]+ [^ ]+ /, "", c); print s "\t" $1 "\t" u "\t" substr(c, 1, 160); next }
      NF >= 7 { sch = $1 " " $2 " " $3 " " $4 " " $5; u = $6; c = $0; for (i = 1; i <= 6; i++) sub(/^[[:space:]]*[^[:space:]]+/, "", c); sub(/^[[:space:]]+/, "", c); print s "\t" sch "\t" u "\t" substr(c, 1, 160) }' "$f"
  done
  for u in root $(getent passwd | awk -F: '$3 >= 1000 && $3 < 65534 { print $1 }'); do
    crontab -l -u "$u" 2>/dev/null | awk -v u="$u" '/^[[:space:]]*(#|$)/ || /^[A-Za-z_]+=/ { next }
      $1 ~ /^@/ { c = $0; sub(/^[^ ]+ /, "", c); print "crontab of " u "\t" $1 "\t" u "\t" substr(c, 1, 160); next }
      NF >= 6 { sch = $1 " " $2 " " $3 " " $4 " " $5; c = $0; for (i = 1; i <= 5; i++) sub(/^[[:space:]]*[^[:space:]]+/, "", c); sub(/^[[:space:]]+/, "", c); print "crontab of " u "\t" sch "\t" u "\t" substr(c, 1, 160) }'
  done
}
cfg_timers() { # TIMER NEXT LAST SERVICE
  systemctl list-timers --all -o json 2>/dev/null | TZ=$(ui_tz) jq -r '.[] | [.unit,
    (if (.next // 0) > 0 then (.next / 1e6 | floor | strflocaltime("%Y-%m-%d %H:%M")) else "-" end),
    (if (.last // 0) > 0 then (.last / 1e6 | floor | strflocaltime("%Y-%m-%d %H:%M")) else "-" end), (.activates // "-")] | join("\t")' 2>/dev/null
}
cfg_ufw() { # NUMBER TO ACTION FROM
  have ufw || return 0
  ufw status numbered 2>/dev/null | sed -nE 's/^\[ *([0-9]+)\] +(.*[^ ]) +(ALLOW|DENY|REJECT|LIMIT)( IN| OUT| FWD)? +(.*[^ ]) *$/\1\t\2\t\3\4\t\5/p'
}
cfg_ssh() { # SETTING VALUE
  sshd -T 2>/dev/null | awk '$1 ~ /^(port|permitrootlogin|passwordauthentication|pubkeyauthentication|kbdinteractiveauthentication|maxauthtries|allowusers|allowgroups|x11forwarding|clientaliveinterval)$/ { k = $1; $1 = ""; sub(/^ /, ""); print k "\t" $0 }'
}
cfg_jails() { # JAIL BANNED FAILED-NOW BANTIME MAXRETRY
  local j s
  have fail2ban-client || return 0
  for j in $(fail2ban-client status 2>/dev/null | sed -n 's/.*Jail list:[[:space:]]*//p' | tr ',' ' '); do
    s=$(fail2ban-client status "$j" 2>/dev/null)
    printf '%s\t%s\t%s\t%s\t%s\n' "$j" "$(sed -n 's/.*Currently banned:[[:space:]]*//p' <<<"$s")" "$(sed -n 's/.*Currently failed:[[:space:]]*//p' <<<"$s")" \
      "$(fail2ban-client get "$j" bantime 2>/dev/null) s" "$(fail2ban-client get "$j" maxretry 2>/dev/null)"
  done
}
cfg_users() { # USER UID GROUPS SHELL LAST-LOGIN
  local u uid sh last
  while IFS=: read -r u _ uid _ _ _ sh; do
    (( uid == 0 || (uid >= 1000 && uid < 65534) )) || continue
    last=$(lastlog -u "$u" 2>/dev/null | awk 'NR == 2 { if ($0 ~ /Never logged in/) print "never"; else { $1 = $2 = $3 = ""; sub(/^ +/, ""); print } }')
    printf '%s\t%s\t%s\t%s\t%s\n' "$u" "$uid" "$(id -nG "$u" 2>/dev/null | tr ' ' ',')" "$sh" "${last:--}"
  done < <(getent passwd)
}
cfg_sites() { # WEBSITE TYPE TARGET SSL
  local s f ssl
  have nginx || return 0
  for s in $(list_sites); do
    f="$SITES_DIR/$s.conf"; ssl=$(conf_get "$f" SSL no); [[ $(conf_get "$f" TUNNEL) == yes ]] && ssl="Cloudflare"
    printf '%s\t%s\t%s\t%s\n' "$s" "$(conf_get "$f" TYPE)" "$(conf_get "$f" TARGET)" "$ssl"
  done
}
cfg_databases() { # DATABASE SIZE OWNER
  local q="select datname, pg_size_pretty(pg_database_size(datname)), pg_get_userbyid(datdba) from pg_database where not datistemplate and datname <> 'postgres' order by 1"
  if have docker && pg_ready 2>/dev/null; then pg_sql -F $'\t' -c "$q" 2>/dev/null; fi
  if pg_native 2>/dev/null && pg_native_ready; then PG_NATIVE=yes pg_sql -F $'\t' -c "$q" 2>/dev/null | sed 's/\t/ (apt)\t/'; fi
  return 0
}
web_config() {
  local d f; d=$(mktemp -d) || return 1
  cfg_jobs | WEB_KEEP_ORDER=yes tsv_table NAME SCHEDULE USER STATE "LAST RUN" RESULT >"$d/jobs"
  cfg_cron_other | WEB_KEEP_ORDER=yes tsv_table SOURCE SCHEDULE USER COMMAND >"$d/cron_other"
  cfg_timers | WEB_KEEP_ORDER=yes tsv_table TIMER NEXT LAST SERVICE >"$d/timers"
  cfg_ufw | WEB_KEEP_ORDER=yes tsv_table NUMBER TO ACTION FROM >"$d/ufw"
  cfg_ssh | WEB_KEEP_ORDER=yes tsv_table SETTING VALUE >"$d/ssh"
  cfg_jails | WEB_KEEP_ORDER=yes tsv_table JAIL BANNED "FAILED NOW" BANTIME MAXRETRY >"$d/jails"
  cfg_users | WEB_KEEP_ORDER=yes tsv_table USER UID GROUPS SHELL "LAST LOGIN" >"$d/users"
  { cfg_sites; docker_sites | awk -F'\t' '$3 == "nginx" { print $1 "\tin Docker\t-\t-" }'; } | awk -F'\t' '!s[$1]++' | WEB_KEEP_ORDER=yes tsv_table WEBSITE TYPE TARGET SSL >"$d/sites"
  { have docker && docker info >/dev/null 2>&1 && docker images --format '{{.Repository}}\t{{.Tag}}\t{{.Size}}\t{{.CreatedSince}}'; } | WEB_KEEP_ORDER=yes tsv_table REPOSITORY TAG SIZE CREATED >"$d/images"
  { have docker && docker info >/dev/null 2>&1 && docker volume ls --format '{{.Name}}\t{{.Driver}}' | while IFS=$'\t' read -r f s; do
      printf '%s\t%s\t%s\n' "$f" "$s" "$(du -sh "/var/lib/docker/volumes/$f/_data" 2>/dev/null | cut -f1)"; done; } | WEB_KEEP_ORDER=yes tsv_table NAME DRIVER SIZE >"$d/volumes"
  { have docker && docker info >/dev/null 2>&1 && docker network ls --format '{{.Name}}\t{{.Driver}}\t{{.Scope}}'; } | WEB_KEEP_ORDER=yes tsv_table NAME DRIVER SCOPE >"$d/networks"
  cfg_databases | WEB_KEEP_ORDER=yes tsv_table DATABASE SIZE OWNER >"$d/databases"
  { have tailscale && tailscale status --json 2>/dev/null | jq -r '([.Self] + [.Peer[]?]) | .[] | [.HostName, (.TailscaleIPs[0] // "-"), (.OS // "-"), (if .Online then "yes" else "no" end)] | join("\t")'; } |
    WEB_KEEP_ORDER=yes tsv_table NAME IP OS ONLINE >"$d/tailscale"
  { cf_routes | sed 's/$/\tserver-manager/'; docker_cf_routes | sed 's/$/\tDocker/'; } | awk -F'\t' '!s[$1]++' | WEB_KEEP_ORDER=yes tsv_table HOSTNAME SERVICE SOURCE >"$d/tunnel"
  { have tailscale && tailscale serve status --json 2>/dev/null | jq -r '.Web // {} | to_entries[] | (.key | sub(":443$"; "")) as $h | .value.Handlers // {} | to_entries[]
      | ["https://" + $h + .key, (.value.Proxy // .value.Path // .value.Text // "-")] | @tsv'; } | WEB_KEEP_ORDER=yes tsv_table URL TARGET >"$d/ts_serve"
  for f in "$d"/*; do [[ -s $f ]] || echo '{"columns":["-"],"rows":[]}' >"$f"; done
  jq -n -c --arg ufw_state "$( { have ufw && ufw status 2>/dev/null | grep -q '^Status: active' && echo active; } || echo inactive)" \
    '{generated: now | floor, facts: {ufw: $ufw_state}, tables: ($ARGS.named | with_entries(select(.value | type == "array")) | map_values(.[0]))}' \
    --slurpfile jobs "$d/jobs" --slurpfile cron_other "$d/cron_other" --slurpfile timers "$d/timers" --slurpfile ufw "$d/ufw" --slurpfile ssh "$d/ssh" \
    --slurpfile jails "$d/jails" --slurpfile users "$d/users" --slurpfile sites "$d/sites" --slurpfile images "$d/images" --slurpfile volumes "$d/volumes" \
    --slurpfile networks "$d/networks" --slurpfile databases "$d/databases" --slurpfile tailscale "$d/tailscale" --slurpfile tunnel "$d/tunnel" --slurpfile ts_serve "$d/ts_serve" | web_put config
  rm -rf "${d:?}"
}
web_speed() {
  local latest; latest=$(tail -n 1 "$SPEED_FILE" 2>/dev/null); [[ -n $latest ]] || latest=null
  speedtest_rows | WEB_KEEP_ORDER=yes tsv_table TIME DOWN UP PING SERVER RESULT | jq -c --argjson l "$latest" '{generated: now | floor, latest: $l, table: .}' | web_put speedtest
}
web_collect() { # runs as a service: system, containers and processes every 5 s; logs and security every 15 s; updates every 5 min
  local n=0 slow="" daily=""
  log_period() { echo "24 hours"; }     # the dashboard always shows one day, whatever the menu uses
  install -d -m 750 -o root -g "$WEB_USER" "$WEB_DIR" "$WEB_DIR/data" || return 1
  cpu_percent; net_rate; sleep 1
  while :; do
    web_sys
    web_docker; web_top
    if (( n % 3 == 0 )) && ! kill -0 "$slow" 2>/dev/null; then ( web_net; web_security; web_logs ) & slow=$!; fi
    if (( n % 60 == 0 )) && ! kill -0 "$daily" 2>/dev/null; then ( web_maintenance; web_backups; web_config; web_speed ) & daily=$!; fi
    n=$((n + 1)); sleep 5
  done
}

# --- install -----------------------------------------------------------------
do_web_install() {
  have python3 || apt_install python3 || return 1
  have jq || apt_install jq || return 1
  getent passwd "$WEB_USER" >/dev/null || useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$WEB_USER" || return 1
  install -d -m 755 "$WEB_LIB" /var/lib/server-manager && web_write_assets "$WEB_LIB" && chmod 644 "$WEB_LIB"/* || return 1
  install -d -m 750 -o root -g "$WEB_USER" "$WEB_DIR" "$WEB_DIR/data"
  install -d -m 700 -o "$WEB_USER" -g "$WEB_USER" "$WEB_STATE"
  # Versions before 2.6.0 kept the accounts in $WEB_DIR/users
  if [[ -f $WEB_DIR/users && ! -f $WEB_USERS_FILE ]]; then cp "$WEB_DIR/users" "$WEB_USERS_FILE" || return 1; fi
  [[ -f $WEB_USERS_FILE ]] || : >"$WEB_USERS_FILE"
  rm -f "$WEB_DIR/users"
  chown -R "$WEB_USER:$WEB_USER" "$WEB_STATE"      # kept from an earlier install, perhaps of another user id
  chmod 600 "$WEB_USERS_FILE"
  echo "$SM_VERSION" >"$WEB_LIB/VERSION"
  cat >"/etc/systemd/system/$WEB_UNIT.service" <<EOF
[Unit]
Description=Server Manager web dashboard (read-only)
After=network.target
[Service]
User=$WEB_USER
Group=$WEB_USER
Environment=SMWEB_PORT=$(web_port) SMWEB_IDLE=$(( $(web_idle) * 60 )) SMWEB_DATA=$WEB_DIR/data SMWEB_USERS=$WEB_USERS_FILE SMWEB_STATE=$WEB_STATE SMWEB_STATIC=$WEB_LIB
ExecStart=/usr/bin/python3 -I $WEB_LIB/app.py
Restart=on-failure
RestartSec=3
# It needs nothing but reading its files and writing its own state
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=$WEB_STATE
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictNamespaces=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
CapabilityBoundingSet=
SystemCallArchitectures=native
SystemCallFilter=@system-service
UMask=0077
MemoryMax=200M
[Install]
WantedBy=multi-user.target
EOF
  cat >"/etc/systemd/system/$WEB_COLLECT_UNIT.service" <<EOF
[Unit]
Description=Server Manager web dashboard: collects the values it shows
After=network-online.target docker.service
[Service]
ExecStart=$BIN_PATH web-collect
Restart=always
RestartSec=10
Nice=10
IOSchedulingClass=idle
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload && systemctl enable "$WEB_UNIT" "$WEB_COLLECT_UNIT" && systemctl restart "$WEB_COLLECT_UNIT" "$WEB_UNIT" || return 1
  local i; for i in {1..20}; do port_in_use "$(web_port)" && break; sleep 0.5; done
  port_in_use "$(web_port)" || { err "The dashboard did not start:"; journalctl -u "$WEB_UNIT" -n 8 --no-pager -o cat; return 1; }
  log "Web dashboard installed"; info "The dashboard runs on 127.0.0.1:$(web_port)"
}
# Every part of a dashboard that exists, whatever version installed it. Empty = nothing.
web_leftovers() {
  local f
  for f in "/etc/systemd/system/$WEB_UNIT.service" "/etc/systemd/system/$WEB_COLLECT_UNIT.service" "$WEB_LIB" "$WEB_DIR" "$WEB_STATE"; do [[ -e $f ]] && echo "$f"; done
  getent passwd "$WEB_USER" >/dev/null && echo "user $WEB_USER"
  web_ts_mine && echo "Tailscale HTTPS share"
  return 0
}
web_version() { cat "$WEB_LIB/VERSION" 2>/dev/null || echo unknown; }     # 2.3.0 wrote no file
# A Tailscale HTTPS share that leads to the dashboard (not one made for something else)
web_ts_mine() { have tailscale && tailscale serve status --json 2>/dev/null | jq -e --arg t "127.0.0.1:$(web_port)" '[.Web // {} | .[] | .Handlers // {} | .[] | .Proxy // "" | select(contains($t))] | length > 0' >/dev/null 2>&1; }
do_web_uninstall() { # keep | purge ; keep leaves the accounts and the sign-in history for a reinstall
  local mode=${1:-keep}
  web_ts_mine && tailscale serve --https=443 off >/dev/null 2>&1 && info "Stopped sharing it through Tailscale"
  systemctl disable --now "$WEB_UNIT" "$WEB_COLLECT_UNIT" >/dev/null 2>&1
  rm -f "/etc/systemd/system/$WEB_UNIT.service" "/etc/systemd/system/$WEB_COLLECT_UNIT.service"; systemctl daemon-reload
  rm -rf "${WEB_LIB:?}" "${WEB_DIR:?}/data" "${WEB_DIR:?}/audit.cache"
  if [[ $mode == purge ]]; then
    rm -rf "${WEB_DIR:?}" "${WEB_STATE:?}"
    getent passwd "$WEB_USER" >/dev/null && userdel "$WEB_USER"
    info "The dashboard, its accounts and its sign-in history were removed."
  else info "The dashboard was removed. Its accounts and sign-in history stay for a reinstall."; fi
  log "Web dashboard removed ($mode)"
}
wizard_web_uninstall() {
  local m
  m=$(ui_menu "Remove the dashboard" "Installed: version $(web_version).\n$(web_leftovers | sed 's/^/  /')" \
    keep "Remove the program, keep accounts and sign-in history" purge "Remove everything, also accounts and history") || return 1
  if [[ $m == purge ]]; then ui_type_to_confirm "This removes the dashboard, its accounts and its sign-in history." "remove" || return 1
  else ui_yesno "Remove" "Remove the dashboard? Nobody can open it until it is installed again." || return 1; fi
  run_screen "Remove the dashboard" do_web_uninstall "$m"
}

# --- accounts and sessions ----------------------------------------------------
# The password goes through stdin; it never appears on a command line.
web_hash() { python3 -I -c 'import hashlib, os, sys; p = sys.stdin.read().encode(); s = os.urandom(16); print("pbkdf2_sha256$600000$" + s.hex() + "$" + hashlib.pbkdf2_hmac("sha256", p, s, 600000).hex())'; }
web_users_put() { # new content of the accounts file on stdin; replaced in one step
  local tmp; tmp=$(mktemp "$WEB_USERS_FILE.XXXXXX") || return 1
  cat >"$tmp" && chown "$WEB_USER:$WEB_USER" "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$WEB_USERS_FILE" || { rm -f "${tmp:?}"; return 1; }
}
do_web_user_set() { # user ; password on stdin
  local h; h=$(web_hash) || return 1
  { grep -v "^$1:" "$WEB_USERS_FILE" 2>/dev/null; echo "$1:$h"; } | web_users_put || return 1
  log "Web dashboard: password set for $1"
}
web_revoke() { # all | USER ; ends sessions, then the server reloads them
  local f="$WEB_STATE/sessions.json" tmp
  [[ -f $f ]] || return 0
  tmp=$(mktemp "$f.XXXXXX") || return 1
  if [[ $1 == all ]]; then echo '{}' >"$tmp"; else jq --arg u "$1" 'with_entries(select(.value.user != $u))' "$f" >"$tmp"; fi
  chown "$WEB_USER:$WEB_USER" "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$f" && systemctl restart "$WEB_UNIT"
}
do_web_user_del() { # user
  { grep -v "^$1:" "$WEB_USERS_FILE"; true; } | web_users_put || return 1
  web_revoke "$1"; log "Web dashboard: account $1 deleted"
}
web_session_rows() { # USER FROM VIA SINCE LAST-SEEN REMEMBERED
  [[ -f $WEB_STATE/sessions.json ]] || return 0
  TZ=$(ui_tz) jq -r --argjson idle "$(( $(web_idle) * 60 ))" 'to_entries[] | .value
    | select(if .remember then (now - .created) <= 2592000 else (now - .seen) <= $idle and (now - .created) <= 43200 end)
    | [.user, .ip, .via, (.created | strflocaltime("%Y-%m-%d %H:%M:%S")), (.seen | strflocaltime("%H:%M:%S")), (if .remember then "30 days" else "no" end)] | join("\t")' "$WEB_STATE/sessions.json"
}
web_audit_rows() { # TIME EVENT USER FROM VIA, oldest first
  cat "$WEB_STATE/audit.log.1" "$WEB_STATE/audit.log" 2>/dev/null | TZ=$(ui_tz) jq -r --argjson since "$(( EPOCHSECONDS - $(log_period | awk '{ print ($2 ~ /^hour/) ? $1 * 3600 : $1 * 86400 }') ))" '
    select(.time >= $since) | [(.time | strflocaltime("%Y-%m-%d %H:%M:%S")),
      ({login: "signed in", logout: "signed out", login_failed: "wrong password", blocked: "blocked: too many tries", expired: "session expired"}[.event] // .event),
      .user, .ip, .via] | join("\t")' 2>/dev/null
}
wizard_web_user() { # [existing user]
  local u=${1:-} p m
  if [[ -z $u ]]; then
    u=$(ui_input "Dashboard account" "Username for the dashboard (not a Linux account):") || return 1
    [[ $u =~ ^[a-zA-Z0-9._-]{2,32}$ ]] || { ui_msg "Invalid" "Use 2 to 32 letters, digits, . _ or -."; return 1; }
  fi
  m=$(ui_menu "Password for $u" "How should the password be made?" random "Generate a strong one (recommended)" own "Type my own (at least 12 characters)") || return 1
  if [[ $m == random ]]; then p=$(random_password 20)
  else
    p=$(ui_password "Password for $u" "At least 12 characters:") || return 1
    (( ${#p} >= 12 )) || { ui_msg "Too short" "Use at least 12 characters."; return 1; }
  fi
  printf '%s' "$p" | do_web_user_set "$u" || { ui_msg "Error" "The password could not be saved."; return 1; }
  [[ $m == random ]] && printf 'Dashboard account\n\nUsername:  %s\nPassword:  %s\n\nSave it in a password manager now. It will not be shown again.\n' "$u" "$p" | ui_text "Dashboard account"
  return 0
}
menu_web_users() {
  local c u
  while c=$(ui_menu "Dashboard accounts" "Accounts: $(web_users | paste -sd' ' | grep . || echo none). They can only look; nobody can change the server from the dashboard." \
      add "Add an account" password "New password for an account" delete "Delete an account"); do
    case $c in
      add) wizard_web_user ;;
      password) u=$(web_users | sed 's/$/\taccount/' | ui_pick "New password" "Which account?") && wizard_web_user "$u" && ui_yesno "Sign out" "Sign $u out everywhere, so the old password stops working at once?" yes && web_revoke "$u" ;;
      delete) u=$(web_users | sed 's/$/\taccount/' | ui_pick "Delete" "Which account?") && ui_yesno "Delete" "Delete the dashboard account $u and end its sessions?" && run_screen "Delete account $u" do_web_user_del "$u" ;;
    esac
  done
}
menu_web_sessions() {
  local c u
  while c=$(ui_menu "Signed in" "$(web_session_rows | grep -c .) sessions now. Sign-outs happen after $(web_idle) minutes without use, and after 12 hours at most; \"Remember me\" keeps a device signed in for 30 days." \
      list "Who is signed in now" history "Sign-in history" one "Sign out one account everywhere" all "Sign everybody out"); do
    case $c in
      list) { printf 'USER\tFROM\tVIA\tSINCE\tLAST SEEN\tREMEMBERED\n'; web_session_rows; } | column -t -s $'\t' | ui_text "Signed in now" ;;
      history) log_browser "Dashboard sign-ins" web_audit_rows "TIME:19" "EVENT:22" "USER:14" "FROM:39" "VIA" ;;
      one) u=$(web_session_rows | cut -f1 | sort -u | sed 's/$/\tsigned in/' | ui_pick "Sign out" "Which account?") && run_screen "Sign out $u" web_revoke "$u" ;;
      all) ui_yesno "Sign out" "End every session of the dashboard?" && run_screen "Sign everybody out" web_revoke all ;;
    esac
  done
}

# --- access ----------------------------------------------------------------------
do_web_ts() { # on|off ; HTTPS with a certificate of Tailscale, only for devices in your tailnet
  if [[ $1 == off ]]; then tailscale serve --https=443 off && info "The dashboard is no longer shared through Tailscale"; return; fi
  if ! tailscale serve --bg --https=443 "http://127.0.0.1:$(web_port)"; then
    err "Tailscale did not share it. HTTPS must be allowed for your tailnet once:"
    echo "  login.tailscale.com > DNS > enable MagicDNS and HTTPS Certificates, then try again."
    return 1
  fi
  info "Open it on a device where Tailscale is connected: $(web_ts_url)"
}
web_access_text() {
  echo "The dashboard listens on 127.0.0.1:$(web_port) only, so the internet cannot reach it."
  echo
  if web_ts_on; then echo "With Tailscale (HTTPS), on any of your devices in the tailnet:"; echo "  $(web_ts_url)"
  else echo "Tailscale HTTPS is off. Turn it on in this menu to open it from your phone."; fi
  echo; echo "Or with an SSH tunnel from your computer:"
  echo "  $(ssh_hint "${SUDO_USER:-root}") -N -L $(web_port):127.0.0.1:$(web_port)"
  echo "  then open http://localhost:$(web_port)"
}
menu_web() {
  local c v
  while :; do
    if ! web_installed; then
      ui_yesno "Web Dashboard" "A read-only dashboard for phone and PC: CPU, memory, disk, containers, logins, fail2ban, logs and more.\n\nNothing can be installed, changed or started from it: the web server runs without any rights and only reads files that this tool writes.\n\nIt is reached through Tailscale (HTTPS) or an SSH tunnel, never directly from the internet, and needs a username and password.\n\nInstall it now?" yes || return
      run_screen "Install the dashboard" do_web_install || return
      [[ -n $(web_users) ]] || { ui_msg "First account" "Create the first account for the dashboard."; wizard_web_user; }
      if ui_yesno "Tailscale" "Open the dashboard with HTTPS on your phone and PC through Tailscale?" yes && need_tailscale; then run_screen "Share through Tailscale" do_web_ts on; fi
      web_access_text | ui_text "Open the dashboard"
      continue
    fi
    c=$(ui_menu "Web Dashboard" "Version $(web_version).  $(web_running && echo Running || echo "NOT RUNNING").  Accounts: $(web_users | grep -c .).  Signed in now: $(web_session_rows | grep -c .).  Tailscale HTTPS: $(web_ts_on && echo on || echo off)" \
        open "How to open it" accounts "Accounts (username and password)" sessions "Signed in now and sign-in history" \
        tailscale "HTTPS through Tailscale - $(web_ts_on && echo "on (choose to turn off)" || echo "off (choose to turn on)")" \
        idle "Sign out after this many minutes without use - $(web_idle)" update "Update or repair the dashboard" restart "Restart" \
        logs "Log of the dashboard service" uninstall "Remove the dashboard") || return
    case $c in
      open) web_access_text | ui_text "Open the dashboard" ;;
      accounts) menu_web_users ;;
      sessions) menu_web_sessions ;;
      tailscale) if web_ts_on; then run_screen "Stop sharing through Tailscale" do_web_ts off; else need_tailscale && run_screen "Share through Tailscale" do_web_ts on; fi ;;
      idle) v=$(ui_input "Sign-out time" "Minutes without use before signing out (5 to 720):" "$(web_idle)") || continue
        [[ $v =~ ^[0-9]+$ ]] && (( v >= 5 && v <= 720 )) || { ui_msg "Invalid" "Enter 5 to 720."; continue; }
        conf_set "$CONF_DIR/main.conf" WEB_IDLE "$v"; run_screen "Apply" do_web_install ;;
      update) run_screen "Update the dashboard" do_web_install ;;
      restart) run_screen "Restart the dashboard" systemctl restart "$WEB_COLLECT_UNIT" "$WEB_UNIT" ;;
      logs) journalctl -u "$WEB_UNIT" -u "$WEB_COLLECT_UNIT" -n 300 --no-pager -o short-iso | tac | ui_text "Dashboard log" ;;
      uninstall) wizard_web_uninstall && return ;;
    esac
  done
}
