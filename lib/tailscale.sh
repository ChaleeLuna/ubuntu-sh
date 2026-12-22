# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Tailscale: private access to apps that stay closed to the internet
#
# Apps keep listening on 127.0.0.1. "tailscale serve" forwards a port from the
# server's Tailscale address to them, so only devices in your own tailnet get in.
# The connection is encrypted by Tailscale, also for plain http:// addresses.
# ---------------------------------------------------------------------------
ts_json()  { tailscale status --json 2>/dev/null; }
ts_state()  { ts_json | jq -r '.BackendState // empty'; }
ts_online() { have tailscale && [[ $(ts_state) == Running ]]; }
# NoState and Starting mean "logged in, still connecting": after a boot, or while
# Tailscale cannot be reached. Logging in again would only hang, so wait a little.
ts_wait() {
  local i
  for i in {1..15}; do
    case $(ts_state) in Running) return 0 ;; NoState|Starting|"") sleep 1 ;; *) return 1 ;; esac
  done; return 2
}
ts_ip()    { tailscale ip -4 2>/dev/null | head -n 1; }
ts_name()  { ts_json | jq -r '.Self.DNSName // "" | rtrimstr(".")'; }
ts_shared() { tailscale serve status --json 2>/dev/null | jq -r '.TCP // {} | to_entries[] | select(.value.TCPForward) | .key + " " + (.value.TCPForward | sub(".*:"; ""))'; }  # "PORT TARGETPORT"
# Websites shared with https ("tailscale serve --https"), not this dashboard: "PORT TARGETPORT"
ts_https_shared() {
  tailscale serve status --json 2>/dev/null | jq -r --arg w "$(web_port)" '.Web // {} | to_entries[] | (.key | sub(".*:"; "")) as $p
    | (.value.Handlers["/"].Proxy // "") | select(test("^https?://(127\\.0\\.0\\.1|localhost):[0-9]+/?$")) | sub("/$"; "") | sub(".*:"; "")
    | select(. != $w) | $p + " " + .'
}
ts_is_shared() { { ts_shared; ts_https_shared; } | awk '{ print $1 }' | match -x "$1"; }
ts_is_https() { ts_https_shared | awk '{ print $1 }' | match -x "$1"; }
ts_https_ok() { ts_json | jq -e '(.CertDomains // []) | length > 0' >/dev/null; }   # MagicDNS and HTTPS certificates are on
ts_port_http() { # port ; does a website answer there?
  local c; c=$(curl -s -m 4 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$1/" 2>/dev/null)
  [[ $c =~ ^[1-5][0-9][0-9]$ ]]
}
ts_web_tcp_shares() { local p t; while read -r p t; do ts_port_http "$t" && echo "$p"; done < <(ts_shared); return 0; }   # old shares that could use https
# What this server shares through Tailscale: "URL<TAB>TARGET<TAB>VIA" (VIA is "Tailscale" or "Tailscale Funnel").
# HTTPS shares come from "tailscale serve", plain ports from "tailscale serve --tcp" (the Share menu here)
ts_sites_all() {
  have tailscale || return 0
  local n; n=$(ts_name); n=${n:-$(ts_ip)}; [[ -n $n ]] || return 0
  tailscale serve status --json 2>/dev/null | jq -r --arg n "$n" '(.AllowFunnel // {}) as $f |
    ((.Web // {} | to_entries[] | .key as $hp | ($hp | sub(":443$"; "")) as $h | .value.Handlers // {} | to_entries[]
        | ["https://" + $h + (if .key == "/" then "" else .key end), (.value.Proxy // .value.Path // .value.Text // "-"), (if $f[$hp] then "Tailscale Funnel" else "Tailscale" end)]),
     (.TCP // {} | to_entries[] | select(.value.TCPForward) | ["http://" + $n + ":" + .key, .value.TCPForward, "Tailscale"])) | @tsv' 2>/dev/null
  return 0
}
ts_sites() { # websites only: not this dashboard, not shared databases or SSH
  ts_sites_all | awk -F'\t' -v w="$(web_port)" -v s="$(sshd_value port 2>/dev/null)" '
    $2 ~ ("(127\\.0\\.0\\.1|localhost):" w "/?$") { next }
    { p = $2; sub(/.*:/, "", p); sub(/\/.*/, "", p) }
    $3 == "Tailscale" && $1 ~ /^http:/ && (p == "22" || p == s || p == "5432" || p == "3306" || p == "6379" || p == "27017") { next }
    { print }'
}
ts_url() { # port
  local n; n=$(ts_name)
  if [[ -n $n ]] && ts_is_https "$1"; then
    if [[ $1 == 443 ]]; then printf 'https://%s' "$n"; else printf 'https://%s:%s' "$n" "$1"; fi
  else printf 'http://%s:%s' "${n:-$(ts_ip)}" "$1"; fi
}
ts_key_days() { # days until this server must log in again; empty if never
  local e; e=$(ts_json | jq -r '.Self.KeyExpiry // empty')
  [[ -n $e ]] && echo $(( ($(date -d "$e" +%s) - EPOCHSECONDS) / 86400 ))
}
ts_used_by_me() { ss -Htn state established "( sport = :$(sshd_value port) )" 2>/dev/null | awk '{ print $4 }' | match -E '^\[?(::ffff:)?(100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|fd7a:115c:a1e0:)'; }

do_install_tailscale() {
  local c; c=$(os_value VERSION_CODENAME)
  apt_install curl jq || return 1
  curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/$c.noarmor.gpg" -o /usr/share/keyrings/tailscale-archive-keyring.gpg &&
    curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/$c.tailscale-keyring.list" -o /etc/apt/sources.list.d/tailscale.list ||
    { err "Tailscale has no packages for $c"; return 1; }
  chmod 644 /usr/share/keyrings/tailscale-archive-keyring.gpg
  apt_install tailscale && systemctl enable --now tailscaled
}
do_ts_login() { # [auth key]
  local f rc
  if [[ -n ${1:-} ]]; then
    f=$(mktemp) && printf '%s' "$1" >"$f"
    tailscale up --auth-key="file:$f" --timeout=60s; rc=$?; rm -f "${f:?}"
  else
    echo "Open the link below in your browser and approve this server."; echo "Press Ctrl+C to cancel."; echo
    tailscale up; rc=$?
  fi
  (( rc == 0 )) && ts_online && info "Connected as $(ts_name), address $(ts_ip)"
}
do_ts_share() { # port
  tailscale serve --bg --tcp="$1" "tcp://127.0.0.1:$1" >/dev/null || return 1
  ts_is_shared "$1" && info "Open it from a device in your tailnet: $(ts_url "$1")"
}
do_ts_share_https() { # port ; a website, with a certificate from Tailscale
  ts_https_ok || { err "HTTPS certificates are not enabled for your tailnet"; return 1; }
  tailscale serve --bg --https="$1" "http://127.0.0.1:$1" </dev/null >/dev/null || return 1
  ts_is_https "$1" && info "Open it from a device in your tailnet: $(ts_url "$1")"
}
do_ts_to_https() { # port ; switches a plain share to https, and back if that fails
  ts_https_ok || { err "HTTPS certificates are not enabled for your tailnet"; return 1; }
  ts_shared | awk '{ print $1 }' | match -x "$1" || { err "Port $1 is not shared as plain http"; return 1; }
  tailscale serve --tcp="$1" off >/dev/null || return 1
  do_ts_share_https "$1" && return 0
  do_ts_share "$1" >/dev/null; err "Could not switch to https. Port $1 is shared with http as before."; return 1
}
do_ts_unshare() { # port
  if ts_is_https "$1"; then tailscale serve --https="$1" off >/dev/null; else tailscale serve --tcp="$1" off >/dev/null; fi
  ! ts_is_shared "$1"
}
readonly TS_HTTPS_HELP="Turn on HTTPS for your tailnet once: login.tailscale.com > DNS > enable MagicDNS, then HTTPS Certificates > Enable HTTPS."
# Public Nginx sites that lead to the same local port
sites_for_port() {
  local d; for d in $(list_sites); do
    [[ $(conf_get "$SITES_DIR/$d.conf" TARGET) =~ ^https?://(127\.0\.0\.1|localhost):$1$ && $(conf_get "$SITES_DIR/$d.conf" ENABLED yes) == yes ]] && echo "$d"
  done; return 0
}
need_tailscale() {
  if ! have tailscale; then
    ui_yesno "Tailscale" "Tailscale is not installed. Install it now?\n\nYou need a free account at tailscale.com, and the Tailscale app on your own computer or phone." yes && run_screen "Install Tailscale" do_install_tailscale || return 1
  fi
  ts_wait; case $? in
    0) return 0 ;;
    1) wizard_ts_login ;;
    *) ui_msg "Tailscale" "This server is set up for Tailscale but cannot connect right now.\n\nIt keeps trying by itself. Check the internet connection, then try again."; return 1 ;;
  esac
}
wizard_ts_login() {
  local m k=""
  m=$(ui_menu "Connect to Tailscale" "How do you want to log in?" browser "Open a link in my browser" key "Use an auth key") || return 1
  if [[ $m == key ]]; then
    k=$(ui_password "Auth key" "Paste the key (starts with tskey-auth-).\nCreate one at login.tailscale.com > Settings > Keys:") || return 1
    [[ $k =~ ^[A-Za-z0-9_-]{10,}$ ]] || { ui_msg "Invalid" "That is not an auth key."; return 1; }
  fi
  run_screen "Connect to Tailscale" do_ts_login "$k" || return 1
  [[ -z $(ts_key_days) ]] || ui_msg "One more step" "This server's login expires in $(ts_key_days) days, and private access stops then.\n\nTo prevent that: login.tailscale.com > Machines > $(hostname) > ... > Disable key expiry."
}
wizard_ts_share() { # port
  local s d note="http is fine here: Tailscale encrypts the connection."
  if ! ts_is_shared "$1"; then
    if ts_port_http "$1" && ui_yesno "Website" "Port $1 answers like a website.\n\nShare it with https (a certificate from Tailscale, no browser warning)?" yes; then
      if ts_https_ok; then run_screen "Share port $1 with https" do_ts_share_https "$1" || return 1; note=""
      else
        ui_msg "HTTPS is off" "$TS_HTTPS_HELP\n\nIt is shared with http for now. After turning HTTPS on, use 'Switch a website to https'."
        run_screen "Share port $1 in your tailnet" do_ts_share "$1" || return 1
      fi
    else run_screen "Share port $1 in your tailnet" do_ts_share "$1" || return 1; fi
  fi
  ts_is_https "$1" && note=""
  s=$(sites_for_port "$1" | paste -sd' ')
  if [[ -n $s ]] && ui_yesno "Hide it from the internet" "This app is still public at: $s\n\nSwitch the public site off, so that it opens only through Tailscale?" yes; then
    for d in $s; do run_screen "Switch off $d" update_site "$d" ENABLED no; done
  fi
  ui_msg "Private address" "Open it on a device where Tailscale is connected:\n\n  $(ts_url "$1")$(ts_is_https "$1" || printf '\\n  http://%s:%s' "$(ts_ip)" "$1")\n\n${note:+$note\n}Everyone in your tailnet can open it, unless your access rules say otherwise."
}
ts_report() {
  local p t d
  echo "Name:     $(ts_name)"; echo "Address:  $(ts_ip)"
  d=$(ts_key_days); if [[ -n $d ]]; then echo "Login:    expires in $d days"; else echo "Login:    does not expire"; fi
  echo; echo "Private apps:"
  while read -r p t; do echo "  $(ts_url "$p")  ->  127.0.0.1:$t  $(docker_ports | awk -v p="$t" '$2 == p { print $4; exit }')"; done < <(ts_shared; ts_https_shared)
  echo; echo "Devices:"; tailscale status
}
menu_tailscale() {
  local c p
  need_tailscale || return
  while c=$(ui_menu "Tailscale" "$(ts_online && echo "Connected as $(ts_name)" || echo "NOT CONNECTED")" \
      status "Status, private apps and devices" share "Open an app privately" https "Switch a website to https" unshare "Stop sharing an app" \
      login "Connect or log in again" down "Disconnect this server" update "Update Tailscale"); do
    case $c in
      login) wizard_ts_login; continue ;;
      update) run_screen "Update Tailscale" apt_install tailscale; continue ;;
    esac
    ts_online || { ui_msg "Tailscale" "This server is not connected. Use 'Connect or log in again'."; continue; }
    case $c in
      status) ts_report | ui_text "Tailscale" ;;
      share)
        p=$({ docker_ports | awk '$3 == "tcp" && !s[$2]++ { print $2 "\tcontainer " $4 }'; printf 'other\tEnter a port of this server\n'; } | ui_pick "Open privately" "Which app should be reachable through Tailscale?") || continue
        [[ $p == other ]] && { p=$(ui_input "Port" "Port on 127.0.0.1:") || continue; }
        if valid_port "$p" && port_in_use "$p"; then wizard_ts_share "$p"; else ui_msg "Invalid" "Nothing is listening on port $p."; fi ;;
      https)
        ts_https_ok || { ui_msg "HTTPS is off" "$TS_HTTPS_HELP\n\nThen come back here."; continue; }
        p=$(ts_web_tcp_shares | while read -r x; do printf '%s\t%s\n' "$x" "$(ts_url "$x")"; done | ui_pick "Switch to https" "Websites shared with http. Switch which one?") || continue
        run_screen "Switch port $p to https" do_ts_to_https "$p" && ui_msg "https" "Open it at:\n\n  $(ts_url "$p")\n\nThe old http address no longer works. Update bookmarks." ;;
      unshare) p=$( { ts_shared; ts_https_shared; } | awk '{ print $1 "\t-> 127.0.0.1:" $2 }' | ui_pick "Private apps" "Stop sharing which port? The app itself keeps running.") && run_screen "Stop sharing port $p" do_ts_unshare "$p" ;;
      down)
        ts_used_by_me && { ui_msg "Refused" "Someone is logged in over SSH through Tailscale right now, possibly you. Log in through the normal address first."; continue; }
        ui_yesno "Disconnect" "Private apps cannot be opened until you connect again. Continue?" && run_screen "Disconnect Tailscale" tailscale down ;;
    esac
  done
}
