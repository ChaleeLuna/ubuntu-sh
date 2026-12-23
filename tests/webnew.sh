#!/bin/bash
# Tests of new apps deployed by GitHub Actions, run as root on a test VM next to new.sh: sudo bash webnew.sh
cd /home/ubuntu || exit 1
. ./new.sh
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
have docker || do_install_docker >/dev/null 2>&1
cleanup(){ for a in wn-a wn-b wn-c; do dc $a down >/dev/null 2>&1; rm -rf "${APPS_DIR:?}/$a"; done
  pg_ready && { pg_sql -c 'drop database if exists "wn-b"' >/dev/null 2>&1; pg_sql -c 'drop role if exists "wn-b"' >/dev/null 2>&1; pg_leave wn-b >/dev/null 2>&1; }; rm -rf /tmp/wn-src; }
cleanup

do_webapp_new wn-a 18111 >/dev/null 2>&1
waiting_app wn-a && grep -qx 'APP_PORT=18111' "$APPS_DIR/wn-a/.env" && [[ $(stat -c %a "$APPS_DIR/wn-a/.env") == 600 ]] && ok "new creates waiting" || bad "new creates waiting" "$(ls -la "$APPS_DIR/wn-a" 2>&1)"
grep -qx wn-a <<<"$(list_web_apps)" && ! grep -qx wn-a <<<"$(list_apps)" && ok "listed" || bad "listed" "$(list_web_apps | paste -sd' ')"
w=$(webapp_workflow wn-a)
[[ $w == *'sudo server-manager app deploy wn-a "$GITHUB_WORKSPACE"'* && $w == *'runs-on: [self-hosted, linux]'* ]] && ok "workflow" || bad "workflow" "$w"
do_webapp_new wn-a 18111 >/dev/null 2>&1 && bad "refuse existing" || ok "refuse existing"

mkdir -p /tmp/wn-src
printf 'services:\n  web:\n    image: nginx:alpine\n    restart: unless-stopped\n    ports: ["127.0.0.1:${APP_PORT}:80"]\n' >/tmp/wn-src/docker-compose.yml
do_app_deploy wn-a /tmp/wn-src >/dev/null 2>&1
! waiting_app wn-a && [[ $(project_state wn-a) == running* ]] && curl -fs -o /dev/null http://127.0.0.1:18111/ && ok "first deploy" || bad "first deploy" "$(project_state wn-a) $(ls -a "$APPS_DIR/wn-a")"

if pg_ready; then
  do_webapp_new wn-b 18112 yes >/dev/null 2>&1
  do_app_deploy wn-b /tmp/wn-src >/dev/null 2>&1
  pg_app_connected wn-b && [[ $(url_host "$(app_env wn-b DATABASE_URL)") == postgres ]] && ok "db on first deploy" || bad "db on first deploy" "$(app_env wn-b DATABASE_URL | sed 's/:[^:@]*@/:***@/')"
else echo "skip db on first deploy (no PostgreSQL)"; fi

do_create_app wn-c nginx:alpine 80 18113 >/dev/null 2>&1
grep -qx 'APP_PORT=18113' "$APPS_DIR/wn-c/.env" && grep -qF '${APP_PORT}' "$APPS_DIR/wn-c/compose.yml" && ok "image app APP_PORT" || bad "image app APP_PORT" "$(cat "$APPS_DIR/wn-c/compose.yml" "$APPS_DIR/wn-c/.env")"
app_action start wn-c >/dev/null 2>&1; curl -fs -o /dev/null http://127.0.0.1:18113/ && ok "image app starts" || bad "image app starts"
do_webapp_new wn-d 18113 >/dev/null 2>&1 && { bad "port in use refused"; rm -rf "$APPS_DIR/wn-d"; } || ok "port in use refused"
cleanup
