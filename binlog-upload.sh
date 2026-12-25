#!/usr/bin/env bash
# Hourly: check the streamer keeps up, snapshot the binlogs, drop old local ones.
set -euo pipefail
LOG_NAME=binlog-upload
source /app/lib.sh

MAX_FILES_BEHIND=1
MAX_MINUTES_BEHIND=15

[[ "${BACKUP_PAUSED:-false}" != "true" ]] || { log "BACKUP_PAUSED=true — skipping"; exit 0; }

exec 8>"${STATE_DIR}/binlog-upload.lock"
flock -n 8 || { log "another upload in progress — exiting"; exit 0; }
trap_errors

# ---------- 1. are we caught up? ----------
# Read the clock before the position: everything committed by then is in the
# binlog up to that position. Once we hold that much, the snapshot is complete
# up to that time, and restore.sh trusts it that far and no further.
TAGS=(--tag "$BINLOG_TAG")
SYNCED=false
if STATUS=$(mysql_query 'SELECT UNIX_TIMESTAMP(), @@server_uuid; SHOW BINARY LOG STATUS;'); then
  read -r NOW SERVER <<<"$(sed -n 1p <<<"$STATUS")"
  read -r FILE POS _ <<<"$(sed -n 2p <<<"$STATUS")"
  for (( i = 0; i < 60; i++ )); do
    if [[ -f "${BINLOG_DIR}/${FILE}" ]] && (( $(stat -c %s "${BINLOG_DIR}/${FILE}") >= POS )); then
      SYNCED=true; break
    fi
    sleep 1
  done
  if [[ "$SYNCED" == true ]]; then
    TAGS+=(--tag "synced-to=${NOW}" --tag "server=${SERVER}")
    log "in sync with the server at ${FILE}:${POS}"
  fi
else
  FILE=""
  notify_send fail "Can't reach MySQL to check the binlog streamer. Uploading what we have." || true
fi

NEWEST=$(local_binlogs | tail -n 1)
if [[ -n "$FILE" && "$SYNCED" != true ]]; then
  if [[ -n "$NEWEST" ]]; then
    FILES_BEHIND=$(( 10#${FILE##*.} - 10#${NEWEST##*.} ))
    MINUTES_BEHIND=$(( ( $(date +%s) - $(stat -c %Y "${BINLOG_DIR}/${NEWEST}") ) / 60 ))
  else
    FILES_BEHIND=$(( MAX_FILES_BEHIND + 1 )); MINUTES_BEHIND=0
  fi
  log "WARN: behind the server: at ${NEWEST:-nothing}, server at ${FILE}:${POS}"
  if (( FILES_BEHIND > MAX_FILES_BEHIND || MINUTES_BEHIND > MAX_MINUTES_BEHIND )); then
    notify_send fail "Binlog streamer is behind.
Server: ${FILE}
Local: ${NEWEST:-none}, last written ${MINUTES_BEHIND} min ago
Reconnecting it now." || true
    # A dead connection can hang forever; ending mysqlbinlog makes it reconnect
    PID=$(cat "$STREAM_PID_FILE" 2>/dev/null || true)
    if [[ -n "$PID" && "$(cat "/proc/${PID}/comm" 2>/dev/null)" == mysqlbinlog ]]; then
      kill "$PID" || true
    fi
  fi
fi

# ---------- 2. upload ----------
FAILED_AT="binlog upload (no local binlogs)"
[[ -n "$NEWEST" ]] || false
FAILED_AT="binlog upload"
SUMMARY=$(restic backup "$BINLOG_DIR" --json --retry-lock 30m --host "$LABEL" "${TAGS[@]}" \
  | jq -cR 'fromjson? | select(.message_type == "summary")')
log "snapshot $(jq -r '.snapshot_id[0:8]' <<<"$SUMMARY"): $(jq -r '.data_added_packed' <<<"$SUMMARY" | numfmt --to=iec --suffix=B) uploaded"

# ---------- 3. local cleanup (only after a good upload) ----------
FAILED_AT="local binlog cleanup"
find "$BINLOG_DIR" -type f ! -name "$NEWEST" ! -name .server-uuid \
  -mmin "+$(( ${BINLOG_RETENTION%d} * 1440 ))" -print -delete
find "$BINLOG_DIR" -mindepth 1 -type d -empty -delete
