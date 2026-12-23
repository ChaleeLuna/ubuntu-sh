#!/bin/bash
# Runs the tests on fresh Ubuntu VMs (multipass). Nothing runs on your own servers.
#   tests/run.sh                 both 24.04 and 26.04
#   tests/run.sh 26.04           one release
#   KEEP=yes tests/run.sh        keep the VMs afterwards
# The look and behaviour of the web dashboard are checked from this Mac with headless Chrome:
#   KEEP=yes tests/run.sh 26.04, then: ssh -fN -L 18765:127.0.0.1:8765 ubuntu@VM_IP
#   node tests/webui-ui.mjs /tmp/shots     (prints ok/FAIL per check, saves screenshots)
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
releases=("${@:-24.04 26.04}"); [[ $# -eq 0 ]] && releases=(24.04 26.04)
out=$(mktemp -d); bash server-manager.sh bundle >"$out/new.sh" || exit 1
for r in "${releases[@]}"; do
  vm="srvmgr-test-${r/./}"
  ( multipass launch "$r" -n "$vm" -c 2 -m 2G -d 15G >/dev/null &&
    multipass transfer "$out/new.sh" tests/tools.sh tests/backup.sh tests/fixes.sh tests/webui.sh tests/dashboard2.sh tests/loginalert.sh tests/events.sh tests/speedtest.sh tests/tunnellinks.sh tests/backupspage.sh tests/dockersites.sh tests/sitespage.sh tests/runner.sh tests/dbtest.sh tests/tshttps.sh tests/composeprod.sh tests/webdeploy.sh tests/webstd.sh tests/webnew.sh tests/adopt.sh tests/webmenu.sh tests/mock_notify.py "$vm:/home/ubuntu/" &&
    for t in tools backup fixes webui dashboard2 loginalert events speedtest tunnellinks backupspage dockersites sitespage runner dbtest tshttps composeprod webdeploy webstd webnew adopt webmenu; do multipass exec "$vm" -- sudo bash "/home/ubuntu/$t.sh"; done >"$out/$vm.log" 2>&1
    [[ ${KEEP:-no} == yes ]] || multipass delete --purge "$vm" ) &
done
wait
for f in "$out"/*.log; do echo "##### $(basename "$f" .log)"; grep -E '^(FAIL|ok |shellcheck)' "$f"; done
echo; echo "Full logs: $out"
