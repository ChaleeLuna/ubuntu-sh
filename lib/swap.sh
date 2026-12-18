# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Swap
# ---------------------------------------------------------------------------
swap_file() { awk '$3 == "swap" && $1 ~ /^\// && $1 !~ /^\/dev\// { print $1; exit }' /etc/fstab | grep . || echo /swapfile; }
swap_report() {
  free -h; echo; swapon --show | grep . || echo "No swap is active."
  echo; echo "Swappiness: $(cat /proc/sys/vm/swappiness) (lower = use RAM longer)"
}
swap_release() { # deactivates the swap file if it is in use
  local f=$1 used avail
  swapon --noheadings --show=NAME | match -xF "$f" || return 0
  used=$(awk -v f="$f" '$1 == f { print $4 }' /proc/swaps); avail=$(awk '/^MemAvailable/ { print $2 }' /proc/meminfo)
  (( used + 102400 < avail )) || { err "Not enough free RAM to empty the current swap. Stop some apps first."; return 1; }
  swapoff "$f"
}
do_set_swap() { # size in GB
  local f need free cur=0; f=$(swap_file)
  [[ -f $f ]] && cur=$(( $(stat -c %s "$f") / 1024 ))
  need=$(( $1 * 1048576 )); free=$(df --output=avail "$(dirname "$f")" | tail -n1)
  (( free + cur - need > 1048576 )) || { err "Not enough disk space. At least 1 GB must stay free."; return 1; }
  swap_release "$f" || return 1
  [[ $f == /?* ]] && rm -f -- "${f:?}"
  install -m 600 /dev/null "$f" && { fallocate -l "${1}G" "$f" && mkswap "$f" && swapon "$f"; } ||
    { info "Retrying with a fully written file"; dd if=/dev/zero of="$f" bs=1M count=$(( $1 * 1024 )) status=progress && mkswap "$f" && swapon "$f"; } || return 1
  awk '$3 == "swap" { print $1 }' /etc/fstab | match -xF "$f" || echo "$f none swap sw 0 0" >>/etc/fstab
  swapon --show
}
do_remove_swap() {
  local f tmp; f=$(swap_file); swap_release "$f" || return 1
  tmp=$(mktemp); awk -v f="$f" '!($1 == f && $3 == "swap")' /etc/fstab >"$tmp" && cat "$tmp" >/etc/fstab; rm -f "${tmp:?}"
  [[ $f == /?* ]] && rm -f -- "${f:?}"
}
do_swappiness() { echo "vm.swappiness=$1" >/etc/sysctl.d/99-server-manager.conf && sysctl -p /etc/sysctl.d/99-server-manager.conf; }
menu_swap() {
  local c v ram
  ram=$(awk '/^MemTotal/ { print int($2 / 1048576 + 0.9) }' /proc/meminfo)
  while c=$(ui_menu "Swap Memory" "RAM: ${ram} GB   Swap: $(human $(( $(awk '/^SwapTotal/ { print $2 }' /proc/meminfo) * 1024 )))" \
      status "Show memory and swap" set "Create or resize swap" swappiness "Set swappiness" remove "Remove swap"); do
    case $c in
      status) swap_report | ui_text "Memory" ;;
      set)
        v=$(ui_input "Swap size" "Size in GB (suggested: $(( ram <= 2 ? 2 : ram <= 8 ? 4 : 8 ))):" "$(( ram <= 2 ? 2 : ram <= 8 ? 4 : 8 ))") || continue
        if [[ $v =~ ^[1-9][0-9]?$ ]]; then run_screen "Set swap to $v GB" do_set_swap "$v"; else ui_msg "Invalid" "Enter a whole number from 1 to 99."; fi ;;
      swappiness)
        v=$(ui_input "Swappiness" "0 to 100. 10 is a good value for servers:" 10) || continue
        if [[ $v =~ ^[0-9]{1,3}$ ]] && (( v <= 100 )); then run_screen "Set swappiness to $v" do_swappiness "$v"; else ui_msg "Invalid" "Enter 0 to 100."; fi ;;
      remove) ui_yesno "Remove swap" "Without swap, apps are killed when RAM runs out. Continue?" && run_screen "Remove swap" do_remove_swap ;;
    esac
  done
}
