# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Live Status
#
# Slow checks (docker, websites) run in a background loop that writes small
# cache files; the screen reads those and stays responsive.
# ---------------------------------------------------------------------------
LIVE_DIR="" LIVE_PID="" CPU_LAST="" NET_LAST="" NET_TIME=0
site_names() { # managed sites, then other names nginx serves
  { list_sites; nginx -T 2>/dev/null | sed -n 's/^[[:space:]]*server_name[[:space:]]\+\(.*\);.*/\1/p' | tr ' ' '\n' |
      grep -E '^[A-Za-z0-9.-]+\.[A-Za-z0-9-]+$' | grep -vxF -f <(for d in $(list_sites); do conf_get "$SITES_DIR/$d.conf" ALIASES | tr ' ' '\n'; echo; done | sed '/^$/d'; echo localhost.localdomain); } | awk '!s[$0]++'
}
collect_sites() { # "DOMAIN HTTP MS SSLDAYS REQ/MIN 4XX 5XX"
  local d scheme port r code ms days stats log_f now; local -A shown=()
  now=$EPOCHSECONDS
  for d in $(site_names); do
    log_f="/var/log/nginx/$d.access.log"; days=$(cert_days "$d"); scheme=http port=80
    [[ -n $days || $(conf_get "$SITES_DIR/$d.conf" SSL) == yes ]] && scheme=https port=443
    [[ $(conf_get "$SITES_DIR/$d.conf" TUNNEL) == yes ]] && port=$TUNNEL_PORT
    if [[ -f $SITES_DIR/$d.conf && $(conf_get "$SITES_DIR/$d.conf" ENABLED yes) == no ]]; then code=off ms=-
    else
      r=$(curl -sk -m 5 -A "$CHECK_UA" -o /dev/null -w '%{http_code} %{time_total}' --resolve "$d:$port:127.0.0.1" "$scheme://$d:$port/")
      code=${r%% *}; ms=$(awk -v t="${r##* }" 'BEGIN { printf "%dms", t * 1000 }'); [[ $code == 000 ]] && { code=DOWN; ms=-; }
    fi
    if [[ -f $SITES_DIR/$d.conf ]]; then
      stats=$(tail -n 20000 "$log_f" 2>/dev/null | awk -F'\t' -v since=$(( now - 60 )) '$1 >= since { n++; if ($4 >= 500) e++; else if ($4 >= 400) f++ } END { printf "%d %d %d", n, f, e }')
    else stats="- - -"; fi
    echo "$d $code $ms ${days:--} $stats"; shown[$d]=1
  done
  # Names that Cloudflare Tunnel sends straight to an app, without Nginx
  while IFS=$'\t' read -r d r; do
    [[ $r == http*://* && $r != *":$TUNNEL_PORT" ]] || continue
    r=$(curl -sk -m 5 -A "$CHECK_UA" -o /dev/null -w '%{http_code} %{time_total}' "$r/")
    code=${r%% *}; ms=$(awk -v t="${r##* }" 'BEGIN { printf "%dms", t * 1000 }'); [[ $code == 000 ]] && { code=DOWN; ms=-; }
    if ! cf_online; then code=DOWN; fi
    echo "$d $code $ms - - - -"; shown[$d]=1
  done < <(cf_routes)
  # Names of nginx and cloudflared in Docker, opened from outside like a visitor would
  while IFS=$'\t' read -r d _; do
    [[ -n $d && -z ${shown[$d]:-} ]] || continue
    r=$(curl -sS -m 8 --doh-url https://cloudflare-dns.com/dns-query -A "$CHECK_UA" -o /dev/null -w '%{http_code} %{time_total}' "https://$d/" 2>/dev/null)
    code=${r%% *}; ms=$(awk -v t="${r##* }" 'BEGIN { printf "%dms", t * 1000 }'); [[ ${code:-000} == 000 ]] && { code=DOWN; ms=-; }
    echo "$d $code $ms - - - -"
  done < <(docker_sites)
  # Shared through Tailscale: asked at this server's Tailscale address, as another device of the tailnet would
  local tsip; tsip=$(ts_ip)
  while IFS=$'\t' read -r d _; do
    [[ -n $d && -z ${shown[$d]:-} ]] || continue
    [[ $d =~ ^https?://([^/:]+):?([0-9]*) ]] || continue
    port=${BASH_REMATCH[2]:-$([[ $d == https* ]] && echo 443 || echo 80)}
    r=$(curl -sk -m 5 -A "$CHECK_UA" ${tsip:+--resolve "${BASH_REMATCH[1]}:$port:$tsip"} -o /dev/null -w '%{http_code} %{time_total}' "$d/" 2>/dev/null)
    code=${r%% *}; ms=$(awk -v t="${r##* }" 'BEGIN { printf "%dms", t * 1000 }'); [[ ${code:-000} == 000 ]] && { code=DOWN; ms=-; }
    echo "$d $code $ms - - - -"; shown[$d]=1
  done < <(ts_sites)
}
collect_apps() { # "PROJECT RUNNING TOTAL CPU MEMBYTES STATUS"
  docker stats --no-stream --format '{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' 2>/dev/null >"$LIVE_DIR/stats.tmp"
  docker ps -a --format '{{.Names}}\t{{.Label "com.docker.compose.project"}}\t{{.State}}\t{{.Status}}' 2>/dev/null |
    awk -F'\t' 'function bytes(s,  v) { v = s + 0; if (s ~ /GiB/) v *= 1073741824; else if (s ~ /MiB/) v *= 1048576; else if (s ~ /KiB/) v *= 1024; return v }
      FILENAME != "-" { split($3, m, " / "); cpu[$1] = $2 + 0; mem[$1] = bytes(m[1]); next }
      { p = $2 == "" ? "(" $1 ")" : $2; t[p]++; if ($3 == "running") { r[p]++; if (up[p] == "") up[p] = $4 } c[p] += cpu[$1]; b[p] += mem[$1] }
      END { for (p in t) { u = up[p]; gsub(/ /, "_", u); printf "%s %d %d %.1f %.0f %s\n", p, r[p], t[p], c[p], b[p], u == "" ? "-" : u } }' "$LIVE_DIR/stats.tmp" - | sort
}
live_collector() {
  local n=0
  while [[ -d $LIVE_DIR ]]; do
    port_table >"$LIVE_DIR/ports.tmp" && mv -f "$LIVE_DIR/ports.tmp" "$LIVE_DIR/ports"
    if have docker; then collect_apps >"$LIVE_DIR/apps.tmp" && mv -f "$LIVE_DIR/apps.tmp" "$LIVE_DIR/apps"; fi
    if { have nginx || [[ -s $CF_ROUTES || -n $(docker_sites) || -n $(ts_sites) ]]; } && (( n % 3 == 0 )); then collect_sites >"$LIVE_DIR/sites.tmp" && mv -f "$LIVE_DIR/sites.tmp" "$LIVE_DIR/sites"; fi
    n=$((n+1)); sleep 4
  done 2>/dev/null
}
live_stop() {
  [[ -n $LIVE_PID ]] && kill "$LIVE_PID" 2>/dev/null; LIVE_PID=""
  [[ $LIVE_DIR == /tmp/srvmgr-live.* ]] && rm -rf "${LIVE_DIR:?}"
  LIVE_DIR=""; printf '\e[?7h\e[?25h\e[?1049l'
}
cpu_percent() { # sets CPU_PCT
  local _ a b c d e f g h total idle lt li
  read -r _ a b c d e f g h _ </proc/stat; total=$((a+b+c+d+e+f+g+h)); idle=$((d+e))
  read -r lt li <<<"${CPU_LAST:-0 0}"; CPU_LAST="$total $idle"
  CPU_PCT=$(( total > lt ? 100 * ((total - lt) - (idle - li)) / (total - lt) : 0 ))
}
net_rate() { # sets NET_RX NET_TX in bytes per second
  local rx tx now dt lr lt
  read -r rx tx < <(awk -F'[: ]+' 'NR > 2 { sub(/^ +/, ""); if ($1 !~ /^(lo|docker|br-|veth|virbr|tun|tap|wg)/) { r += $2; t += $10 } } END { printf "%.0f %.0f\n", r, t }' /proc/net/dev)
  now=${EPOCHREALTIME/./}; now=$(( now / 1000 )); read -r lr lt <<<"${NET_LAST:-$rx $tx}"
  dt=$(( now - NET_TIME )); (( dt > 0 )) || dt=1
  NET_RX=$(( (rx - lr) * 1000 / dt )); NET_TX=$(( (tx - lt) * 1000 / dt )); NET_LAST="$rx $tx"; NET_TIME=$now
}
paint() { # value warn crit text
  local c=$C_G; (( $1 >= $2 )) && c=$C_Y; (( $1 >= $3 )) && c=$C_R; printf '%s%s%s' "$c" "$4" "$C_0"
}
bar() { local n=$(( $1 / 5 )) s; (( n > 20 )) && n=20; printf -v s '%*s' "$n" ''; s=${s// /#}; printf '[%-20s]' "$s"; }
live_resources() {
  local mt ma st sf mp sp
  cpu_percent; net_rate
  read -r mt ma st sf < <(awk '/^MemTotal/ {a=$2} /^MemAvailable/ {b=$2} /^SwapTotal/ {c=$2} /^SwapFree/ {d=$2} END {print a, b, c, d}' /proc/meminfo)
  mp=$(( 100 * (mt - ma) / mt )); sp=$(( st ? 100 * (st - sf) / st : 0 ))
  printf 'CPU   %s %3d%%   load %s   %d cores   up %s\n' "$(paint "$CPU_PCT" 70 90 "$(bar "$CPU_PCT")")" "$CPU_PCT" "$(cut -d' ' -f1-3 /proc/loadavg)" "$(nproc)" "$(uptime -p | sed 's/^up //')"
  printf 'RAM   %s %3d%%   %s / %s\n' "$(paint "$mp" 75 90 "$(bar "$mp")")" "$mp" "$(human $(( (mt - ma) * 1024 )))" "$(human $(( mt * 1024 )))"
  if (( st )); then printf 'SWAP  %s %3d%%   %s / %s\n' "$(paint "$sp" 40 80 "$(bar "$sp")")" "$sp" "$(human $(( (st - sf) * 1024 )))" "$(human $(( st * 1024 )))"; else echo "SWAP  none"; fi
  df --output=pcent,used,size,target -B1 -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs 2>/dev/null | tail -n +2 | while read -r p u s t; do
    [[ $t == /boot* ]] && continue; p=${p%\%}
    printf 'DISK  %s %3d%%   %s / %s  %s\n' "$(paint "$p" 80 90 "$(bar "$p")")" "$p" "$(human "$u")" "$(human "$s")" "$t"
  done
  printf 'NET   down %s/s   up %s/s\n' "$(human "$NET_RX")" "$(human "$NET_TX")"
}
live_top() {
  echo "${C_H}Processes using the most CPU${C_0}"
  top -b -n 2 -d 0.4 -o %CPU -w 120 2>/dev/null | awk '/^top -/ { n++ } n == 2 && /^ *PID/ { on = 1 } on' | head -n "$(( $1 + 1 ))" | awk '{ printf "%-8s %-14s %6s %6s  %s\n", $1, $2, $9, $10, $12 }'
  echo; echo "${C_H}Processes using the most memory${C_0}"
  ps -eo pid,user:14,rss,comm --sort=-rss --no-headers | head -n "$1" | while read -r p u m c; do printf '%-8s %-14s %13s  %s\n' "$p" "$u" "$(human $(( m * 1024 )))" "$c"; done
}
live_ports() { # max-lines
  printf '%s%-7s %-6s %-34s %s%s\n' "$C_H" PORT PROTO SERVICE EXPOSED "$C_0"
  [[ -f $LIVE_DIR/ports ]] || { echo "checking..."; return; }
  awk '!s[$1 $3 $4 $5]++' "$LIVE_DIR/ports" | head -n "$1" | while read -r p _ n s e; do
    case $e in public) e="${C_Y}public${C_0}" ;; local) e="this server only" ;; docker) e="containers only" ;; tailnet) e="Tailscale only" ;; firewalled) e="blocked by firewall" ;; esac
    printf '%-7s %-6s %-34s %s\n' "$n" "$p" "${s:0:34}" "$e"
  done
}
live_apps() { # max-lines
  local p r t c m u col
  printf '%s%-26s %-12s %7s %8s  %s%s\n' "$C_H" APP STATUS CPU RAM UPTIME "$C_0"
  [[ -f $LIVE_DIR/apps ]] || { have docker && echo "checking..." || echo "Docker is not installed"; return; }
  [[ -s $LIVE_DIR/apps ]] || echo "No apps yet"
  head -n "$1" "$LIVE_DIR/apps" | while read -r p r t c m u; do
    if (( r == t )); then col="${C_G}running $r/$t"; elif (( r == 0 )); then col="${C_R}stopped"; else col="${C_Y}partial $r/$t"; fi
    printf '%-26s %-21s %6s%% %8s  %s\n' "${p:0:26}" "$col$C_0" "$c" "$(human "$m")" "${u//_/ }"
  done
}
live_sites() { # max-lines
  local d h m s n f e col
  printf '%s%-32s %-5s %8s %6s %8s %6s %6s%s\n' "$C_H" WEBSITE HTTP TIME SSL REQ/MIN 4XX 5XX "$C_0"
  have nginx || [[ -s $CF_ROUTES ]] || { echo "Nginx is not installed"; return; }
  [[ -f $LIVE_DIR/sites ]] || { echo "checking..."; return; }
  [[ -s $LIVE_DIR/sites ]] || echo "No sites yet"
  head -n "$1" "$LIVE_DIR/sites" | while read -r d h m s n f e; do
    case $h in 2*|3*|401) col=$C_G ;; off) col=$C_D ;; 4*) col=$C_Y ;; *) col=$C_R ;; esac
    [[ $s != - ]] && s="${s}d"
    printf '%-32s %s%-5s%s %8s %6s %8s %6s %6s\n' "${d:0:32}" "$col" "$h" "$C_0" "$m" "$s" "$n" "$f" "$e"
  done
}
nginx_connections() {
  curl -s -m 2 "http://127.0.0.1:$STATUS_PORT/nginx_status" 2>/dev/null | awk '/^Active/ { a = $3 } /^Reading/ { printf "Connections: %d open, %d being answered, %d idle\n", a, ($4 > 0 ? $4 - 1 : 0), $6 }'
}
live_requests() { # count ; newest first. Deploy users do not see visitor addresses.
  local f files=()
  for f in $(list_sites); do [[ -f /var/log/nginx/$f.access.log ]] && files+=("/var/log/nginx/$f.access.log"); done
  (( ${#files[@]} )) || { echo "No requests yet"; return; }
  tail -q -n 5000 "${files[@]}" | awk -F'\t' -v since=$(( EPOCHSECONDS - 300 )) '$1 >= since { c[$7]++ } END { for (u in c) print c[u] "\t" u }' | sort -rn | head -n 5 >"$LIVE_DIR/urls"
  echo "${C_H}Most requested paths (5 minutes)${C_0}"; awk -F'\t' '{ printf "%7d  %s\n", $1, substr($2, 1, 70) }' "$LIVE_DIR/urls"
  if [[ $ROLE == admin ]]; then
    echo; echo "${C_H}Busiest visitors (5 minutes)${C_0}"
    tail -q -n 5000 "${files[@]}" | awk -F'\t' -v since=$(( EPOCHSECONDS - 300 )) '$1 >= since { c[$3]++ } END { for (u in c) printf "%7d  %s\n", c[u], u }' | sort -rn | head -n 3
  fi
  echo; echo "${C_H}Latest requests${C_0}"
  for f in "${files[@]}"; do tail -n "$1" "$f" | awk -v s="$(basename "$f" .access.log)" '{ print $0 "\t" s }'; done | sort -rn | head -n "$1" |
    awk -F'\t' -v ip="$([[ $ROLE == admin ]] && echo 1)" '{ printf "%s  %3s %7.0fms  %-6s %-24s %-40s %s\n", substr($2, 12, 8), $4, $5 * 1000, substr($6, 1, 6), substr($NF, 1, 24), substr($7, 1, 40), ip ? $3 : "" }'
}
live_deploy() {
  local u a seen=0
  live_apps 15; echo
  echo "${C_H}Managed apps in $APPS_DIR${C_0}"
  for a in $(list_apps); do printf '  %s\n' "$a"; done
  echo; echo "${C_H}Processes of deploy users${C_0}"
  for u in $(getent group "$DEPLOY_GROUP" | cut -d: -f4 | tr ',' ' '); do
    seen=1; ps -u "$u" -o pid=,user:12=,%cpu=,%mem=,etime=,comm= | head -n 15 | grep . || echo "  $u: none"
  done
  (( seen )) || echo "  No deploy user yet"
}
live_frame() { # view rows
  local keys=" [o] Overview  [r] Resources  [p] Ports  [d] Deploy services  [w] Websites  [q] Quit"
  [[ $ROLE == admin ]] && keys+=$'\n'" [b] btop: all processes  [n] nethogs: network per program  [i] iotop: disk per program"
  printf '%s%s - Live Status - %s%s\n%s\n\n' "$C_H" "$(hostname)" "$(ui_now)" "$C_0" "$C_D$keys$C_0"
  case $1 in
    o) local n=$(( ($2 - 18) / 3 )); (( n < 3 )) && n=3
       live_resources; echo; live_sites "$n"; nginx_connections; echo; live_apps "$n"; echo; live_ports "$n" ;;
    r) live_resources; echo; live_top $(( ($2 - 16) / 2 > 3 ? ($2 - 16) / 2 : 3 )) ;;
    p) live_ports $(( $2 - 6 )) ;;
    d) live_deploy ;;
    w) live_sites 12; nginx_connections; echo; live_requests $(( $2 > 40 ? $2 - 28 : 10 )) ;;
  esac
}
live_status() {
  local view=o key size rows out
  [[ -t 0 && -t 1 ]] || { err "Live status needs a terminal"; return 1; }
  LIVE_DIR=$(mktemp -d /tmp/srvmgr-live.XXXXXX) || return 1
  trap live_stop EXIT; trap 'exit 129' HUP TERM
  live_collector </dev/null >/dev/null 2>&1 &
  LIVE_PID=$!; disown
  cpu_percent; net_rate; sleep 0.4     # a first sample, so the first frame is not distorted
  printf '\e[?1049h\e[?25l\e[?7l\e[2J'
  while :; do
    size=$(stty size); rows=${size% *}; (( rows > 0 )) || rows=24
    out=$(live_frame "$view" "$rows" | head -n $(( rows - 1 )))
    # Subshell counters do not survive, so refresh them here
    cpu_percent; net_rate
    printf '\e[H%s\e[K\n\e[J' "${out//$'\n'/$'\e[K\n'}"
    key=""; IFS= read -rsn1 -t 2 key; local rc=$?
    case ${key,,} in
      o|r|p|d|w) view=${key,,}; printf '\e[2J' ;;
      b|n|i) [[ $ROLE == admin ]] && case ${key,,} in b) live_tool btop ;; n) live_tool nethogs ;; i) live_tool iotop ;; esac ;;   # deploy users must not get root tools
      q|$'\e') break ;;
    esac
    (( rc == 1 )) && break      # terminal closed
  done
  trap - EXIT HUP TERM; live_stop
}
