#!/usr/bin/env bash
# Copies the server's binlogs into BINLOG_DIR as they are written. mysqlbinlog
# doesn't reconnect by itself, so this loop restarts it from the newest file we
# hold (downloaded again in full, since it may be partial).
set -euo pipefail
LOG_NAME=binlog-stream
source /app/lib.sh

mkdir -p "$BINLOG_DIR"
UUID_FILE="${BINLOG_DIR}/.server-uuid"
CHILD=""

# A leftover mysqlbinlog would fight the next one over the same server id
stop() { [[ -z "$CHILD" ]] || kill "$CHILD" 2>/dev/null || true; exit 143; }
trap stop TERM INT

# Files from before a gap can't be continued. Move them aside so they never mix
# with the new sequence; they stay in earlier snapshots and expire by age.
chain_broken() {
  local dir f
  dir="${BINLOG_DIR}/broken-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$dir"
  while IFS= read -r f; do mv "${BINLOG_DIR}/$f" "$dir/"; done < <(local_binlogs)
  log "FATAL: binlog chain broken: $1"
  notify_send fail "Binlog chain broken; next base needed.
$1
Point-in-time recovery stops here until a new base is taken. Take one now:
docker exec ${HOSTNAME} /app/backup.sh --force" || true
}

# Sets START to the file to stream from; fails if the server can't be reached
pick_start() {
  local uuid logs newest known
  uuid=$(mysql_query 'SELECT @@server_uuid') || return 1
  logs=$(mysql_query 'SHOW BINARY LOGS' | cut -f1) || return 1
  [[ -n "$uuid" && -n "$logs" ]] || return 1
  newest=$(local_binlogs | tail -n 1)
  known=$(cat "$UUID_FILE" 2>/dev/null || true)

  if [[ -z "$newest" ]]; then
    START=$(mysql_query 'SHOW BINARY LOG STATUS' | cut -f1) || return 1
    [[ -n "$START" ]] || return 1
    log "WARN: no local binlogs — starting at ${START}. Point-in-time recovery is possible from the next base on."
  elif [[ -n "$known" && "$known" != "$uuid" ]]; then
    chain_broken "This is a different MySQL server than before (server uuid changed)."
    START=$(head -n 1 <<<"$logs")
  elif ! grep -qxF "$newest" <<<"$logs"; then
    chain_broken "${newest} no longer exists on the server (expired or reset)."
    START=$(head -n 1 <<<"$logs")
  else
    START="$newest"
  fi
  echo "$uuid" > "$UUID_FILE"
}

DELAY=5
while true; do
  STARTED=$(date +%s)
  if pick_start; then
    log "streaming from ${START}"
    MYSQL_PWD="$DB_PASSWORD" mysqlbinlog --read-from-remote-server --raw --stop-never \
      --connection-server-id="${BINLOG_SERVER_ID:-1001}" \
      -h "$DB_HOST" -P "${DB_PORT:-3306}" -u "$DB_USER" \
      --result-file="${BINLOG_DIR}/" "$START" &
    CHILD=$!
    echo "$CHILD" > "$STREAM_PID_FILE"
    RC=0; wait "$CHILD" || RC=$?
    CHILD=""
    log "mysqlbinlog exited (${RC})"
  else
    log "can't read binlogs from ${DB_HOST} — is it up, and are the REPLICATION grants in place?"
  fi

  (( $(date +%s) - STARTED < 60 )) || DELAY=5
  log "retrying in ${DELAY}s"
  sleep "$DELAY" & wait $! || true
  DELAY=$(( DELAY * 2 > 60 ? 60 : DELAY * 2 ))
done
