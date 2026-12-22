# --- Test an app's database connection -----------------------------------------
# Tests the PostgreSQL settings an app uses from where the app runs: inside its
# running container's network, else its database network. A throwaway container
# of the PostgreSQL image does the test; the password goes in an env file only.

# Reads KEY=VALUE lines and finds the database settings: a postgres:// URL
# (DATABASE_URL first), else DB_* / PG* / POSTGRES_* parts.
# Prints: host<TAB>port<TAB>user<TAB>password<TAB>database<TAB>sslmode<TAB>key
dbt_parse_env() {
  local l k v url="" ukey="" rest q hp auth h p u="" pw="" d="" ssl="" key
  local -A kv=()
  while IFS= read -r l || [[ -n $l ]]; do
    l=${l%$'\r'}; l=${l#export }
    [[ $l =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    k=${BASH_REMATCH[1]}; v=${BASH_REMATCH[2]}
    if [[ $v =~ ^\"(.*)\"$ || $v =~ ^\'(.*)\'$ ]]; then v=${BASH_REMATCH[1]}; fi
    kv[$k]=$v
    if [[ $v =~ ^postgres(ql)?:// ]] && [[ -z $url || $k == DATABASE_URL ]]; then url=$v; ukey=$k; fi
  done
  if [[ -n $url ]]; then
    rest=${url#*://}; q=""
    [[ $rest == *\?* ]] && { q=${rest#*\?}; rest=${rest%%\?*}; }
    hp=${rest%%/*}; [[ $rest == */* ]] && d=${rest#*/}
    if [[ $hp == *@* ]]; then auth=${hp%@*}; hp=${hp##*@}; u=${auth%%:*}; [[ $auth == *:* ]] && pw=${auth#*:}; fi
    if [[ $hp =~ ^\[([^]]*)\](:([0-9]+))?$ ]]; then h=${BASH_REMATCH[1]}; p=${BASH_REMATCH[3]}
    else h=${hp%%:*}; p=""; [[ $hp == *:* ]] && p=${hp#*:}; fi
    u=$(dbt_decode "$u"); pw=$(dbt_decode "$pw"); d=$(dbt_decode "$d")
    ssl=$(sed -n 's/.*\(^\|&\)sslmode=\([a-z-]*\).*/\2/p' <<<"$q")
    key=$ukey
  else
    for k in DB_HOST PGHOST POSTGRES_HOST DATABASE_HOST; do [[ -n ${kv[$k]:-} ]] && { h=${kv[$k]}; key=$k; break; }; done
    [[ -n ${key:-} ]] || return 0
    for k in DB_PORT PGPORT POSTGRES_PORT DATABASE_PORT; do [[ -n ${kv[$k]:-} ]] && { p=${kv[$k]}; break; }; done
    for k in DB_USER DB_USERNAME PGUSER POSTGRES_USER DATABASE_USER; do [[ -n ${kv[$k]:-} ]] && { u=${kv[$k]}; break; }; done
    for k in DB_PASSWORD DB_PASS PGPASSWORD POSTGRES_PASSWORD DATABASE_PASSWORD; do [[ -n ${kv[$k]:-} ]] && { pw=${kv[$k]}; break; }; done
    for k in DB_NAME DB_DATABASE PGDATABASE POSTGRES_DB DATABASE_NAME; do [[ -n ${kv[$k]:-} ]] && { d=${kv[$k]}; break; }; done
    ssl=${kv[PGSSLMODE]:-}
  fi
  [[ -n $h ]] || return 0
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$h" "${p:-5432}" "$u" "$pw" "${d:-$u}" "$ssl" "$key"
}
dbt_decode() { local s=${1//\\/\\\\}; printf '%b' "${s//%/\\x}"; }

# The test inside the throwaway container. Prints "dns|port|psql ok|fail detail".
# shellcheck disable=SC2016
DBT_SCRIPT='
if printf %s "$PGHOST" | grep -Eq "^[0-9.]+$|:"; then echo "dns ok $PGHOST"
else a=$(getent hosts "$PGHOST" | awk "{print \$1; exit}"); if [ -n "$a" ]; then echo "dns ok $a"; else echo "dns fail"; exit 0; fi; fi
pg_isready -q -t 5; r=$?
case $r in 0) echo "port ok" ;; 1) echo "port starting" ;; *) echo "port fail"; exit 0 ;; esac
e=$(psql -X -qAt -c "select 1" 2>&1 >/dev/null) && echo "psql ok" || echo "psql fail $(printf %s "$e" | grep -m1 . | sed "s/^psql: //; s/^error: //")"
'
dbt_line() { printf '%-5s%-11s%s\n' "$1" "$2" "$3"; }
dbt_run_app() { # app ; DBT_URL in the environment = a pasted URL. Exit 0 ok, 1 failed, 3 no settings
  local a=$1 info="" src="" id c="" net where img f out h p u pw d ssl key dns port msg rc=1
  app_exists "$a" || { err "Unknown app: $a"; return 2; }
  if [[ -n ${DBT_URL:-} ]]; then
    info=$(printf 'DATABASE_URL=%s\n' "$DBT_URL" | dbt_parse_env); src="the pasted URL"
    c=$(docker ps -q --filter "label=com.docker.compose.project=$a" | head -n 1)
  else
    for id in $(docker ps -q --filter "label=com.docker.compose.project=$a"); do
      [[ -z $c ]] && c=$id
      info=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$id" | dbt_parse_env)
      [[ -n $info ]] && { c=$id; src="the running container"; break; }
    done
    if [[ -z $info && -f $APPS_DIR/$a/.env ]]; then info=$(dbt_parse_env <"$APPS_DIR/$a/.env"); src="$APPS_DIR/$a/.env"; fi
  fi
  [[ -n $info ]] || { echo "No database settings found for $a: no postgres:// URL and no DB_HOST or PGHOST."; return 3; }
  IFS=$'\x1f' read -r h p u pw d ssl key < <(tr '\t' '\037' <<<"$info")
  if [[ -n $c ]]; then net="container:$c"; where="its running container $(docker inspect -f '{{.Name}}' "$c" | sed 's#^/##')"
  elif docker network inspect "$(pg_net "$a")" >/dev/null 2>&1; then net=$(pg_net "$a"); where="its database network $net (the app is not running)"
  else net=bridge; where="Docker's default network (the app is not running and not connected to the database)"; fi
  img=$(docker inspect -f '{{.Config.Image}}' "$PG_BOX" 2>/dev/null) || img="postgres:18-alpine"
  f=$(umask 077; mktemp) || return 1
  printf 'PGHOST=%s\nPGPORT=%s\nPGUSER=%s\nPGPASSWORD=%s\nPGDATABASE=%s\nPGCONNECT_TIMEOUT=5\n%s' "$h" "$p" "$u" "$pw" "$d" "${ssl:+PGSSLMODE=$ssl$'\n'}" >"$f"
  out=$(timeout 90 docker run --rm --env-file "$f" --network "$net" --entrypoint sh "$img" -c "$DBT_SCRIPT" 2>&1)
  rm -f "$f"
  echo "Testing $a from $where"
  echo "Settings from $src${src:+ }($key): user $u, host $h, port $p, database $d${ssl:+, sslmode $ssl}"
  echo
  dns=$(sed -n 's/^dns //p' <<<"$out"); port=$(sed -n 's/^port //p' <<<"$out"); msg=$(sed -n 's/^psql //p' <<<"$out")
  if [[ -z $dns ]]; then dbt_line FAIL "Test" "could not run: $(tail -n 1 <<<"$out")"; return 1; fi
  if [[ $dns == fail ]]; then
    dbt_line FAIL "Host name" "$h is not known from there"
    if [[ $h == postgres ]] && ! pg_app_connected "$a"; then echo "Fix: Database Management > Connect an app > $a"
    else echo "Fix: check the host name in the app's settings"; fi
    return 1
  fi
  dbt_line OK "Host name" "$h -> ${dns#ok }"
  case $port in
    ok) dbt_line OK "Port" "$p accepts connections" ;;
    starting) dbt_line FAIL "Port" "$p answers, but the database is starting up. Try again in a moment."; return 1 ;;
    *) dbt_line FAIL "Port" "nothing answers on $h:$p"
       if [[ $h == 127.0.0.1 || $h == localhost || $h == ::1 ]]; then echo "Fix: inside a container $h is the container itself. Use host postgres:5432 (after Database Management > Connect an app)."
       elif [[ $h == postgres && $p != 5432 ]]; then echo "Fix: inside Docker the database listens on 5432, not $p."
       else echo "Fix: is the database running, and does a firewall allow port $p?"; fi
       return 1 ;;
  esac
  case $msg in
    ok) dbt_line OK "Login" "as $u"; dbt_line OK "Database" "$d"; rc=0 ;;
    *"database \"$d\" does not exist"*|*"database \""*"\" does not exist"*)
      dbt_line OK "Login" "as $u"; dbt_line FAIL "Database" "$d does not exist"
      echo "Fix: create it in Database Management > Create database and user, or correct the name" ;;
    *"permission denied for database"*|*"not have CONNECT privilege"*)
      dbt_line OK "Login" "as $u"; dbt_line FAIL "Database" "$u may not connect to $d"
      echo "Fix: use the user that owns $d" ;;
    *)
      dbt_line FAIL "Login" "${msg#fail }"; dbt_line SKIP "Database" "not checked"
      if [[ $msg == *password* ]]; then echo "Fix: Database Management > New random password for $u, then put it in App Management > $a > Edit environment, and restart $a"
      elif [[ $msg == *"role \"$u\" does not exist"* ]]; then echo "Fix: user $u does not exist. Create it in Database Management > Create database and user"
      elif [[ $msg == *pg_hba* ]]; then echo "Fix: the database does not accept this user from there (pg_hba.conf)"; fi ;;
  esac
  return $rc
}
wizard_dbtest() { # [app]
  local a=${1:-} out rc url
  [[ -n $a ]] || a=$(list_apps | while read -r x; do printf '%s\t%s\n' "$x" "$(project_state "$x")"; done | ui_pick "Apps" "Test the database connection of which app?") || return
  out=$(dbt_run_app "$a" 2>&1); rc=$?
  if (( rc == 3 )); then
    url=$(ui_password "Database URL" "$out\n\nPaste the URL to test, for example\npostgresql://USER:PASSWORD@postgres:5432/DATABASE") || return
    [[ -n $url ]] || return
    out=$(DBT_URL=$url dbt_run_app "$a" 2>&1)
  fi
  ui_msg "Database connection: $a" "$out"
}
