#!/bin/bash
# Tests of the GitHub Actions runners, run as root on a test VM next to new.sh: sudo bash runner.sh
# Downloads the real runner release; registration uses a stub config.sh (no real token needed).
cd /home/ubuntu || exit 1
. ./new.sh
install -m 755 new.sh "$BIN_PATH"
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
T=AABBCCDDEEFFGGHHIIJJKKLLMMNN1

# Input: the config line from GitHub, or a bare token
runner_parse "./config.sh --url https://github.com/acme/web --token $T" && [[ $RUNNER_PURL == https://github.com/acme/web && $RUNNER_PTOKEN == "$T" ]] \
  && ok "parse config line" || bad "parse config line" "$RUNNER_PURL $RUNNER_PTOKEN"
runner_parse "  $T " && [[ -z $RUNNER_PURL && $RUNNER_PTOKEN == "$T" ]] && ok "parse token" || bad "parse token" "$RUNNER_PURL $RUNNER_PTOKEN"
! runner_parse "./config.sh --url https://evil.example/x --token $T" && ! runner_parse 'abc;rm -rf /' && ! runner_parse "" \
  && ok "parse rejects" || bad "parse rejects"
valid_runner_url https://github.com/acme && valid_runner_url https://github.com/acme/web.site && ! valid_runner_url "https://github.com/a/b/c" && ! valid_runner_url http://github.com/a \
  && ok "url rules" || bad "url rules"

# Download: newest release, checksum checked
d=$(mktemp -d); v=$(runner_fetch "$d" 2>/tmp/fetch.err)
[[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && -x $d/config.sh && -f $d/bin/systemd.svc.sh.template && -x $d/bin/Runner.Listener ]] && ok "fetch newest ($v)" || bad "fetch newest" "$v $(cat /tmp/fetch.err)"
rel=$(curl -fsSL -m 30 "$RUNNER_API"); a=$(runner_asset_name "$rel")
s1=$(runner_sha "$rel" "$a"); s2=$(runner_sha "$(jq 'del(.assets[].digest)' <<<"$rel")" "$a")
[[ $s1 =~ ^[0-9a-f]{64}$ && $s1 == "$s2" ]] && ok "checksum from digest and notes" || bad "checksum" "$s1 / $s2"
[[ -z $(runner_sha "$(jq 'del(.assets[].digest) | .body = ""' <<<"$rel")" "$a") ]] && ok "no checksum, no download" || bad "no checksum"

# A refused registration (fake token) leaves nothing behind
out=$(do_runner_add t-fail https://github.com/acme/web "$T" 2>&1); r=$?
[[ $r != 0 && ! -e $RUNNER_DIR/t-fail ]] && ok "failed add cleans up" || bad "failed add cleans up" "exit $r $(ls "$RUNNER_DIR" 2>&1)"
grep -qiE "token.*(required|missing)|enter.*token" <<<"$out" && bad "token reaches config.sh" "$out" || ok "token reaches config.sh"; echo "$out" | tail -n 3

# Full add and remove with a stub config.sh inside the real release
stub=$(mktemp -d); cp -a "$d/." "$stub/"
cat >"$stub/config.sh" <<'EOF'
#!/bin/bash
echo "$(id -un) $* tok=$ACTIONS_RUNNER_INPUT_TOKEN" >>/tmp/stub-config.log
[[ $1 == remove ]] && { rm -f .runner; exit 0; }
name=; url=; while (( $# )); do case $1 in --name) name=$2; shift ;; --url) url=$2; shift ;; esac; shift; done
printf '\xef\xbb\xbf{"agentName":"%s","gitHubUrl":"%s","workFolder":"_work"}' "$name" "$url" >.runner
sed "s/{{SvcNameVar}}/actions.runner.test.$name.service/; s/{{SvcDescription}}/GitHub Actions Runner (test $name)/" bin/systemd.svc.sh.template >svc.sh; chmod 755 svc.sh
EOF
chmod 755 "$stub/config.sh"
runner_fetch() { cp -a "$stub/." "$1/"; echo 9.9.9; }
rm -f /tmp/stub-config.log
do_runner_add t-one https://github.com/acme/web "$T" >/tmp/add.log 2>&1; r=$?
u=$(runner_unit t-one)
[[ $r == 0 && -n $u && $(systemctl is-enabled "$u" 2>&1) == enabled && $(stat -c %U "$RUNNER_DIR/t-one/.runner") == "$RUNNER_USER" ]] \
  && ok "add installs a service" || bad "add installs a service" "exit $r unit $u $(tail -n 5 /tmp/add.log)"
grep -q "^$RUNNER_USER --unattended .*--url https://github.com/acme/web .*--name t-one .*tok=$T" /tmp/stub-config.log && ! grep -q -- "--token" /tmp/stub-config.log \
  && ok "registers as $RUNNER_USER, token by environment" || bad "registers" "$(cat /tmp/stub-config.log)"
[[ $(conf_get "$CONF_DIR/main.conf" RUNNER_LAST_URL) == https://github.com/acme/web ]] && ok "remembers url" || bad "remembers url"
id -nG "$RUNNER_USER" | grep -qw docker || ! getent group docker >/dev/null && ok "docker group" || bad "docker group" "$(id -nG "$RUNNER_USER")"
[[ $(runner_list) == t-one ]] && grep -q "https://github.com/acme/web" <<<"$(runner_info t-one)" && ok "list and info" || bad "list and info" "$(runner_list) / $(runner_info t-one)"
do_runner_add t-one https://github.com/acme/web "$T" >/dev/null 2>&1 && bad "name taken" || ok "name taken"
! do_runner_add "Bad Name" https://github.com/acme/web "$T" >/dev/null 2>&1 && ! do_runner_add t-two https://evil.example/a "$T" >/dev/null 2>&1 && ok "add rejects bad input" || bad "add rejects bad input"
do_runner_remove t-one REMOVETOKEN123 >/tmp/rm.log 2>&1; r=$?
[[ $r == 0 && ! -e $RUNNER_DIR/t-one && ! -e /etc/systemd/system/$u ]] && grep -q "remove tok=REMOVETOKEN123" /tmp/stub-config.log \
  && ok "remove with token" || bad "remove with token" "exit $r $(cat /tmp/rm.log)"
do_runner_add t-two https://github.com/acme "$T" >/dev/null 2>&1; u=$(runner_unit t-two)
do_runner_remove t-two "" >/dev/null 2>&1
[[ ! -e $RUNNER_DIR/t-two && ! -e /etc/systemd/system/$u ]] && ! grep -q "remove tok=$" /tmp/stub-config.log && ok "remove without token" || bad "remove without token"
rm -rf "$d" "$stub"
