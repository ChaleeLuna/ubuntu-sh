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
