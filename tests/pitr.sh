#!/usr/bin/env bash
# End-to-end test of base + binlog backups and point-in-time restore.
# Runs in its own compose project and removes it afterwards.
#
#   tests/pitr.sh              # mysql:8.4
#   tests/pitr.sh mysql:9.7
set -euo pipefail
cd "$(dirname "$0")/.."

export BASE_IMAGE="${1:-mysql:8.4}"
VER=${BASE_IMAGE##*:}
P="pitr-test-${VER//./}"
export TEST_DB_PORT="33${VER//./}"
TEST_REPO="$(mktemp -d)"; export TEST_REPO
TEST_ARCH="$(docker version -f '{{.Server.Arch}}')"; export TEST_ARCH
export BINLOG_UPLOAD_CRON="0 0 1 1 *"    # uploads are run by hand below
FRESH="$P-fresh"
FAILS=0

dc() { docker compose -p "$P" -f docker-compose.test.yml "$@"; }
cleanup() { docker rm -f "$FRESH" >/dev/null 2>&1 || true; dc down -v --remove-orphans >/dev/null 2>&1 || true; rm -rf "$TEST_REPO"; }
trap cleanup EXIT

step()  { printf '\n[%s] === %s\n' "$VER" "$*"; }
check() { if [[ "$2" == "$3" ]]; then echo "  PASS  $1 ($2)"; else echo "  FAIL  $1: got '$2', want '$3'"; FAILS=$((FAILS + 1)); fi; }
has()   { if grep -qF -- "$3" <<<"$2"; then echo "  PASS  $1"; else echo "  FAIL  $1: '$3' not in output"; FAILS=$((FAILS + 1)); fi; }

src()   { dc exec -T -e MYSQL_PWD=rootpw db mysql -uroot -N -B app_production -e "$1"; }
fresh() { docker exec -e MYSQL_PWD=rootpw "$FRESH" mysql -uroot -N -B -e "$1"; }
empty_fresh() { fresh 'DROP DATABASE IF EXISTS app_production; CREATE DATABASE app_production'; }
app()   { dc exec -T backup "$@"; }
snaps() { app restic snapshots --json --tag "$1" | jq length; }
# restore ARGS… into the fresh server, output captured, never aborts the test
restore() {
  dc run --rm --no-deps -T -e DB_HOST="$FRESH" -e DB_USER=root -e DB_PASSWORD=rootpw \
    -e BACKUP_LABEL="${RLABEL:-local-test}" -e I_UNDERSTAND_THIS_OVERWRITES=yes \
    --entrypoint /app/restore.sh backup "$@" 2>&1 | grep -v 'option --database has been used' || true
}
now()   { app date '+%F %T'; }
sums()  { "$1" 'CHECKSUM TABLE app_production.big, app_production.customers, app_production.after_restart'; }
wait_for() { local i; for i in $(seq 1 60); do eval "$1" >/dev/null 2>&1 && return 0; sleep 1; done; echo "  FAIL  timed out: $1"; FAILS=$((FAILS + 1)); }

step "1. seed, start, first base"
dc up -d --build --wait db >/dev/null 2>&1
src "
  CREATE TABLE big (id INT PRIMARY KEY, v VARCHAR(200));
  SET SESSION cte_max_recursion_depth = 1000000;
  INSERT INTO big WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 600000)
    SELECT i, CONCAT(SHA2(i, 256), SHA2(-i, 256)) FROM n;
  CREATE TABLE customers (id INT PRIMARY KEY, name VARCHAR(50));
  INSERT INTO customers VALUES (1, 'Ada'), (2, 'Bola');
  CREATE VIEW v_customers AS SELECT * FROM customers;
  CREATE PROCEDURE p_count() SELECT COUNT(*) FROM customers;
  CREATE EVENT e_yearly ON SCHEDULE EVERY 1 YEAR STARTS '2040-01-01' DO DELETE FROM customers;"
dc up -d --build backup >/dev/null 2>&1
docker run -d --name "$FRESH" --network "${P}_test" -e MYSQL_ROOT_PASSWORD=rootpw "$BASE_IMAGE" >/dev/null
wait_for 'app test -f /state/last-success-base'
dc logs --no-log-prefix backup | grep -vE 'level=|created new cache'
has "base carries its binlog position" "$(app restic snapshots --tag local-test-base --json)" 'binlog-pos=mysql-bin.'

step "2. insert (T1), more inserts, DROP TABLE (T2)"
src "CREATE TABLE payments (id INT PRIMARY KEY, amount INT); INSERT INTO payments VALUES (1, 100), (2, 200), (3, 300)"
T1=$(now); sleep 3
src "INSERT INTO payments VALUES (4, 400)"; sleep 2
src "DROP TABLE payments"; T2=$(now)
echo "  T1=$T1  T2=$T2"

step "3. upload"
app /app/binlog-upload.sh 2>&1

step "4. restore to T1+1s"
T1P=$(app date -d "$T1 1 second" '+%F %T')
wait_for "fresh 'SELECT 1'"; empty_fresh
restore --to "$T1P"
check "payments is back, without the later row" "$(fresh 'SELECT COUNT(*), SUM(amount) FROM app_production.payments' | tr '\t' /)" 3/600
check "procedure and event restored" "$(fresh "SELECT (SELECT COUNT(*) FROM information_schema.routines WHERE routine_schema='app_production') + (SELECT COUNT(*) FROM information_schema.events WHERE event_schema='app_production')")" 2
check "event_scheduler is back on" "$(fresh 'SELECT @@GLOBAL.event_scheduler')" ON

step "4b. refusals leave the target alone"
OUT=$(restore --to "$T1P"); echo "$OUT" | tail -n 1
has "non-empty target refused" "$OUT" "needs an empty database"
empty_fresh
OUT=$(restore --to "$(app date -d '1 hour' '+%F %T')"); echo "$OUT" | tail -n 1
has "target past the last complete upload refused" "$OUT" "binlogs are only complete up to"
OUT=$(restore --to "2020-01-01 00:00:00"); has "target before the first base refused" "$OUT" "no base was taken before the target"
check "target untouched" "$(fresh "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='app_production'")" 0

step "5. second base after small changes"
src "UPDATE big SET v = 'changed' WHERE id BETWEEN 300000 AND 300100"
app /app/backup.sh --force 2>&1 | grep -E 'uploaded|Added'
app restic stats --mode raw-data --tag local-test-base
ADDED=$(app restic snapshots --json --tag local-test-base | jq '[sort_by(.time)[].summary.data_added]')
echo "  data_added per base, oldest first: $(tr -d ' \n' <<<"$ADDED")"
check "second base adds under a third of the first" "$(jq '.[1] < .[0] / 3' <<<"$ADDED")" true

step "6. kill the streamer mid-stream"
app bash -c 'kill -9 $(cat /state/mysqlbinlog.pid)'
src "INSERT INTO customers VALUES (3, 'Chidi'); FLUSH BINARY LOGS; INSERT INTO customers VALUES (4, 'Dayo'); FLUSH BINARY LOGS"
wait_for "[[ \$(app ls /state/binlogs | tail -n 1) == \$(src 'SHOW BINARY LOGS' | tail -n 1 | cut -f1) ]]"
OUT=$(app /app/binlog-upload.sh 2>&1); echo "$OUT"
has "caught up after the kill" "$OUT" "in sync with the server"
FIRST=$(app ls /state/binlogs | head -n 1)
check "no missing files" "$(app ls /state/binlogs | tr '\n' ' ')" "$(src 'SHOW BINARY LOGS' | cut -f1 | sed -n "/$FIRST/,\$p" | tr '\n' ' ')"

step "7. restart MySQL"
BEFORE=$(app ls /state/binlogs | tail -n 1)
dc restart db >/dev/null 2>&1; dc up -d --wait db >/dev/null 2>&1
src "CREATE TABLE after_restart (id INT PRIMARY KEY); INSERT INTO after_restart VALUES (1), (2)"
wait_for "[[ \$(app ls /state/binlogs | tail -n 1) != $BEFORE ]]"
sleep 2; T3=$(now); sleep 1
OUT=$(app /app/binlog-upload.sh 2>&1); echo "$OUT"
has "reconnected to the new file" "$OUT" "in sync with the server"
dc logs --no-log-prefix backup | grep -E 'exited|retrying|streaming from|reach|read binlogs' | tail -n 6

step "7b. restore across the kill and the restart; compare checksums with the source"
empty_fresh; restore --to "$T3" | tail -n 4
echo "  source: $(sums src | tr '\t\n' '  ')"
check "table checksums match" "$(sums fresh)" "$(sums src)"
empty_fresh; restore --to latest | tail -n 1
check "--to latest matches too" "$(sums fresh)" "$(sums src)"
empty_fresh; restore --to "$T1P" | grep 'base .* from'
check "T1 still restorable from the older base" "$(fresh 'SELECT COUNT(*) FROM app_production.payments')" 3

step "8. retention (label with backdated snapshots, dry run)"
app bash -c '
  for d in 0 7 15 21; do restic backup -q --host x --time "$(date -d "-$d days" "+%F %T")" --tag ret-base --tag "binlog-pos=mysql-bin.0000$((50-d)):4" /etc/hostname; done
  for d in 0 7 14 16 20; do restic backup -q --host x --time "$(date -d "-$d days" "+%F %T")" --tag ret-binlog --tag "synced-to=$d" /etc/hostname; done'
OUT=$(app env BACKUP_LABEL=ret /app/prune.sh --dry-run 2>&1); grep -E '^\[prune|keep [0-9]+ snap|remove [0-9]+ snap|Would|^[0-9a-f]{8} ' <<<"$OUT"
check "kept / removed: 2 of 4 bases, 3 of 5 binlogs" "$(grep -oE '^(keep|remove) [0-9]+ snapshots' <<<"$OUT" | tr -dc '0-9\n' | tr '\n' ' ')" "2 2 3 2 "

step "9. failed dump leaves no snapshot"
N=$(snaps local-test-base)
app env DB_NAME=nope BACKUP_LABEL=local-test /app/backup.sh --force 2>&1 | grep -E 'FAILED|mysqldump:|notify:fail' || true
check "base count unchanged" "$(snaps local-test-base)" "$N"

step "10. BINLOG_ENABLED=false, and an old .sql.gz snapshot"
app env BINLOG_ENABLED=false BACKUP_LABEL=plain /app/backup.sh --force 2>&1 | grep -E 'uploaded|keep within|Retained'
empty_fresh; RLABEL=plain restore latest | tail -n 1
check "plain dump restores" "$(sums fresh)" "$(sums src)"
app bash -c 'cd /tmp && MYSQL_PWD=$DB_PASSWORD mysqldump -h db -ubackup --single-transaction --no-tablespaces --set-gtid-purged=OFF app_production | gzip > old-2026-01-01.sql.gz && restic backup -q --tag old old-2026-01-01.sql.gz'
empty_fresh; RLABEL=old restore latest | tail -n 1
check "old .sql.gz restores" "$(sums fresh)" "$(sums src)"

step "11. binlogs expire on the server while the streamer is down"
dc stop backup >/dev/null 2>&1
src "FLUSH BINARY LOGS; FLUSH BINARY LOGS; INSERT INTO customers VALUES (5, 'Efe')"
src "PURGE BINARY LOGS TO '$(src 'SHOW BINARY LOGS' | tail -n 1 | cut -f1)'"
dc start backup >/dev/null 2>&1
wait_for 'app bash -c "ls -d /state/binlogs/broken-*"'
OUT=$(dc logs --no-log-prefix backup); grep -A4 'notify:fail' <<<"$OUT" | tail -n 5
has "chain break reported" "$OUT" "Binlog chain broken; next base needed"
sleep 3; T4=$(now); sleep 1; app /app/binlog-upload.sh >/dev/null 2>&1
empty_fresh; OUT=$(restore --to "$T4"); echo "$OUT" | tail -n 1
has "restore across the gap refused" "$OUT" "without a gap"
app /app/backup.sh --force >/dev/null 2>&1; src "INSERT INTO customers VALUES (6, 'Femi')"; sleep 1
app /app/binlog-upload.sh >/dev/null 2>&1
empty_fresh; restore --to latest | tail -n 1
check "works again after a new base" "$(sums fresh)" "$(sums src)"

step "12. the database server is gone; restore everything we hold"
src "INSERT INTO customers VALUES (7, 'Gbenga')"; sleep 1; WANT=$(sums src)
dc kill db >/dev/null 2>&1
OUT=$(app /app/binlog-upload.sh 2>&1); echo "$OUT"
has "unreachable server reported" "$OUT" "Can't reach MySQL"
empty_fresh; restore --to latest | tail -n 1
check "last insert before the crash is there" "$(sums fresh)" "$WANT"

step "13. a dead supercronic takes the container down"
app bash -c 'for p in /proc/[0-9]*; do [[ $(cat $p/comm 2>/dev/null) == supercronic ]] && kill ${p#/proc/}; done; true'
wait_for "[[ \$(docker inspect -f '{{.State.Status}}' \$(dc ps -aq backup)) == exited ]]"
check "exit code" "$(docker inspect -f '{{.State.ExitCode}}' "$(dc ps -aq backup)")" 1

printf '\n[%s] %s\n' "$VER" "$( ((FAILS)) && echo "$FAILS FAILED" || echo "all passed")"
(( FAILS == 0 ))
