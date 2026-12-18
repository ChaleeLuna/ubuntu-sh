# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Ports: what is in use, what is open, and who uses a given port
# (port_table, docker_ports and exposure are in security.sh)
# ---------------------------------------------------------------------------
exposure_text() {
  case $1 in
    public) echo "OPEN to the internet" ;; local) echo "this server only" ;; docker) echo "containers only" ;;
    tailnet) echo "Tailscale only" ;; firewalled) echo "blocked by firewall" ;; *) echo "$1" ;;
  esac
}
exposure_level() { case $1 in public) echo 5 ;; firewalled) echo 4 ;; tailnet) echo 3 ;; docker) echo 2 ;; *) echo 1 ;; esac; }
# One line per port; if a port listens on several addresses, the most open one counts.
port_summary() { # [only: an exposure] -> "PORT PROTO SERVICE EXPOSURE"
  local p port svc e
  port_table | while read -r p _ port svc e; do echo "$port $p $(exposure_level "$e") $svc $e"; done |
    sort -k1,1n -k2,2 -k3,3rn | awk '!s[$1 $2]++ { print $1, $2, $4, $5 }' | awk -v o="${1:-}" 'o == "" || $4 == o'
}
port_rows() { # summary on stdin
  local port p svc e
  printf '%-7s %-6s %-40s %s\n' PORT PROTO "USED BY" "REACHABLE FROM"
  while read -r port p svc e; do printf '%-7s %-6s %-40s %s\n' "$port" "$p" "${svc:0:40}" "$(exposure_text "$e")"; done
}
ports_open_report() {
  local l port p svc
  l=$(port_summary public)
  echo "Firewall (UFW): $(ufw_active && echo active || echo "NOT ACTIVE, every port that listens on all addresses is open")"; echo
  if [[ -n $l ]]; then port_rows <<<"$l"; else echo "No port is open to the internet."; fi
  while read -r port p svc _; do
    [[ $svc == *"(docker)" ]] && echo && echo "! $port is published by ${svc%(docker)} and bypasses UFW. Bind it to 127.0.0.1 in its compose file."
  done <<<"$l"
  if [[ -s $CF_ROUTES ]]; then echo; echo "Also public, through Cloudflare Tunnel without an open port:"; cf_routes | awk -F'\t' '{ print "  https://" $1 "  ->  " $2 }'; fi
  echo; echo "A firewall of your hosting provider or router is not visible from here and can block more."
}
# Compares the firewall rules with what really listens.
ports_rules_report() {
  local rule from p proto use svc e table
  ufw_active || { echo "The firewall (UFW) is not active, so its rules have no effect."; return; }
  table=$(port_table)
  printf '%-18s %-24s %s\n' "ALLOWED PORT" FROM "IN USE BY"
  while IFS=$'\t' read -r rule from; do
    use=""
    while read -r proto _ p svc e; do
      [[ $e != local && " $use " != *" $svc "* ]] && ufw_allows "${rule%% *}" "$p" "$proto" && use+="${use:+ }$svc"
    done <<<"$table"
    use=${use:-NOTHING - close it if you do not need it}
    printf '%-18s %-24s %s\n' "$rule" "$from" "$use"
  done < <(ufw_rules)
  echo; echo "To close a port, choose 'Delete a rule' in this menu."
}
next_free_port() { # start
  local p=$1; while (( p < 65535 )) && { port_in_use "$p" || [[ -n $(port_reserved "$p") ]]; }; do p=$((p+1)); done; echo "$p"
}
port_reserved() { # port -> stopped containers that take it when they start
  have docker || return 0
  local id; for id in $(docker ps -aq --filter status=exited --filter status=created 2>/dev/null); do
    docker inspect -f '{{$n := .Name}}{{range .HostConfig.PortBindings}}{{range .}}{{println .HostPort $n}}{{end}}{{end}}' "$id"
  done | awk -v p="$1" '$1 == p { sub("^/", "", $2); print $2 }'
}
port_detail() { # port
  local p=$1 l proto addr proc pid unit v seen=" "
  l=$(ss -Hltunp "sport = :$p")
  if [[ -z $l ]]; then
    echo "Port $p is FREE. Nothing is listening on it."
    v=$(port_reserved "$p" | paste -sd' '); [[ -n $v ]] && echo && echo "But it is reserved by a stopped container: $v"
  else
    echo "Port $p is IN USE."; echo
    while read -r proto _ _ _ addr _ proc; do echo "  $proto  $addr"; done <<<"$l"
    for pid in $(grep -oE 'pid=[0-9]+' <<<"$l" | cut -d= -f2 | sort -un); do
      unit=$(ps -o unit= -p "$pid" | xargs); v=$(ps -o comm= -p "$pid")/$unit
      [[ $seen == *" $v "* ]] && continue      # workers of the same program
      seen+="$v "; echo
      echo "Process:     $(ps -o comm= -p "$pid") (pid $pid, user $(ps -o user:32= -p "$pid" | xargs), running for $(ps -o etime= -p "$pid" | xargs))"
      [[ $unit == *.service || $unit == *.socket ]] && echo "Service:     $unit"
    done
    v=$(docker_ports | awk -v p="$p" '$2 == p && !s[$4]++ { print $4 }' | paste -sd' '); [[ -n $v ]] && echo "Container:   $v"
  fi
  echo
  v=$(port_summary | awk -v p="$p" '$1 == p { print $4 }' | while read -r l; do exposure_text "$l"; done | sort -u | paste -sd',')
  [[ -n $v ]] && echo "Reachable:   $v"
  if ufw_active; then
    l=$(ufw_rules | while IFS=$'\t' read -r unit v; do if ufw_allows "${unit%% *}" "$p" tcp || ufw_allows "${unit%% *}" "$p" udp; then echo "$v"; fi; done | sort -u | paste -sd' ')
    case " $l " in "  ") echo "Firewall:    blocked" ;; *" Anywhere "*) echo "Firewall:    allowed for everybody" ;; *) echo "Firewall:    allowed only from $l" ;; esac
    if docker_ports | awk -v p="$p" '$2 == p && $1 !~ /^127|^\[::1/' | match .; then echo "             Docker publishes this port and bypasses the firewall"; fi
  else echo "Firewall:    not active"; fi
  v=$(sites_for_port "$p" | paste -sd' '); [[ -n $v ]] && echo "Nginx site:  $v"
  if have tailscale && ts_is_shared "$p"; then echo "Tailscale:   $(ts_url "$p")"; fi
  v=$(cf_hosts_for_port "$p" | paste -sd' '); [[ -n $v ]] && echo "Cloudflare:  $v"
  port_in_use "$p" && echo && echo "Next free port: $(next_free_port $((p+1)))"
  return 0
}
# What has to be stopped to free a port, one "KIND NAME" per line. Killing only the
# process of a container or service would not help: it comes straight back.
port_targets() { # port proto
  local pid comm unit id n
  for pid in $(ss -Hlnp "--$2" "sport = :$1" | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -un); do
    comm=$(ps -o comm= -p "$pid") || continue; unit=$(ps -o unit= -p "$pid" | xargs)
    case $comm in
      docker-proxy) docker_ports | awk -v p="$1" -v t="$2" '$2 == p && $3 == t { print "container " $4 }'; continue ;;
      sshd*|systemd*|dockerd|containerd|tailscaled) echo "protected $comm"; continue ;;
    esac
    if [[ $unit =~ ^docker-([0-9a-f]{64})\.scope$ ]]; then      # container with network_mode: host
      id=${BASH_REMATCH[1]}; n=$(docker inspect -f '{{.Name}}' "$id" 2>/dev/null); echo "container ${n#/}"; continue
    fi
    case $unit in
      user@*|cron.service|atd.service|ssh.service|docker.service|containerd.service|init.scope) echo "process $pid $comm" ;;   # started from there, but not that service
      *.service) echo "service $unit" ;;
      *) echo "process $pid $comm" ;;
    esac
  done | sort -u
}
stop_process() { # pid ; asks politely first
  local i; kill "$1" 2>/dev/null || return 0
  for i in {1..10}; do kill -0 "$1" 2>/dev/null || return 0; sleep 0.5; done
  warn "It did not stop by itself, so it is killed"; kill -KILL "$1" 2>/dev/null; sleep 0.5
}
do_kill_port() { # port proto stop|disable targets
  local kind n rest s
  # The answer to the question may have come late
  [[ $(port_targets "$1" "$2") == "$4" ]] || { err "Something else uses port $1 now. Nothing was stopped; please look again."; return 1; }
  while read -r kind n rest; do
    info "Stopping $kind $n $rest"
    case $kind in
      container) docker stop "$n" >/dev/null || return 1 ;;
      service)
        # A socket would start the service again at the next connection
        for s in $(systemctl show -p TriggeredBy --value "$n"); do [[ $s == *.socket ]] && n+=" $s"; done
        # shellcheck disable=SC2086
        if [[ $3 == disable ]]; then systemctl disable --now $n || return 1; else systemctl stop $n || return 1; fi ;;
      process) stop_process "$n" ;;
      *) return 1 ;;
    esac
    log "Killed port $1/$2: $kind $n $rest"
  done <<<"$4"
  sleep 2
  s=$(port_targets "$1" "$2" | paste -sd',')
  [[ -z $s ]] || { err "Port $1 is in use again by: $s. Another program restarts it."; return 1; }
  info "Port $1/$2 is free"
}
wizard_kill_port() {
  local v p proto t x m=stop
  v=$(port_summary | awk '{ print $1 "/" $2 "\t" $3 }' | ui_pick "Kill a port" "Which port should be freed?") || return
  p=${v%/*} proto=${v#*/}; t=$(port_targets "$p" "$proto")
  [[ -n $t ]] || { ui_msg "Port $p" "The program behind this port cannot be found. It may have stopped already."; return; }
  if match '^protected' <<<"$t"; then
    ui_msg "Refused" "Port $v belongs to $(sed -n 's/^protected //p' <<<"$t" | paste -sd' '), which this server needs. Stopping it could lock you out or stop all containers."; return
  fi
  x=$(sed 's/^/  /; s/^  process \([0-9]*\) \(.*\)/  program \2 (pid \1)/' <<<"$t")
  if match '^service' <<<"$t"; then
    m=$(ui_menu "Kill port $v" "Used by:\n$x" stop "Stop it now; it starts again after a reboot" disable "Stop it and keep it off after a reboot") || return
  fi
  ui_yesno "Kill port $v" "This stops:\n\n$x\n\nEverything that depends on it stops working. Continue?" && run_screen "Free port $v" do_kill_port "$p" "$proto" "$m" "$t"
}
menu_ports() {
  local c p
  while c=$(ui_menu "Port Management" "$(port_summary | wc -l) in use, $(port_summary public | wc -l) open to the internet" \
      used "All ports in use" open "Ports open to the internet" check "Check one port: free, or used by what?" \
      kill "Kill a port: stop what uses it"); do
    case $c in
      used) port_summary | port_rows | ui_text "Ports in use" ;;
      open) ports_open_report | ui_text "Ports open to the internet" ;;
      kill) wizard_kill_port ;;
      check) p=$(ui_input "Check a port" "Port number:") || continue
        if valid_port "$p"; then port_detail "$p" | ui_text "Port $p"; else ui_msg "Invalid" "Enter a number from 1 to 65535."; fi ;;
    esac
  done
}
