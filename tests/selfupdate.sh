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

echo "=== install"
# A signing key for the test, allowed in place of the owner's
rm -f /tmp/k /tmp/k.pub /tmp/k2 /tmp/k2.pub; ssh-keygen -q -t ed25519 -N "" -C test -f /tmp/k; ssh-keygen -q -t ed25519 -N "" -C other -f /tmp/k2
UPDATE_SIGNERS="release@server-manager namespaces=\"server-manager\" $(cut -d' ' -f1,2 /tmp/k.pub)"
mk(){ # version [key] : release files for that version, signed
  sed "s/^readonly SM_VERSION=\".*\"/readonly SM_VERSION=\"$1\"/" new.sh >$F/server-manager; rm -f $F/server-manager.sig
  ssh-keygen -q -Y sign -f "${2:-/tmp/k}" -n server-manager $F/server-manager >/dev/null 2>&1; rel "v${3:-$1}"; rm -f $F/half; }
reset(){ install -m 755 new.sh "$BIN_PATH"; rm -f "$BIN_PATH.previous"; }
sum(){ sha256sum "$BIN_PATH" | cut -c1-16; }
unchanged(){ [[ $(sum) == "$1" && $(bundle_version "$BIN_PATH") == "$SM_VERSION" ]]; }
do_web_install >/dev/null 2>&1

reset; mk 9.9.9; update_latest 2>/dev/null; do_update_install >/tmp/o 2>&1; rc=$?
[[ $rc == 0 && $(bundle_version "$BIN_PATH") == 9.9.9 && $(bundle_version "$BIN_PATH.previous") == "$SM_VERSION" && $(stat -c '%U %a' "$BIN_PATH") == "root 755" ]] && ok "install" || bad "install" "rc=$rc $(tail -2 /tmp/o | tr '\n' ' ')"
[[ $(cat /usr/local/lib/server-manager/web/VERSION 2>/dev/null) == 9.9.9 ]] && ok "dashboard follows" || bad "dashboard follows" "$(cat /usr/local/lib/server-manager/web/VERSION 2>&1)"
do_update_rollback >/tmp/o 2>&1; [[ $(bundle_version "$BIN_PATH") == "$SM_VERSION" ]] && ok "rollback" || bad "rollback" "$(tail -1 /tmp/o)"

reset; before=$(sum); mk 9.9.9; printf 'X' | dd of=$F/server-manager bs=1 seek=200 conv=notrunc 2>/dev/null; update_latest 2>/dev/null
do_update_install >/tmp/o 2>&1; [[ $? -ne 0 ]] && grep -qi signature /tmp/o && unchanged "$before" && ok "tampered" || bad "tampered" "$(tail -1 /tmp/o)"
mk 9.9.9 /tmp/k2; update_latest 2>/dev/null; do_update_install >/tmp/o 2>&1; [[ $? -ne 0 ]] && unchanged "$before" && ok "other key" || bad "other key" "$(tail -1 /tmp/o)"
mk 9.9.8 /tmp/k 9.9.9; update_latest 2>/dev/null; do_update_install >/tmp/o 2>&1; [[ $? -ne 0 ]] && unchanged "$before" && ok "version mismatch" || bad "version mismatch" "$(tail -1 /tmp/o)"
mk 9.9.9; printf '\nif then fi\n' >>$F/server-manager; rm -f $F/server-manager.sig; ssh-keygen -q -Y sign -f /tmp/k -n server-manager $F/server-manager >/dev/null 2>&1; update_latest 2>/dev/null
do_update_install >/tmp/o 2>&1; [[ $? -ne 0 ]] && unchanged "$before" && ok "broken file" || bad "broken file" "$(tail -1 /tmp/o)"
mk 9.9.9; touch $F/half; update_latest 2>/dev/null; do_update_install >/tmp/o 2>&1; [[ $? -ne 0 ]] && grep -Eqi 'download failed|signature' /tmp/o && unchanged "$before" && ok "download cut" || bad "download cut" "$(tail -1 /tmp/o)"
mk "$SM_VERSION"; update_latest 2>/dev/null; do_update_install >/tmp/o 2>&1; [[ $? == 0 ]] && grep -q 'Already up to date' /tmp/o && unchanged "$before" && ok "not newer" || bad "not newer" "$(tail -1 /tmp/o)"
reset; do_update_rollback >/tmp/o 2>&1; [[ $? -ne 0 ]] && grep -q 'There is no earlier version to go back to.' /tmp/o && ok "no previous" || bad "no previous" "$(tail -1 /tmp/o)"
reset; mk 9.9.9; update_latest 2>/dev/null; : >/tmp/err
( while :; do "$BIN_PATH" version >/dev/null 2>>/tmp/err || echo "exit $?" >>/tmp/err; done ) & L=$!
sleep 1; do_update_install >/dev/null 2>&1; sleep 1; kill $L; wait $L 2>/dev/null
[[ ! -s /tmp/err ]] && ok "running menu survives" || bad "running menu survives" "$(head -2 /tmp/err | tr '\n' ' ')"
reset; do_web_install >/dev/null 2>&1
