cd /home/ubuntu; . ./new.sh; apt-get update -qq; apt-get install -y shellcheck jq >/dev/null 2>&1; shellcheck -S warning new.sh && echo "shellcheck clean"; install -m 755 new.sh /usr/local/sbin/server-manager
do_install_docker >/dev/null 2>&1; do_install_nginx >/dev/null 2>&1; do_install_fail2ban >/dev/null 2>&1; docker run -d --name web1 --restart unless-stopped nginx:alpine >/dev/null 2>&1; docker run -d --name crashy --restart on-failure:2 alpine sh -c 'echo boom; exit 3' >/dev/null 2>&1
do_add_site demo.test "" static /var/www/demo.test 10m >/dev/null 2>&1
t(){ local n=$1; shift; if "$@" >/tmp/o 2>&1; then echo "ok   $n"; else echo "FAIL $n"; tail -8 /tmp/o; fi; }
t install do_web_install; printf '%s' 'Correct-horse-battery-9' | do_web_user_set admin; cut -c1-40 $WEB_USERS_FILE; ls -l $WEB_USERS_FILE | awk '{print $1, $3, $4}'
sleep 75; ls $WEB_DIR/data; for f in $WEB_DIR/data/*.json; do jq -e . $f >/dev/null || echo "BAD JSON $f"; done
age(){ echo $(( EPOCHSECONDS - $(jq .generated "$WEB_DIR/data/$1.json") )); }
sleep 20
echo "freshness: docker $(age docker)s (want <=7) security $(age security)s (want <=20)"
(( $(age docker) <= 7 && $(age security) <= 20 )) && echo "ok   freshness" || echo "FAIL freshness"
P=$(web_port); B=http://127.0.0.1:$P; c(){ curl -s -o /dev/null -w '%{http_code}' "$@"; }
echo "page: $(c $B/)  csp: $(curl -sI $B/ | grep -ci content-security-policy)  no-login data: $(c $B/api/data/system)"
for i in 1 2 3 4 5; do c -X POST -H 'Content-Type: application/json' -d '{"username":"admin","password":"nope"}' $B/api/login >/dev/null; done
echo "6th try (want 429): $(c -X POST -d '{"username":"admin","password":"Correct-horse-battery-9"}' $B/api/login)"
echo "other address via proxy header (want 200): $(c -c /tmp/cj -X POST -H 'X-Forwarded-For: 100.64.0.9' -d '{"username":"admin","password":"Correct-horse-battery-9"}' $B/api/login)"
grep -o 'sm_session[^;]*' /tmp/cj | head -c 20; echo
echo "me: $(curl -s -b /tmp/cj $B/api/me)"
for n in system docker top ports websites problems security logs container_logs maintenance; do printf '%s %s  ' $n "$(c -b /tmp/cj $B/api/data/$n)"; done; echo
echo "traversal: $(c -b /tmp/cj "$B/api/data/..%2Fusers") $(c -b /tmp/cj $B/api/data/users) $(c -b /tmp/cj "$B/api/data/../web/users")  evil origin: $(c -b /tmp/cj -X POST -H 'Origin: https://evil.example' $B/api/logout)  PUT: $(c -X PUT $B/api/data/system)"
echo "sessions api: $(curl -s -b /tmp/cj $B/api/sessions | jq -c '{active: (.active|length), history: [.history[].event] | unique}')"
jq -c '{cpu, mem: .mem.used, disks: (.disks|length), host, time}' $WEB_DIR/data/system.json; jq -c '[.table.rows[] | .[0:3]]' $WEB_DIR/data/docker.json
jq -c '.tables | map_values(.rows | length)' $WEB_DIR/data/security.json; jq -c '.tables | map_values(.rows | length)' $WEB_DIR/data/logs.json; jq -c '.facts, (.tables | map_values(.rows | length))' $WEB_DIR/data/maintenance.json
jq -c '.items' $WEB_DIR/data/problems.json; jq -c '.logs | keys' $WEB_DIR/data/container_logs.json
echo "revoke: "; web_revoke all; sleep 2; echo "after revoke (want 401): $(c -b /tmp/cj $B/api/me)"
ps -o user=,args= -C python3 | head -2; systemd-analyze security $WEB_UNIT 2>/dev/null | tail -1
sudo -u $WEB_USER cat /etc/shadow >/dev/null 2>&1 && echo "BAD: web user reads shadow" || echo "web user cannot read /etc/shadow"
sudo -u $WEB_USER docker ps >/dev/null 2>&1 && echo "BAD: web user uses docker" || echo "web user cannot use docker"
ps -o pcpu=,rss= -C python3; top -b -n1 -p $(systemctl show -p MainPID --value $WEB_COLLECT_UNIT) | tail -1 | awk '{print "collector cpu", $9, "%"}'
echo "=== uninstall"
PW='Correct-horse-battery-9'; login(){ curl -s -o /dev/null -w '%{http_code}' -X POST -d "{\"username\":\"admin\",\"password\":\"$PW\"}" "http://127.0.0.1:$(web_port)/api/login"; }
do_web_install >/dev/null 2>&1; printf '%s' "$PW" | do_web_user_set admin
do_web_uninstall keep >/dev/null 2>&1
if ! systemctl cat server-manager-web >/dev/null 2>&1 && [[ ! -d $WEB_LIB ]] && grep -q '^admin:' "$WEB_USERS_FILE" 2>/dev/null; then
  do_web_install >/dev/null 2>&1; sleep 2; [[ $(login) == 200 ]] && echo "ok   keep" || echo "FAIL keep: old password refused after reinstall"
else echo "FAIL keep: $(systemctl cat server-manager-web >/dev/null 2>&1 && echo unit-left) $([[ -d $WEB_LIB ]] && echo files-left) $(grep -c '^admin:' "$WEB_USERS_FILE" 2>/dev/null || echo accounts-gone)"; fi
do_web_uninstall purge >/dev/null 2>&1
if [[ -z $(web_leftovers 2>/dev/null) ]] && ! getent passwd srvmgr-web >/dev/null && ! port_in_use 8765 && type web_leftovers >/dev/null 2>&1; then echo "ok   purge"; else echo "FAIL purge: $(web_leftovers 2>&1 | paste -sd,)"; fi
do_web_install >/dev/null 2>&1; printf '%s' "$PW" | do_web_user_set admin; rm -f "$WEB_LIB/VERSION"
bash /home/ubuntu/new.sh install >/dev/null 2>&1; sleep 2
[[ $(web_version 2>/dev/null) == "$SM_VERSION" && $(login) == 200 ]] && echo "ok   old version" || echo "FAIL old version: version=$(web_version 2>&1) login=$(login)"
do_web_uninstall purge >/dev/null 2>&1; userdel srvmgr-web 2>/dev/null; useradd --system --no-create-home --shell /usr/sbin/nologin srvmgr-web; install -d "$WEB_STATE"
l1=$(uninstall_list 2>/dev/null | grep -c '^webui:dashboard'); /usr/local/sbin/server-manager web-uninstall purge >/tmp/wu.out 2>&1; rc=$?
if (( l1 == 1 && rc == 0 )) && ! getent passwd srvmgr-web >/dev/null && [[ ! -d $WEB_STATE ]]; then echo "ok   leftovers only"
else echo "FAIL leftovers only: listed=$l1 rc=$rc user=$(getent passwd srvmgr-web | cut -d: -f1) state=$([[ -d $WEB_STATE ]] && echo left) $(tail -2 /tmp/wu.out | tr '\n' ' ')"; fi
