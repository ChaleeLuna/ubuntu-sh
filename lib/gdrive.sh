# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Google Drive for backups (through rclone)
#
# Uses the user's own Google client ID, because rclone's shared one is retired in
# 2026. The permission is "drive.file": rclone sees only the files it created,
# so a stolen token does not open the rest of the Drive.
# ---------------------------------------------------------------------------
readonly GD_REMOTE="gdrive"
readonly GD_PORT=53682        # fixed by rclone for the browser login
readonly RCLONE_CONF="/root/.config/rclone/rclone.conf"

gd_value() { # key
  [[ -f $RCLONE_CONF ]] && awk -v k="$1" -v s="[$GD_REMOTE]" '/^\[/ { on = ($0 == s) } on && index($0, k " = ") == 1 { print substr($0, length(k) + 4); exit }' "$RCLONE_CONF"
}
gd_connected() { have rclone && [[ -n $(gd_value token) ]]; }
gd_folder() { local r; r=$(conf_get "$BACKUP_CONF" REMOTE); [[ $r == "$GD_REMOTE:"* ]] && printf '%s' "${r#*:}"; }
gd_other_sections() { [[ -f $RCLONE_CONF ]] && awk -v s="[$GD_REMOTE]" '/^\[/ { skip = ($0 == s) } !skip' "$RCLONE_CONF"; return 0; }
gd_status() {
  local f; f=$(gd_folder)
  if ! gd_connected; then echo "Not connected"; elif [[ -n $f ]]; then echo "Connected, backups go to the folder $f"; else echo "Connected, but uploads are off"; fi
}
# Works on a copy, so a cancelled login keeps the connection that was there.
do_gd_connect() { # client-id client-secret
  local tmp rc
  port_in_use "$GD_PORT" && { err "Port $GD_PORT is in use. Another Google login may still be running."; return 1; }
  install -d -m 700 "$(dirname "$RCLONE_CONF")"; tmp=$(mktemp "$(dirname "$RCLONE_CONF")/connect.XXXXXX") || return 1
  { gd_other_sections; printf '[%s]\ntype = drive\nscope = drive.file\nclient_id = %s\nclient_secret = %s\n' "$GD_REMOTE" "$1" "$2"; } >"$tmp"
  cat <<EOF
1. On YOUR OWN computer, open a new terminal, run this and leave it open
   (it prints nothing after the login):

     $(ssh_hint "${SUDO_USER:-root}") -N -L $GD_PORT:127.0.0.1:$GD_PORT

2. Open the link below in the browser of that computer and allow access.
   If Google says it has not verified the app: Advanced > Go to ... It is your own app.

Press Ctrl+C to cancel.

EOF
  rclone --config "$tmp" config reconnect "$GD_REMOTE:" --auto-confirm </dev/null 2>&1 |
    sed -u -E -e '/Redirect URL|Log in and authorize|^\[/d' -e 's#^.*(http://127\.0\.0\.1:[0-9]+/auth[^ ]*)#     \1\n#' -e 's#^[0-9/]+ [0-9:]+ (NOTICE: )?##'
  rc=${PIPESTATUS[0]}
  if (( rc == 0 )) && match '^token = ' "$tmp" && rclone --config "$tmp" lsf --max-depth 1 "$GD_REMOTE:" >/dev/null; then
    chmod 600 "$tmp" && mv -f "$tmp" "$RCLONE_CONF" && info "Google Drive is connected"
  else rm -f "${tmp:?}"; err "Google Drive was not connected. Nothing was changed."; return 1; fi
}
do_gd_test() { # folder
  local f="$GD_REMOTE:$1/.server-manager-test"
  info "Writing, reading and deleting a test file"
  echo ok | rclone rcat "$f" && [[ $(rclone cat "$f") == ok ]] && rclone deletefile --drive-use-trash=false "$f" || return 1
  rclone about "$GD_REMOTE:" 2>/dev/null || warn "Google did not report the free space"
}
do_gd_disconnect() {
  local tmp; tmp=$(mktemp "$(dirname "$RCLONE_CONF")/connect.XXXXXX") || return 1
  gd_other_sections >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$RCLONE_CONF" || return 1
  [[ -z $(gd_folder) ]] || conf_set "$BACKUP_CONF" REMOTE ""
  info "Files in Google Drive were kept. New backups stay on this server only."
}
wizard_gd_folder() {
  local v
  v=$(ui_input "Google Drive folder" "Folder for the backups of all your servers. It is created if needed:" "$(gd_folder | grep . || echo server-backups)") || return 1
  [[ $v =~ ^[A-Za-z0-9][A-Za-z0-9\ ._/-]*$ && $v != *..* ]] || { ui_msg "Invalid" "Use letters, digits, spaces, dots, - _ and / only."; return 1; }
  run_screen "Test Google Drive" do_gd_test "${v%/}" && conf_set "$BACKUP_CONF" REMOTE "$GD_REMOTE:${v%/}"
}
wizard_gd_connect() {
  local id secret old; old=$(gd_value client_id)
  have rclone || run_screen "Install rclone" apt_install rclone || return 1
  [[ -n $old ]] || ui_msg "Google client ID" "Google needs a client ID of your own. It is free and takes about 5 minutes, once for all your servers.\n\nAt console.cloud.google.com, with any Google account:\n1. Create a project.\n2. APIs & Services > Library: enable 'Google Drive API'.\n3. OAuth consent screen > Get started: any name, Audience 'External'.\n4. Audience > Publish app. Without this the login stops after 7 days.\n5. Clients > Create client: type 'Desktop app'.\n6. Keep the Client ID and Client secret for the next step, and save both in your password manager."
  id=$(ui_input "Google client ID" "Client ID (ends with .apps.googleusercontent.com).\nOn a new server use the same one as before, or old backups are not visible:" "$old") || return 1
  id=${id//[[:space:]]/}
  [[ $id =~ ^[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com$ ]] || { ui_msg "Invalid" "That is not a Google client ID."; return 1; }
  secret=$(ui_password "Google client secret" "Client secret$([[ -n $old && $id == "$old" ]] && echo ' (leave empty to use the saved one)'):") || return 1
  secret=${secret//[[:space:]]/}
  [[ -z $secret && $id == "$old" ]] && secret=$(gd_value client_secret)
  [[ $secret =~ ^[A-Za-z0-9_-]{10,}$ ]] || { ui_msg "Invalid" "That is not a client secret."; return 1; }
  run_screen "Connect Google Drive" do_gd_connect "$id" "$secret" && wizard_gd_folder
}
menu_gdrive() {
  local c v
  gd_connected || { wizard_gd_connect; gd_connected || return; }
  while c=$(ui_menu "Google Drive" "Backups of this server are copied to your own Google Drive, so they survive if the server is lost.\nOnly files made by this tool are visible to it.  Status: $(gd_status)" test "Test the connection and show free space" folder "Choose the folder and turn uploads on" \
      off "Turn uploads off (stay connected)" connect "Log in again or change the account" disconnect "Disconnect Google Drive"); do
    case $c in
      test) v=$(gd_folder); run_screen "Test Google Drive" do_gd_test "${v:-server-backups}" ;;
      folder) wizard_gd_folder ;;
      off) conf_set "$BACKUP_CONF" REMOTE ""; ui_msg "Uploads are off" "New backups stay on this server only." ;;
      connect) wizard_gd_connect ;;
      disconnect) ui_yesno "Disconnect" "Remove the Google login from this server? Files in Google Drive are kept." && run_screen "Disconnect Google Drive" do_gd_disconnect && return ;;
    esac
  done
}
