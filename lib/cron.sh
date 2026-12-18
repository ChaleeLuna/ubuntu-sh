# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Scheduled jobs (cron)
#
# A job is /etc/cron.d/sm-NAME plus a script in /usr/local/lib/server-manager/jobs.
# The command lives in the script because cron treats "%" specially. Output goes
# to the journal, and a job never overlaps with its own previous run.
# ---------------------------------------------------------------------------
readonly JOBS_DIR="/usr/local/lib/server-manager/jobs"

list_jobs() { local f; for f in /etc/cron.d/sm-*; do [[ -f $f ]] && basename "$f" | sed 's/^sm-//'; done; return 0; }
job_line() { grep -E '^(#off )?[0-9*]' "/etc/cron.d/sm-$1" | head -n 1; }
job_off() { [[ $(job_line "$1") == "#off "* ]]; }
job_schedule() { job_line "$1" | sed 's/^#off //' | cut -d' ' -f1-5; }
job_user() { job_line "$1" | sed 's/^#off //' | cut -d' ' -f6; }
job_command() { sed '1,/^# COMMAND$/d' "$JOBS_DIR/$1"; }
valid_cron() { # "m h dom mon dow"
  local -a f lo=(0 0 1 1 0) hi=(59 23 31 12 7); local i n p
  [[ $1 =~ ^[0-9*,/\ -]+$ ]] || return 1
  IFS=' ' read -ra f <<<"$1"; (( ${#f[@]} == 5 )) || return 1
  for i in 0 1 2 3 4; do
    while IFS= read -r p; do
      [[ $p =~ ^(\*|[0-9]{1,2}(-[0-9]{1,2})?)(/[1-9][0-9]?)?$ ]] || return 1
      for n in $(tr -- '-' ' ' <<<"${p%%/*}" | tr -d '*'); do (( 10#$n >= lo[i] && 10#$n <= hi[i] )) || return 1; done
    done < <(tr ',' '\n' <<<"${f[i]}")
  done
}
do_save_job() { # name user schedule command
  local s="$JOBS_DIR/$1" c="/etc/cron.d/sm-$1" tmp
  valid_app "$1" && valid_cron "$3" && getent passwd "$2" >/dev/null && [[ -n $4 ]] || { err "Invalid job"; return 1; }
  have cron || apt_install cron || return 1
  tmp=$(mktemp) || return 1
  # shellcheck disable=SC2016
  printf '#!/bin/bash\n# Managed by server-manager\ntrap '\''echo "finished with exit code $?"'\'' EXIT\ncd ~ || exit 1\n# COMMAND\n%s\n' "$4" >"$tmp"
  bash -n "$tmp" || { rm -f "${tmp:?}"; err "The command has a syntax error"; return 1; }
  install -d -m 755 "$JOBS_DIR"
  # Readable by the job's user only: commands may contain secrets
  install -o root -g "$(id -gn "$2")" -m 750 "$tmp" "$s"; rm -f "${tmp:?}"
  printf '# Managed by server-manager\nPATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\nMAILTO=""\n%s %s flock -n %s %s 2>&1 | logger -t sm-job-%s\n' \
    "$3" "$2" "$s" "$s" "$1" >"$c.tmp" && chmod 644 "$c.tmp" && mv -f "$c.tmp" "$c"
  systemctl enable --now cron
}
do_run_job() { # name ; same user and logging as cron
  local u; u=$(job_user "$1")
  runuser -u "$u" -- env -i HOME="$(user_home "$u")" LOGNAME="$u" SHELL=/bin/sh PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin flock -n "$JOBS_DIR/$1" "$JOBS_DIR/$1" 2>&1 | tee >(logger -t "sm-job-$1")
  return "${PIPESTATUS[0]}"
}
do_toggle_job() { # name
  if job_off "$1"; then sed -i 's/^#off //' "/etc/cron.d/sm-$1"; else sed -i -E 's/^([0-9*])/#off \1/' "/etc/cron.d/sm-$1"; fi
}
do_remove_job() { rm -f "/etc/cron.d/sm-${1:?}" "${JOBS_DIR:?}/${1:?}"; }
wizard_schedule() { # [current] -> cron expression
  local k t d v h m
  k=$(ui_menu "When" "How often should it run?" daily "Every day at a set time" weekly "Once a week" monthly "Once a month" \
    hourly "Every hour" minutes "Every few minutes" custom "Cron expression") || return 1
  case $k in
    hourly) echo "0 * * * *"; return ;;
    minutes) v=$(ui_menu "When" "Run every" 5 "minutes" 10 "minutes" 15 "minutes" 30 "minutes") || return 1; echo "*/$v * * * *"; return ;;
    custom)
      v=$(ui_input "Cron expression" "Five fields: minute hour day month weekday\nExample: 30 2 * * 1-5  (02:30 on Monday to Friday)" "${1:-0 3 * * *}") || return 1
      read -r v < <(tr -s ' ' <<<"$v") ;;
  esac
  if [[ $k != custom ]]; then
    t=$(ui_input "Time" "24-hour format. Server time now: $(date '+%H:%M %Z')" "03:00") || return 1
    [[ $t =~ ^([01][0-9]|2[0-3]):([0-5][0-9])$ ]] || { ui_msg "Invalid" "Use a time like 03:00."; return 1; }
    h=$(( 10#${BASH_REMATCH[1]} )); m=$(( 10#${BASH_REMATCH[2]} ))
    case $k in
      daily) v="$m $h * * *" ;;
      weekly) d=$(ui_menu "Day" "On which day?" 1 Monday 2 Tuesday 3 Wednesday 4 Thursday 5 Friday 6 Saturday 0 Sunday) || return 1; v="$m $h * * $d" ;;
      monthly) d=$(ui_input "Day" "Day of the month (1 to 28):" 1) || return 1; [[ $d =~ ^([1-9]|1[0-9]|2[0-8])$ ]] || { ui_msg "Invalid" "Enter 1 to 28."; return 1; }; v="$m $h $d * *" ;;
    esac
  fi
  valid_cron "$v" || { ui_msg "Invalid" "That is not a valid schedule."; return 1; }
  echo "$v"
}
wizard_add_job() {
  local n u s c
  n=$(ui_input "Add job" "Short name (lowercase letters, digits, - and _):") || return
  valid_app "$n" || { ui_msg "Invalid" "Invalid name."; return; }
  [[ -e /etc/cron.d/sm-$n ]] && { ui_msg "Exists" "A job named $n already exists."; return; }
  c=$(ui_input "Add job" "Command to run, with full paths:\nExample: curl -fsS https://example.com/cron") && [[ -n $c ]] || return
  u=$({ printf 'root\tFull rights. Only if the job needs them\n'; for u in $(human_users); do printf '%s\tuser\n' "$u"; done; } | ui_pick "Run as" "Which user runs the job?") || return
  s=$(wizard_schedule) || return
  run_screen "Add job $n" do_save_job "$n" "$u" "$s" "$c"
}
menu_job() { # name
  local n=$1 c v
  while c=$(ui_menu "Job: $n" "Schedule: $(job_schedule "$n")    User: $(job_user "$n")    $(job_off "$n" && echo PAUSED || echo active)\nCommand: $(job_command "$n" | head -n 1 | cut -c1-70)" \
      run "Run now" logs "Show output" schedule "Change the schedule" command "Change the command" toggle "Pause or resume" remove "Delete"); do
    case $c in
      run) run_screen "Run $n" do_run_job "$n" ;;
      logs) journalctl -q -t "sm-job-$n" -n 300 -r --no-pager | ui_text "$n (newest first)" ;;
      schedule) v=$(wizard_schedule "$(job_schedule "$n")") && run_screen "Reschedule $n" do_save_job "$n" "$(job_user "$n")" "$v" "$(job_command "$n")" ;;
      command) v=$(ui_input "Command" "Command to run:" "$(job_command "$n")") && [[ -n $v ]] && run_screen "Update $n" do_save_job "$n" "$(job_user "$n")" "$(job_schedule "$n")" "$v" ;;
      toggle) run_screen "Pause or resume $n" do_toggle_job "$n" ;;
      remove) ui_yesno "Delete" "Delete the job $n?" && run_screen "Delete $n" do_remove_job "$n" && return ;;
    esac
  done
}
other_jobs() {
  local u f
  echo "Personal crontabs"; for u in root $(human_users); do crontab -l -u "$u" 2>/dev/null | grep -vE '^[[:space:]]*(#|$)' | sed "s/^/  $u: /"; done
  echo; echo "System files"; for f in /etc/crontab /etc/cron.d/*; do [[ $f == */sm-* || ! -f $f ]] || grep -HE '^[[:space:]]*[0-9*@]' "$f" | sed 's/^/  /'; done
  echo; echo "Run by the system"; for f in hourly daily weekly monthly; do echo "  $f: $(ls "/etc/cron.$f" 2>/dev/null | paste -sd' ')"; done
}
menu_cron() {
  local c n
  while c=$(ui_menu "Scheduled Jobs" "Server time: $(date '+%F %H:%M %Z')" list "Manage jobs" add "Add a job" others "Show jobs not made with this tool"); do
    case $c in
      list) n=$(for n in $(list_jobs); do printf '%s\t%-14s %-10s %s\n' "$n" "$(job_schedule "$n")" "$(job_user "$n")" "$(job_off "$n" && echo PAUSED || echo active)"; done | ui_pick "Jobs" "minute hour day month weekday") && menu_job "$n" ;;
      add) wizard_add_job ;;
      others) other_jobs | ui_text "Other scheduled jobs" ;;
    esac
  done
}
