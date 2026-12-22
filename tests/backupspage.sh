#!/bin/bash
# Tests of the data behind the dashboard's Backups page, run as root on a test VM next to new.sh:
#   sudo bash backupspage.sh
cd /home/ubuntu || exit 1
. ./new.sh
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
id "$WEB_USER" >/dev/null 2>&1 || do_web_install >/dev/null 2>&1     # web_put needs the dashboard user
D=$WEB_DIR/data
# The real backups and database schedules of this VM are put aside and brought back at the end
[[ -e $BACKUP_DIR ]] && mv "$BACKUP_DIR" /root/backups.keep
[[ -f $PG_AUTO_CONF ]] && mv "$PG_AUTO_CONF" /root/pgauto.keep
install -d -m 700 "$BACKUP_DIR"
mk(){ # seconds-ago files... ; prints the timestamp
  local ts; ts=$(date -d "@$(( EPOCHSECONDS - $1 ))" +%Y%m%d-%H%M%S); shift
  install -d -m 700 "$BACKUP_DIR/$ts"; for f in "$@"; do head -c 2048 /dev/urandom >"$BACKUP_DIR/$ts/$f"; done; echo "$ts"
}
old=$(mk $(( 5 * 86400 )) web.tar.gz.gpg)
bad1=$(mk $(( 2 * 86400 )) vol_data.gpg); echo "upload to Google Drive" >"$BACKUP_DIR/$bad1/FAILED"
good=$(mk 3600 vol_data.gpg app_shop.gpg config.tar.gz.gpg pg_shop.dump.gpg)
mkdir -p "$(dirname "$PG_AUTO_CONF")"; echo "shop.TIME=03:00" >"$PG_AUTO_CONF"

echo "=== categories"
web_backups
j=$D/backups.json
jq -e --argjson g "$(ts_epoch "$good")" --argjson o "$(ts_epoch "$old")" '[.categories[] | [.name, .last]] ==
  [["Docker", $g], ["Websites", $o], ["Server settings", $g], ["Database shop", $g]]' "$j" >/dev/null \
  && ok "categories" || bad "categories" "$(jq -c '[.categories[] | [.name, .last]]' "$j" 2>&1)"
jq -e '[.categories[] | .schedule] | .[3] == "daily at 03:00" and all(type == "string")' "$j" >/dev/null \
  && ok "schedules" || bad "schedules" "$(jq -c '[.categories[] | .schedule]' "$j" 2>&1)"

echo "=== history"
jq -e '.history.columns == ["TIME", "CONTENTS", "SIZE", "RESULT"] and (.history.rows | length) == 3' "$j" >/dev/null \
  && ok "history table" || bad "history table" "$(jq -c '.history' "$j" 2>&1)"
jq -e --arg g "$(ts_text "$good")" '.history.rows[0][0:2] == [$g, "Docker, Server settings, Database shop"] and .history.rows[0][3] == "ok"' "$j" >/dev/null \
  && ok "history ok row" || bad "history ok row" "$(jq -c '.history.rows[0]' "$j" 2>&1)"
jq -e '.history.rows[1][3] == "failed: upload to Google Drive" and .history.rows[2][1] == "Websites"' "$j" >/dev/null \
  && ok "history failed row" || bad "history failed row" "$(jq -c '.history.rows[1:]' "$j" 2>&1)"
# A backup that is still being written carries the FAILED marker until it ends
run=$(mk 5 MANIFEST); echo "Backup did not finish" >"$BACKUP_DIR/$run/FAILED"
( exec 9>/run/lock/server-manager-backup.lock; flock 9; sleep 20 ) & L=$!; sleep 1
web_backups
jq -e '.history.rows[0][3] == "running"' "$j" >/dev/null && ok "running backup" || bad "running backup" "$(jq -c '.history.rows[0]' "$j")"
kill $L 2>/dev/null; wait $L 2>/dev/null
web_backups
jq -e '.history.rows[0][3] == "failed: Backup did not finish"' "$j" >/dev/null && ok "unfinished backup" || bad "unfinished backup" "$(jq -c '.history.rows[0]' "$j")"

echo "=== storage"
jq -e --arg d "$BACKUP_DIR" '.store.dir == $d and (.store.used | type == "number" and . > 8000) and .store.keep_days == 7 and (.store.gdrive == null or (.store.gdrive | type == "string"))' "$j" >/dev/null \
  && ok "storage" || bad "storage" "$(jq -c '.store' "$j" 2>&1)"
web_maintenance
jq -e '.tables | has("backups") | not' "$D/maintenance.json" >/dev/null && ok "moved out of maintenance" || bad "moved out of maintenance" "$(jq -c '.tables | keys' "$D/maintenance.json")"

echo "=== nothing yet"
rm -rf "${BACKUP_DIR:?}"; rm -f "$PG_AUTO_CONF"
web_backups
jq -e '(.categories | length) == 3 and all(.categories[]; .last == null) and .history.rows == [] and .store.used == 0' "$j" >/dev/null \
  && ok "no backups" || bad "no backups" "$(jq -c . "$j" 2>&1)"

rm -rf "${BACKUP_DIR:?}"
[[ -e /root/backups.keep ]] && mv /root/backups.keep "$BACKUP_DIR"
[[ -f /root/pgauto.keep ]] && mv /root/pgauto.keep "$PG_AUTO_CONF"
web_backups
