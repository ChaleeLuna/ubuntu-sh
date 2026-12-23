# shellcheck shell=bash
# ---------------------------------------------------------------------------
# RAM management: memory limits for apps, so that one app cannot push the
# others, or the database, out of memory.
#
# A limit is set at once with "docker update" (no restart) and written to the
# generated compose.override.yml, so it stays when the container is recreated.
# That file also carries the database network (see postgres.sh).
# ---------------------------------------------------------------------------
readonly LIMITS_DIR="$CONF_DIR/limits"          # PROJECT.conf: SERVICE=512M
readonly MEM_OVERRIDE_MARK="# Managed by server-manager: memory limits"
readonly RESTART_OVERRIDE_MARK="# Managed by server-manager: restart"
restart_fixed() { [[ -f $LIMITS_DIR/$1.restart ]]; }    # project ; "restart: unless-stopped" for services without a policy

# The projects this tool can limit: "PROJECT<TAB>DIRECTORY<TAB>KIND"
limit_projects() {
  local a t
  for a in $(list_apps); do printf '%s\t%s\tapp\n' "$a" "$APPS_DIR/$a"; done
  for t in uptime-kuma beszel dozzle adminer; do if [[ -f $TOOLS_DIR/$t/compose.yml ]]; then printf 'sm-%s\t%s\ttool\n' "$t" "$TOOLS_DIR/$t"; fi; done
  if pg_installed; then printf '%s\t%s\tpostgres\n' "$PG_BOX" "$PG_DIR"; fi
}
project_dir() { limit_projects | awk -F'\t' -v p="$1" '$1 == p { print $2 }'; }
mem_limit_of() { conf_get "$LIMITS_DIR/$1.conf" "$2"; }       # project service
to_bytes() { case $1 in *G) echo $(( ${1%G} * 1073741824 )) ;; *M) echo $(( ${1%M} * 1048576 )) ;; *) echo 0 ;; esac; }
valid_mem() { [[ $1 =~ ^[1-9][0-9]{0,5}[MG]$ ]] && (( $(to_bytes "$1") >= 33554432 )); }

# Writes the override from both sources; removes it when neither has anything.
write_override() { # directory
  local d=$1 f="$1/compose.override.yml" p main cfg pg=no rs=no net="" svc nets m o r tmp
  p=$(limit_projects | awk -F'\t' -v d="$d" '$2 == d { print $1 }')
  [[ -n $p ]] || { err "$d is not managed by this tool"; return 1; }
  for o in "$d"/{compose,docker-compose}.override.{yml,yaml}; do
    if [[ -e $o ]] && ! grep -qsF -e "$PG_OVERRIDE_MARK" -e "$MEM_OVERRIDE_MARK" -e "$RESTART_OVERRIDE_MARK" "$o"; then err "$o was written by hand. Merge it into the compose file first."; return 1; fi
  done
  if [[ $d == "$APPS_DIR/"* ]] && { [[ ${OVERRIDE_PG:-} == yes ]] || { [[ ${OVERRIDE_PG:-} != no ]] && pg_app_connected "$p"; }; }; then pg=yes; net=$(pg_net "$p"); fi
  restart_fixed "$p" && rs=yes
  main=$(compose_files "$d" base) || return 1
  cfg=$( cd "$d" && COMPOSE_FILE=$main docker compose -p "$p" config --format json ) || return 1
  if [[ $pg == no && $rs == no && ! -s $LIMITS_DIR/$p.conf ]]; then rm -f "${f:?}"; return 0; fi
  tmp=$(mktemp "$d/.override.XXXXXX") || return 1
  {
    [[ $pg == yes ]] && echo "$PG_OVERRIDE_MARK"
    [[ $rs == yes ]] && echo "$RESTART_OVERRIDE_MARK"
    echo "$MEM_OVERRIDE_MARK"; echo "services:"
    while IFS=$'\t' read -r svc r o nets; do
      m=$(mem_limit_of "$p" "$svc")
      [[ $rs == yes && $r == none ]] || r=""
      [[ -n $m || -n $r || ( $pg == yes && $o == bridge ) ]] || continue
      printf '  "%s":\n' "$svc"
      [[ -n $r ]] && printf '    restart: unless-stopped\n'
      [[ -n $m ]] && printf '    mem_limit: %s\n    memswap_limit: %s\n' "${m,,}" "$(( $(to_bytes "$m") * 2 / 1048576 ))m"   # up to the same again in swap
      if [[ $pg == yes && $o == bridge ]]; then
        # Naming a network drops the implicit default one, so list the current ones too
        printf '    networks:\n'; for o in $nets "$net"; do printf '      "%s": {}\n' "$o"; done
      fi
    done < <(jq -r --arg n "$net" '.services | to_entries[] | [.key, (if .value.restart == null and .value.deploy.restart_policy == null then "none" else "set" end), (if .value.network_mode == null then "bridge" else "other" end), ((.value.networks // {"default": null}) | keys | map(select(. != $n)) | join(" "))] | @tsv' <<<"$cfg")
    [[ $pg == yes ]] && printf 'networks:\n  %s:\n    external: true\n' "$net"
  } >"$tmp"
  [[ -f $f ]] && cp -p "$f" "$f.bak"
  chmod 640 "$tmp" && mv -f "$tmp" "$f"
  if ! ( cd "$d" && COMPOSE_FILE=$(compose_files "$d") docker compose -p "$p" config -q ); then
    if [[ -f $f.bak ]]; then mv -f "$f.bak" "$f"; else rm -f "${f:?}"; fi
    err "Compose rejected the generated settings. Nothing was changed."; return 1
  fi
  rm -f "${f:?}.bak"
}
project_up() { # project ; recreates what changed
  case $(limit_projects | awk -F'\t' -v p="$1" '$1 == p { print $3 }') in
    app) app_action start "$1" ;; tool) dc_tool "${1#sm-}" up -d && app_wait_healthy "$1" ;; postgres) pg_up ;; *) return 1 ;;
  esac
}
svc_containers() { docker ps -aq --filter "label=com.docker.compose.project=$1" --filter "label=com.docker.compose.service=$2"; }
svc_usage() { local id t=0 u; for id in $(svc_containers "$1" "$2"); do u=$(docker stats --no-stream --format '{{.MemUsage}}' "$id" 2>/dev/null | awk '{ v = $1 + 0; if ($1 ~ /GiB/) v *= 1024; else if ($1 ~ /KiB/) v /= 1024; else if ($1 ~ /^[0-9.]+B$/) v /= 1048576; printf "%d", v }'); t=$(( t + ${u:-0} )); done; echo "$t"; }   # MB
suggest_limit() { # project service -> twice the current use, at least 256M; more for PostgreSQL
  local u s; u=$(svc_usage "$1" "$2"); s=$(( (u * 2 + 63) / 64 * 64 )); (( s < 256 )) && s=256
  if [[ $1 == "$PG_BOX" ]]; then u=$(( $(pg_sql -c "select pg_size_bytes(current_setting('shared_buffers'))" 2>/dev/null || echo 134217728) / 1048576 + 512 )); (( s < u )) && s=$u; fi
  if (( s >= 2048 && s % 1024 == 0 )); then echo "$(( s / 1024 ))G"; else echo "${s}M"; fi
}
do_set_limit() { # project service size|off
  local p=$1 s=$2 m=$3 d id u; d=$(project_dir "$p")
  [[ -n $d ]] || { err "Unknown project $p"; return 1; }
  install -d -m 700 "$LIMITS_DIR"
  if [[ $m == off ]]; then
    conf_set "$LIMITS_DIR/$p.conf" "$s" ""; sed -i "/^$s=\$/d" "$LIMITS_DIR/$p.conf"
    write_override "$d" || return 1
    info "Recreating $s without a limit"; project_up "$p"; log "Memory limit of $p/$s removed"; return
  fi
  u=$(svc_usage "$p" "$s")
  (( u * 1048576 * 10 < $(to_bytes "$m") * 9 )) || { err "$s uses $u MB now, so $m is too small. It would be stopped at once."; return 1; }
  conf_set "$LIMITS_DIR/$p.conf" "$s" "$m"
  write_override "$d" || { sed -i "/^$s=/d" "$LIMITS_DIR/$p.conf"; return 1; }
  # Takes effect now, without a restart
  for id in $(svc_containers "$p" "$s"); do docker update --memory "${m,,}" --memory-swap "$(( $(to_bytes "$m") * 2 / 1048576 ))m" "$id" >/dev/null || return 1; done
  log "Memory limit of $p/$s: $m"; info "$s may now use at most $m of RAM"
}
# "PROJECT SERVICE USED_MB LIMIT_BYTES OOM" for each container of the projects of this tool
ram_rows() {
  local stats; stats=$(docker stats --no-stream --format '{{.ID}} {{.MemUsage}}' 2>/dev/null)
  docker ps -aq | xargs -r docker inspect -f '{{.Id}} {{index .Config.Labels "com.docker.compose.project"}} {{index .Config.Labels "com.docker.compose.service"}} {{.HostConfig.Memory}} {{.State.OOMKilled}} {{.Name}}' |
    awk -v s="$stats" 'BEGIN { n = split(s, l, "\n"); for (i = 1; i <= n; i++) { split(l[i], f, " "); v = f[2] + 0; if (f[2] ~ /GiB/) v *= 1024; else if (f[2] ~ /KiB/) v /= 1024; else if (f[2] ~ /^[0-9.]+B$/) v = 0; u[f[1]] = v } }
      { id = substr($1, 1, 12); p = $2 == "" ? "-" : $2; sv = $3 == "" ? substr($6, 2) : $3; printf "%s %s %d %s %s\n", p, sv, u[id], $4, $5 }'
}
ram_report() {
  local mt ma sum=0 p s u l o
  read -r mt ma < <(awk '/^MemTotal/ { a = $2 } /^MemAvailable/ { b = $2 } END { print int(a / 1024), int(b / 1024) }' /proc/meminfo)
  echo "RAM: $(( mt - ma )) MB used of $mt MB, $ma MB available.  Swap: $(awk '/^SwapTotal/ { t = $2 } /^SwapFree/ { f = $2 } END { printf "%d MB used of %d MB", (t - f) / 1024, t / 1024 }' /proc/meminfo)"
  echo
  printf '%-22s %-16s %8s %10s  %s\n' PROJECT SERVICE USED LIMIT NOTE
  while read -r p s u l o; do
    (( l > 0 )) && sum=$(( sum + l / 1048576 ))
    printf '%-22s %-16s %6s MB %10s  %s\n' "${p:0:22}" "${s:0:16}" "$u" "$( (( l > 0 )) && echo "$(( l / 1048576 )) MB" || echo none)" \
      "$([[ $o == true ]] && echo "was STOPPED: out of memory")$( (( l > 0 && u * 100 > l / 1048576 * 85 )) && echo " near its limit")"
  done < <(ram_rows | sort)
  echo; echo "Sum of all limits: $sum MB of $mt MB RAM$( (( sum > mt )) && echo ' - more than the RAM: limits only help if not all apps are full at the same time')"
  o=$(journalctl -k --since "-7 days" --no-pager -q 2>/dev/null | grep -ciE 'out of memory|oom-kill')
  echo "Out-of-memory events in the last 7 days: ${o:-0}"
}
pick_limit_target() { # -> "PROJECT SERVICE"
  local p
  p=$(ram_rows | while read -r p s u l _; do
      project_dir "$p" | match . || continue
      printf '%s/%s\t%5s MB used, limit %s\n' "$p" "$s" "$u" "$( (( l > 0 )) && echo "$(( l / 1048576 )) MB" || echo none)"
    done | sort -u | ui_pick "Memory limit" "Which app? Apps of this tool only: other containers are not recreated with a limit.") || return 1
  echo "${p/\// }"
}
wizard_set_limit() {
  local p s v t; t=$(pick_limit_target) || return; read -r p s <<<"$t"
  v=$(ui_input "Limit for $s" "Uses $(svc_usage "$p" "$s") MB now. Maximum RAM, for example 512M or 2G\n(suggested: $(suggest_limit "$p" "$s"), or 'off' to remove the limit):" "$(mem_limit_of "$p" "$s" | grep . || suggest_limit "$p" "$s")") || return
  v=${v^^}; [[ $v == OFF ]] && v=off
  [[ $v == off ]] || valid_mem "$v" || { ui_msg "Invalid" "Use a number with M or G, at least 32M."; return; }
  if [[ $v == off ]]; then ui_yesno "Remove limit" "$s is recreated without a limit, which takes a few seconds. Continue?" || return; fi
  run_screen "Memory limit of $s: $v" do_set_limit "$p" "$s" "$v"
}
do_limit_all() { # gives every service without a limit the suggested one
  local p s u l rc=0
  while read -r p s u l _; do
    (( l == 0 )) && project_dir "$p" | match . || continue
    do_set_limit "$p" "$s" "$(suggest_limit "$p" "$s")" || rc=1
  done < <(ram_rows | sort -u)
  return $rc
}
menu_ram() {
  local c l
  need_docker || return
  while c=$(ui_menu "RAM Management" "$(awk '/^MemTotal/ { t = $2 } /^MemAvailable/ { a = $2 } END { printf "%d MB of %d MB in use", (t - a) / 1024, t / 1024 }' /proc/meminfo)" \
      status "Memory of each app and its limit" set "Set or remove the limit of an app" all "Give every app without a limit a suggested one" \
      top "Programs using the most memory" swap "Swap memory"); do
    case $c in
      status) clear; echo "Measuring ..."; ram_report | ui_text "RAM" ;;
      set) wizard_set_limit ;;
      all)
        l=$(ram_rows | sort -u | while read -r p s u lim _; do if (( lim == 0 )) && project_dir "$p" | match .; then echo "  $s ($p): $u MB now -> $(suggest_limit "$p" "$s")"; fi; done)
        [[ -n $l ]] || { ui_msg "Limits" "Every app already has a limit."; continue; }
        ui_yesno "Suggested limits" "Twice what each app uses now, at least 256 MB. Nothing restarts:\n\n$l\n\nApply?" yes && run_screen "Set memory limits" do_limit_all ;;
      top) ps -eo rss,user:14,pid,comm --sort=-rss --no-headers | head -n 25 | awk '{ printf "%8d MB  %-14s %-8s %s\n", $1 / 1024, $2, $3, $4 }' | ui_text "Memory per program" ;;
      swap) menu_swap ;;
    esac
  done
}
