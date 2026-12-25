#!/usr/bin/env bash
# Postgres / MongoDB: dump, restore into an emptied database, and check that a
# snapshot from v0.2.x (compressed) still restores.
#
#   tests/engines.sh postgres | mongodb
set -euo pipefail
cd "$(dirname "$0")/.."

ENGINE=$1
NET="engine-test-$ENGINE"; DB="$NET-db"; IMG="db-backup-test:$ENGINE"
cleanup() { docker rm -f "$DB" >/dev/null 2>&1 || true; docker network rm "$NET" >/dev/null 2>&1 || true; docker volume rm "$NET" >/dev/null 2>&1 || true; }
trap cleanup EXIT
cleanup

case $ENGINE in
  postgres) BASE=postgres:16; DB_ENV=(-e POSTGRES_PASSWORD=pw -e POSTGRES_DB=app)
    docker_pw=(-e PGPASSWORD=pw)
    q() { docker exec "${docker_pw[@]}" "$DB" psql -h "$DB" -U postgres -d app -qtAc "$1"; }
    SEED="CREATE TABLE t AS SELECT i, md5(i::text) v FROM generate_series(1,100000) i"
    TOUCH="UPDATE t SET v='x' WHERE i=50000"; WIPE="DROP TABLE t"; COUNT="SELECT count(*) FROM t"; PING="SELECT 1"
    OLD='PGPASSWORD=$DB_PASSWORD pg_dump -h $DB_HOST -U $DB_USER -Fc $DB_NAME > old.dump' ;;
  mongodb) BASE=mongo:7; DB_ENV=(-e MONGO_INITDB_ROOT_USERNAME=root -e MONGO_INITDB_ROOT_PASSWORD=pw)
    q() { docker exec "$DB" mongosh --quiet --host "$DB" -u root -p pw --eval "db=db.getSiblingDB('app');$1"; }
    SEED="db.t.insertMany([...Array(100000).keys()].map(i=>({_id:i,v:'value-'+i*7919}))).acknowledged"
    TOUCH="db.t.updateOne({_id:50000},{\$set:{v:'x'}}).acknowledged"; WIPE="db.t.drop()"; COUNT="db.t.countDocuments()"; PING="db.runCommand({ping:1})"
    OLD='mongodump --quiet --uri="$DB_URI" --archive --gzip > old.archive.gz' ;;
esac

docker build -q --build-arg BASE_IMAGE="$BASE" --build-arg TARGETARCH="$(docker version -f '{{.Server.Arch}}')" -t "$IMG" . >/dev/null
docker network create "$NET" >/dev/null
docker run -d --name "$DB" --network "$NET" "${DB_ENV[@]}" "$BASE" >/dev/null
for _ in $(seq 1 60); do q "$PING" >/dev/null 2>&1 && break; sleep 1; done

run() {
  docker run --rm --network "$NET" -v "$NET:/repo" -e RESTIC_REPOSITORY=/repo -e RESTIC_PASSWORD=x -e NOTIFIER=none \
    -e DB_ENGINE="$ENGINE" -e DB_HOST="$DB" -e DB_USER=postgres -e DB_PASSWORD=pw -e DB_NAME=app \
    -e DB_URI="mongodb://root:pw@$DB:27017/?authSource=admin" -e RESTORE_SKIP_ROLES=true \
    -e I_UNDERSTAND_THIS_OVERWRITES=yes --entrypoint bash "$IMG" -c "$1" 2>&1
}
check() { if [[ "$2" == "$3" ]]; then echo "  PASS  [$ENGINE] $1 ($2)"; else echo "  FAIL  [$ENGINE] $1: got '$2', want '$3'"; exit 1; fi; }

q "$SEED" >/dev/null
run 'restic init -q; /app/backup.sh --force' | grep -E 'uploaded|FAILED|keep within'
q "$TOUCH" >/dev/null
run '/app/backup.sh --force' | grep -E 'uploaded|FAILED'
q "$WIPE" >/dev/null
run '/app/restore.sh latest' | tail -n 1
check "restored" "$(q "$COUNT")" 100000
run "cd /tmp && $OLD && restic backup -q --tag old old.*" ; q "$WIPE" >/dev/null
run 'BACKUP_LABEL=old /app/restore.sh latest' | tail -n 1
check "old compressed snapshot restored" "$(q "$COUNT")" 100000
OUT=$(run '/app/restore.sh --to latest' || true); check "--to refused" "$(grep -c 'only works with MySQL' <<<"$OUT")" 1
