#!/bin/bash
#
# server-manager - Ubuntu server manager with a terminal UI.
#
#   First run:   sudo bash server-manager.sh
#   Afterwards:  sudo server-manager        (administrators, full menu)
#                server-manager             (deploy users, apps only)
#
# Roles
#   * Anyone with normal sudo rights gets the full menu.
#   * Members of the "srvmgr-deploy" group get passwordless sudo for THIS script
#     only, and the script limits them to app control and read-only status.
#     They are deliberately not in the "docker" group, which equals root.
#
# Development
#   * The code lives in lib/*.sh. To add a module, create lib/NAME.sh, add NAME
#     to SM_MODULES below, and call its menu from menu_main in lib/cli.sh.
#   * Modules only define functions and constants; nothing runs on load.
#   * Installing always merges everything into one root-owned file, because
#     deploy users run it as root and it must not load files from elsewhere.
#   * "bash server-manager.sh bundle > FILE" writes that single file.
#
# Run "server-manager help" for the non-interactive commands.

# Started with "sh server-manager.sh"? Ubuntu's sh is not bash, so switch over.
# This line must stay first and use plain sh syntax.
[ -n "${BASH_VERSION:-}" ] || exec /bin/bash "$0" "$@"

set -uo pipefail
umask 022

# BEGIN MODULES (the bundle replaces this block with the content of the files)
SM_BUNDLED=no
SM_DIR="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
SM_MODULES=(core ui system users security updates ports ssh nginx docker projects logs postgres dbtest gdrive backup pgbackup monitoring tailscale cloudflare runner webapps swap ram optimize alerts loginalert events speedtest tools logview webui_assets webui selfupdate services cron uninstall live cli)
for SM_MODULE in "${SM_MODULES[@]}"; do
  # shellcheck source=/dev/null
  . "$SM_DIR/lib/$SM_MODULE.sh" || { echo "ERROR: cannot load $SM_DIR/lib/$SM_MODULE.sh. Copy the lib directory next to this script." >&2; exit 1; }
done
# END MODULES

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; exit $?; fi
