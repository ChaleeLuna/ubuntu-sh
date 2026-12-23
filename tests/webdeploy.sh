#!/bin/bash
# Tests of deploy (build) and deploy from a source folder, run as root on a test VM next to new.sh: sudo bash webdeploy.sh
cd /home/ubuntu || exit 1
. ./new.sh
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
have docker || do_install_docker >/dev/null 2>&1
A=wd-a D=$APPS_DIR/wd-a S=/opt/action-runner/r1/_work/wd/wd
label(){ docker inspect -f '{{index .Config.Labels "v"}}' "$(docker ps -q --filter label=com.docker.compose.project=$A | head -n 1)" 2>/dev/null; }
cleanup(){ dc $A down --rmi local >/dev/null 2>&1; rm -rf "${D:?}" /opt/action-runner/r1 /tmp/wd-src; }
cleanup
mkdir -p "$D/data" "$S/src"
printf 'services:\n  web:\n    build: .\n    restart: unless-stopped\n    volumes:\n      - ./data:/data\n' >"$D/docker-compose.yml"
printf 'FROM nginx:alpine\n' >"$D/Dockerfile"; echo KEEP=1 >"$D/.env"; echo x >"$D/data/x"
app_action start $A >/dev/null 2>&1

# Deploy builds
printf 'FROM nginx:alpine\nLABEL v=2\n' >"$D/Dockerfile"
app_action deploy $A >/dev/null 2>&1; [[ $(label) == 2 ]] && ok "deploy builds" || bad "deploy builds" "label $(label)"
printf 'FROM nginx:alpine\nLABEL v=3\n' >"$D/Dockerfile"
app_action redeploy $A >/dev/null 2>&1; [[ $(label) == 3 ]] && ok "redeploy = deploy" || bad "redeploy = deploy" "label $(label)"

# Sync from a source folder
printf '# managed\nservices: {}\n' >"$D/compose.override.yml"; printf '%s\n' "# Managed by server-manager: memory limits" "services: {}" >"$D/compose.override.yml"
cp "$D/docker-compose.yml" "$S/"; printf 'FROM nginx:alpine\nLABEL v=4\n' >"$S/Dockerfile"; echo OTHER=1 >"$S/.env"
echo new >"$S/src/new.txt"; echo old >"$D/old.txt"; ln -s /etc "$S/lnk"; chmod 644 "$S/src/new.txt"
do_app_sync $A "$S" >/dev/null 2>&1
[[ -f $D/src/new.txt ]] && ok "sync copies code" || bad "sync copies code"
[[ ! -e $D/old.txt ]] && ok "sync deletes removed files" || bad "sync deletes removed files"
[[ $(cat "$D/.env") == KEEP=1 ]] && ok "sync keeps .env" || bad "sync keeps .env" "$(cat "$D/.env")"
[[ -f $D/data/x ]] && ok "sync keeps bind data" || bad "sync keeps bind data"
[[ -f $D/compose.override.yml ]] && ok "sync keeps override" || bad "sync keeps override"
[[ -L $D/lnk ]] && ok "symlink stays a link" || bad "symlink stays a link"
[[ $(stat -c %U "$D/src/new.txt") == root && $(stat -c %a "$D") == 750 && -z $(find "$D/src" "$D/Dockerfile" "$D/docker-compose.yml" -perm -o=r | head -n 1) ]] && ok "owner root" || bad "owner root" "$(stat -c '%U %a' "$D/src/new.txt" "$D") $(find "$D/src" "$D/Dockerfile" -perm -o=r | head -n 3)"
mkdir -p /tmp/wd-src; echo hi >/tmp/wd-src/readme
if ! do_app_sync $A /tmp/wd-src >/dev/null 2>&1 && [[ -f $D/docker-compose.yml ]]; then ok "no compose refused"; else bad "no compose refused"; fi

# Unknown data folders (the compose file does not resolve): nothing is copied
B=$APPS_DIR/wd-b; rm -rf "$B" /tmp/wd-srcb; mkdir -p "$B/store" /tmp/wd-srcb
printf 'services:\n  web:\n    image: nginx:alpine\n    environment:\n      X: ${NEEDED:?set NEEDED}\n    volumes:\n      - ./store:/s\n' >"$B/docker-compose.yml"; echo 1 >"$B/store/x"
printf 'services:\n  web:\n    image: nginx:alpine\n' >/tmp/wd-srcb/docker-compose.yml
if ! do_app_sync wd-b /tmp/wd-srcb >/dev/null 2>&1 && [[ -f $B/store/x ]]; then ok "unresolved compose refused"; else bad "unresolved compose refused" "$(ls "$B")"; fi
rm -rf "$B" /tmp/wd-srcb

# A failed build keeps the old containers
id1=$(docker ps -q --filter label=com.docker.compose.project=$A)
printf 'FROM nginx:alpine\nRUN false\n' >"$D/Dockerfile"
if ! app_action deploy $A >/dev/null 2>&1 && [[ $(docker ps -q --filter label=com.docker.compose.project=$A) == "$id1" && -n $id1 ]]; then ok "failed build keeps old"; else bad "failed build keeps old" "$id1"; fi

# Who may pass a source folder
mkdir -p /opt/action-runner/r1/_work/x/x
( ROLE=deploy SUDO_USER=github-runner; deploy_source_ok /opt/action-runner/r1/_work/x/x ) && ok "runner source ok" || bad "runner source ok"
( ROLE=deploy SUDO_USER=github-runner; deploy_source_ok /tmp/wd-src ) && bad "runner other source refused" || ok "runner other source refused"
( ROLE=deploy SUDO_USER=github-runner; deploy_source_ok /opt/action-runner/r1/_work/../../../etc ) && bad "runner dotdot refused" || ok "runner dotdot refused"
( ROLE=deploy SUDO_USER=bob; deploy_source_ok /opt/action-runner/r1/_work/x/x ) && bad "deploy user refused" || ok "deploy user refused"
( ROLE=admin; deploy_source_ok /tmp/wd-src ) && ok "admin ok" || bad "admin ok"
echo marker >"$S/marker"
( ROLE=deploy SUDO_USER=bob; cli_app deploy $A "$S" >/dev/null 2>&1; exit $? ); rc=$?
[[ $rc == 2 && ! -e $D/marker ]] && ok "cli refuses deploy user" || bad "cli refuses deploy user" "rc $rc"

# The runner may call server-manager through sudo
if id github-runner >/dev/null 2>&1; then
  runner_deploy_access >/dev/null 2>&1
  id -nG github-runner | tr ' ' '\n' | grep -qx "$DEPLOY_GROUP" && [[ -f $DEPLOY_SUDOERS ]] && id -nG github-runner | grep -qw docker && ok "runner joins deploy group" || bad "runner joins deploy group" "$(id -nG github-runner)"
else bad "runner joins deploy group" "no github-runner user on this VM"; fi
cleanup
