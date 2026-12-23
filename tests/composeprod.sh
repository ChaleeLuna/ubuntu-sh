#!/bin/bash
# Tests of apps whose compose file is docker-compose.prod.yml, run as root on a test VM next to new.sh: sudo bash composeprod.sh
cd /home/ubuntu || exit 1
. ./new.sh
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
have docker || do_install_docker >/dev/null 2>&1
envof(){ docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$(docker ps -q --filter "label=com.docker.compose.project=$1" | head -n 1)" 2>/dev/null | sed -n "s/^$2=//p"; }
for a in cp-only cp-both cp-env; do dc "$a" down >/dev/null 2>&1; rm -rf "${APPS_DIR:?}/$a"; done

# Only a prod file
mkdir -p "$APPS_DIR/cp-only"; printf 'services:\n  web:\n    image: nginx:alpine\n    environment:\n      STAGE: prod\n' >"$APPS_DIR/cp-only/docker-compose.prod.yml"
[[ $(compose_file "$APPS_DIR/cp-only") == "$APPS_DIR/cp-only/docker-compose.prod.yml" ]] && ok "finds the prod file" || bad "finds the prod file" "$(compose_file "$APPS_DIR/cp-only")"
grep -qx cp-only <<<"$(list_apps)" && ok "listed as an app" || bad "listed as an app"
app_action start cp-only >/dev/null 2>&1; [[ $(envof cp-only STAGE) == prod ]] && ok "starts from the prod file" || bad "starts from the prod file" "$(app_action status cp-only 2>&1)"

# Base and prod: prod is layered on top
mkdir -p "$APPS_DIR/cp-both"
printf 'services:\n  web:\n    image: nginx:alpine\n    environment:\n      STAGE: base\n      KEEP: yes\n' >"$APPS_DIR/cp-both/docker-compose.yml"
printf 'services:\n  web:\n    environment:\n      STAGE: prod\n' >"$APPS_DIR/cp-both/docker-compose.prod.yml"
[[ $(compose_files "$APPS_DIR/cp-both") == "docker-compose.yml:docker-compose.prod.yml" ]] && ok "base then prod" || bad "base then prod" "$(compose_files "$APPS_DIR/cp-both")"
app_action start cp-both >/dev/null 2>&1; [[ $(envof cp-both STAGE) == prod && $(envof cp-both KEEP) == yes ]] && ok "prod overrides base" || bad "prod overrides base" "$(envof cp-both STAGE) $(envof cp-both KEEP)"

# COMPOSE_FILE in .env decides
mkdir -p "$APPS_DIR/cp-env"
printf 'services:\n  web:\n    image: nginx:alpine\n    environment:\n      STAGE: base\n' >"$APPS_DIR/cp-env/docker-compose.yml"
printf 'services:\n  web:\n    environment:\n      STAGE: staging\n' >"$APPS_DIR/cp-env/docker-compose.staging.yml"
printf 'services:\n  web:\n    environment:\n      STAGE: prod\n' >"$APPS_DIR/cp-env/docker-compose.prod.yml"
printf 'COMPOSE_FILE="docker-compose.yml:docker-compose.staging.yml"\n' >"$APPS_DIR/cp-env/.env"
app_action start cp-env >/dev/null 2>&1; [[ $(envof cp-env STAGE) == staging ]] && ok "COMPOSE_FILE in .env" || bad "COMPOSE_FILE in .env" "$(envof cp-env STAGE)"

# The generated override still applies (memory limit)
do_set_limit cp-only web 64M >/dev/null 2>&1 || bad "set limit" "$(do_set_limit cp-only web 64M 2>&1)"
app_action start cp-only >/dev/null 2>&1
m=$(docker inspect -f '{{.HostConfig.Memory}}' "$(docker ps -q --filter label=com.docker.compose.project=cp-only | head -n 1)")
[[ $m == 67108864 && $(envof cp-only STAGE) == prod ]] && ok "override with the prod file" || bad "override with the prod file" "memory $m, $(ls "$APPS_DIR/cp-only")"

do_set_limit cp-env web 64M >/dev/null 2>&1; app_action start cp-env >/dev/null 2>&1
m=$(docker inspect -f '{{.HostConfig.Memory}}' "$(docker ps -q --filter label=com.docker.compose.project=cp-env | head -n 1)")
[[ $m == 67108864 && $(envof cp-env STAGE) == staging ]] && ok "override with COMPOSE_FILE" || bad "override with COMPOSE_FILE" "memory $m"

# The override comes last, and can be left out
[[ $(compose_files "$APPS_DIR/cp-only") == "docker-compose.prod.yml:compose.override.yml" ]] && ok "override listed last" || bad "override listed last" "$(compose_files "$APPS_DIR/cp-only")"
[[ $(compose_files "$APPS_DIR/cp-only" base) == "docker-compose.prod.yml" ]] && ok "without the override" || bad "without the override"

for a in cp-only cp-both cp-env; do dc "$a" down >/dev/null 2>&1; rm -rf "${APPS_DIR:?}/$a"; rm -f "$LIMITS_DIR/$a.conf"; done
