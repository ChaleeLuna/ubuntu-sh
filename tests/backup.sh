cd /home/ubuntu; . ./new.sh; t(){ local n=$1; shift; if "$@" >/tmp/o 2>&1; then echo "ok   $n"; else echo "FAIL $n"; tail -8 /tmp/o; fi; }
echo "=== BACKUP PER CATEGORY"; ensure_backup_setup; find "${BACKUP_DIR:?}" -mindepth 1 -maxdepth 1 -name "2*" -exec rm -rf {} +
mkdir -p $APPS_DIR/notes; printf 'services:\n  app:\n    image: nginx:alpine\n    restart: unless-stopped\n    volumes: ["notes:/data"]\nvolumes:\n  notes:\n' >$APPS_DIR/notes/compose.yml; app_action start notes >/dev/null 2>&1
docker exec notes-app-1 sh -c 'echo first > /data/f'; echo original >/var/www/web.test/index.html
for s in docker web system; do t "backup $s" backup_run $s; done; t "backup db" backup_run db shop
for d in $(local_backups); do echo "$d $(cat $BACKUP_DIR/$d/SCOPE) : $(ls $BACKUP_DIR/$d | grep gpg | paste -sd' ' | cut -c1-90)"; done
echo "docker: $(scope_backups docker | wc -l)  web: $(scope_backups web | wc -l)  system: $(scope_backups system | wc -l)  shop: $(db_backups shop | wc -l)"
backup_state "$(latest_scope_backup docker)"
t "schedule" do_schedule_backup docker 03:10; schedule_text docker; systemctl start server-manager-backup@docker; systemctl show -p Result --value server-manager-backup@docker; echo "docker backups now: $(scope_backups docker | wc -l)"
docker exec notes-app-1 sh -c 'echo changed > /data/f'; D=$BACKUP_DIR/$(latest_scope_backup docker); V=$(awk -F'\t' '$1=="vol" && $2 ~ /notes/ {print $2}' $D/MANIFEST)
t "restore volume" do_restore $D vol $V -; echo "volume file: $(docker exec notes-app-1 cat /data/f)"
echo broken >/var/www/web.test/index.html; W=$BACKUP_DIR/$(latest_scope_backup web); t "restore web" do_restore $W web - -; echo "site: $(curl -s -H 'Host: web.test' 127.0.0.1/)"; nginx -t 2>&1 | tail -1
t "restore system" do_restore $BACKUP_DIR/$(latest_scope_backup system) config - -
echo "--- retention keeps the newest of each category"; for d in $(local_backups); do mv $BACKUP_DIR/$d $BACKUP_DIR/2025${d:4}; done; echo "before: $(local_backups | wc -l)"; t "new web" backup_run web; echo "after: $(local_backups | paste -sd' ')"
for s in docker system web; do echo "$s newest: $(latest_scope_backup $s)"; done; echo "shop newest: $(db_backups shop | head -1)"
echo "--- Google Drive listing per category"; apt-get install -y rclone >/dev/null 2>&1; rm -rf /tmp/gd; mkdir -p $(dirname $RCLONE_CONF) /tmp/gd; printf '[gdrive]\ntype = alias\nremote = /tmp/gd\ntoken = x\n' >$RCLONE_CONF; conf_set $BACKUP_CONF REMOTE gdrive:b
backup_run docker >/dev/null 2>&1; backup_run web >/dev/null 2>&1; echo "docker in drive: $(rclone lsf -R --files-only "$(remote_base)/" | awk -F/ -v p='vol_.*\.gpg|app_.*\.gpg' '$2 ~ "^(" p ")$" { print $1 }' | sort -ru | wc -l)  all dirs: $(rclone lsf --dirs-only "$(remote_base)/" | wc -l)"
echo "--- alerts"; do_schedule_backup docker off >/dev/null 2>&1; do_schedule_backup web 03:00 >/dev/null; alert_checks | grep backup || echo "no backup alert while fresh"; for d in $(scope_backups web); do mv $BACKUP_DIR/$d $BACKUP_DIR/2024${d:4}; done; alert_checks | grep backup | cut -f2
echo "--- CLI"; server-manager backup docker >/dev/null 2>&1; echo "cli docker rc=$?"; server-manager backup nonsense >/dev/null 2>&1; echo "bad rc=$?"
echo "=== MENUS"; install -m 755 new.sh /usr/local/sbin/server-manager
tm(){ tmux -L t "$@"; }; cap(){ echo "=== $1"; tm capture-pane -p -t a | sed 's/ *$//' | grep -v '^$' | grep -v '│ *│$' | head -${2:-24}; }
go(){ local i; for ((i=1;i<$1;i++)); do tm send-keys -t a Down; sleep .08; done; tm send-keys -t a Enter; sleep 3; }; back(){ tm send-keys -t a Tab; sleep .2; tm send-keys -t a Tab; sleep .2; tm send-keys -t a Enter; sleep 2; }
tm new -d -s a -x 100 -y 40 /usr/local/sbin/server-manager; sleep 3; cap main 24
for n in 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do go $n; cap "main $n" 22; back; done
go 3; go 6; cap "docker backup" 18; back; back; go 5; go 4; cap "web backup" 18; back; back; go 16; go 4; cap "system backup" 18; back; go 5; cap "backup settings" 12; tm kill-server
