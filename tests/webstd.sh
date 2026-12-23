#!/bin/bash
# Tests of Check standard and its fixes, run as root on a test VM next to new.sh: sudo bash webstd.sh
cd /home/ubuntu || exit 1
. ./new.sh
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
have docker || do_install_docker >/dev/null 2>&1
state(){ std_check "$1" 2>/dev/null | awk -F'\t' -v r="$2" '$2 == r { print $1 }'; }
line(){ std_check "$1" 2>/dev/null | awk -F'\t' -v r="$2" '$2 == r { print $3 }'; }
cleanup(){ for a in ws-a ws-b ws-c; do dc $a down >/dev/null 2>&1; rm -rf "${APPS_DIR:?}/$a"; rm -f "$LIMITS_DIR/$a.conf" "$LIMITS_DIR/$a.restart"; done; }
cleanup

# An app that breaks most rules
mkdir -p "$APPS_DIR/ws-a"
printf 'services:\n  web:\n    image: nginx:alpine\n    ports: ["18131:80"]\n' >"$APPS_DIR/ws-a/docker-compose.yml"
printf 'DATABASE_URL=postgres://u:p@sm-postgres:5432/x\r\n' >"$APPS_DIR/ws-a/.env"; chmod 644 "$APPS_DIR/ws-a/.env"
app_action start ws-a >/dev/null 2>&1
[[ $(state ws-a compose) == OK ]] && ok "compose ok" || bad "compose ok" "$(std_check ws-a 2>&1)"
[[ $(state ws-a port) == NOTE && $(line ws-a port) == *127.0.0.1:18131:80* ]] && ok "port public" || bad "port public" "$(state ws-a port) $(line ws-a port)"
[[ $(state ws-a appport) == NOTE ]] && ok "appport missing" || bad "appport missing" "$(state ws-a appport)"
[[ $(state ws-a restart) == FIX ]] && ok "restart fix" || bad "restart fix" "$(state ws-a restart)"
[[ $(state ws-a health) == NOTE ]] && ok "health note" || bad "health note" "$(state ws-a health)"
[[ $(state ws-a env) == FIX ]] && ok "env fix" || bad "env fix" "$(state ws-a env)"
if pg_installed; then [[ $(state ws-a database) == FIX ]] && ok "database fix" || bad "database fix" "$(state ws-a database) $(line ws-a database)"; else echo "skip database fix (no PostgreSQL)"; fi
[[ $(app_env ws-a DATABASE_URL) == "postgres://u:p@sm-postgres:5432/x" ]] && ok "crlf" || bad "crlf" "$(app_env ws-a DATABASE_URL | od -c | head -n 2)"
n=$(std_check ws-a | awk -F'\t' '$1 != "OK"' | wc -l)
[[ $(std_problems ws-a) == "$n" ]] && ok "problems count" || bad "problems count" "$(std_problems ws-a) vs $n"

do_std_fix ws-a >/dev/null 2>&1
p=$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$(docker ps -q --filter label=com.docker.compose.project=ws-a | head -n 1)")
[[ $p == unless-stopped && $(state ws-a restart) == OK ]] && ok "fix restart" || bad "fix restart" "$p $(state ws-a restart)"
[[ $(stat -c '%a %U' "$APPS_DIR/ws-a/.env") == "600 root" ]] && ok "fix env" || bad "fix env" "$(stat -c '%a %U' "$APPS_DIR/ws-a/.env")"
if pg_installed; then pg_app_connected ws-a && ok "fix database" || bad "fix database"; do_pg_disconnect_app ws-a >/dev/null 2>&1; fi
grep -q 'restart: unless-stopped' "$APPS_DIR/ws-a/compose.override.yml" 2>/dev/null && ok "override kept with only restart" || bad "override kept with only restart" "$(cat "$APPS_DIR/ws-a/compose.override.yml" 2>&1)"
do_set_limit ws-a web 64M >/dev/null 2>&1
grep -q 'restart: unless-stopped' "$APPS_DIR/ws-a/compose.override.yml" && grep -q 'mem_limit: 64m' "$APPS_DIR/ws-a/compose.override.yml" && ok "limit still works" || bad "limit still works" "$(cat "$APPS_DIR/ws-a/compose.override.yml")"

# An app that follows the standard
mkdir -p "$APPS_DIR/ws-b"
cat >"$APPS_DIR/ws-b/docker-compose.yml" <<'EOF'
services:
  web:
    image: nginx:alpine
    restart: unless-stopped
    ports: ["127.0.0.1:${APP_PORT}:80"]
    healthcheck:
      test: ["CMD", "wget", "-q", "-O", "/dev/null", "http://127.0.0.1/"]
EOF
( umask 077; echo APP_PORT=18132 >"$APPS_DIR/ws-b/.env" )
app_action start ws-b >/dev/null 2>&1
std_check ws-b | grep -q '^FIX' && bad "clean app" "$(std_check ws-b)" || ok "clean app"
[[ $(state ws-b port) == OK && $(state ws-b appport) == OK && $(state ws-b health) == OK ]] && ok "clean rules ok" || bad "clean rules ok" "$(std_check ws-b)"

# Its own database network (like mygoal)
mkdir -p "$APPS_DIR/ws-c"
printf 'services:\n  web:\n    image: nginx:alpine\n    restart: unless-stopped\n    networks: [shared-db]\nnetworks:\n  shared-db:\n    external: true\n    name: sm-postgres_default\n' >"$APPS_DIR/ws-c/docker-compose.yml"
( umask 077; echo 'DATABASE_URL=postgres://u:p@sm-postgres:5432/x' >"$APPS_DIR/ws-c/.env" )
[[ $(state ws-c database) == NOTE && $(line ws-c database) == *sm-postgres_default* ]] && ok "own db network note" || bad "own db network note" "$(state ws-c database) $(line ws-c database)"
cleanup
