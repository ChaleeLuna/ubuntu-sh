#!/bin/bash
# Tests of dashboard 2 (accounts, remembered sign-in, health facts), run as root on a test VM next to new.sh:
#   sudo bash dashboard2.sh
cd /home/ubuntu || exit 1
. ./new.sh
install -m 755 new.sh "$BIN_PATH"
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
PW='Correct-horse-battery-9' PW2='Another-good-pass-1'
hash(){ python3 -c 'import hashlib,os,sys; s=os.urandom(16); print("pbkdf2_sha256$600000$%s$%s" % (s.hex(), hashlib.pbkdf2_hmac("sha256", sys.argv[1].encode(), s, 600000).hex()))' "$1"; }
B(){ echo "http://127.0.0.1:$(web_port)"; }
# login PASSWORD [remember] [cookie jar]
login(){ curl -s -o /dev/null -w '%{http_code}' -c "${3:-/dev/null}" -X POST -H 'Content-Type: application/json' \
  -d "{\"username\":\"admin\",\"password\":\"$1\",\"remember\":${2:-false}}" "$(B)/api/login"; }
waitweb(){ for _ in $(seq 30); do curl -s -o /dev/null "$(B)/" && return 0; sleep .5; done; return 1; }

echo "=== users file"
do_web_install >/dev/null 2>&1
# A server set up by 2.5.0: the accounts are in $WEB_DIR/users
rm -f "$WEB_STATE/users"; echo "admin:$(hash "$PW")" >"$WEB_DIR/users"; chown "root:$WEB_USER" "$WEB_DIR/users"; chmod 640 "$WEB_DIR/users"
do_web_install >/dev/null 2>&1; waitweb
r=$(login "$PW")
if [[ -f $WEB_STATE/users && ! -e $WEB_DIR/users && $(stat -c '%U %a' "$WEB_STATE/users") == "$WEB_USER 600" && $r == 200 ]]; then ok "users moved"
else bad "users moved" "state file $(stat -c '%U %a' "$WEB_STATE/users" 2>&1), old $(ls "$WEB_DIR/users" 2>&1), login $r"; fi
printf '%s' "$PW" | do_web_user_set bob >/dev/null 2>&1
grep -q '^bob:pbkdf2_sha256' "$WEB_STATE/users" && [[ $(stat -c '%U %a' "$WEB_STATE/users") == "$WEB_USER 600" ]] && [[ $(web_users | paste -sd' ') == "admin bob" ]] \
  && ok "menu user set" || bad "menu user set" "$(stat -c '%U %a' "$WEB_STATE/users") users: $(web_users | paste -sd' ')"
before=$(grep '^admin:' "$WEB_STATE/users"); login "$PW" false /tmp/cj >/dev/null
r=$(curl -s -o /dev/null -w '%{http_code}' -b /tmp/cj -X POST -H 'Content-Type: application/json' -d "{\"current\":\"$PW\",\"new\":\"$PW2\"}" "$(B)/api/password")
after=$(grep '^admin:' "$WEB_STATE/users"); r2=$(login "$PW2")
[[ $r == 200 && $before != "$after" && $r2 == 200 ]] && ok "web password change" || bad "web password change" "change $r, login with new $r2"
printf '%s' "$PW" | do_web_user_set admin >/dev/null 2>&1
login "$PW" true /tmp/cj >/dev/null; web_revoke admin; waitweb; sleep 1
r=$(curl -s -o /dev/null -w '%{http_code}' -b /tmp/cj "$(B)/api/me")
[[ $r == 401 ]] && ok "revoke remembered" || bad "revoke remembered" "me after revoke: $r"

echo "=== health facts"
# A user who signs in over SSH with a key (also used by the SSH alert tests)
id t1 >/dev/null 2>&1 || useradd -m -s /bin/bash t1
[[ -f /root/t1key ]] || ssh-keygen -q -t ed25519 -N '' -f /root/t1key
install -d -m 700 -o t1 -g t1 /home/t1/.ssh; install -m 600 -o t1 -g t1 /root/t1key.pub /home/t1/.ssh/authorized_keys
ssh -i /root/t1key -o StrictHostKeyChecking=no -o BatchMode=yes t1@127.0.0.1 sleep 25 >/dev/null 2>&1 & SSHP=$!; sleep 3
log_period() { echo "24 hours"; }
web_sys; web_docker; web_security; web_maintenance
D=$WEB_DIR/data
jq -e '.uptime | type == "number" and . > 0' $D/system.json >/dev/null && ok "system uptime" || bad "system uptime"
jq -e '.load_verdict | IN("normal", "busy", "overloaded")' $D/system.json >/dev/null && ok "load verdict" || bad "load verdict" "$(jq -c .load_verdict $D/system.json)"
jq -e '[.disks[] | .inodes_pct] | any(type == "number")' $D/system.json >/dev/null && ok "inodes" || bad "inodes" "$(jq -c '.disks[0]' $D/system.json)"
jq -e '.facts | has("cert_days_min")' $D/maintenance.json >/dev/null && ok "maintenance facts" || bad "maintenance facts" "$(jq -c .facts $D/maintenance.json)"
jq -e '.tables.ssh_now.columns == ["USER", "FROM", "SINCE"] and ([.tables.ssh_now.rows[] | select(.[0] == "t1")] | length >= 1)' $D/security.json >/dev/null \
  && ok "ssh now" || bad "ssh now" "$(jq -c .tables.ssh_now $D/security.json)"
docker inspect crashy >/dev/null 2>&1 || docker run -d --name crashy --restart on-failure:2 alpine sh -c 'exit 3' >/dev/null 2>&1; sleep 5; web_docker
jq -e '.table.columns[-3:-1] == ["HEALTH", "RESTARTS"] and ([.table.rows[] | select(.[0] == "crashy") | .[-2] | tonumber] | .[0] >= 1)' $D/docker.json >/dev/null \
  && ok "docker health" || bad "docker health" "$(jq -c '.table.columns, [.table.rows[] | select(.[0] == "crashy")]' $D/docker.json)"
kill $SSHP 2>/dev/null

echo "=== backup"
# The system backup must carry the dashboard accounts where they now live
declare -f bk_system | grep -q 'var/lib/server-manager/web-state/users' && ok "backup has accounts" || bad "backup has accounts" "bk_system does not list web-state/users"

echo "=== config"
do_save_job t3 root "30 3 * * *" "echo hello" >/dev/null 2>&1; do_run_job t3 >/dev/null 2>&1
have ufw || apt_install ufw >/dev/null 2>&1
web_config
C=$WEB_DIR/data/config.json
cols(){ jq -c ".tables.$1.columns" $C; }
want='{"jobs":["NAME","SCHEDULE","USER","STATE","LAST RUN","RESULT"],"cron_other":["SOURCE","SCHEDULE","USER","COMMAND"],"timers":["TIMER","NEXT","LAST","SERVICE"],
"ufw":["NUMBER","TO","ACTION","FROM"],"ssh":["SETTING","VALUE"],"jails":["JAIL","BANNED","FAILED NOW","BANTIME","MAXRETRY"],"users":["USER","UID","GROUPS","SHELL","LAST LOGIN"],
"sites":["WEBSITE","TYPE","TARGET","SSL"],"images":["REPOSITORY","TAG","SIZE","CREATED"],"volumes":["NAME","DRIVER","SIZE"],"networks":["NAME","DRIVER","SCOPE"],
"databases":["DATABASE","SIZE","OWNER"],"tailscale":["NAME","IP","OS","ONLINE"],"tunnel":["HOSTNAME","SERVICE","SOURCE"],"ts_serve":["URL","TARGET"]}'
jq -e --argjson w "$want" '.tables | to_entries | map({key, value: .value.columns}) | from_entries == $w' $C >/dev/null && ok "config tables" || bad "config tables" "$(jq -c '.tables | map_values(.columns)' $C | cut -c1-300)"
jq -e '[.tables.jobs.rows[] | select(.[0] == "t3" and .[1] == "30 3 * * *" and .[5] == "ok")] | length == 1' $C >/dev/null && ok "jobs" || bad "jobs" "$(jq -c .tables.jobs.rows $C)"
jq -e '(.facts.ufw | IN("active", "inactive")) and ([.tables.ssh.rows[] | .[0]] | index("port") != null) and ([.tables.timers.rows[]] | length > 3)' $C >/dev/null \
  && ok "ufw ssh timers" || bad "ufw ssh timers" "$(jq -c '{f: .facts, ssh: .tables.ssh.rows[0:2], t: (.tables.timers.rows | length)}' $C)"
jq -e '[.tables.users.rows[] | .[0]] | index("t1") != null' $C >/dev/null && jq -e '[.tables.sites.rows[] | .[0]] | index("demo.test") != null' $C >/dev/null \
  && jq -e '(.tables.images.rows | length) > 0 and (.tables.networks.rows | length) > 0' $C >/dev/null && ok "users sites docker" || bad "users sites docker" "$(jq -c '.tables | map_values(.rows | length)' $C)"
rm -f $C; ( have(){ case $1 in docker|ufw|tailscale|fail2ban-client|nginx) return 1 ;; esac; command -v "$1" >/dev/null 2>&1; }; web_config )
jq -e '(.tables.images.rows | length) == 0 and (.tables.ufw.rows | length) == 0 and (.tables.tailscale.rows | length) == 0 and (.tables.jails.rows | length) == 0' $C >/dev/null \
  && ok "bare server" || bad "bare server" "$(ls -l $C 2>&1)"
do_remove_job t3
printf '{"time":%s,"ok":true,"down":93500000,"up":41200000,"ping":12.3,"server":"TestNet, Bangkok","isp":"X"}\n' "$EPOCHSECONDS" >"$SPEED_FILE"; web_speed
jq -e '.latest.down == 93500000 and .table.columns == ["TIME","DOWN","UP","PING","SERVER","RESULT"] and .table.rows[0][1] == "93.5 Mbit/s"' $WEB_DIR/data/speedtest.json >/dev/null \
  && ok "speedtest json" || bad "speedtest json" "$(cat $WEB_DIR/data/speedtest.json 2>&1 | cut -c1-300)"
