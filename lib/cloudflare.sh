# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Cloudflare Tunnel: public websites without open ports
#
# With one API token this creates the tunnel, its DNS records and the service.
# cloudflared connects outwards, so ports 80 and 443 and a fixed address are not
# needed. The routes are stored at Cloudflare and also show up in its dashboard;
# CF_ROUTES is only a local copy for status screens.
#
# A route leads either to a port of this server, or to a managed Nginx site that
# then listens on 127.0.0.1:TUNNEL_PORT only (TUNNEL=yes in its description).
# ---------------------------------------------------------------------------
readonly CF_CONF="$CONF_DIR/cloudflare.conf"       # API_TOKEN ACCOUNT TUNNEL NAME
readonly CF_ENV="$CONF_DIR/cloudflared.env"        # the key cloudflared logs in with
readonly CF_ROUTES="$CONF_DIR/cloudflare.routes"   # "HOST<TAB>SERVICE"
readonly CF_UNIT="server-manager-tunnel.service"
readonly CF_METRICS="127.0.0.1:18098"
CF_API="https://api.cloudflare.com/client/v4"

readonly DOCKER_SITES_CACHE="/run/server-manager-docker-sites"   # "HOST<TAB>SERVICE<TAB>NGINX", renewed every 5 minutes
cf_configured() { [[ -n $(conf_get "$CF_CONF" TUNNEL) ]] && have cloudflared; }
cf_online() { curl -fsS -m 3 "http://$CF_METRICS/ready" >/dev/null 2>&1; }
# The API token goes through a file descriptor, never through the process list.
cf_api() { # METHOD path ; JSON body on stdin for POST and PUT ; prints .result
  local body=() r t=${CF_NEW_TOKEN:-$(conf_get "$CF_CONF" API_TOKEN)}
  case $1 in POST|PUT) body=(--data-binary @- -H 'Content-Type: application/json') ;; esac
  r=$(curl -sS -m 30 -X "$1" "${body[@]}" -K <(printf 'header = "Authorization: Bearer %s"\n' "$t") "$CF_API/$2") || { err "Cloudflare cannot be reached"; return 1; }
  if jq -e '.success == true' <<<"$r" >/dev/null 2>&1; then jq -c '.result' <<<"$r"; return; fi
  err "Cloudflare: $(jq -r '[.errors[]? | "\(.message) (\(.code))"] | join(", ")' <<<"$r" 2>/dev/null | grep . || echo "unexpected answer")"
  return 1
}
cf_tunnel_path() { printf 'accounts/%s/cfd_tunnel/%s' "$(conf_get "$CF_CONF" ACCOUNT)" "$(conf_get "$CF_CONF" TUNNEL)"; }
cf_target() { printf '%s.cfargotunnel.com' "$(conf_get "$CF_CONF" TUNNEL)"; }
cf_zones() { # "DOMAIN ZONEID ACCOUNTID STATUS ACCOUNTNAME"
  local p r
  for (( p = 1; p <= 20; p++ )); do
    r=$(cf_api GET "zones?per_page=50&page=$p") || return 1
    jq -r '.[] | [.name, .id, .account.id, .status, .account.name] | @tsv' <<<"$r"
    (( $(jq length <<<"$r") == 50 )) || break
  done
}
cf_zone_of() { # host -> "DOMAIN ZONEID ACCOUNTID STATUS"; the longest matching domain of this account
  local z; z=$(cf_zones) || return 1
  z=$(awk -F'\t' -v h="$1" -v a="$(conf_get "$CF_CONF" ACCOUNT)" '$3 == a && (h == $1 || substr(h, length(h) - length($1)) == "." $1) && length($1) > best { best = length($1); line = $1 " " $2 " " $3 " " $4 } END { print line }' <<<"$z")
  [[ -n $z ]] && echo "$z" || { err "No domain in your Cloudflare account matches $1"; return 1; }
}
cf_dns() { # zone host -> JSON list of the records that decide where the host leads
  cf_api GET "zones/$1/dns_records?name.exact=$2&per_page=100" | jq -c '[.[] | select(.type == "A" or .type == "AAAA" or .type == "CNAME")]'
}
cf_dns_foreign() { jq -r --arg t "$(cf_target)" '.[] | select(.content != $t) | "\(.type) \(.content)"'; }   # records on stdin
cf_config() { cf_api GET "$(cf_tunnel_path)/configurations" | jq -c '.config // {}'; }
cf_save_routes() { jq -r '.ingress[]? | select(.hostname) | [.hostname, .service] | @tsv' | awk -F'\t' '!s[$1]++' >"$CF_ROUTES.tmp" && chmod 600 "$CF_ROUTES.tmp" && mv -f "$CF_ROUTES.tmp" "$CF_ROUTES"; }
cf_routes() { [[ -f $CF_ROUTES ]] && cat "$CF_ROUTES"; return 0; }
cf_hosts_for_port() { cf_routes | awk -F'\t' -v p="$1" '$2 ~ "^https?://(127\\.0\\.0\\.1|localhost):" p "/?$" { print $1 }'; }
# Websites of nginx and cloudflared containers that this tool did not set up.
# A tunnel made in the Cloudflare dashboard keeps its routes at Cloudflare; cloudflared
# prints them when it gets them ("Updated to new configuration"), so they come from its log.
docker_sites_scan() { # "HOST<TAB>SERVICE<TAB>NGINX": the tunnel route ("-" if none), "nginx" if an nginx container serves the name
  have docker && docker info >/dev/null 2>&1 || return 0
  local id img
  { while read -r id img; do
      case $img in
        *cloudflared*) docker logs "$id" </dev/null 2>&1 | grep -F 'Updated to new configuration' | tail -n 1 | sed -n 's/.* config="\(.*\)" version=.*/\1/p' |
            sed 's/\\"/"/g' | jq -r '.ingress[]? | select(.hostname) | [.hostname, .service, "-"] | @tsv' 2>/dev/null ;;
        *nginx*|*openresty*) docker exec "$id" nginx -T </dev/null 2>/dev/null | sed -n 's/^[[:space:]]*server_name[[:space:]]\+\([^;]*\);.*/\1/p' | tr ' ' '\n' |
            grep -E '^[A-Za-z0-9.-]+\.[A-Za-z0-9-]+$' | sed 's/$/\t-\tnginx/' ;;
      esac
    done < <(docker ps --format '{{.ID}} {{.Image}}' 2>/dev/null)
  } | awk -F'\t' '{ if (!($1 in svc)) { name[++k] = $1; svc[$1] = "-" } if ($3 == "nginx") ng[$1] = 1; else if (svc[$1] == "-") svc[$1] = $2 }
      END { for (i = 1; i <= k; i++) { h = name[i]; print h "\t" svc[h] "\t" (ng[h] ? "nginx" : "-") } }'
  return 0     # a container without names is not an error
}
docker_sites() {
  local f=$DOCKER_SITES_CACHE
  if [[ ! -f $f ]] || (( EPOCHSECONDS - $(stat -c %Y "$f") > 300 )); then ( umask 077; docker_sites_scan >"$f.tmp" ) && mv -f "$f.tmp" "$f"; fi
  cat "$f" 2>/dev/null; return 0
}
docker_cf_routes() { docker_sites | awk -F'\t' '$2 != "-" && $2 != "" { print $1 "\t" $2 }'; }

# "PORT<TAB>HOST" for each published name that ends at a port of this server,
# directly or through a managed Nginx site that forwards to that port
cf_port_links() {
  local h s d f
  while IFS=$'\t' read -r h s; do
    if [[ $s =~ ^https?://(127\.0\.0\.1|localhost):${TUNNEL_PORT}/?$ ]]; then
      s=""
      for d in $(list_sites); do
        f="$SITES_DIR/$d.conf"
        if [[ $(conf_get "$f" TUNNEL) == yes && $(conf_get "$f" TYPE) == proxy && " $d $(conf_get "$f" ALIASES) " == *" $h "* ]]; then s=$(conf_get "$f" TARGET); break; fi
      done
    fi
    [[ $s =~ ^https?://(127\.0\.0\.1|localhost):([0-9]+)/?$ ]] && printf '%s\t%s\n' "${BASH_REMATCH[2]}" "$h"
  done < <(cf_routes; docker_cf_routes)
  return 0
}
cf_container_links() { # "CONTAINER<TAB>URL URL..." for the running containers a published name leads to
  local m
  { m=$(cf_port_links)
    [[ -n $m ]] && docker_ports | awk -v m="$m" 'BEGIN { n = split(m, a, "\n"); for (i = 1; i <= n; i++) { split(a[i], f, "\t"); h[f[1]] = h[f[1]] " " f[2] } }
      $3 == "tcp" && ($2 in h) { n = split(h[$2], x, " "); for (i = 1; i <= n; i++) print $4 "\t" x[i] }'
    # cloudflared in Docker reaches other containers by their name or compose service name
    m=$(docker_cf_routes | awk -F'\t' 'match($2, /^https?:\/\/[A-Za-z0-9_.-]+/) { n = substr($2, RSTART, RLENGTH); sub(/^https?:\/\//, "", n); print n "\t" $1 }')
    [[ -n $m ]] && docker ps --format '{{.Names}}\t{{.Label "com.docker.compose.service"}}' 2>/dev/null | awk -F'\t' -v m="$m" '
      BEGIN { n = split(m, a, "\n"); for (i = 1; i <= n; i++) { split(a[i], f, "\t"); h[f[1]] = h[f[1]] " " f[2] } }
      { for (k = 1; k <= 2; k++) if ($k != "" && ($k in h)) { n = split(h[$k], x, " "); for (i = 1; i <= n; i++) print $1 "\t" x[i] } }'
  } | awk -F'\t' '!u[$1 SUBSEP $2]++ { if (!c[$1]++) order[++k] = $1; out[$1] = out[$1] (out[$1] == "" ? "" : " ") "https://" $2 }
      END { for (i = 1; i <= k; i++) print order[i] "\t" out[order[i]] }'
}
# Changes one host only. Rules made in the Cloudflare dashboard stay as they are.
cf_set_route() { # host [service] ; without a service the route is removed
  local c
  c=$(cf_config) && [[ -n $c ]] || return 1
  c=$(jq -c --arg h "$1" --arg s "${2:-}" '.ingress = ((if $s == "" then [] else [{hostname: $h, service: $s}] end)
      + [.ingress[]? | select(.hostname != $h)]) | if (.ingress[-1] | has("hostname") | not) and (.ingress | length) > 0 then . else .ingress += [{service: "http_status:404"}] end' <<<"$c") || return 1
  jq -c '{config: .}' <<<"$c" | cf_api PUT "$(cf_tunnel_path)/configurations" >/dev/null || return 1
  cf_save_routes <<<"$c"
}

do_install_cloudflared() {
  apt_install curl jq ca-certificates || return 1
  curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg -o /usr/share/keyrings/cloudflare-main.gpg || { err "The package key could not be downloaded"; return 1; }
  chmod 644 /usr/share/keyrings/cloudflare-main.gpg
  echo 'deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main' >/etc/apt/sources.list.d/cloudflared.list
  apt_install cloudflared
}
cf_start() {
  local i
  cat >"/etc/systemd/system/$CF_UNIT" <<EOF
[Unit]
Description=Cloudflare Tunnel (server-manager)
After=network-online.target
Wants=network-online.target
[Service]
EnvironmentFile=$CF_ENV
ExecStart=$(command -v cloudflared) --no-autoupdate --metrics $CF_METRICS tunnel run
Restart=always
RestartSec=5
DynamicUser=yes
ProtectHome=yes
PrivateDevices=yes
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload && systemctl enable "$CF_UNIT" && systemctl restart "$CF_UNIT" || return 1
  info "Waiting for the tunnel"
  for (( i = 0; i < 45; i++ )); do cf_online && { ok "The tunnel is connected"; return 0; }; sleep 1; done
  err "The tunnel does not connect. Outgoing traffic to port 7844 (TCP and UDP) must be allowed. Last messages:"
  journalctl -u "$CF_UNIT" -n 5 --no-pager -o cat; return 1
}
# Can be repeated: an existing tunnel of this server is used again.
do_cf_connect() { # api-token account-id
  local CF_NEW_TOKEN=$1 acc=$2 name r id key
  name=$(conf_get "$CF_CONF" NAME "server-manager-$(hostname)")     # keeps its name when the hostname changes
  r=$(cf_api GET "accounts/$acc/cfd_tunnel?is_deleted=false&per_page=100&name=$name") || { err "The token needs the permission Account > Cloudflare Tunnel > Edit"; return 1; }
  r=$(jq -c --arg n "$name" '[.[] | select(.name == $n)][0] // empty' <<<"$r")
  if [[ -n $r ]]; then
    id=$(jq -r .id <<<"$r")
    if [[ $id != "$(conf_get "$CF_CONF" TUNNEL)" && $(jq '.connections | length' <<<"$r") -gt 0 ]]; then
      err "Another server already uses the tunnel $name. Give this server a different hostname first (System Settings & Maintenance > Hostname, timezone > Set hostname)."; return 1
    fi
    info "Using the existing tunnel $name"
  else
    info "Creating the tunnel $name"
    id=$(jq -n --arg n "$name" '{name: $n, config_src: "cloudflare"}' | cf_api POST "accounts/$acc/cfd_tunnel" | jq -r '.id // empty')
  fi
  [[ $id =~ ^[0-9a-f-]{36}$ ]] || { err "The tunnel could not be created"; return 1; }
  key=$(cf_api GET "accounts/$acc/cfd_tunnel/$id/token" | jq -r .); [[ ${#key} -gt 20 ]] || { err "The key of the tunnel could not be read"; return 1; }
  conf_set "$CF_CONF" API_TOKEN "$1"; conf_set "$CF_CONF" ACCOUNT "$acc"; conf_set "$CF_CONF" TUNNEL "$id"; conf_set "$CF_CONF" NAME "$name"
  ( umask 077; printf 'TUNNEL_TOKEN=%s\n' "$key" >"$CF_ENV" )
  r=$(cf_config) && cf_save_routes <<<"$r"
  cf_start
}
# The old DNS records are put back if the new one is refused.
do_cf_route() { # host service
  local zone old rec id dom st
  read -r dom zone _ st < <(cf_zone_of "$1"); [[ -n $zone ]] || return 1
  [[ $st == active ]] || warn "$dom is not active at Cloudflare yet ($st). Change its nameservers at your registrar first."
  old=$(cf_dns "$zone" "$1") && [[ -n $old ]] || { err "The token needs the permission Zone > DNS > Edit"; return 1; }
  info "Route $1 -> $2"; cf_set_route "$1" "$2" || return 1
  if [[ $(jq length <<<"$old") == 1 && -z $(cf_dns_foreign <<<"$old") && $(jq -r '.[0].proxied' <<<"$old") == true ]]; then info "The DNS record is already right"
  else
    for id in $(jq -r '.[].id' <<<"$old"); do cf_api DELETE "zones/$zone/dns_records/$id" >/dev/null || return 1; done
    [[ $old == '[]' ]] || { info "Replaced DNS records: $(jq -r '[.[] | "\(.type) \(.content)"] | join(", ")' <<<"$old")"; log "Replaced DNS of $1: $(jq -r '[.[] | "\(.type) \(.content)"] | join(", ")' <<<"$old")"; }
    info "Creating the DNS record"
    if ! jq -n --arg n "$1" --arg c "$(cf_target)" '{type: "CNAME", name: $n, content: $c, proxied: true, ttl: 1, comment: "server-manager"}' | cf_api POST "zones/$zone/dns_records" >/dev/null; then
      while IFS= read -r rec; do [[ -n $rec ]] && cf_api POST "zones/$zone/dns_records" <<<"$rec" >/dev/null && info "Put back: $(jq -r '"\(.type) \(.content)"' <<<"$rec")"; done < <(jq -c '.[] | {type, name, content, proxied, ttl}' <<<"$old")
      cf_set_route "$1"; return 1
    fi
  fi
  cf_check "$1"
}
cf_check() { # host ; asks through encrypted DNS, so old answers in local caches do not matter
  local i code=""
  info "Opening https://$1"
  for (( i = 0; i < 12; i++ )); do
    code=$(curl -sS -m 8 --doh-url https://cloudflare-dns.com/dns-query -o /dev/null -w '%{http_code}' "https://$1/" 2>/dev/null)
    case $code in ""|000|530) sleep 4 ;; *) break ;; esac
  done
  case $code in
    ""|000|530) warn "Not reachable yet. A new domain can need some minutes for DNS and its certificate." ;;
    502|503|504) warn "Cloudflare reaches this server, but the app does not answer (HTTP $code)." ;;
    *) ok "https://$1 works (HTTP $code)" ;;
  esac
  return 0
}
do_cf_unroute() { # host ; removes only a DNS record that leads to this tunnel
  local zone id
  read -r _ zone _ < <(cf_zone_of "$1")
  if [[ -n $zone ]]; then
    for id in $(cf_dns "$zone" "$1" | jq -r --arg t "$(cf_target)" '.[] | select(.content == $t) | .id'); do cf_api DELETE "zones/$zone/dns_records/$id" >/dev/null || return 1; done
  fi
  cf_set_route "$1" && info "$1 is no longer published"
}
# Moves a managed Nginx site behind the tunnel. Its password, logs and upload
# limit keep working, and it no longer answers on ports 80 and 443.
do_cf_site() { # domain
  local d=$1 n f="$SITES_DIR/$1.conf"
  nginx_base_config
  update_site "$d" TUNNEL yes || return 1
  for n in "$d" $(conf_get "$f" ALIASES); do
    do_cf_route "$n" "http://127.0.0.1:$TUNNEL_PORT" || { err "$n could not be published. The site answers on ports 80 and 443 again."; update_site "$d" TUNNEL no; return 1; }
  done
  # Cloudflare provides the certificate from now on, and renewing this one would fail
  if [[ $(conf_get "$f" SSL) == yes ]]; then conf_set "$f" SSL no; certbot delete --non-interactive --cert-name "$d" || warn "The old certificate was not removed"; fi
  return 0
}
do_cf_unsite() { # domain ; the site is switched off, so it does not become reachable in another way
  local n; for n in "$1" $(conf_get "$SITES_DIR/$1.conf" ALIASES); do do_cf_unroute "$n" || return 1; done
  update_site "$1" TUNNEL no ENABLED no && info "The Nginx site is switched off. To use it without the tunnel, enable it in Website & Domain Management > Nginx & SSL."
}
do_cf_disconnect() { # deletes the DNS records, the tunnel and the service
  local h s i t; t=$(cf_tunnel_path)
  while IFS=$'\t' read -r h s; do
    if [[ -f $SITES_DIR/$h.conf && $(conf_get "$SITES_DIR/$h.conf" TUNNEL) == yes ]]; then update_site "$h" TUNNEL no ENABLED no; fi
    do_cf_unroute "$h" </dev/null || return 1
  done < <(cf_config | jq -r '.ingress[]? | select(.hostname) | [.hostname, .service] | @tsv' | sort -u)
  systemctl disable --now "$CF_UNIT"
  cf_api DELETE "$t/connections" >/dev/null
  for i in 1 2 3 4 5; do cf_api DELETE "$t" >/dev/null && break; (( i < 5 )) || return 1; sleep 3; done
  rm -f "/etc/systemd/system/${CF_UNIT:?}" "${CF_CONF:?}" "${CF_ENV:?}" "${CF_ROUTES:?}"; systemctl daemon-reload
  info "Delete the API token too: dash.cloudflare.com > My Profile > API Tokens"
}
cf_report() {
  local h s c
  echo "Tunnel:   $(conf_get "$CF_CONF" NAME)"
  if cf_online; then echo "Status:   connected ($(curl -s -m 3 "http://$CF_METRICS/ready" | jq -r .readyConnections) connections)"; else echo "Status:   NOT CONNECTED"; fi
  if c=$(cf_config 2>/dev/null) && [[ -n $c ]]; then cf_save_routes <<<"$c"; else echo "          Cloudflare did not answer; this list may be old"; fi
  echo; echo "Published:"
  [[ -s $CF_ROUTES ]] || echo "  nothing yet"
  while IFS=$'\t' read -r h s; do if [[ $s == "http://127.0.0.1:$TUNNEL_PORT" ]]; then s="Nginx site"; fi; echo "  https://$h  ->  $s"; done < <(cf_routes)
}

wizard_cf_connect() {
  local t z a
  have cloudflared && have jq || run_screen "Install cloudflared" do_install_cloudflared || return 1
  ui_msg "Cloudflare API token" "Your domain must already be at Cloudflare (a free plan is enough).\n\nCreate the token once:\n1. dash.cloudflare.com > My Profile > API Tokens > Create Token.\n2. Choose 'Create Custom Token' and add three permissions:\n     Account  -  Cloudflare Tunnel  -  Edit\n     Zone     -  DNS                -  Edit\n     Zone     -  Zone               -  Read\n3. Zone Resources: choose only the domains this server may use.\n4. Create it and copy the token for the next step.\n\nEverything else is set up for you."
  t=$(ui_password "Cloudflare API token" "Paste the token$([[ -n $(conf_get "$CF_CONF" API_TOKEN) ]] && echo ' (leave empty to keep the saved one)'):") || return 1
  t=${t//[[:space:]]/}; t=${t:-$(conf_get "$CF_CONF" API_TOKEN)}
  [[ $t =~ ^[A-Za-z0-9_-]{30,}$ ]] || { ui_msg "Invalid" "That is not an API token."; return 1; }
  z=$(CF_NEW_TOKEN=$t cf_zones 2>&1) || { ui_msg "Not accepted" "$z\n\nCheck the token and its three permissions."; return 1; }
  [[ -n $z ]] || { ui_msg "No domain" "The token works, but shows no domain. Add a domain at dash.cloudflare.com, or allow the token to use it."; return 1; }
  a=$(awk -F'\t' '!s[$3]++ { print $3 "\t" $5 }' <<<"$z")
  if (( $(wc -l <<<"$a") > 1 )); then a=$(ui_pick "Cloudflare account" "Which account should own the tunnel?" <<<"$a") || return 1; fi
  if [[ -n $(conf_get "$CF_CONF" ACCOUNT) && $(conf_get "$CF_CONF" ACCOUNT) != "${a%%$'\t'*}" ]]; then ui_msg "Other account" "This server is connected to a different Cloudflare account. Use 'Disconnect and delete the tunnel' first."; return 1; fi
  run_screen "Connect Cloudflare Tunnel" do_cf_connect "$t" "${a%%$'\t'*}"
}
need_cloudflare() { cf_configured || wizard_cf_connect; }
cf_confirm_dns() { # host ; shows what would be replaced
  local z l c
  z=$(cf_zone_of "$1" 2>&1) || { ui_msg "Domain" "$z"; return 1; }
  l=$(cf_dns "$(cut -d' ' -f2 <<<"$z")" "$1" | cf_dns_foreign | sed 's/^/  /')
  c=${1%."${z%% *}"}
  if [[ $c != "$1" && $c == *.* ]]; then ui_yesno "Certificate" "The free certificate of Cloudflare covers names like app.${z%% *}, but not $1. Browsers will show an error unless you buy an Advanced Certificate.\n\nContinue?" || return 1; fi
  [[ -z $l ]] || ui_yesno "Replace DNS" "$1 already leads somewhere else:\n\n$l\n\nReplace this, so that it leads to this server through the tunnel?"
}
wizard_cf_add() { # [port]
  local p=${1:-} d h n s
  need_cloudflare || return 1
  if [[ -z $p ]]; then
    p=$({ for d in $(list_sites); do if [[ $(conf_get "$SITES_DIR/$d.conf" TUNNEL) != yes ]]; then printf 'site:%s\tNginx site, moves behind the tunnel\n' "$d"; fi; done
      docker_ports | awk '$3 == "tcp" && !s[$2]++ { print $2 "\tcontainer " $4 }'; printf 'other\tEnter a port of this server\n'; } | ui_pick "Publish" "What should be reachable through Cloudflare?") || return 1
    [[ $p == other ]] && { p=$(ui_input "Port" "Port on 127.0.0.1:") || return 1; }
  fi
  if [[ $p == site:* ]]; then
    d=${p#site:}
    for n in "$d" $(conf_get "$SITES_DIR/$d.conf" ALIASES); do cf_confirm_dns "$n" || return 1; done
    ui_yesno "Publish $d" "$d will be reachable only through Cloudflare, no longer directly on ports 80 and 443.\nIts password and logs keep working. Continue?" yes && run_screen "Publish $d" do_cf_site "$d"
    return
  fi
  valid_port "$p" && port_in_use "$p" || { ui_msg "Invalid" "Nothing is listening on port $p."; return 1; }
  case $p in
    "$(tool_port dozzle)") ui_msg "No login" "Dozzle has no login, so everyone could read your logs.\n\nUse Tailscale instead, or publish it with a password: add an Nginx site for it, then choose that site here."; return 1 ;;
    5432|"$(pg_port)"|"${TUNNEL_PORT}"|"${STATUS_PORT}"|"${CF_METRICS#*:}") ui_msg "Refused" "Port $p must not be public."; return 1 ;;
    "$(tool_port uptime-kuma)") ui_yesno "Login" "The first visitor of Uptime Kuma creates the administrator account. Have you created it already?" || return 1 ;;
  esac
  s="http://127.0.0.1:$p"
  h=$(ui_input "Domain" "Public name for port $p (app.example.com):") || return 1
  h=${h,,}; valid_domain "$h" || { ui_msg "Invalid" "Invalid domain name."; return 1; }
  if [[ -f $SITES_DIR/$h.conf ]]; then ui_msg "Nginx site" "$h is an Nginx site. Choose it in the list instead, so that its settings and password stay in use."; return 1; fi
  cf_confirm_dns "$h" || return 1
  run_screen "Publish $h" do_cf_route "$h" "$s" || return 1
  ui_msg "Published" "https://$h\n\nEveryone on the internet can open it, so the app needs its own login.\nTip: turn on 'Always Use HTTPS' at Cloudflare (SSL/TLS > Edge Certificates)."
}
menu_cloudflare() {
  local c h
  need_cloudflare || return
  while cf_configured && c=$(ui_menu "Cloudflare Tunnel" "$(cf_online && echo Connected || echo "NOT CONNECTED") - $(conf_get "$CF_CONF" NAME)" \
      status "Status and published names" add "Publish an app or website" remove "Stop publishing a name" restart "Restart the tunnel" \
      logs "Show the tunnel log" connect "Change the API token or repair" update "Update cloudflared" disconnect "Disconnect and delete the tunnel"); do
    case $c in
      status) cf_report | ui_text "Cloudflare Tunnel" ;;
      add) wizard_cf_add ;;
      remove)
        h=$(cf_routes | sed "s#\thttp://127.0.0.1:$TUNNEL_PORT\$#\tNginx site#" | ui_pick "Published names" "Stop publishing which name? The app itself keeps running.") || continue
        for c in $(list_sites); do if [[ " $c $(conf_get "$SITES_DIR/$c.conf" ALIASES) " == *" $h "* && $(conf_get "$SITES_DIR/$c.conf" TUNNEL) == yes ]]; then h="site:$c"; fi; done
        if [[ $h == site:* ]]; then run_screen "Stop publishing ${h#site:}" do_cf_unsite "${h#site:}"; else run_screen "Stop publishing $h" do_cf_unroute "$h"; fi ;;
      restart) run_screen "Restart the tunnel" cf_start ;;
      logs) journalctl -u "$CF_UNIT" -n 200 --no-pager -o short | ui_text "Tunnel log" ;;
      connect) wizard_cf_connect ;;
      update) run_screen "Update cloudflared" sh -c 'apt-get update -qq; apt-get install -y --only-upgrade cloudflared' && run_screen "Restart the tunnel" cf_start ;;
      disconnect) ui_type_to_confirm "All published names stop working, and their DNS records and the tunnel are deleted:\n\n$(cf_routes | cut -f1 | sed 's/^/  /')" "disconnect" && run_screen "Disconnect Cloudflare Tunnel" do_cf_disconnect ;;
    esac
  done
}
