# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Uninstall: apps, monitoring tools, PostgreSQL, other Compose projects, packages
# ---------------------------------------------------------------------------
un_project() { case $1 in tool) printf 'sm-%s' "$2" ;; postgres) printf '%s' "$PG_BOX" ;; *) printf '%s' "$2" ;; esac; }  # kind name
un_dir()     { case $1 in app) printf '%s/%s' "$APPS_DIR" "$2" ;; tool) printf '%s/%s' "$TOOLS_DIR" "$2" ;; postgres) printf '%s' "$PG_DIR" ;; esac; }
project_volumes() { docker volume ls -q --filter "label=com.docker.compose.project=$1"; }
project_ports() { # also of stopped containers
  local id; for id in $(docker ps -aq --filter "label=com.docker.compose.project=$1"); do
    docker inspect -f '{{range .HostConfig.PortBindings}}{{range .}}{{println .HostPort}}{{end}}{{end}}' "$id"
  done | grep -E '^[0-9]+$' | sort -un
}
do_uninstall() { # kind name keep|purge
  local kind=$1 n=$2 mode=$3 p d keep port v; local -a vols imgs ports
  p=$(un_project "$kind" "$n"); d=$(un_dir "$kind" "$n")
  mapfile -t vols < <(project_volumes "$p")
  mapfile -t imgs < <(docker ps -a --filter "label=com.docker.compose.project=$p" --format '{{.Image}}' | sort -u)
  mapfile -t ports < <(project_ports "$p")
  if [[ $(project_state "$p") != "not created" ]]; then dc_name "$p" down --remove-orphans || return 1; fi
  # A share left behind would open whatever uses this port next
  for port in "${ports[@]}"; do
    if have tailscale && ts_is_shared "$port"; then do_ts_unshare "$port" && info "Port $port is no longer shared through Tailscale"; fi
  done
  for port in "${ports[@]}"; do
    for v in $(cf_hosts_for_port "$port"); do do_cf_unroute "$v" || warn "$v is still published by Cloudflare Tunnel"; done
  done
  if [[ $kind == tool && $n == adminer ]]; then pg_leave adminer || warn "The database network of Adminer could not be removed"; fi
  if [[ $kind == postgres ]]; then pg_auto_sync off; [[ $mode == purge ]] && rm -f "${PG_AUTO_CONF:?}"; fi
  if [[ $kind == app ]] && pg_app_connected "$n"; then pg_leave "$n" || warn "The database network of $n could not be removed"; fi
  if [[ $mode == purge ]]; then
    if (( ${#vols[@]} )); then docker volume rm "${vols[@]}" || { err "Some data could not be deleted"; return 1; }; fi
    for v in "${imgs[@]}"; do docker image rm "$v" >/dev/null 2>&1 && info "Deleted image $v"; done   # fails if another container uses it
    if [[ -n $d && -d $d ]]; then rm -rf "${d:?}" && info "Deleted $d"; fi
  elif [[ $kind == postgres ]]; then
    mv -f "$d/compose.yml" "$d/compose.yml.removed" && info "The data was kept. Open Database Management to bring it back."
  else
    if [[ -n $d && -d $d ]]; then
      install -d -m 700 "$BACKUP_DIR/replaced"; keep="$BACKUP_DIR/replaced/$kind-$n-$(date +%Y%m%d-%H%M%S)"
      mv "$d" "$keep" && info "Files were moved to $keep" || return 1
    fi
    (( ${#vols[@]} )) && info "Data was kept in these volumes: ${vols[*]}"
  fi
  log "Uninstalled $kind $n ($mode)"
}
wizard_uninstall() { # kind name ; true if it was uninstalled
  local kind=$1 n=$2 p d m vols size a s port text
  p=$(un_project "$kind" "$n"); d=$(un_dir "$kind" "$n")
  if [[ $kind == postgres ]]; then
    a=$(for s in $(list_apps); do if pg_app_connected "$s"; then echo "$s"; fi; done | paste -sd' ')
    [[ -z $a ]] || { ui_msg "Apps use the database" "Disconnect these apps first (Database Management > Disconnect an app), or uninstall them:\n\n$a"; return 1; }
  fi
  vols=$(project_volumes "$p" | while read -r a; do size=$(du -sh "$(docker volume inspect -f '{{.Mountpoint}}' "$a")" 2>/dev/null | cut -f1); echo "  volume $a  ${size:-}"; done)
  m=$(ui_menu "Uninstall $n" "What should happen to its data?" keep "Remove the program, keep the data" purge "Delete everything, including the data") || return 1
  # Read before the containers are gone
  s=$(for port in $(project_ports "$p"); do sites_for_port "$port"; done | sort -u | paste -sd' ')
  if [[ $m == purge ]]; then
    text="This cannot be undone. Deleted for good:\n\n  containers of $n\n${vols:+$vols\n}${d:+  folder $d\n}"
    [[ $kind == project ]] && text+="\nThe project folder with the compose file is not touched."
    [[ $kind == app ]] && text+="\nDatabases in PostgreSQL are kept. Delete those in Database Management."
    ui_type_to_confirm "$text" "$n" || return 1
  else ui_yesno "Uninstall" "Remove the containers of $n and keep its data?" || return 1; fi
  run_screen "Uninstall $n" do_uninstall "$kind" "$n" "$m" || return 1
  if [[ -n $s ]] && ui_yesno "Website" "These sites still lead to $n: $s\n\nRemove them from Nginx? Otherwise they show whatever uses the port next." yes; then
    for a in $s; do run_screen "Remove site $a" do_remove_site "$a"; done
  fi
  return 0
}
do_uninstall_package() { # nginx|tailscale|cloudflared|fail2ban|docker
  local -a pk
  case $1 in
    nginx)     pk=(nginx nginx-common nginx-core certbot python3-certbot) ;;
    tailscale) tailscale serve reset; tailscale logout; pk=(tailscale) ;;
    cloudflared) if [[ -n $(conf_get "$CF_CONF" TUNNEL) ]]; then do_cf_disconnect || return 1; fi; pk=(cloudflared) ;;
    fail2ban)  pk=(fail2ban) ;;
    docker)    pk=(docker-ce docker-ce-cli docker-ce-rootless-extras containerd.io docker-buildx-plugin docker-compose-plugin docker.io docker-compose-v2 containerd runc) ;;
    *) return 2 ;;
  esac
  mapfile -t pk < <(dpkg-query -W -f '${db:Status-Status} ${Package}\n' "${pk[@]}" 2>/dev/null | awk '$1 == "installed" { print $2 }')
  (( ${#pk[@]} )) || { err "$1 was not installed with apt, so it cannot be removed here"; return 1; }
  apt-get -o DPkg::Lock::Timeout=180 -y remove "${pk[@]}" || return 1
  if [[ $1 == tailscale ]]; then rm -f /etc/apt/sources.list.d/tailscale.list /usr/share/keyrings/tailscale-archive-keyring.gpg; fi
  if [[ $1 == cloudflared ]]; then rm -f /etc/apt/sources.list.d/cloudflared.list /usr/share/keyrings/cloudflare-main.gpg; fi
  hash -r; log "Removed package $1"
}
wizard_uninstall_package() { # name
  local t
  case $1 in
    postgresql) wizard_uninstall_pg_native; return ;;
    nginx) t="All websites of this server go offline: $(list_sites | paste -sd' ')\n\nSite settings and SSL certificates are kept and work again after a new install." ;;
    tailscale)
      ts_used_by_me && { ui_msg "Refused" "Someone is logged in over SSH through Tailscale right now, possibly you. Log in through the normal address first."; return 1; }
      t="Private apps cannot be opened any more, and this server leaves your tailnet." ;;
    cloudflared) t="These names stop working, and their DNS records and the tunnel are deleted:\n\n$(cf_routes | cut -f1 | sed 's/^/  /')" ;;
    fail2ban) t="Addresses that guess passwords are no longer blocked." ;;
    docker)
      [[ -z $(docker ps -aq 2>/dev/null) ]] || { ui_msg "Docker is in use" "Uninstall these containers first:\n\n$(docker ps -a --format '  {{.Names}}  ({{.Status}})')"; return 1; }
      t="Volumes and images in /var/lib/docker are kept." ;;
  esac
  ui_type_to_confirm "$t" "$1" && run_screen "Uninstall $1" do_uninstall_package "$1"
}
uninstall_list() { # "KIND:NAME<TAB>DESCRIPTION"
  local a n f s
  if have docker && docker info >/dev/null 2>&1; then
    for a in $(list_apps); do printf 'app:%s\tApp, %s\n' "$a" "$(project_state "$a")"; done
    for a in uptime-kuma beszel dozzle adminer; do if [[ -f $TOOLS_DIR/$a/compose.yml ]]; then printf 'tool:%s\tMonitoring tool, %s\n' "$a" "$(project_state "sm-$a")"; fi; done
    if pg_installed; then printf 'postgres:postgres\tDatabase server, %s\n' "$(project_state "$PG_BOX")"; fi
    while IFS=$'\t' read -r n f; do
      case $n in sm-uptime-kuma|sm-beszel|sm-dozzle|sm-adminer|"$PG_BOX") continue ;; esac
      app_exists "$n" && [[ $(readlink -m -- "${f%%,*}") == "$APPS_DIR/$n/"* ]] && continue
      printf 'project:%s\tCompose project, %s\n' "$n" "$(project_state "$n")"
    done < <(known_projects)
  fi
  if [[ -n $(web_leftovers) ]]; then printf 'webui:dashboard\tWeb dashboard, version %s\n' "$(web_version)"; fi
  if pg_native; then printf 'package:postgresql\tDatabase server installed with apt (not Docker)\n'; fi
  for a in nginx tailscale cloudflared fail2ban docker; do
    case $a in nginx) s="Web server" ;; tailscale) s="Private access" ;; cloudflared) s="Cloudflare Tunnel" ;; fail2ban) s="Blocks password guessing" ;; docker) s="Container engine" ;; esac
    if have "$a" || { [[ $a == fail2ban ]] && have fail2ban-client; }; then printf 'package:%s\t%s\n' "$a" "$s"; fi
  done
}
menu_uninstall() {
  local c
  while c=$(uninstall_list | ui_pick "Uninstall" "What do you want to remove? You choose next what happens to the data."); do
    case $c in package:*) wizard_uninstall_package "${c#*:}" ;; webui:*) wizard_web_uninstall ;; *) wizard_uninstall "${c%%:*}" "${c#*:}" ;; esac
  done
}
