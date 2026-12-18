# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Nginx and SSL
#
# Every site is described by a small file in /etc/server-manager/sites and the
# nginx config is generated from it, so editing a site never loses SSL.
# ---------------------------------------------------------------------------
cert_days() { # domain -> days left, empty if there is no certificate
  local e; e=$(openssl x509 -enddate -noout -in "/etc/letsencrypt/live/$1/fullchain.pem" 2>/dev/null | cut -d= -f2)
  [[ -n $e ]] && echo $(( ($(date -d "$e" +%s) - EPOCHSECONDS) / 86400 ))
}
list_sites() { local f; for f in "$SITES_DIR"/*.conf; do [[ -f $f ]] && basename "$f" .conf; done; }
pick_site() {
  local d f x; for d in $(list_sites); do
    f="$SITES_DIR/$d.conf"; x=""
    [[ $(conf_get "$f" SSL) == yes ]] && x+=" [SSL]"
    [[ $(conf_get "$f" TUNNEL) == yes ]] && x+=" [Cloudflare]"
    [[ $(conf_get "$f" ENABLED yes) == no ]] && x+=" [off]"
    printf '%s\t%s -> %s%s\n' "$d" "$(conf_get "$f" TYPE)" "$(conf_get "$f" TARGET)" "$x"
  done | ui_pick "Select site" "Choose a domain"
}
nginx_base_config() {
  mkdir -p "$ACME_ROOT" "$SITES_DIR"; chmod 755 "$ACME_ROOT"
  cat >/etc/nginx/conf.d/server-manager.conf <<EOF
# Managed by server-manager
map \$http_upgrade \$sm_connection_upgrade { default upgrade; '' close; }
# Paths are logged without the query string, which may contain tokens
map \$request_uri \$sm_path { "~^(?<sm_p>[^?]*)" \$sm_p; }
map "\$remote_addr:\$http_user_agent" \$sm_loggable { "127.0.0.1:$CHECK_UA" 0; default 1; }
log_format sm '\$msec\t\$time_iso8601\t\$remote_addr\t\$status\t\$request_time\t\$request_method\t\$sm_path\t\$http_user_agent';
server {
    listen 127.0.0.1:$STATUS_PORT;
    access_log off;
    location = /nginx_status { stub_status; allow 127.0.0.1; deny all; }
    location / { return 404; }
}
EOF
}
do_install_nginx() {
  apt_install nginx certbot openssl curl || return 1
  nginx_base_config
  nginx -t || return 1
  systemctl enable --now nginx && systemctl reload nginx && ssl_auto_on
}
# certbot.timer checks twice a day and renews certificates with under 30 days left.
# The hook makes nginx load the new certificate, also for ones made by hand.
ssl_auto_on() {
  local h=/etc/letsencrypt/renewal-hooks/deploy/server-manager-nginx
  mkdir -p "$(dirname "$h")"
  printf '#!/bin/sh\n# Managed by server-manager\nnginx -t && systemctl reload nginx\n' >"$h" && chmod 755 "$h"
  systemctl enable --now certbot.timer
}
do_ssl_auto() { # turns renewal on and proves that it works
  ssl_auto_on || return 1
  systemctl list-timers certbot.timer --no-pager | head -n 2; echo
  if [[ -z $(ls /etc/letsencrypt/renewal/*.conf 2>/dev/null) ]]; then info "No certificates yet. Renewal starts by itself once there is one."; return 0; fi
  info "Trying a renewal without changing anything"; certbot renew --dry-run --no-random-sleep-on-renew
}
render_site() { # domain -> nginx config on stdout
  local f="$SITES_DIR/$1.conf" names type target ssl body v6=no h2="" listen="ssl http2" auth="" ver tunnel proto=\$scheme xff=\$proxy_add_x_forwarded_for
  names="$1 $(conf_get "$f" ALIASES)"; names=${names% }
  type=$(conf_get "$f" TYPE); target=$(conf_get "$f" TARGET); ssl=$(conf_get "$f" SSL no); body=$(conf_get "$f" MAX_BODY 20m)
  tunnel=$(conf_get "$f" TUNNEL no); [[ $tunnel == yes ]] && { ssl=no; proto=https; xff=\$remote_addr; }
  [[ -e /proc/net/if_inet6 ]] && v6=yes
  ver=$(nginx -v 2>&1 | sed 's/.*nginx\/\([0-9.]*\).*/\1/')
  if [[ $(printf '%s\n' 1.25.1 "$ver" | sort -V | head -n1) == 1.25.1 ]]; then h2="    http2 on;"$'\n'; listen="ssl"; fi
  [[ -f "$SITES_DIR/$1.htpasswd" ]] && auth="    auth_basic \"Restricted\";"$'\n'"    auth_basic_user_file /etc/nginx/sm-auth/$1;"$'\n'

  echo "# Managed by server-manager. Manual changes are overwritten."
  echo "server {"
  if [[ $tunnel == yes ]]; then
    # Only cloudflared reaches this port; it passes on the address of the visitor
    echo "    listen 127.0.0.1:$TUNNEL_PORT;"
    echo "    set_real_ip_from 127.0.0.1;"
    echo "    real_ip_header CF-Connecting-IP;"
    echo "    if (\$http_x_forwarded_proto = http) { return 301 https://\$host\$request_uri; }"
  else echo "    listen 80;"; [[ $v6 == yes ]] && echo "    listen [::]:80;"; fi
  echo "    server_name $names;"
  echo "    server_tokens off;"
  echo "    location ^~ /.well-known/acme-challenge/ { root $ACME_ROOT; auth_basic off; default_type text/plain; }"
  if [[ $ssl == yes ]]; then
    echo "    access_log off;"
    echo "    location / { return 301 https://\$host\$request_uri; }"
    echo "}"
    echo "server {"
    echo "    listen 443 $listen;"; [[ $v6 == yes ]] && echo "    listen [::]:443 $listen;"
    printf '%s' "$h2"
    echo "    server_name $names;"
    echo "    server_tokens off;"
    echo "    ssl_certificate /etc/letsencrypt/live/$1/fullchain.pem;"
    echo "    ssl_certificate_key /etc/letsencrypt/live/$1/privkey.pem;"
    echo "    ssl_protocols TLSv1.2 TLSv1.3;"
    echo "    ssl_session_cache shared:SMSSL:10m;"
    echo "    ssl_session_timeout 1d;"
    echo "    ssl_session_tickets off;"
  fi
  echo "    access_log /var/log/nginx/$1.access.log sm if=\$sm_loggable;"
  echo "    error_log /var/log/nginx/$1.error.log;"
  echo "    client_max_body_size $body;"
  printf '%s' "$auth"
  if [[ $type == proxy ]]; then
    cat <<EOF
    location / {
        proxy_pass $target;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For $xff;
        proxy_set_header X-Forwarded-Proto $proto;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$sm_connection_upgrade;
        proxy_read_timeout 300s;
EOF
    # The proxied app must not receive the nginx password
    [[ -n $auth ]] && echo "        proxy_set_header Authorization \"\";"
    echo "    }"
  else
    cat <<EOF
    root $target;
    index index.html index.htm;
    location ~ /\. { deny all; }
    location / { try_files \$uri \$uri/ =404; }
EOF
  fi
  echo "}"
}
# Writes and activates one site; puts the old config back if nginx rejects it.
apply_site() { # domain
  local d=${1:?} old="" was=no out
  local conf="/etc/nginx/sites-available/$d.conf" link="/etc/nginx/sites-enabled/$d.conf"
  [[ -f $conf ]] && { old=$(mktemp); cp -p "$conf" "$old"; }
  [[ -L $link ]] && was=yes
  if [[ -f "$SITES_DIR/$d.htpasswd" ]]; then
    install -d -o root -g www-data -m 750 /etc/nginx/sm-auth
    install -o root -g www-data -m 640 "$SITES_DIR/$d.htpasswd" "/etc/nginx/sm-auth/$d"
  fi
  render_site "$d" >"$conf"
  if [[ $(conf_get "$SITES_DIR/$d.conf" ENABLED yes) == yes ]]; then ln -sfn "$conf" "$link"; else rm -f "/etc/nginx/sites-enabled/${d:?}.conf"; fi
  if out=$(nginx -t 2>&1); then
    [[ -n $old ]] && rm -f "${old:?}"
    systemctl reload nginx || return 1
    sleep 1; return 0     # old workers keep the previous settings for a moment
  fi
  printf '%s\n' "$out" >&2
  if [[ -n $old ]]; then mv -f "$old" "$conf"; else rm -f "/etc/nginx/sites-available/${d:?}.conf"; fi
  if [[ $was == yes ]]; then ln -sfn "$conf" "$link"; else rm -f "/etc/nginx/sites-enabled/${d:?}.conf"; fi
  err "nginx rejected the configuration. The previous one is still active."
  return 1
}
# Changes settings of a site, reverting the description file when apply fails.
update_site() { # domain KEY VALUE [KEY VALUE...]
  local d=${1:?} bak; local f="$SITES_DIR/$d.conf"; shift
  bak=$(mktemp) || return 1; cp -p "$f" "$bak"
  while (( $# )); do conf_set "$f" "$1" "$2"; shift 2; done
  if apply_site "$d"; then rm -f "${bak:?}"; else mv -f "$bak" "$f"; return 1; fi
}
forget_site() { # domain ; removes only this tool's description files
  local d=${1:?}
  rm -f "${SITES_DIR:?}/${d:?}.conf" "${SITES_DIR:?}/${d:?}.htpasswd" "/etc/nginx/sm-auth/${d:?}"
}
do_add_site() { # domain aliases type target max_body
  local d=${1:?}; local f="$SITES_DIR/$d.conf"
  [[ -f $f ]] && { err "$d already exists"; return 1; }
  if [[ $3 == static && ! -d $4 ]]; then
    mkdir -p "$4" && printf '<!doctype html><title>%s</title><h1>%s is ready</h1>\n' "$d" "$d" >"$4/index.html"
  fi
  conf_set "$f" ALIASES "$2"; conf_set "$f" TYPE "$3"; conf_set "$f" TARGET "$4"
  conf_set "$f" MAX_BODY "$5"; conf_set "$f" SSL no; conf_set "$f" ENABLED yes
  apply_site "$d" || { forget_site "$d"; return 1; }
}
do_enable_ssl() { # domain email
  local f="$SITES_DIR/$1.conf" a mail=(--register-unsafely-without-email) names=(-d "$1")
  for a in $(conf_get "$f" ALIASES); do names+=(-d "$a"); done
  [[ -n $2 ]] && mail=(--email "$2" --no-eff-email)
  certbot certonly --webroot -w "$ACME_ROOT" --cert-name "$1" "${names[@]}" "${mail[@]}" \
    --non-interactive --agree-tos --keep-until-expiring --expand --deploy-hook "systemctl reload nginx" || return 1
  update_site "$1" SSL yes
}
do_remove_site() { # domain
  local d=${1:?}
  if [[ $(conf_get "$SITES_DIR/$d.conf" TUNNEL) == yes ]]; then do_cf_unsite "$d" || return 1; fi
  rm -f "/etc/nginx/sites-enabled/${d:?}.conf" "/etc/nginx/sites-available/${d:?}.conf"
  forget_site "$d"
  nginx -t && systemctl reload nginx || return 1
  if [[ -d /etc/letsencrypt/live/$d ]]; then certbot delete --non-interactive --cert-name "$d"; fi
}
set_site_password() { # domain user password
  local h; h=$(printf '%s' "$3" | openssl passwd -6 -stdin) || return 1
  ( umask 077; mkdir -p "$SITES_DIR"; printf '%s:%s\n' "$2" "$h" >"$SITES_DIR/$1.htpasswd" )
}
# Normalises "3000", "host:3000" or a URL
proxy_target() {
  local t=$1
  valid_port "$t" && t="http://127.0.0.1:$t"
  [[ $t == *://* ]] || t="http://$t"
  [[ $t =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?/?$ ]] || return 1
  printf '%s' "${t%/}"
}
wizard_target() { # type default
  local v
  if [[ $1 == proxy ]]; then
    v=$({ docker_ports | awk '$3 == "tcp" && !s[$2]++ { print $2 "\tcontainer " $4 }'; printf 'other\tEnter a port or address\n'; } |
      ui_pick "Forward to" "Which service should receive the traffic?") || return 1
    [[ $v == other ]] && { v=$(ui_input "Forward to" "Port or address (3000 or 127.0.0.1:3000):" "$2") || return 1; }
    proxy_target "$v" || { ui_msg "Invalid" "Invalid address." >/dev/tty; return 1; }
  else
    v=$(ui_input "Web root" "Directory with the website files:" "$2") || return 1
    [[ $v =~ ^/(var/www|srv|opt|home)/[A-Za-z0-9._/-]+$ && $v != *..* ]] || { ui_msg "Invalid" "Use a directory below /var/www, /srv, /opt or /home." >/dev/tty; return 1; }
    printf '%s' "$v"
  fi
}
wizard_site_password() { # domain
  local p; p=$(random_password)
  set_site_password "$1" admin "$p" || return 1
  printf 'Login for %s\n\nUser:      admin\nPassword:  %s\n\nSave it now. It will not be shown again.\n' "$1" "$p" | ui_text "Site password"
}
wizard_add_site() { # [target] [require-password]
  local d al="" a type target
  d=$(ui_input "Add domain" "Domain name (example.com):") || return
  d=${d,,}; valid_domain "$d" || { ui_msg "Invalid" "Invalid domain name."; return; }
  [[ -f "$SITES_DIR/$d.conf" ]] && { ui_msg "Exists" "$d is already set up."; return; }
  al=$(ui_input "More names" "Other names for the same site, separated by spaces.\nLeave empty if there are none:" "$([[ $d != *.*.* ]] && echo "www.$d")") || return
  al=${al,,}; for a in $al; do valid_domain "$a" || { ui_msg "Invalid" "Invalid name: $a"; return; }; done
  if [[ -n ${1:-} ]]; then type=proxy target=$1
  else
    type=$(ui_menu "Site type" "What should $d serve?" proxy "Forward to an app or container" static "Static files from a directory") || return
    target=$(wizard_target "$type" "$([[ $type == static ]] && echo "/var/www/$d" || echo 3000)") || return
  fi
  if [[ -n ${2:-} ]]; then
    ui_msg "Password required" "This tool has no login of its own, so a password will be set up for $d."; wizard_site_password "$d" || return
  elif [[ $type == proxy ]] && ui_yesno "Password" "Protect the whole site with a username and password?\n(Choose No for public websites.)"; then wizard_site_password "$d" || return; fi
  run_screen "Add $d" do_add_site "$d" "$al" "$type" "$target" 20m || return
  if ui_yesno "SSL" "Get a free SSL certificate for $d now?\nThe DNS record must already point to this server." yes; then wizard_ssl "$d"; fi
}
wizard_ssl() { # domain
  local m n r out=""
  [[ $(conf_get "$SITES_DIR/$1.conf" TUNNEL) == yes ]] && { ui_msg "SSL" "Cloudflare provides the certificate of $1."; return; }
  for n in "$1" $(conf_get "$SITES_DIR/$1.conf" ALIASES); do
    r=$(getent ahosts "$n" | awk '{ print $1 }' | sort -u | paste -sd' '); out+="$n -> ${r:-NO DNS RECORD}\n"
  done
  ui_yesno "Check DNS" "$out\nThis server: $(server_ip) (may be a private address behind NAT)\n\nEvery name must point to this server. Continue?" yes || return
  m=$(ui_input "Email" "Email for Let's Encrypt (optional):" "$(conf_get "$CONF_DIR/main.conf" ACME_EMAIL)") || return
  [[ -z $m || $m =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || { ui_msg "Invalid" "Invalid email."; return; }
  conf_set "$CONF_DIR/main.conf" ACME_EMAIL "$m"
  run_screen "SSL for $1" do_enable_ssl "$1" "$m"
}
ssl_report() {
  local d n
  printf '%-40s %s\n' DOMAIN "SSL CERTIFICATE"
  for d in $(list_sites); do
    n=$(cert_days "$d"); if [[ -n $n ]]; then n="$n days left"; elif [[ $(conf_get "$SITES_DIR/$d.conf" TUNNEL) == yes ]]; then n="by Cloudflare"; else n="none"; fi
    printf '%-40s %s\n' "$d" "$n"
  done
  echo; echo "Automatic renewal: $(systemctl is-active certbot.timer)"
  systemctl list-timers certbot.timer --no-pager 2>/dev/null | head -n 2
}
need_nginx() {
  have nginx && [[ -f /etc/nginx/conf.d/server-manager.conf ]] && return 0
  ui_yesno "Nginx" "Nginx is not set up yet. Install it now?" yes && run_screen "Install Nginx and Certbot" do_install_nginx
}
menu_nginx() {
  local c d f v a bad
  need_nginx || return
  while c=$(ui_menu "Nginx & SSL" "Websites and certificates" \
      list    "List sites" \
      add     "Add a domain" \
      target  "Change where a site points" \
      ssl     "Get an SSL certificate" \
      names   "Change additional names (www...)" \
      auth    "Password-protect a site (on/off)" \
      body    "Change maximum upload size" \
      toggle  "Enable or disable a site" \
      remove  "Remove a site" \
      certs   "Certificate status" \
      autossl "Automatic renewal: turn on and test" \
      renew   "Renew certificates now" \
      errors  "Show the error log of a site" \
      visitors "Visitor report (GoAccess)" \
      reload  "Test and reload Nginx"); do
    case $c in
      add) wizard_add_site; continue ;;
      certs) ssl_report | ui_text "Certificates"; continue ;;
      autossl) run_screen "Automatic SSL renewal" do_ssl_auto; continue ;;
      renew) run_screen "Renew certificates" certbot renew; continue ;;
      visitors) open_goaccess; continue ;;
      reload) run_screen "Reload Nginx" sh -c 'nginx -t && systemctl reload nginx'; continue ;;
    esac
    d=$(pick_site) || continue; f="$SITES_DIR/$d.conf"
    case $c in
      list) { cat "$f"; echo; render_site "$d"; } | ui_text "$d" ;;
      target) v=$(wizard_target "$(conf_get "$f" TYPE)" "$(conf_get "$f" TARGET)") && run_screen "Update $d" update_site "$d" TARGET "$v" ;;
      ssl) wizard_ssl "$d" ;;
      names)
        [[ $(conf_get "$f" TUNNEL) == yes ]] && { ui_msg "Cloudflare Tunnel" "First stop publishing $d in the Cloudflare Tunnel menu, change the names, then publish it again."; continue; }
        v=$(ui_input "Names" "Additional names, separated by spaces:" "$(conf_get "$f" ALIASES)") || continue
        v=${v,,}; bad=""; for a in $v; do valid_domain "$a" || bad=$a; done
        [[ -n $bad ]] && { ui_msg "Invalid" "Invalid name: $bad"; continue; }
        run_screen "Update $d" update_site "$d" ALIASES "$v" && [[ $(conf_get "$f" SSL) == yes ]] && wizard_ssl "$d" ;;
      auth)
        if [[ -f "$SITES_DIR/$d.htpasswd" ]]; then
          ui_yesno "Password" "Remove the password from $d? Anyone will be able to open it." || continue
          rm -f "${SITES_DIR:?}/${d:?}.htpasswd"
        else wizard_site_password "$d" || continue; fi
        run_screen "Update $d" apply_site "$d" ;;
      body)
        v=$(ui_input "Upload size" "Maximum upload size (20m, 500m, 2g):" "$(conf_get "$f" MAX_BODY 20m)") || continue
        if [[ $v =~ ^[0-9]{1,5}[mMgG]$ ]]; then run_screen "Update $d" update_site "$d" MAX_BODY "$v"; else ui_msg "Invalid" "Use a number followed by m or g."; fi ;;
      toggle) if [[ $(conf_get "$f" ENABLED yes) == yes ]]; then v=no; else v=yes; fi
        run_screen "Set $d enabled=$v" update_site "$d" ENABLED "$v" ;;
      remove) ui_type_to_confirm "This removes the site configuration and certificate. Website files are kept." "$d" && run_screen "Remove $d" do_remove_site "$d" ;;
      errors) tail -n 200 "/var/log/nginx/$d.error.log" 2>/dev/null | tac | ui_text "Errors of $d (newest first)" ;;
    esac
  done
}
