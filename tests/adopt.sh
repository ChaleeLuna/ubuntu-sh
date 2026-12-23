#!/bin/bash
# Tests of adopting compose projects into /opt/apps, run as root on a test VM next to new.sh: sudo bash adopt.sh
cd /home/ubuntu || exit 1
. ./new.sh
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
have docker || do_install_docker >/dev/null 2>&1
cleanup(){ for p in ad-p ad-q; do docker compose -p $p down -v >/dev/null 2>&1; dc_name $p down -v >/dev/null 2>&1; rm -rf "/srv/$p" "${APPS_DIR:?}/$p"; done; rm -f /srv/ad-q-extra.env; }
cleanup

mkdir -p /srv/ad-p
printf 'services:\n  web:\n    image: nginx:alpine\n    restart: unless-stopped\n    volumes: [data:/data]\nvolumes:\n  data:\n' >/srv/ad-p/docker-compose.yml
( cd /srv/ad-p && docker compose -p ad-p up -d >/dev/null 2>&1 )
docker compose -p ad-p -f /srv/ad-p/docker-compose.yml exec -T web sh -c 'echo 1 > /data/keep'
do_adopt ad-p /srv/ad-p/docker-compose.yml >/dev/null 2>&1
[[ -d $APPS_DIR/ad-p && ! -e /srv/ad-p ]] && app_exists ad-p && ok "adopt moves" || bad "adopt moves" "$(ls /srv "$APPS_DIR")"
[[ $(dc ad-p exec -T web cat /data/keep 2>/dev/null) == 1 ]] && ok "volume kept" || bad "volume kept"
[[ $(project_state ad-p) == running* ]] && ok "running" || bad "running" "$(project_state ad-p)"

adopt_check x /root/docker-compose.yml 2>/dev/null && bad "refuse home root" || ok "refuse home root"
adopt_check x /home/ubuntu/docker-compose.yml 2>/dev/null && bad "refuse home folder" || ok "refuse home folder"
adopt_check x /srv/docker-compose.yml 2>/dev/null && bad "refuse scan dir" || ok "refuse scan dir"
mkdir -p /srv/ad-q; printf 'services:\n  web:\n    image: nginx:alpine\n    env_file: ../ad-q-extra.env\n' >/srv/ad-q/docker-compose.yml; echo A=1 >/srv/ad-q-extra.env
adopt_check ad-p /srv/ad-q/docker-compose.yml 2>/dev/null && bad "refuse existing" || ok "refuse existing"
adopt_check 'Bad Name' /srv/ad-q/docker-compose.yml 2>/dev/null && bad "refuse bad name" || ok "refuse bad name"
printf 'services: {}\n' >/srv/ad-q/compose.dev.yml
adopt_check ad-q /srv/ad-q/compose.dev.yml 2>/dev/null && bad "refuse other file name" || ok "refuse other file name"

# Fails after the move (../ad-q-extra.env is not there any more): goes back
( cd /srv/ad-q && docker compose -p ad-q up -d >/dev/null 2>&1 )
do_adopt ad-q /srv/ad-q/docker-compose.yml >/dev/null 2>&1 && bad "rollback" "adopt succeeded" ||
  { [[ -f /srv/ad-q/docker-compose.yml && ! -e $APPS_DIR/ad-q && $(project_state ad-q) == running* ]] && ok "rollback" || bad "rollback" "$(ls /srv/ad-q "$APPS_DIR" 2>&1 | paste -sd' ') $(project_state ad-q)"; }
cleanup
