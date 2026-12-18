cd /home/ubuntu; . ./new.sh; t(){ local n=$1; shift; if "$@" >/tmp/o 2>&1; then echo "ok   $n"; else echo "FAIL $n"; tail -6 /tmp/o; fi; }
shellcheck -S warning new.sh && echo "shellcheck clean"; install -m 755 new.sh /usr/local/sbin/server-manager
t lazydocker do_install_lazydocker; lazydocker --version | head -1
t grype do_install_grype; grype version 2>/dev/null | head -1; t scan do_scan_images; tail -4 /tmp/o
t lynis do_lynis; tail -2 /tmp/o
OLD=$(curl -fsSL "https://registry.hub.docker.com/v2/repositories/library/redis/tags/7.2-alpine3.19" | jq -r .digest); docker pull -q "redis@$OLD" >/dev/null && docker tag "redis@$OLD" redis:7-alpine; dc cache up -d --force-recreate >/dev/null 2>&1
python3 mock_notify.py >/tmp/mock.log 2>&1 & sleep 1; TG_API=http://127.0.0.1:9888; rm -f $IMG_CACHE $IMG_SENT
alerts_check >/dev/null; alerts_check >/dev/null; rm -f $IMG_CACHE; alerts_check >/dev/null; sleep 1; echo "new-version messages (want 1): $(grep -c 'NEW VERSIONS' /tmp/mock.log)"; grep 'NEW VERSIONS' /tmp/mock.log | cut -c1-110; kill %1
echo "--- nethogs quits with q"; tm(){ tmux -L t "$@"; }
tm new -d -s a -x 110 -y 30 'bash -c ". /home/ubuntu/new.sh; run_nethogs; echo EXITED; sleep 30"'; sleep 5; tm capture-pane -p -t a | grep -m1 'DEV'; tm send-keys -t a q; sleep 4; tm capture-pane -p -t a | grep -c EXITED; pgrep -c nethogs; tm kill-server
tm new -d -s a -x 110 -y 40 'server-manager live'; sleep 4; tm send-keys -t a n; sleep 5; tm send-keys -t a q; sleep 4; tm capture-pane -p -t a | grep -c 'Live Status'; tm send-keys -t a q; sleep 1; tm kill-server
echo "--- drive listing"; rclone lsf -R --files-only "$(remote_base)/" 2>&1 | awk -F/ -v p="$(scope_files docker | sed 's/\./[.]/g; s/\*/.*/g; s/ /|/g')" '$2 ~ "^(" p ")$" { print $1 }' | sort -ru | wc -l
