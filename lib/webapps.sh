# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Web Apps: one standard for every web app in /opt/apps/NAME
#
# The code comes from the app's repository, usually copied in by a GitHub
# Actions workflow on this server's runner ("server-manager app deploy NAME
# DIR"). This tool owns .env, compose.override.yml, the database connection
# and the website. The standard is in webapp_standard_text.
# ---------------------------------------------------------------------------
readonly WAITING_MARK=".sm-waiting"     # a new app that has had no deploy yet

waiting_app() { valid_app "$1" && [[ -f $APPS_DIR/$1/$WAITING_MARK ]]; }

# --- Deploy from a source folder ---------------------------------------------
# Deploy users may start, stop and deploy, but not bring their own files: a compose
# file can mount / and so give root. The runner is in the docker group (root
# already), and may copy from its own work folders only.
deploy_source_ok() { # dir
  local s
  [[ $ROLE != deploy ]] && return 0
  [[ ${SUDO_USER:-} == "$RUNNER_USER" ]] || return 1
  s=$(readlink -f -- "$1") || return 1
  [[ -d $s && $s =~ ^"$RUNNER_DIR"/[^/]+/_work/. ]]
}
# Bind-mount sources inside the folder, relative to it: their data must survive a copy
bind_paths() { # directory ; resolved with the files found there
  local d=$1 l; l=$(compose_files "$d" base 2>/dev/null) || return 0
  ( cd "$d" && COMPOSE_FILE=$l docker compose -p keep config --format json 2>/dev/null ) |
    jq -r '.services[]?.volumes[]? | select(.type == "bind") | .source' 2>/dev/null |
    while IFS= read -r p; do [[ $p == "$d"/* ]] && printf '%s\n' "${p#"$d"/}"; done
}
webapp_keep_paths() { # app [source]
  { printf '%s\n' '.env*' compose.override.yml .git "$WAITING_MARK"
    bind_paths "$APPS_DIR/$1"; [[ -n ${2:-} ]] && bind_paths "$(readlink -f -- "$2")"; } | awk 'NF && !s[$0]++'
}
do_app_sync() { # app source
  local a=$1 d=$APPS_DIR/$1 src p ex=()
  src=$(readlink -f -- "$2") && [[ -d $src ]] || { err "$2 is not a folder"; return 1; }
  [[ $src != "$d" ]] || { err "The source is the app folder itself"; return 1; }
  compose_file "$src" >/dev/null || { err "$src has no compose file (docker-compose.yml). Nothing was copied."; return 1; }
  have rsync || apt_install rsync || return 1
  while IFS= read -r p; do ex+=("--exclude=/$p"); done < <(webapp_keep_paths "$a" "$src")
  install -d -m 750 "$APPS_DIR" "$d" || return 1
  info "Copying $src to $d"
  rsync -a --delete --chown=root:root --chmod=o-rwx "${ex[@]}" "$src/" "$d/" || { err "Copying the code failed"; return 1; }
  chmod 750 "$d"; log "Copied the code of $a from $src"
}
do_app_deploy() { # app [source] ; copies the code first when a source is given
  local a=$1 d=$APPS_DIR/$1 pg=no rc
  exec 7>"/run/lock/server-manager-deploy-$a.lock"
  flock -w 600 7 || { err "Another deploy of $a is still running"; return 1; }
  if [[ -n ${2:-} ]]; then do_app_sync "$a" "$2" 7>&- || { exec 7>&-; return 1; }; fi
  app_exists "$a" || { exec 7>&-; err "$a has no compose file yet. Deploy it with its source folder."; return 1; }
  if waiting_app "$a"; then
    grep -qsx 'PG_CONNECT=yes' "$d/$WAITING_MARK" && pg=yes
    rm -f "${d:?}/$WAITING_MARK"
    if [[ $pg == yes ]]; then
      { pg_join "$a" && OVERRIDE_PG=yes write_override "$d"; } 7>&- || warn "$a could not be connected to the database. Use Database > Connect."
    fi
  fi
  app_action deploy "$a" 7>&-; rc=$?
  exec 7>&-; return "$rc"
}
# The runner may call "sudo server-manager app deploy" without a password
runner_deploy_access() {
  id "$RUNNER_USER" >/dev/null 2>&1 || { err "There is no runner on this server yet"; return 1; }
  ensure_deploy_sudoers && usermod -aG "$DEPLOY_GROUP" "$RUNNER_USER" || return 1
  log "$RUNNER_USER may deploy apps"; ok "Workflows on this server may now run: sudo server-manager app deploy NAME \"\$GITHUB_WORKSPACE\""
}
