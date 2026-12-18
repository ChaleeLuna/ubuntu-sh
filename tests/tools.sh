cd /home/ubuntu; . ./new.sh; t(){ local n=$1; shift; if "$@" >/tmp/o 2>&1; then echo "ok   $n"; else echo "FAIL $n"; tail -8 /tmp/o; fi; }
apt-get update -qq; apt-get install -y tmux shellcheck >/dev/null 2>&1; shellcheck -S warning new.sh && echo "shellcheck clean"; install -m 755 new.sh /usr/local/sbin/server-manager
t docker do_install_docker; t nginx do_install_nginx; t pg do_install_postgres 18; do_pg_create shop shop pw12345678 >/dev/null 2>&1
tm(){ tmux -L t "$@"; }; cap(){ echo "=== $1"; tm capture-pane -p -t a | sed 's/ *$//' | grep -v '^$' | head -${2:-14}; }
for p in ncdu iotop-c btop nethogs mtr-tiny dnsutils goaccess lynis; do apt_install $p >/dev/null 2>&1 || echo "no package $p"; done
echo "=== Disk"; disk_big_files | head -3; disk_docker_report | head -6
tm new -d -s a -x 110 -y 30 'ncdu -x /var'; sleep 4; cap ncdu 6; tm kill-server
sysctl -qw kernel.task_delayacct=1; tm new -d -s a -x 110 -y 30 'iotop-c -o'; sleep 3; cap iotop 4; tm kill-server
echo "=== Live keys"; tm new -d -s a -x 110 -y 40 'server-manager live'; sleep 4; cap live 4; tm send-keys -t a b; sleep 4; cap btop 4; tm send-keys -t a q; sleep 2; cap "back in live" 2; tm send-keys -t a n; sleep 4; cap nethogs 4; tm send-keys -t a q; sleep 2; tm send-keys -t a q; sleep 1; tm kill-server
echo "=== Network"; dns_report example.com | tail -6; cert_report example.com | grep -E 'issuer|Days'; mtr -r -w -c 3 1.1.1.1 | tail -1; speed_test
echo "=== lazydocker"; t lazydocker do_install_lazydocker; tail -1 /tmp/o; tm new -d -s a -x 110 -y 30 lazydocker; sleep 4; cap lazydocker 4; tm kill-server
echo "=== image updates"; OLD=$(curl -fsSL "https://registry.hub.docker.com/v2/repositories/library/redis/tags/7.2-alpine3.19" | jq -r .digest)
docker pull -q "redis@$OLD" >/dev/null && docker tag "redis@$OLD" redis:7-alpine
mkdir -p $APPS_DIR/cache; printf 'services:\n  cache:\n    image: redis:7-alpine\n    restart: unless-stopped\n' >$APPS_DIR/cache/compose.yml; app_action start cache >/dev/null 2>&1
t "check" images_check; cut -c1-80 $IMG_CACHE
python3 mock_notify.py >/tmp/mock.log 2>&1 & sleep 1; TG_API=http://127.0.0.1:9888; conf_set $ALERT_CONF TG_TOKEN 123:x; conf_set $ALERT_CONF TG_CHAT 1; rm -f $IMG_CACHE $IMG_SENT
alerts_check >/dev/null; alerts_check >/dev/null; rm -f $IMG_CACHE; alerts_check >/dev/null; sleep 1; echo "new-version messages: $(grep -c 'NEW VERSIONS' /tmp/mock.log)"; grep 'NEW VERSIONS' /tmp/mock.log | head -1 | cut -c1-120; kill %1
t "update app" do_update_image cache-cache-1; images_check; echo "after update: [$(cat $IMG_CACHE)]"
echo "=== Lynis"; t lynis do_lynis; lynis_report | sed -n '1p;3,4p'
echo "=== Grype"; t grype do_install_grype; grype version | head -1; t scan do_scan_images; tail -5 /tmp/o
echo "=== GoAccess"; do_add_site web.test "" static /var/www/web.test 10m >/dev/null 2>&1; for i in $(seq 40); do curl -s -o /dev/null -A "Mozilla/5.0 test$i" -H 'Host: web.test' 127.0.0.1/p$((i%5)); done
logs_as_combined /var/log/nginx/web.test.access.log* >/tmp/c.log; head -1 /tmp/c.log; goaccess /tmp/c.log --log-format=COMBINED --no-global-config -o /tmp/r.json >/dev/null 2>&1; jq '.general.total_requests, .general.unique_visitors' /tmp/r.json | paste -sd' '
echo "=== Adminer"; t adminer do_install_tool adminer; curl -s -o /dev/null -w 'page %{http_code}\n' 127.0.0.1:8081/
J=/tmp/cj; curl -s -c $J -b $J 127.0.0.1:8081/ >/dev/null; curl -s -c $J -b $J -o /tmp/a.html -L --data 'auth[driver]=pgsql&auth[server]=postgres&auth[username]=shop&auth[password]=pw12345678&auth[db]=shop' 127.0.0.1:8081/; grep -o 'Logout' /tmp/a.html | head -1
dc_pg up -d --force-recreate >/dev/null 2>&1; t "pg up" pg_up; docker exec sm-adminer-adminer-1 php -r 'exit(@fsockopen("postgres",5432)?0:1);' && echo "adminer reaches db after recreate"
t "uninstall adminer" do_uninstall tool adminer purge; echo "adminer networks left: $(docker network ls --format '{{.Name}}' | grep -c sm-db-adminer)"
echo "=== clock"; clock_text; do_fix_clock | tail -1; date -s "-2 hours" >/dev/null; sleep 1; echo "after jump: $(clock_text)"; alert_checks | grep clock | cut -f2; do_fix_clock | tail -1
echo "=== updates"; t "security updates" do_security_updates; tail -2 /tmp/o; do_uu_settings yes 04:30; echo "reboot: $(uu_value Automatic-Reboot) $(uu_value Automatic-Reboot-Time)"; t "time" do_update_time 03:15; updates_report | head -3
echo "=== display clock"; ui_now; conf_set $CONF_DIR/main.conf DISPLAY_TZ UTC; ui_now; conf_set $CONF_DIR/main.conf DISPLAY_TZ Asia/Bangkok
