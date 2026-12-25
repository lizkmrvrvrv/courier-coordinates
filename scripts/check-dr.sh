#!/usr/bin/env bash
# Один шард на двух временных PostgreSQL 16. Сеть не слушаем.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d /tmp/courier-dr.XXXXXXXX)
unset PGSERVICE PGHOSTADDR PGOPTIONS
export PGHOST="$tmp" PGUSER=postgres PGDATABASE=positions
cleanup() {
  for i in 2 1; do
    if [[ -f "$tmp/db$i/postmaster.pid" ]]; then
      pg_ctl -D "$tmp/db$i" -m fast -w stop
    fi
  done
  rm -rf "$tmp"
}
trap cleanup EXIT

for i in 1 2; do
  export PGPORT="5743$i"
  initdb -D "$tmp/db$i" -U postgres --locale=C --encoding=UTF8 --auth-local=trust --auth-host=reject >/dev/null
  cat >> "$tmp/db$i/postgresql.conf" <<CONF
listen_addresses = ''
unix_socket_directories = '$tmp'
port = $PGPORT
wal_level = logical
wal_receiver_status_interval = '1s'
CONF
  pg_ctl -D "$tmp/db$i" -l "$tmp/db$i.log" -w start
  createdb positions
  psql -Xq -v ON_ERROR_STOP=1 <<'SQL'
CREATE ROLE courier_owner LOGIN;
CREATE ROLE reader LOGIN;
CREATE ROLE ingest LOGIN;
CREATE ROLE analytics LOGIN;
CREATE ROLE dr_repl REPLICATION LOGIN;
ALTER DATABASE positions OWNER TO courier_owner;
SQL
  psql -Xq -v ON_ERROR_STOP=1 -U courier_owner -f db/schema.sql -f db/access.sql
done

primary_db() { psql -p 57431 -XqAt -v ON_ERROR_STOP=1 "$@"; }
standby_db() { psql -p 57432 -XqAt -v ON_ERROR_STOP=1 "$@"; }
await_true() {
  for _ in {1..30}; do
    if [[ $("$@") == t ]]; then return 0; fi
    sleep 0.5
  done
  echo "Timed out waiting for $*" >&2
  return 1
}
expect_rejection() {
  local sqlstate=$1
  shift
  if "$@" -v VERBOSITY=verbose 2>"$tmp/error"; then
    echo "Unexpected successful write" >&2
    return 1
  fi
  grep -q "$sqlstate" "$tmp/error" || { cat "$tmp/error" >&2; return 1; }
}

primary_db -U courier_owner -f db/dr-publisher.sql -f db/enable-writes.sql
standby_db -U courier_owner -f db/dr-subscriber.sql
courier=00000000-0000-0000-0000-000000000001
point="INSERT INTO position_history VALUES ('$courier',gen_random_uuid(),now(),5,10,1,1)"
expect_rejection 55000 primary_db -U ingest -c "$point"
expect_rejection 42501 standby_db -U ingest -c "$point"

standby_db -c "CREATE SUBSCRIPTION courier_dr
  CONNECTION 'host=$tmp port=57431 user=dr_repl dbname=positions'
  PUBLICATION courier_dr WITH (synchronous_commit='on',copy_data=true)"
await_true standby_db -c "SELECT count(*)=3 FROM pg_subscription_rel WHERE srsubstate='r'"
await_true primary_db -U ingest -c 'SELECT dr_tick()>clock_timestamp()'
primary_db -U ingest -c "$point; INSERT INTO current_positions VALUES ('$courier',now(),5,10)"
# Вызов только в новой транзакции. Проверяем, что сразу после разрешения
# выдать ack обе строки уже доступны пользователю аналитики.
test "$(primary_db -U ingest -c 'SELECT dr_ack_ready()')" = t
test "$(standby_db -U analytics -c 'SELECT count(*) FROM position_history JOIN current_positions USING(courier_id)')" = 1

# Слот остаётся активным, но применение нового COMMIT заблокировано.
standby_db -c 'BEGIN; LOCK TABLE position_history IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep(2); ROLLBACK' &
lock_pid=$!
await_true standby_db -c "SELECT EXISTS (SELECT FROM pg_locks WHERE relation='position_history'::regclass
  AND mode='AccessExclusiveLock' AND granted)"
primary_db -U ingest -c "$point"
test "$(primary_db -U ingest -c 'SELECT dr_ack_ready()')" = f
test "$(primary_db -U ingest -c 'SELECT count(*) FROM dr_progress')" = 1
wait "$lock_pid"
await_true standby_db -U analytics -c 'SELECT count(*)=2 FROM position_history'
await_true primary_db -U ingest -c 'SELECT dr_ack_ready()'

# Даже если опрос остановился вместе с каналом, старое разрешение истекает.
standby_db -c 'ALTER SUBSCRIPTION courier_dr DISABLE'
await_true primary_db -c "SELECT NOT active FROM pg_replication_slots WHERE slot_name='courier_dr'"
# Разрешение на запись ещё действует, но новый COMMIT уже нельзя подтвердить.
primary_db -U ingest -c "$point"
test "$(primary_db -U ingest -c 'SELECT dr_ack_ready()')" = f
test "$(primary_db -U reader -c 'SELECT count(*) FROM position_history')" = 3
test "$(standby_db -U reader -c 'SELECT count(*) FROM position_history')" = 2
echo "Waiting for the 45 second write lease to expire"
sleep 46
expect_rejection 55000 primary_db -U ingest -c "$point"
await_true primary_db -U ingest -c 'SELECT dr_tick() IS NULL'
standby_db -U courier_owner -f db/enable-writes.sql
standby_db -U ingest -c "$point"
test "$(standby_db -U reader -c 'SELECT count(*) FROM position_history')" = 3
echo "Replication, write protection and local activation passed"
