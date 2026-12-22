#!/bin/bash
# Tests of websites served by nginx and cloudflared that run in Docker, run as root on a test VM next to new.sh:
#   sudo bash dockersites.sh
cd /home/ubuntu || exit 1
. ./new.sh
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
id "$WEB_USER" >/dev/null 2>&1 || do_web_install >/dev/null 2>&1
W=/root/dockersites; mkdir -p "$W"
had_routes=no; [[ -f $CF_ROUTES ]] && { mv "$CF_ROUTES" /root/routes.keep; had_routes=yes; }
rm -f "$DOCKER_SITES_CACHE"
cleanup(){ docker rm -f tl-cf tl-nginx tl-api >/dev/null 2>&1; rm -f "$DOCKER_SITES_CACHE"; }
cleanup

# What cloudflared prints when a tunnel made in the Cloudflare dashboard gets its routes
cat >"$W/cf.log" <<'EOF'
2026-12-22T01:00:00Z INF Starting tunnel tunnelID=0000
2026-12-22T01:00:01Z INF Updated to new configuration config="{\"ingress\":[{\"hostname\":\"old.example.com\", \"service\":\"http://tl-nginx:80\"}, {\"service\":\"http_status:404\"}], \"warp-routing\":{\"enabled\":false}}" version=1
2026-12-22T01:05:00Z INF Updated to new configuration config="{\"ingress\":[{\"hostname\":\"app.example.com\", \"originRequest\":{}, \"service\":\"http://tl-nginx:80\"}, {\"hostname\":\"api.example.com\", \"service\":\"http://api:3000\"}, {\"service\":\"http_status:404\"}], \"warp-routing\":{\"enabled\":false}}" version=2
EOF
cat >"$W/site.conf" <<'EOF'
server {
    listen 80;
    server_name app.example.com www.example.com;
    location / { return 200 "hi"; }
}
EOF
docker pull -q alpine >/dev/null 2>&1; docker tag alpine local/cloudflared:test
docker run -d --name tl-cf -v "$W/cf.log:/cf.log:ro" local/cloudflared:test sh -c 'cat /cf.log >&2; sleep 900' >/dev/null
docker run -d --name tl-nginx -v "$W/site.conf:/etc/nginx/conf.d/default.conf:ro" nginx:alpine >/dev/null
docker run -d --name tl-api -l com.docker.compose.service=api alpine sleep 900 >/dev/null
sleep 3
rm -f "$DOCKER_SITES_CACHE"     # the dashboard's collector may have scanned before the containers started

echo "=== names"
r=$(docker_sites | sort)
[[ $r == $'api.example.com\thttp://api:3000\t-\napp.example.com\thttp://tl-nginx:80\tnginx\nwww.example.com\t-\tnginx' ]] && ok "docker sites" || bad "docker sites" "$(printf '%q' "$r")"
r=$(docker_cf_routes | cut -f1 | sort | paste -sd' ')
[[ $r == "api.example.com app.example.com" ]] && ok "docker tunnel routes" || bad "docker tunnel routes" "$r"

echo "=== cache"
docker rm -f tl-cf >/dev/null
r=$(docker_cf_routes | wc -l)
[[ $r == 2 ]] && ok "read from the cache" || bad "read from the cache" "$r routes"
touch -d '-10 min' "$DOCKER_SITES_CACHE"
r=$(docker_cf_routes | wc -l)
[[ $r == 0 ]] && ok "cache renewed after 5 minutes" || bad "cache renewed after 5 minutes" "$r routes"
docker run -d --name tl-cf -v "$W/cf.log:/cf.log:ro" local/cloudflared:test sh -c 'cat /cf.log >&2; sleep 900' >/dev/null; sleep 2
rm -f "$DOCKER_SITES_CACHE"

echo "=== links and websites"
r=$(cf_container_links | sort)
[[ $r == $'tl-api\thttps://api.example.com\ntl-nginx\thttps://app.example.com' ]] && ok "container links" || bad "container links" "$(printf '%q' "$r")"
r=$(LIVE_DIR=$(mktemp -d); collect_sites | awk '$1 ~ /example\.com$/ { print $1, NF }' | sort | paste -sd' ')
[[ $r == "api.example.com 7 app.example.com 7 www.example.com 7" ]] && ok "websites card" || bad "websites card" "$r"
web_config
jq -e '[.tables.tunnel.rows[] | .[0]] | sort == ["api.example.com", "app.example.com"]' "$WEB_DIR/data/config.json" >/dev/null \
  && ok "config tunnel table" || bad "config tunnel table" "$(jq -c .tables.tunnel "$WEB_DIR/data/config.json")"

echo "=== without docker sites"
cleanup
r=$(docker_sites; cf_container_links)
[[ -z $r ]] && ok "nothing in docker" || bad "nothing in docker" "$r"

docker rmi local/cloudflared:test >/dev/null 2>&1
[[ $had_routes == yes ]] && mv /root/routes.keep "$CF_ROUTES"
