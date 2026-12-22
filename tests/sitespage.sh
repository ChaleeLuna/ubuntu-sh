#!/bin/bash
# Tests of the data behind the dashboard's Websites page, run as root on a test VM next to new.sh:
#   sudo bash sitespage.sh
cd /home/ubuntu || exit 1
. ./new.sh
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
id "$WEB_USER" >/dev/null 2>&1 || do_web_install >/dev/null 2>&1
systemctl stop "$WEB_COLLECT_UNIT"     # it would write the same files every few seconds
D=$WEB_DIR/data; mkdir -p "$SITES_DIR"
had_routes=no; [[ -f $CF_ROUTES ]] && { mv "$CF_ROUTES" /root/routes.keep; had_routes=yes; }
site(){ printf 'ALIASES=\nTYPE=proxy\nTARGET=http://127.0.0.1:3000\nTUNNEL=%s\nENABLED=yes\nSSL=no\n' "$2" >"$SITES_DIR/$1.conf"; }
site sp-plain.test no; site sp-tunnel.test yes
printf '%s\n' $'sp-direct.test\thttp://127.0.0.1:3000' $'sp-tunnel.test\thttp://127.0.0.1:18080' >"$CF_ROUTES"
printf '%s\n' $'sp-dcf.test\thttp://nginx:80\t-' $'sp-dng.test\t-\tnginx' >"$DOCKER_SITES_CACHE"; touch "$DOCKER_SITES_CACHE"

echo "=== how each name is reached"
r=$(for d in sp-plain.test sp-tunnel.test sp-direct.test sp-dcf.test sp-dng.test other.test; do printf '%s=%s;' "$d" "$(site_via "$d")"; done)
[[ $r == "sp-plain.test=Nginx;sp-tunnel.test=Nginx, Cloudflare;sp-direct.test=Cloudflare;sp-dcf.test=Docker, Cloudflare;sp-dng.test=Docker nginx;other.test=Nginx;" ]] \
  && ok "site via" || bad "site via" "$r"

echo "=== websites data"
web_net
jq -e '.table.columns == ["WEBSITE", "HTTP", "ANSWER TIME", "CERTIFICATE", "REQUESTS/MIN", "4XX", "5XX", "VIA"]
  and ([.table.rows[] | select(.[0] == "sp-direct.test") | .[-1]] == ["Cloudflare"])
  and ([.table.rows[] | select(.[0] == "sp-dng.test") | .[-1]] == ["Docker nginx"])' "$D/websites.json" >/dev/null \
  && ok "via column" || bad "via column" "$(jq -c '.table.columns, [.table.rows[] | [.[0], .[-1]]]' "$D/websites.json")"
jq -e '.facts | (.nginx | IN("running", "stopped", "in Docker", "none")) and (.tunnel | IN("connected", "not connected", "in Docker", "none"))
  and (.tailscale | IN("online", "offline", "none")) and has("tailscale_name")' "$D/websites.json" >/dev/null \
  && ok "status facts" || bad "status facts" "$(jq -c .facts "$D/websites.json")"
r=$( have(){ case $1 in nginx|tailscale) return 1 ;; esac; command -v "$1" >/dev/null 2>&1; }; docker(){ [[ $1 == ps ]] && printf '%s\n' nginx:alpine cloudflare/cloudflared:latest; }; cf_configured(){ return 1; }; site_facts )
[[ $r == '{"nginx":"in Docker","tunnel":"in Docker","tailscale":"none","tailscale_name":null}' ]] && ok "facts for Docker" || bad "facts for Docker" "$r"

echo "=== setup tables"
tailscale(){ case "$1 $2" in "serve status") echo '{"TCP":{"443":{"HTTPS":true}},"Web":{"srv.tail1.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8765"}}}}}' ;;
  "status --json") echo '{"BackendState":"Running","Self":{"HostName":"srv","DNSName":"srv.tail1.ts.net.","TailscaleIPs":["100.1.2.3"],"OS":"linux","Online":true},"Peer":{}}' ;; esac; }
web_config
C=$D/config.json
jq -e '.tables.tunnel.columns == ["HOSTNAME", "SERVICE", "SOURCE"] and ([.tables.tunnel.rows[] | select(.[0] == "sp-dcf.test") | .[2]] == ["Docker"])
  and ([.tables.tunnel.rows[] | select(.[0] == "sp-direct.test") | .[2]] == ["server-manager"])' "$C" >/dev/null \
  && ok "tunnel source" || bad "tunnel source" "$(jq -c .tables.tunnel "$C")"
jq -e '[.tables.sites.rows[] | select(.[0] == "sp-dng.test") | .[1]] == ["in Docker"]' "$C" >/dev/null \
  && ok "docker nginx in sites" || bad "docker nginx in sites" "$(jq -c .tables.sites "$C")"
jq -e '.tables.ts_serve == {"columns": ["URL", "TARGET"], "rows": [["https://srv.tail1.ts.net", "http://127.0.0.1:8765"]]}' "$C" >/dev/null \
  && ok "tailscale serve" || bad "tailscale serve" "$(jq -c .tables.ts_serve "$C")"
r=$(site_facts)
jq -e '.tailscale == "online" and .tailscale_name == "srv.tail1.ts.net"' <<<"$r" >/dev/null && ok "tailscale facts" || bad "tailscale facts" "$r"
unset -f tailscale

echo "=== websites shared through Tailscale"
# The dashboard itself on 443, an app with Funnel on 8443, and two plain TCP shares: a web app and PostgreSQL
tailscale(){ case "$1 $2" in
  "serve status") echo '{"TCP":{"443":{"HTTPS":true},"8443":{"HTTPS":true},"3000":{"TCPForward":"127.0.0.1:3000"},"5432":{"TCPForward":"127.0.0.1:5432"}},
    "Web":{"srv.tail1.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:'"$(web_port)"'"}}},"srv.tail1.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:3001"}}}},
    "AllowFunnel":{"srv.tail1.ts.net:8443":true}}' ;;
  "status --json") echo '{"BackendState":"Running","Self":{"HostName":"srv","DNSName":"srv.tail1.ts.net.","TailscaleIPs":["100.1.2.3"],"OS":"linux","Online":true},"Peer":{}}' ;;
  "ip -4") echo 100.1.2.3 ;; esac; }
r=$(ts_sites)
[[ $r == $'https://srv.tail1.ts.net:8443\thttp://127.0.0.1:3001\tTailscale Funnel\nhttp://srv.tail1.ts.net:3000\t127.0.0.1:3000\tTailscale' ]] \
  && ok "tailscale sites" || bad "tailscale sites" "$(printf '%q' "$r")"
r=$(for d in https://srv.tail1.ts.net:8443 http://srv.tail1.ts.net:3000; do printf '%s;' "$(site_via "$d")"; done)
[[ $r == "Tailscale Funnel;Tailscale;" ]] && ok "tailscale via" || bad "tailscale via" "$r"
web_net
jq -e '[.table.rows[] | select(.[0] | test("ts.net")) | [.[0], .[-1]]] == [["https://srv.tail1.ts.net:8443", "Tailscale Funnel"], ["http://srv.tail1.ts.net:3000", "Tailscale"]]' "$D/websites.json" >/dev/null \
  && ok "tailscale in websites" || bad "tailscale in websites" "$(jq -c '[.table.rows[] | [.[0], .[1], .[-1]]]' "$D/websites.json")"
web_config
jq -e '[.tables.ts_serve.rows[] | .[0]] == ["https://srv.tail1.ts.net", "https://srv.tail1.ts.net:8443", "http://srv.tail1.ts.net:3000", "http://srv.tail1.ts.net:5432"]' "$D/config.json" >/dev/null \
  && ok "tailscale setup table" || bad "tailscale setup table" "$(jq -c .tables.ts_serve "$D/config.json")"
r=$( rm -f "$CF_ROUTES" "$DOCKER_SITES_CACHE"; touch "$DOCKER_SITES_CACHE"; have(){ case $1 in nginx) return 1 ;; esac; command -v "$1" >/dev/null 2>&1; }; web_net; jq -r '[.table.rows[] | select(.[0] | test("ts.net"))] | length' "$D/websites.json")
[[ $r == 2 ]] && ok "tailscale only server" || bad "tailscale only server" "$r rows"
unset -f tailscale

rm -f "$SITES_DIR"/sp-*.test.conf "$CF_ROUTES" "$DOCKER_SITES_CACHE"
[[ $had_routes == yes ]] && mv /root/routes.keep "$CF_ROUTES"
systemctl start "$WEB_COLLECT_UNIT"
