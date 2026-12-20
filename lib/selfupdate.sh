# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Updates of server-manager itself, from the GitHub releases of the project
#
# A release carries the bundled program (server-manager) and its SSH signature
# (server-manager.sig), made by release.sh with the owner's key. Only a file signed
# by that key is installed, so a changed release on GitHub cannot reach a server.
# Never installed by itself: the daily check only sends an alert.
# ---------------------------------------------------------------------------
UPDATE_API="https://api.github.com/repos/ChaleeLuna/ubuntu-sh/releases/latest"
# The only key allowed to sign releases (the owner's ~/.ssh/id_ed25519.pub)
UPDATE_SIGNERS='release@server-manager namespaces="server-manager" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAUi6q28o0nbNZYdxhTzKQIfg/fvAK47AFO1iLaoml31'
UPD_TAG="" UPD_VERSION="" UPD_NOTES="" UPD_DATE="" UPD_BIN_URL="" UPD_SIG_URL=""

version_newer() { [[ $1 != "$2" && $(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1) == "$1" ]]; }   # a b
# Reads the latest release; sets UPD_*. On failure one line on stderr says why.
update_latest() {
  local body code r
  UPD_TAG="" UPD_VERSION="" UPD_NOTES="" UPD_DATE="" UPD_BIN_URL="" UPD_SIG_URL=""
  body=$(mktemp) || return 1
  code=$(curl -sS -m 20 -H 'Accept: application/vnd.github+json' -o "$body" -w '%{http_code}' "$UPDATE_API" 2>/dev/null)
  case $code in
    200) ;;
    403|429) rm -f "${body:?}"; echo "GitHub refused the request (rate limit); try again in an hour" >&2; return 1 ;;
    000|"") rm -f "${body:?}"; echo "GitHub cannot be reached" >&2; return 1 ;;
    *) rm -f "${body:?}"; echo "GitHub answered HTTP $code" >&2; return 1 ;;
  esac
  r=$(jq -r '[.tag_name // "", .published_at // "", ((.assets // [])[] | select(.name == "server-manager") | .browser_download_url) // "",
    ((.assets // [])[] | select(.name == "server-manager.sig") | .browser_download_url) // ""] | join("\t")' "$body" 2>/dev/null)
  IFS=$'\t' read -r UPD_TAG UPD_DATE UPD_BIN_URL UPD_SIG_URL <<<"$r"
  # Notes are shown in a dialog: no control characters, and not endless
  UPD_NOTES=$(jq -r '.body // ""' "$body" 2>/dev/null | sed 's/\x1b\[[0-9;]*[A-Za-z]//g' | tr -d '\000-\010\013-\037\177' | head -c 3000)
  rm -f "${body:?}"
  [[ $UPD_TAG =~ ^v([0-9]+\.[0-9]+\.[0-9]+)$ ]] || { echo "The latest release has no version tag" >&2; return 1; }
  UPD_VERSION=${BASH_REMATCH[1]}
  [[ -n $UPD_BIN_URL && -n $UPD_SIG_URL ]] || { echo "The latest release has no server-manager files" >&2; return 1; }
}
update_report() {
  echo "Installed: $SM_VERSION"
  echo "Latest:    $UPD_VERSION (released ${UPD_DATE%%T*})"
  echo
  if version_newer "$UPD_VERSION" "$SM_VERSION"; then echo "A newer version is available."; else echo "This is the newest version."; fi
  [[ -n $UPD_NOTES ]] && { echo; echo "What changed in $UPD_VERSION:"; echo "$UPD_NOTES"; }
  return 0
}
