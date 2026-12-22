#!/bin/bash
# Tests of sharing websites through Tailscale with https, run as root on a test VM next to new.sh: sudo bash tshttps.sh
# A stub "tailscale" keeps the serve configuration in a JSON file, like the real one.
cd /home/ubuntu || exit 1
. ./new.sh
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
S=/tmp/ts-serve.json; echo '{}' >$S; CERT=yes; H=srv.tail1.ts.net
have(){ [[ $1 == tailscale ]] || command -v "$1" >/dev/null 2>&1; }
tailscale(){
  local p t
  case $1 in
    status) jq -n --arg c "$CERT" '{BackendState: "Running", Self: {DNSName: "srv.tail1.ts.net.", TailscaleIPs: ["100.1.2.3"]}, CertDomains: (if $c == "yes" then ["srv.tail1.ts.net"] else null end)}' ;;
    ip) echo 100.1.2.3 ;;
    serve) shift
      [[ $1 == status ]] && { cat $S; return; }
      [[ $1 == --bg ]] && shift
      case $1 in
        --tcp=*) p=${1#--tcp=}
          if [[ $2 == off ]]; then jq --arg p "$p" 'del(.TCP[$p])' $S >$S.n
          else jq --arg p "$p" --arg t "${2#tcp://}" '.TCP[$p] = {TCPForward: $t}' $S >$S.n; fi ;;
        --https=*) p=${1#--https=}
          if [[ $2 == off ]]; then jq --arg p "$p" --arg w "$H:$p" 'del(.TCP[$p]) | del(.Web[$w])' $S >$S.n
          else
            [[ $CERT == yes ]] || { echo "error: HTTPS is not enabled for your tailnet" >&2; return 1; }
            jq -e --arg p "$p" '.TCP[$p].TCPForward' $S >/dev/null && { echo "error: port $p is already serving TCP" >&2; return 1; }
            jq --arg p "$p" --arg w "$H:$p" --arg t "$2" '.TCP[$p] = {HTTPS: true} | .Web[$w] = {Handlers: {"/": {Proxy: $t}}}' $S >$S.n
          fi ;;
        *) return 1 ;;
      esac
      mv $S.n $S ;;
  esac
}
python3 -m http.server --bind 127.0.0.1 18081 >/dev/null 2>&1 & W1=$!
python3 -m http.server --bind 127.0.0.1 18083 >/dev/null 2>&1 & W2=$!
python3 -c 'import socket; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 18082)); s.listen()
while True: c, _ = s.accept(); c.close()' & W3=$!
for i in {1..30}; do curl -s -m 1 -o /dev/null http://127.0.0.1:18081/ && curl -s -m 1 -o /dev/null http://127.0.0.1:18083/ && break; sleep 0.5; done

ts_https_ok && ok "https enabled" || bad "https enabled"
CERT=no; ! ts_https_ok && ok "https not enabled" || bad "https not enabled"; CERT=yes
ts_port_http 18081 && ! ts_port_http 18082 && ! ts_port_http 18097 && ok "website or not" || bad "website or not"

do_ts_share_https 18081 >/dev/null 2>&1
[[ $(jq -r --arg w "$H:18081" '.Web[$w].Handlers["/"].Proxy' $S) == http://127.0.0.1:18081 ]] && ts_is_shared 18081 && [[ $(ts_url 18081) == https://$H:18081 ]] \
  && ok "share with https" || bad "share with https" "$(cat $S) $(ts_url 18081)"
do_ts_share 18082 >/dev/null 2>&1
[[ $(ts_url 18082) == http://$H:18082 ]] && ts_is_shared 18082 && ok "plain port stays tcp" || bad "plain port stays tcp" "$(ts_url 18082)"
[[ $(ts_https_shared) == "18081 18081" ]] && ok "https shares listed" || bad "https shares listed" "$(ts_https_shared)"

# Old websites shared as plain tcp can be switched
do_ts_share 18083 >/dev/null 2>&1
[[ $(ts_web_tcp_shares) == 18083 ]] && ok "switchable list" || bad "switchable list" "$(ts_web_tcp_shares)"
CERT=no; do_ts_to_https 18083 >/dev/null 2>&1; r=$?; CERT=yes
[[ $r != 0 && $(jq -r '.TCP["18083"].TCPForward' $S) == 127.0.0.1:18083 ]] && ok "switch refused keeps http" || bad "switch refused keeps http" "$r $(cat $S)"
do_ts_to_https 18083 >/dev/null 2>&1; r=$?
[[ $r == 0 && $(jq -r '.TCP["18083"] | has("TCPForward")' $S) == false && $(ts_url 18083) == https://$H:18083 ]] && ok "switch to https" || bad "switch to https" "$r $(cat $S)"
grep -q "https://$H:18083" <<<"$(ts_sites)" && ok "websites show https" || bad "websites show https" "$(ts_sites)"

# The dashboard's own https share is not an app
jq --arg w "$H:443" --arg t "http://127.0.0.1:$(web_port)" '.TCP["443"] = {HTTPS: true} | .Web[$w] = {Handlers: {"/": {Proxy: $t}}}' $S >$S.n && mv $S.n $S
! grep -q "^443 " <<<"$(ts_https_shared)" && ok "dashboard not listed" || bad "dashboard not listed" "$(ts_https_shared)"

do_ts_unshare 18081 >/dev/null 2>&1 && do_ts_unshare 18082 >/dev/null 2>&1
! ts_is_shared 18081 && ! ts_is_shared 18082 && [[ $(jq -r --arg w "$H:443" '.Web[$w] != null' $S) == true ]] && ok "stop sharing both kinds" || bad "stop sharing both kinds" "$(cat $S)"
kill $W1 $W2 $W3 2>/dev/null
