#!/bin/bash
# Tests of the Web Apps menu helpers, run as root on a test VM next to new.sh: sudo bash webmenu.sh
cd /home/ubuntu || exit 1
. ./new.sh
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
have docker || do_install_docker >/dev/null 2>&1
cleanup(){ for a in wm-a wm-b; do dc $a down >/dev/null 2>&1; rm -rf "${APPS_DIR:?}/$a"; done; rm -f "$SITES_DIR/wm.example.test.conf"; }
cleanup
for a in wm-a:18121 wm-b:18122; do
  mkdir -p "$APPS_DIR/${a%:*}"; ( umask 077; echo "APP_PORT=${a#*:}" >"$APPS_DIR/${a%:*}/.env" )
  printf 'services:\n  web:\n    image: nginx:alpine\n    restart: unless-stopped\n    ports: ["127.0.0.1:${APP_PORT}:80"]\n' >"$APPS_DIR/${a%:*}/docker-compose.yml"
  app_action start "${a%:*}" >/dev/null 2>&1
done
install -d "$SITES_DIR"; printf 'TYPE=proxy\nTARGET=http://127.0.0.1:18121\nENABLED=yes\nSSL=yes\n' >"$SITES_DIR/wm.example.test.conf"
[[ " $(app_links_all wm-a) " == *" https://wm.example.test "* ]] && ok "links nginx" || bad "links nginx" "$(app_links_all wm-a)"
v=$(app_links_all wm-b); rc=$?
[[ -z $v && $rc == 0 ]] && ok "links none" || bad "links none" "rc $rc: $v"
m=$(declare -f menu_main)
[[ $m == *menu_webapps* && $m != *menu_docker* ]] && ok "main menu" || bad "main menu"
t=$(webapp_standard_text)
for w in 127.0.0.1 unless-stopped healthcheck DATABASE_URL "server-manager app deploy"; do [[ $t == *"$w"* ]] || { bad "standard text" "no $w"; w=x; break; }; done
[[ $w != x ]] && ok "standard text"
declare -F menu_webapp menu_app_website menu_app_database menu_app_github menu_docker_engine >/dev/null && ok "menus defined" || bad "menus defined"
cleanup
