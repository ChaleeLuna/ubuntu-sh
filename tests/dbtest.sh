#!/bin/bash
# Tests of "Test an app's database connection", run as root on a test VM next to new.sh: sudo bash dbtest.sh
cd /home/ubuntu || exit 1
. ./new.sh
install -m 755 new.sh "$BIN_PATH"
ok(){ echo "ok   $1"; }; bad(){ echo "FAIL $1${2:+: $2}"; }
have docker || do_install_docker >/dev/null 2>&1
pg_installed || do_install_postgres 18 >/dev/null 2>&1
pg_ready || pg_up >/dev/null 2>&1
pg_sql -c "drop database if exists dbt" >/dev/null 2>&1; pg_sql -c "drop role if exists dbt" >/dev/null 2>&1
do_pg_create dbt dbt 'p@ss:w/rd' >/dev/null 2>&1 || bad "setup database"

# Reading the settings: a URL (percent-encoded), or DB_* / PG* parts
r=$(printf '# c\nOTHER=1\nDATABASE_URL="postgresql://dbt:p%%40ss%%3Aw%%2Frd@postgres:5432/dbt?sslmode=disable"\n' | dbt_parse_env)
[[ $r == $'postgres\t5432\tdbt\tp@ss:w/rd\tdbt\tdisable\tDATABASE_URL' ]] && ok "parse url" || bad "parse url" "$r"
r=$(printf "DB_HOST=postgres\nDB_PORT='5433'\nDB_USERNAME=u1\nDB_PASSWORD=secret\nDB_DATABASE=d1\n" | dbt_parse_env)
[[ $r == $'postgres\t5433\tu1\tsecret\td1\t\tDB_HOST' ]] && ok "parse DB_ parts" || bad "parse DB_ parts" "$r"
r=$(printf "PGHOST=db.example.com\nPGUSER=u2\nPGPASSWORD=x\nPGDATABASE=d2\n" | dbt_parse_env)
[[ $r == $'db.example.com\t5432\tu2\tx\td2\t\tPGHOST' ]] && ok "parse PG parts" || bad "parse PG parts" "$r"
r=$(printf 'X=1\n' | dbt_parse_env); [[ -z $r ]] && ok "nothing found" || bad "nothing found" "$r"

# An app that is connected and running, with a good URL
mkdir -p "$APPS_DIR/dbtapp"; printf 'services:\n  web:\n    image: nginx:alpine\n    env_file: .env\n' >"$APPS_DIR/dbtapp/compose.yml"
printf 'DATABASE_URL=postgresql://dbt:p%%40ss%%3Aw%%2Frd@postgres:5432/dbt\n' >"$APPS_DIR/dbtapp/.env"
do_pg_connect_app dbtapp >/dev/null 2>&1
out=$(dbt_run_app dbtapp 2>&1); r=$?
[[ $r == 0 ]] && grep -q "^OK *Host name" <<<"$out" && grep -q "^OK *Login" <<<"$out" && grep -q "^OK *Database" <<<"$out" && grep -q "running container" <<<"$out" \
  && ok "connected app passes" || bad "connected app passes" "$out"
! grep -q 'p@ss' <<<"$out" && ok "password not shown" || bad "password not shown"

# Wrong password: says so and how to fix it
printf 'DATABASE_URL=postgresql://dbt:wrong@postgres:5432/dbt\n' >"$APPS_DIR/dbtapp/.env"; app_action start dbtapp >/dev/null 2>&1
out=$(dbt_run_app dbtapp 2>&1); r=$?
[[ $r != 0 ]] && grep -q "^FAIL *Login" <<<"$out" && grep -qi "password" <<<"$out" && ok "wrong password" || bad "wrong password" "$out"

# Missing database
printf 'DATABASE_URL=postgresql://dbt:p%%40ss%%3Aw%%2Frd@postgres:5432/nope\n' >"$APPS_DIR/dbtapp/.env"; app_action start dbtapp >/dev/null 2>&1
out=$(dbt_run_app dbtapp 2>&1)
grep -q "^FAIL *Database" <<<"$out" && grep -q "^OK *Login" <<<"$out" && ok "missing database" || bad "missing database" "$out"

# localhost inside a container is the container itself
printf 'DATABASE_URL=postgresql://dbt:x@127.0.0.1:5432/dbt\n' >"$APPS_DIR/dbtapp/.env"; app_action start dbtapp >/dev/null 2>&1
out=$(dbt_run_app dbtapp 2>&1)
grep -q "^FAIL *Port" <<<"$out" && grep -q "postgres:5432" <<<"$out" && ok "localhost hint" || bad "localhost hint" "$out"

# A stopped app is tested from its database network
printf 'DATABASE_URL=postgresql://dbt:p%%40ss%%3Aw%%2Frd@postgres:5432/dbt\n' >"$APPS_DIR/dbtapp/.env"; app_action stop dbtapp >/dev/null 2>&1
out=$(dbt_run_app dbtapp 2>&1); r=$?
[[ $r == 0 ]] && grep -q "sm-db-dbtapp" <<<"$out" && ok "stopped app" || bad "stopped app" "$out"

# An app that is not connected: the name does not resolve, and the hint says to connect it
mkdir -p "$APPS_DIR/dbtnew"; printf 'services:\n  web:\n    image: nginx:alpine\n' >"$APPS_DIR/dbtnew/compose.yml"
printf 'DB_HOST=postgres\nDB_USER=dbt\nDB_PASSWORD=x\nDB_NAME=dbt\n' >"$APPS_DIR/dbtnew/.env"
out=$(dbt_run_app dbtnew 2>&1); r=$?
[[ $r != 0 ]] && grep -q "^FAIL *Host name" <<<"$out" && grep -q "Connect an app" <<<"$out" && ok "not connected" || bad "not connected" "$out"

# No settings in the app: a pasted URL is used
printf '' >"$APPS_DIR/dbtnew/.env"; do_pg_connect_app dbtnew >/dev/null 2>&1
out=$(dbt_run_app dbtnew 2>&1); r=$?
[[ $r == 3 ]] && ok "no settings found" || bad "no settings found" "exit $r $out"
out=$(DBT_URL='postgresql://dbt:p%40ss%3Aw%2Frd@postgres/dbt' dbt_run_app dbtnew 2>&1); r=$?
[[ $r == 0 ]] && grep -q "pasted" <<<"$out" && ok "pasted url" || bad "pasted url" "$out"

# The password never reaches the process list
printf 'DATABASE_URL=postgresql://dbt:p%%40ss%%3Aw%%2Frd@postgres:5432/dbt\n' >"$APPS_DIR/dbtapp/.env"; app_action start dbtapp >/dev/null 2>&1
( while sleep 0.2; do ps -eo args; done >/tmp/dbt-ps.log ) & w=$!
dbt_run_app dbtapp >/dev/null 2>&1; kill $w
! grep -q 'p@ss\|p%40ss' /tmp/dbt-ps.log && ok "not in process list" || bad "not in process list"

for a in dbtapp dbtnew; do do_pg_disconnect_app "$a" >/dev/null 2>&1; dc "$a" down >/dev/null 2>&1; rm -rf "${APPS_DIR:?}/$a"; done
pg_sql -c "drop database dbt" >/dev/null 2>&1; pg_sql -c "drop role dbt" >/dev/null 2>&1
