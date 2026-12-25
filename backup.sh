#!/usr/bin/env bash
# Full dump, streamed into restic. With point-in-time recovery on, this is the
# weekly base; otherwise it is the whole backup, on BACKUP_CRON.
#
#   backup.sh             scheduled run (skips if one succeeded recently)
#   backup.sh --force     run now, whatever the last run was
#   backup.sh --startup   container start: only if a run was missed
#   backup.sh --dump      internal: the command restic reads the dump from
set -euo pipefail
source /app/lib.sh

MODE="${1:-}"
POS_FILE="${STATE_DIR}/base-position"

# ---------- dump mode (run by restic) ----------
# If this exits non-zero, restic saves no snapshot.
if [[ "$MODE" == --dump ]]; then
  pitr_enabled || { driver_dump; exit; }

  # The binlog position is a comment in the first lines of the dump. Copy those
  # by hand until it shows up, then let cat stream the rest at full speed.
  driver_dump | {
    found=""
    for (( i = 0; i < 200; i++ )); do
      IFS= read -r line || break
      printf '%s\n' "$line"
      if [[ "$line" =~ SOURCE_LOG_FILE=\'([^\']+)\',\ SOURCE_LOG_POS=([0-9]+) ]]; then
        found="${BASH_REMATCH[1]}:${BASH_REMATCH[2]}"
        break
      fi
    done
    [[ -n "$found" ]] || { log "no binlog position in the dump header"; exit 1; }
    now=$(mysql_query 'SELECT UNIX_TIMESTAMP()')
    printf '%s %s\n' "$found" "$now" > "$POS_FILE"
    cat
  }
  exit
fi

if pitr_enabled; then
  TAG="$BASE_TAG"
  STAMP="${STATE_DIR}/last-success-base"
  KIND="Base backup"
else
  TAG="$LABEL"
  STAMP="${STATE_DIR}/last-success"
  KIND="Backup"
fi

# ---------- 0. pause ----------
if [[ "${BACKUP_PAUSED:-false}" == "true" ]]; then
  log "BACKUP_PAUSED=true — skipping this run"
  notify_send paused "Scheduled backup skipped." || true
  exit 0
fi

# ---------- 1. gate ----------
if [[ "$MODE" == --startup ]] && pitr_enabled; then
  # A restart must not cost a full dump: only fill in a missing or missed base
  NEWEST=$(list_snapshots "$BASE_TAG" | head -n 1 | cut -f1)
  if [[ -n "$NEWEST" ]] && (( $(date +%s) - NEWEST < 7 * 86400 )); then
    log "newest base is from $(date -d "@$NEWEST" '+%F %T') — no startup base needed"
    exit 0
  fi
elif [[ "$MODE" != --force && -f "$STAMP" ]]; then
  AGE=$(( ( $(date +%s) - $(stat -c %Y "$STAMP") ) / 3600 ))
  if (( AGE < ${MIN_INTERVAL_HOURS:-10} )); then
    log "last success ${AGE}h ago (< ${MIN_INTERVAL_HOURS:-10}h) — skipping"
    exit 0
  fi
fi

# ---------- 2. lock ----------
command -v flock >/dev/null || { log "FATAL: flock not found — cannot guarantee single-run"; exit 1; }

exec 9>"${STATE_DIR}/backup.lock"
flock -n 9 || { log "another run in progress — exiting"; exit 0; }

# ---------- 3. failure trap ----------
trap_errors

START_TS=$(date +%s)
notify_send start "${KIND} started" || true

# ---------- 4. pre-hook (failure aborts) ----------
if [[ -x /app/hooks/pre-backup.sh ]]; then
  FAILED_AT="pre-backup hook"
  log "running pre-backup hook"
  /app/hooks/pre-backup.sh
fi

# ---------- 5. dump + upload ----------
if pitr_enabled; then
  # The streamer must be running first, or the binlogs right after this base
  # could be missed
  FAILED_AT="waiting for the binlog streamer (no binlog received yet)"
  for (( i = 0; i < 300; i++ )); do
    [[ -n "$(local_binlogs)" ]] && break
    sleep 1
  done
  [[ -n "$(local_binlogs)" ]] || false
  rm -f "$POS_FILE"
fi

FAILED_AT="database dump / restic backup"
log "dumping ${DB_NAME} from ${DB_HOST:-DB_URI} into restic"
RC=0
# --retry-lock 1h: the daily prune may still hold the repository
SUMMARY=$(restic backup --json --retry-lock 1h --host "$LABEL" --tag "$TAG" \
  --stdin-filename "${LABEL}.$(driver_ext)" --stdin-from-command -- /app/backup.sh --dump \
  | jq -cR 'fromjson? | select(.message_type == "summary")') || RC=$?
SNAPSHOT_ID=$(jq -r '.snapshot_id // empty' <<<"$SUMMARY")
if (( RC )) || [[ -z "$SNAPSHOT_ID" ]]; then
  # An empty dump still leaves an (empty) snapshot, which must not be restorable
  [[ -z "$SNAPSHOT_ID" ]] || restic forget "$SNAPSHOT_ID" --retry-lock 5m || true
  false
fi
ADDED=$(jq -r '.data_added_packed' <<<"$SUMMARY" | numfmt --to=iec --suffix=B)
TOTAL=$(jq -r '.total_bytes_processed' <<<"$SUMMARY" | numfmt --to=iec --suffix=B)
log "snapshot ${SNAPSHOT_ID:0:8}: dump ${TOTAL}, ${ADDED} uploaded"

# ---------- 6. record the binlog position ----------
if pitr_enabled; then
  FAILED_AT="recording the binlog position on the base"
  read -r POS POS_TIME < "$POS_FILE"
  SERVER=$(mysql_query 'SELECT @@server_uuid')
  restic tag --retry-lock 30m "$SNAPSHOT_ID" \
    --add "binlog-pos=${POS}" --add "binlog-time=${POS_TIME}" --add "server=${SERVER}"
  # Changing tags gives the snapshot a new ID
  SNAPSHOT_ID=$(list_snapshots "$BASE_TAG" | grep -F "binlog-pos=${POS}" | head -n 1 | cut -f2)
  log "base is consistent with binlog ${POS}"

  FAILED_AT="checking binlog ${POS%:*} was streamed (this base has no binlogs to replay)"
  for (( i = 0; i < 60; i++ )); do
    [[ -f "${BINLOG_DIR}/${POS%:*}" ]] && break
    sleep 1
  done
  [[ -f "${BINLOG_DIR}/${POS%:*}" ]] || false
fi

# ---------- 7. retention (with binlogs on, PRUNE_CRON does it) ----------
if ! pitr_enabled; then
  FAILED_AT="restic forget/prune"
  NOTIFIER=none /app/prune.sh   # this script sends the notification
fi

# ---------- 8. success ----------
touch "$STAMP"
DURATION=$(( $(date +%s) - START_TS ))
SNAPSHOT_COUNT=$(list_snapshots "$TAG" | wc -l)

# ---------- 9. post-hook (failure only warns) ----------
export SNAPSHOT_ID
if [[ -x /app/hooks/post-backup.sh ]]; then
  log "running post-backup hook"
  /app/hooks/post-backup.sh || log "WARN: post-backup hook failed (backup itself is safe)"
fi

trap - ERR
log "done in ${DURATION}s"
notify_send success "${KIND} done
Added: ${ADDED} (dump: ${TOTAL})
Duration: ${DURATION}s
Snapshot: ${SNAPSHOT_ID:0:8}
Retained: ${SNAPSHOT_COUNT} snapshots" || true
