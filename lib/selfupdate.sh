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
  have jq || apt_install jq >/dev/null 2>&1 || { echo "jq is missing and could not be installed" >&2; return 1; }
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

bundle_version() { sed -n 's/^readonly SM_VERSION="\([0-9.]*\)".*/\1/p' "$1" 2>/dev/null | head -n 1; }   # file
# Checks a downloaded program before it may replace the installed one
update_verify() { # file signature version
  local signers rc
  signers=$(mktemp) || return 1
  printf '%s\n' "$UPDATE_SIGNERS" >"$signers"
  ssh-keygen -Y verify -f "$signers" -I release@server-manager -n server-manager -s "$2" <"$1" >/dev/null 2>&1; rc=$?
  rm -f "${signers:?}"
  (( rc == 0 )) || { err "The signature does not match: this file was not made by the owner of server-manager, or it was changed. Nothing was installed."; return 1; }
  bash -n "$1" 2>/dev/null || { err "The downloaded program has syntax errors. Nothing was installed."; return 1; }
  [[ $(bundle_version "$1") == "$3" ]] || { err "The downloaded program says version $(bundle_version "$1"), the release says $3. Nothing was installed."; return 1; }
}
# Replaces the program in one step (mv), so a running menu keeps its old file
update_swap_in() { # new-file
  local tmp; tmp=$(mktemp "$BIN_PATH.new.XXXXXX") || return 1
  install -o root -g root -m 755 "$1" "$tmp" && mv -f "$tmp" "$BIN_PATH" || { rm -f "${tmp:?}"; return 1; }
}
do_update_install() { # uses update_latest; installs only a newer, verified release
  local d rc=1
  if [[ -z $UPD_VERSION ]]; then update_latest || return 1; fi
  version_newer "$UPD_VERSION" "$SM_VERSION" || { info "Already up to date ($SM_VERSION)."; return 0; }
  need_space 50 "the update" || return 1
  # Next to the program, so the final move stays on one disk
  d=$(mktemp -d "$BIN_PATH.dl.XXXXXX") || return 1
  info "Downloading version $UPD_VERSION"
  if ! curl -fsSL -m 120 -o "$d/server-manager" "$UPD_BIN_URL" || ! curl -fsSL -m 60 -o "$d/server-manager.sig" "$UPD_SIG_URL"; then
    err "The download failed. Nothing was installed."
  elif update_verify "$d/server-manager" "$d/server-manager.sig" "$UPD_VERSION"; then
    cp -p "$BIN_PATH" "$BIN_PATH.previous" 2>/dev/null
    if update_swap_in "$d/server-manager"; then
      rc=0; log "Updated from $SM_VERSION to $UPD_VERSION"; ok "Installed version $UPD_VERSION. The previous one is kept for 'Roll back'."
      # Only the new program carries the new web dashboard
      "$BIN_PATH" web-update || warn "The web dashboard could not be updated"
    else err "The new program could not be put in place. Nothing was changed."; fi
  fi
  rm -rf "${d:?}"
  return $rc
}
do_update_rollback() {
  local old
  [[ -f $BIN_PATH.previous ]] || { err "There is no earlier version to go back to."; return 1; }
  bash -n "$BIN_PATH.previous" || { err "The earlier version is damaged. Nothing was changed."; return 1; }
  old=$(mktemp) || return 1; cp -p "$BIN_PATH" "$old"
  update_swap_in "$BIN_PATH.previous" || { rm -f "${old:?}"; return 1; }
  install -o root -g root -m 755 "$old" "$BIN_PATH.previous"; rm -f "${old:?}"
  log "Rolled back to $(bundle_version "$BIN_PATH")"; ok "Version $(bundle_version "$BIN_PATH") is installed again."
  "$BIN_PATH" web-update || warn "The web dashboard could not be updated"
}

# One alert per new version, and at most one question to GitHub a day
update_new_for_alert() {
  local cache="$CONF_DIR/update.cache" sent="$CONF_DIR/update.sent" v
  if [[ ! -f $cache ]] || (( EPOCHSECONDS - $(stat -c %Y "$cache") > 86400 )); then
    if update_latest 2>/dev/null; then echo "$UPD_VERSION" >"$cache"; else touch "$cache"; fi
  fi
  v=$(cat "$cache" 2>/dev/null)
  [[ -n $v ]] && version_newer "$v" "$SM_VERSION" && ! grep -qsxF "$v" "$sent" || return 0
  echo "$v" >>"$sent"; echo "$v"
}
menu_selfupdate() {
  local c prev
  while prev=$(bundle_version "$BIN_PATH.previous"); c=$(ui_menu "Updates of server-manager" "Installed version $SM_VERSION. Updates come from github.com/ChaleeLuna/ubuntu-sh and are checked against the owner's signature." \
      check "Check for updates" install "Update now" rollback "Roll back$([[ -n $prev ]] && echo " to version $prev" || echo " (no earlier version kept)")"); do
    case $c in
      check) clear; echo "Asking GitHub ..."; if update_latest 2>/tmp/srvmgr-upd.$$; then update_report | ui_text "Updates"; else ui_msg "Updates" "$(cat /tmp/srvmgr-upd.$$)"; fi; rm -f "/tmp/srvmgr-upd.$$" ;;
      install)
        clear; echo "Asking GitHub ..."
        update_latest 2>/tmp/srvmgr-upd.$$ || { ui_msg "Updates" "$(cat /tmp/srvmgr-upd.$$)"; rm -f "/tmp/srvmgr-upd.$$"; continue; }
        rm -f "/tmp/srvmgr-upd.$$"
        version_newer "$UPD_VERSION" "$SM_VERSION" || { ui_msg "Updates" "Version $SM_VERSION is the newest. Nothing to do."; continue; }
        ui_yesno "Update to $UPD_VERSION" "$(update_report | head -c 1500)\n\nInstall version $UPD_VERSION now? The menu closes afterwards; open it again to use the new version." yes || continue
        run_screen "Update to $UPD_VERSION" do_update_install && { clear; echo "Updated. Run server-manager again."; exit 0; } ;;
      rollback)
        [[ -n $prev ]] || { ui_msg "Roll back" "There is no earlier version to go back to."; continue; }
        ui_yesno "Roll back" "Go back from $SM_VERSION to $prev?" || continue
        run_screen "Roll back to $prev" do_update_rollback && { clear; echo "Rolled back. Run server-manager again."; exit 0; } ;;
    esac
  done
}
