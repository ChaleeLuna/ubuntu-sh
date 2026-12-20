#!/bin/bash
# Tests of the self-update module, run as root on a test VM next to new.sh:
#   sudo bash selfupdate.sh        (needs fake_github.py next to it)
cd /home/ubuntu || exit 1
. ./new.sh
F=/tmp/fakegh; rm -rf "${F:?}"; mkdir -p $F
python3 fake_github.py 8999 $F >/dev/null 2>&1 & FAKE=$!; trap 'kill $FAKE 2>/dev/null' EXIT; sleep 1
UPDATE_API=http://127.0.0.1:8999/releases/latest
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
check(){ local n=$1; shift; if "$@"; then ok "$n"; else bad "$n"; fi; }
# rel TAG [assets: yes|no] [notes]
rel(){ jq -n --arg t "$1" --arg n "${3:-Changes in $1}" --arg a "${2:-yes}" '{tag_name: $t, body: $n, published_at: "2026-12-20T03:00:00Z",
  assets: (if $a == "yes" then [{name: "server-manager", browser_download_url: "http://127.0.0.1:8999/assets/server-manager"}, {name: "server-manager.sig", browser_download_url: "http://127.0.0.1:8999/assets/server-manager.sig"}] else [] end)}' >$F/latest.json; }

echo "=== check"
check "newer" bash -c '. ./new.sh; version_newer 2.10.0 2.9.9 && ! version_newer 2.4.0 2.4.0 && ! version_newer 2.4.0 2.5.0'
rel v9.9.9; if update_latest 2>/tmp/e && [[ $UPD_VERSION == 9.9.9 ]] && update_report | grep -q 'A newer version is available.'; then ok "check newer"; else bad "check newer" "$(cat /tmp/e)"; fi
rel "v$SM_VERSION"; if update_latest 2>/tmp/e && update_report | grep -q 'This is the newest version.'; then ok "check same"; else bad "check same" "$(cat /tmp/e)"; fi
rel prod-v.1.2.0; update_latest 2>/tmp/e; [[ $? -ne 0 ]] && grep -q 'The latest release has no version tag' /tmp/e && ok "bad tag" || bad "bad tag" "$(cat /tmp/e)"
rel v9.9.9 no; update_latest 2>/tmp/e; [[ $? -ne 0 ]] && grep -q 'The latest release has no server-manager files' /tmp/e && ok "no assets" || bad "no assets" "$(cat /tmp/e)"
rel v9.9.9; touch $F/ratelimit; update_latest 2>/tmp/e; [[ $? -ne 0 ]] && grep -q 'rate limit' /tmp/e && ok "rate limit" || bad "rate limit" "$(cat /tmp/e)"; rm -f $F/ratelimit
U=$UPDATE_API; UPDATE_API=http://127.0.0.1:1/x; update_latest 2>/tmp/e; [[ $? -ne 0 ]] && grep -q 'GitHub cannot be reached' /tmp/e && ok "offline" || bad "offline" "$(cat /tmp/e)"; UPDATE_API=$U
rel v9.9.9 yes "$(printf '\033[31mred\033[0m '; head -c 5000 /dev/zero | tr '\0' x)"; update_latest 2>/dev/null
[[ $UPD_NOTES != *$'\e'* && ${#UPD_NOTES} -le 3000 ]] && ok "notes cleaned" || bad "notes cleaned" "length ${#UPD_NOTES}"
