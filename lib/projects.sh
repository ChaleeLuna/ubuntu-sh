# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Compose projects anywhere on this server
#
# Finds compose files on disk and projects Docker already knows, and controls
# them where they are. Administrators only: whoever can edit a compose file
# that root starts can become root, so deploy users get /opt/apps only.
# ---------------------------------------------------------------------------
readonly SCAN_DIRS=(/home /root /opt /srv /var/www /data)

scan_compose_files() {
  local d dirs=(); for d in "${SCAN_DIRS[@]}"; do [[ -d $d ]] && dirs+=("$d"); done
  find "${dirs[@]}" -xdev -maxdepth 7 -type d \( -name '.?*' -o -name node_modules -o -name vendor -o -name venv \) -prune -o \
    -type f \( -name 'compose*.yml' -o -name 'compose*.yaml' -o -name 'docker-compose*.yml' -o -name 'docker-compose*.yaml' \) ! -name '*override*' \
    -exec grep -lE '^"?services"?:' {} + 2>/dev/null | sort
}
known_projects() { docker compose ls -a --format json 2>/dev/null | jq -r '.[] | [.Name, (.ConfigFiles | if . == "" then "?" else . end)] | @tsv'; }
list_projects() { # "NAME<TAB>FILE<TAB>STATE"; the name is "-" if it was never started
  local -A seen=(); local n files f first list
  while IFS=$'\t' read -r n files; do
    first=""; IFS=',' read -ra list <<<"$files"
    for f in "${list[@]}"; do f=$(readlink -m -- "$f"); seen["$f"]=1; first=${first:-$f}; done
    [[ $files == "?" ]] && first="?"
    printf '%s\t%s\t%s\n' "$n" "$first" "$(project_state "$n")"
  done < <(known_projects)
  while IFS= read -r f; do f=$(readlink -m -- "$f"); [[ -n ${seen["$f"]:-} ]] || printf '%s\t%s\t%s\n' - "$f" "not started"; done < <(scan_compose_files)
}
project_label() { docker ps -a --filter "label=com.docker.compose.project=$1" --format "{{.Label \"com.docker.compose.project.$2\"}}" | awk 'NR == 1'; }
# By name only, from a directory without a compose file: Compose then works on the
# existing containers and cannot pick up another file by accident.
dc_name() { ( cd / && docker compose -p "$@" ); }
dc_file() { # project file args... ; repeats the options the project was started with
  local n=$1 f=$2 v opt=() list; shift 2
  v=$(project_label "$n" config_files)
  if [[ -n $v ]]; then IFS=',' read -ra list <<<"$v"; else list=("$f"); fi
  for v in "${list[@]}"; do [[ -f $v ]] || { err "$v does not exist any more"; return 1; }; opt+=(-f "$v"); done
  v=$(project_label "$n" working_dir); [[ -d $v ]] && opt+=(--project-directory "$v")
  v=$(project_label "$n" environment_file)
  if [[ -n $v ]]; then IFS=',' read -ra list <<<"$v"; for v in "${list[@]}"; do [[ -f $v ]] && opt+=(--env-file "$v"); done; fi
  ( cd "$(dirname "$f")" && docker compose -p "$n" "${opt[@]}" "$@" )
}
project_action() { # action project file
  local n=$2 f=$3 rc
  case $1 in
    create)  dc_file "$n" "$f" config --format json | compose_warnings && dc_file "$n" "$f" up -d && app_wait_healthy "$n" ;;
    start)   dc_name "$n" start && app_wait_healthy "$n" ;;
    stop)    dc_name "$n" stop ;;
    restart) dc_name "$n" restart && app_wait_healthy "$n" ;;
    update)  dc_file "$n" "$f" pull --ignore-buildable && dc_file "$n" "$f" up -d --build --remove-orphans && app_wait_healthy "$n" ;;
    *) return 2 ;;
  esac; rc=$?
  log "project $1 $n: exit $rc"; echo; dc_name "$n" ps -a
  (( rc == 0 )) || err "$1 of $n did not finish cleanly. Check its logs."
  return "$rc"
}
# Two files in directories with the same name would get the same project name, and
# starting one would replace the containers of the other.
new_project_name() { # file
  local n; n=$( cd "$(dirname "$1")" && docker compose -f "$1" config --format json 2>&1 ) || { printf '%s\n' "$n" | ui_text "Compose rejected the file"; return 1; }
  n=$(jq -r '.name // empty' <<<"$n" 2>/dev/null)
  while [[ -z $n || $(project_state "$n") != "not created" ]]; do
    n=$(ui_input "Project name" "The name '$n' is already used by another project. Enter a different one:" "${n:-app}-2") || return 1
    valid_app "$n" || n=""
  done
  printf '%s' "$n"
}
menu_project() { # name file
  local n=$1 f=$2 c items v
  if [[ $n == - ]]; then
    ui_yesno "Start project" "$f\n\nThis project was never started. Start it now?" yes || return
    n=$(new_project_name "$f") || return
    run_screen "Start $n" project_action create "$n" "$f"
    [[ $(project_state "$n") != "not created" ]] || return
  fi
  while [[ $(project_state "$n") != "not created" ]]; do
    items=(start "Start" stop "Stop" restart "Restart" logs "Show logs" status "Show containers")
    [[ -f $f ]] && items+=(update "Apply the file, with new images or a new build" view "Show the compose file")
    [[ -f $f ]] && items+=(adopt "Adopt into Web Apps (moves the folder to $APPS_DIR/$n)")
    items+=(uninstall "Uninstall")
    c=$(ui_menu "Project: $n" "Status: $(project_state "$n")\n$f" "${items[@]}") || return
    case $c in
      stop) ui_yesno "Stop" "Stop $n?" && run_screen "Stop $n" project_action stop "$n" "$f" ;;
      start|restart|update) run_screen "${c^} $n" project_action "$c" "$n" "$f" ;;
      logs) dc_name "$n" logs --no-color --tail 200 2>&1 | tr -d '\000-\010\013-\037' | ui_text "$n logs" ;;
      status) dc_name "$n" ps -a 2>&1 | ui_text "$n" ;;
      view) ui_text "$f" <"$f" ;;
      uninstall) wizard_uninstall project "$n" ;;
      adopt)
        v=$(adopt_check "$n" "$f" 2>&1) || { ui_msg "Cannot adopt" "$(sed 's/\x1b\[[0-9;]*m//g' <<<"$v")"; continue; }
        ui_type_to_confirm "$(dirname "$f") moves to $APPS_DIR/$n and becomes a web app. Volumes and networks keep their names, so the data stays. Anything else that uses the old folder must change." "$n" || continue
        run_screen "Adopt $n" do_adopt "$n" "$f" && { menu_app "$n"; return; } ;;
    esac
  done
}
open_project() { # name file ; projects of this tool keep their own menus
  local d; d=$(dirname "$2")
  if [[ $(dirname "$d") == "$APPS_DIR" ]] && app_exists "$(basename "$d")"; then menu_app "$(basename "$d")"
  elif [[ $(dirname "$d") == "$TOOLS_DIR" ]]; then menu_tool "$(basename "$d")"
  elif [[ $d == "$PG_DIR" ]]; then menu_postgres
  else menu_project "$1" "$2"; fi
}
menu_projects() {
  local list i n f s
  while :; do
    clear; echo "Looking for compose files in ${SCAN_DIRS[*]} ..."
    list=$(list_projects)
    i=$(awk -F'\t' '{ f = $2; if (length(f) > 62) f = "..." substr(f, length(f) - 58); printf "%d\t%-13s %s\n", NR, $3, f }' <<<"$list" | { [[ -n $list ]] && cat; } |
      ui_pick "Compose projects" "Found on this server. Choose one to start, stop or manage it.") || return
    IFS=$'\t' read -r n f s <<<"$(sed -n "${i}p" <<<"$list")"
    open_project "$n" "$f"
  done
}
