# shellcheck shell=bash
readonly SM_VERSION="2.12.0"
readonly BIN_PATH="/usr/local/sbin/server-manager"
readonly CONF_DIR="/etc/server-manager"
readonly SITES_DIR="$CONF_DIR/sites"
readonly BACKUP_CONF="$CONF_DIR/backup.conf"
readonly BACKUP_KEY="$CONF_DIR/backup.key"
readonly APPS_DIR="/opt/apps"
readonly TOOLS_DIR="/opt/monitoring"
readonly BACKUP_DIR="/var/backups/server-manager"
readonly LOG_FILE="/var/log/server-manager.log"
readonly DEPLOY_GROUP="srvmgr-deploy"
readonly DEPLOY_SUDOERS="/etc/sudoers.d/server-manager-deploy"
readonly SSH_DROPIN="/etc/ssh/sshd_config.d/00-server-manager.conf"
readonly ACME_ROOT="/var/www/letsencrypt"
readonly STATUS_PORT=18099
readonly TUNNEL_PORT=18080       # Nginx sites behind Cloudflare Tunnel, 127.0.0.1 only
readonly CHECK_UA="server-manager-check"
readonly TS_REGEX='^[0-9]{8}-[0-9]{6}$'

ROLE="admin"          # admin | deploy
TITLE="Server Manager"

if [[ $EUID -eq 0 ]]; then
  export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin"
  export HOME="/root"
fi
export LC_ALL="C.UTF-8"
export DEBIAN_FRONTEND="noninteractive" NEEDRESTART_MODE="a"

# ---------------------------------------------------------------------------
# Generic helpers
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_B=$'\e[36m' C_D=$'\e[2m' C_H=$'\e[1m' C_0=$'\e[0m'
else
  C_R='' C_G='' C_Y='' C_B='' C_D='' C_H='' C_0=''
fi

info() { printf '%s\n' "${C_B}==>${C_0} $*"; }
ok()   { printf '%s\n' "${C_G}OK:${C_0} $*"; }
warn() { printf '%s\n' "${C_Y}WARNING:${C_0} $*" >&2; }
err()  { printf '%s\n' "${C_R}ERROR:${C_0} $*" >&2; }
die()  { err "$*"; exit 1; }
# For pipelines: unlike "grep -q" this reads all input, so with pipefail the
# command in front is never killed early and reported as a failure.
match() { grep "$@" | cat >/dev/null; }
have() { command -v "$1" >/dev/null 2>&1; }

# Audit trail. Never pass secrets to this function.
log() {
  [[ $EUID -eq 0 ]] || return 0
  [[ -e $LOG_FILE ]] || install -m 640 /dev/null "$LOG_FILE"
  printf '%s [%s] %s\n' "$(date '+%F %T')" "${SUDO_USER:-root}" "$*" >>"$LOG_FILE"
}

# Reads stay limited to a fixed size so no process is killed by SIGPIPE.
random_password() {
  local out=""
  while (( ${#out} < ${1:-24} )); do
    out+=$(head -c 128 /dev/urandom | LC_ALL=C tr -dc 'A-HJ-NP-Za-km-z2-9')
  done
  printf '%s' "${out:0:${1:-24}}"
}

# KEY=value files are parsed, never sourced.
conf_get() { # file key [default]
  local v=""
  [[ -f $1 ]] && v=$(awk -v k="$2" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$1")
  printf '%s' "${v:-${3:-}}"
}
conf_set() { # file key value
  local tmp
  mkdir -p "$(dirname "$1")"
  tmp=$(mktemp "$1.XXXXXX") || return 1
  [[ -f $1 ]] && awk -v k="$2" 'index($0, k "=") != 1' "$1" >"$tmp"
  printf '%s=%s\n' "$2" "${3//$'\n'/ }" >>"$tmp"
  chmod 600 "$tmp" && mv -f "$tmp" "$1"
}

# A full disk leaves packages half installed, so check before starting.
need_space() { # MB purpose
  local free; free=$(df --output=avail -BM /var | tail -n1 | tr -dc '0-9')
  (( free >= $1 )) && return 0
  err "Not enough disk space for $2: $free MB free, $1 MB needed. Enlarge the disk or use Disk Management > Free disk space."
  return 1
}
apt_install() {
  need_space 300 "installing packages" || return 1
  # Finish an installation that was interrupted earlier
  if [[ -n $(dpkg --audit 2>/dev/null) ]]; then dpkg --configure -a || warn "Some packages are still not configured"; fi
  apt-get -o DPkg::Lock::Timeout=180 -qq update || warn "apt update reported a problem, continuing"
  apt-get -o DPkg::Lock::Timeout=180 -o Dpkg::Options::=--force-confold -y install "$@"
}

os_value() { ( . /etc/os-release; printf '%s' "${!1:-}" ); }   # subshell: the file sets many variables
valid_domain() { [[ ${#1} -le 253 && $1 =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+([a-z]{2,63}|xn--[a-z0-9-]{1,59})$ ]]; }
valid_user()   { [[ $1 =~ ^[a-z][a-z0-9_-]{0,31}$ ]]; }
valid_app()    { [[ $1 =~ ^[a-z0-9][a-z0-9_-]{0,40}$ ]]; }
valid_pgname() { [[ $1 =~ ^[a-z_][a-z0-9_]{0,62}$ ]]; }
valid_port()   { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )); }

human() { # bytes -> 1.2G
  local b=${1:-0} u=B n
  for n in K M G T; do (( b >= 1024 * 10 )) || break; b=$(( b / 1024 )); u=$n; done
  if (( b >= 1024 )) && [[ $u != T ]]; then
    case $u in B) u=K;; K) u=M;; M) u=G;; G) u=T;; esac
    printf '%d.%d%s' $(( b / 1024 )) $(( (b % 1024) * 10 / 1024 )) "$u"
  else
    printf '%d%s' "$b" "$u"
  fi
}

port_in_use() { ss -Hltn "sport = :$1" 2>/dev/null | match .; }

server_ip() {
  local ip
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1)
  printf '%s' "${ip:-SERVER_IP}"
}

# Runs a rollback automatically unless guard_keep is called in time, so a bad
# SSH or firewall change cannot lock the administrator out for good.
guard_start() { # unit shell-command
  systemctl stop "$1.timer" "$1.service" >/dev/null 2>&1
  systemctl reset-failed "$1.timer" "$1.service" >/dev/null 2>&1
  systemd-run --quiet --collect --unit="$1" --on-active=300 /bin/sh -c "$2"
}
guard_keep() { # unit ; fails if the rollback has already run
  systemctl is-active --quiet "$1.timer" || return 1
  systemctl stop "$1.timer"
}
