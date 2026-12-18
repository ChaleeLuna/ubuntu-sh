# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Dialogs (whiptail). All return non-zero on Cancel/Esc.
# ---------------------------------------------------------------------------
ui_size() {
  local s; s=$(stty size 2>/dev/null </dev/tty) || s="24 80"
  UI_H=${s% *} UI_W=${s#* }
  (( UI_H > 0 && UI_W > 0 )) || { UI_H=24; UI_W=80; }
  UI_H=$(( UI_H - 2 )); UI_W=$(( UI_W - 4 ))
  (( UI_H > 32 )) && UI_H=32
  (( UI_W > 100 )) && UI_W=100
  return 0
}
# Date and time in the display zone (Thai time unless changed in System Settings).
ui_tz() { local z; z=$(conf_get "$CONF_DIR/main.conf" DISPLAY_TZ Asia/Bangkok); [[ -e /usr/share/zoneinfo/$z ]] && echo "$z" || echo UTC; }
ui_now() { TZ=$(ui_tz) date "+%a %d %b %Y  %H:%M:%S"; }
ui_back() { printf '%s %s - %s - %s' "$TITLE" "$SM_VERSION" "$(hostname)" "$(ui_now)"; }
# whiptail draws its screen once, so a small background loop rewrites the time
# in the top line every second while a window is open. It saves and restores the
# cursor, and writes in the colours of that line (white on blue).
UI_CLOCK_PID=""
ui_clock_on() {
  local col tz; tz=$(ui_tz); col=$(( ${#TITLE} + ${#SM_VERSION} + ${#HOSTNAME} + 8 ))
  [[ -t 1 || -w /dev/tty ]] || return 0
  ( trap 'exit 0' TERM
    while sleep 1; do printf '\e7\e[1;%dH\e[0;37;44m%s\e[0m\e8' "$col" "$(TZ=$tz date '+%a %d %b %Y  %H:%M:%S')" >/dev/tty 2>/dev/null || exit 0; done
  ) </dev/null >/dev/null 2>&1 3>&- &
  UI_CLOCK_PID=$!
}
ui_clock_off() { [[ -n $UI_CLOCK_PID ]] && { kill "$UI_CLOCK_PID" 2>/dev/null; wait "$UI_CLOCK_PID" 2>/dev/null; }; UI_CLOCK_PID=""; return 0; }
wt() { local rc; ui_clock_on; whiptail --backtitle "$(ui_back)" "$@"; rc=$?; ui_clock_off; return $rc; }
ui_menu() { # title text tag item [tag item...]
  local t=$1 x=$2 lines h lh; shift 2
  ui_size
  lines=$(printf '%b\n' "$x" | fold -s -w $(( UI_W - 6 )) | wc -l)
  lh=$(( $# / 2 )); (( lh < 2 )) && lh=2; h=$(( lh + lines + 7 ))
  if (( h > UI_H )); then h=$UI_H; lh=$(( UI_H - lines - 7 )); fi
  (( lh < 2 )) && lh=2
  wt --title "$t" --ok-button Select --cancel-button Back \
    --menu "$x" "$h" "$UI_W" "$lh" -- "$@" 3>&1 1>/dev/tty 2>&3 </dev/tty
}
ui_msg() { # title text
  printf '%b\n' "$2" | ui_text "$1"
}
ui_yesno() { # title text [default: no]
  ui_size; local n d=(); n=$(printf '%b\n' "$2" | fold -s -w $(( UI_W - 6 )) | wc -l)
  [[ ${3:-no} == no ]] && d=(--defaultno)
  n=$(( n + 7 )); (( n > UI_H )) && n=$UI_H
  wt --title "$1" "${d[@]}" --yesno -- "$2" "$n" "$UI_W" </dev/tty >/dev/tty
}
ui_input() { # title text [default]
  ui_size; local n; n=$(printf '%b\n' "$2" | fold -s -w $(( UI_W - 6 )) | wc -l)
  wt --title "$1" --inputbox -- "$2" $(( n + 8 )) "$UI_W" "${3:-}" 3>&1 1>/dev/tty 2>&3 </dev/tty
}
ui_password() { ui_size; wt --title "$1" --passwordbox -- "$2" 11 "$UI_W" 3>&1 1>/dev/tty 2>&3 </dev/tty; }
ui_text() { # title ; content on stdin. Content never reaches the process list.
  local f n title=$1 opt=(); f=$(mktemp) || return 1
  ui_size; sed 's/\x1b\[[0-9;]*m//g' >"$f"     # dialogs cannot show colours
  [[ -s $f ]] || echo "Nothing to show." >"$f"
  n=$(( $(fold -s -w $(( UI_W - 6 )) "$f" | wc -l) + 7 ))
  # A scrolling window takes the Enter key for itself, so say how to leave it
  if (( n > UI_H )); then n=$UI_H; opt=(--scrolltext); title+=" - arrows scroll, Esc closes"; fi
  wt --title "$title" "${opt[@]}" --textbox "$f" "$n" "$UI_W" </dev/tty >/dev/tty
  rm -f "$f"
}
ui_type_to_confirm() { # text word
  local a; a=$(ui_input "Confirm" "$1\n\nType  $2  to confirm:") || return 1
  [[ $a == "$2" ]] || { ui_msg "Cancelled" "The text did not match. Nothing was changed."; return 1; }
}
ui_pick() { # title text ; "tag<TAB>description" lines on stdin
  local a=() t d
  while IFS=$'\t' read -r t d; do [[ -n $t ]] && a+=("$t" "${d:- }"); done
  (( ${#a[@]} )) || { ui_msg "$1" "Nothing to show yet."; return 1; }
  ui_menu "$1" "$2" "${a[@]}"
}
# Runs a command on a plain screen so its output and prompts stay visible.
run_screen() { # title command...
  local t=$1 rc; shift
  clear; printf '%s\n\n' "${C_H}$t${C_0}"
  "$@"; rc=$?
  echo
  if (( rc == 0 )); then ok "$t"; else err "$t failed (exit code $rc)"; fi
  log "$t: exit $rc"
  read -rsp "Press Enter to continue..." _ </dev/tty; echo
  return $rc
}
edit_file() { if have nano; then nano "$1"; else "${EDITOR:-vi}" "$1"; fi </dev/tty >/dev/tty; }
