#!/bin/bash
# Tests of the Cloudflare Tunnel links shown next to apps and containers, run as root on a test VM next to new.sh:
#   sudo bash tunnellinks.sh
cd /home/ubuntu || exit 1
. ./new.sh
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
mkdir -p "$CONF_DIR" "$SITES_DIR"
had_routes=no; [[ -f $CF_ROUTES ]] && { cp "$CF_ROUTES" /root/routes.keep; had_routes=yes; }
site(){ printf 'ALIASES=%s\nTYPE=%s\nTARGET=%s\nTUNNEL=%s\nENABLED=yes\n' "$2" "$3" "$4" "$5" >"$SITES_DIR/$1.conf"; }
routes(){ printf '%s\n' "$@" >"$CF_ROUTES"; }

echo "=== port links"
routes $'a.example.com\thttp://127.0.0.1:18555' $'l.example.com\thttp://localhost:18556/' $'s.example.com\thttps://127.0.0.1:18557' \
  $'b.example.com\thttp://127.0.0.1:18080' $'c.example.com\thttp://127.0.0.1:18080' $'n.example.com\thttp://127.0.0.1:18080' \
  $'x.example.com\thttp://10.0.0.5:18555' $'o.example.com\thttp_status:404'
site b.example.com c.example.com proxy http://127.0.0.1:18555 yes
site n.example.com "" proxy http://127.0.0.1:18558 no
site st.example.com "" static /var/www/st yes
r=$(cf_port_links | sort | tr "\t" " " | paste -sd" ")
[[ $r == "18555 a.example.com 18555 b.example.com 18555 c.example.com 18556 l.example.com 18557 s.example.com" ]] \
  && ok "port links" || bad "port links" "$r"

echo "=== container links"
# docker_ports is replaced inside the subshell only
r=$(docker_ports(){ printf '%s\n' "127.0.0.1 18555 tcp web1" "0.0.0.0 18556 tcp web2" "[::] 18556 tcp web2" "0.0.0.0 18557 udp web3" "0.0.0.0 9999 tcp web4"; }
  cf_container_links | sort)
[[ $r == $'web1\thttps://a.example.com https://b.example.com https://c.example.com\nweb2\thttps://l.example.com' ]] \
  && ok "container links" || bad "container links" "$(printf '%q' "$r")"

echo "=== no tunnel"
rm -f "$CF_ROUTES"
r=$(cf_port_links; cf_container_links)
declare -F cf_port_links cf_container_links >/dev/null && [[ -z $r ]] && ok "no routes, no links" || bad "no routes, no links" "$r"

echo "=== real containers"
docker inspect tl-web >/dev/null 2>&1 || docker run -d --name tl-web -l com.docker.compose.project=tlapp -p 127.0.0.1:18555:80 nginx:alpine >/dev/null 2>&1
docker inspect tl-plain >/dev/null 2>&1 || docker run -d --name tl-plain alpine sleep 600 >/dev/null 2>&1
routes $'a.example.com\thttp://127.0.0.1:18555'
r=$(app_links tlapp)
[[ $r == "https://a.example.com" ]] && ok "app links" || bad "app links" "$r"
r=$(app_links nosuchapp)
[[ -z $r ]] && ok "app without links" || bad "app without links" "$r"
web_docker; D=$WEB_DIR/data
jq -e '.table.columns[-1] == "LINK"
  and ([.table.rows[] | select(.[0] == "tl-web") | .[-1]] == ["https://a.example.com"])
  and ([.table.rows[] | select(.[0] == "tl-plain") | .[-1]] == ["-"])' "$D/docker.json" >/dev/null \
  && ok "dashboard link column" || bad "dashboard link column" "$(jq -c '.table.columns, [.table.rows[] | select(.[0] | startswith("tl-")) | [.[0], .[-1]]]' "$D/docker.json")"

docker rm -f tl-web tl-plain >/dev/null 2>&1
rm -f "$SITES_DIR"/{b,n,st}.example.com.conf "$CF_ROUTES"
[[ $had_routes == yes ]] && mv /root/routes.keep "$CF_ROUTES"
