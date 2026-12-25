#!/usr/bin/env bash
#   restore.sh [snapshot]                 load one dump (default: latest)
#   restore.sh --to "YYYY-MM-DD HH:MM:SS" base + binlogs up to that time (container TZ)
#   restore.sh --to latest                base + every uploaded binlog
set -euo pipefail
LOG_NAME=restore
source /app/lib.sh

fatal() { log "FATAL: $*"; exit 1; }

TO=""
SNAPSHOT="${1:-latest}"
if [[ "$SNAPSHOT" == --to ]]; then
  TO="${2:?usage: restore.sh --to \"YYYY-MM-DD HH:MM:SS\" | latest}"
  SNAPSHOT="base + binlogs to ${TO}"
fi

# Refuse to run without an explicit acknowledgement — this overwrites a live DB
if [[ "${I_UNDERSTAND_THIS_OVERWRITES:-no}" != "yes" ]]; then
  log "REFUSING: set I_UNDERSTAND_THIS_OVERWRITES=yes to proceed"
  log "target: ${DB_NAME} on ${DB_HOST:-DB_URI}  |  snapshot: ${SNAPSHOT}"
  exit 1
fi

SCHEDULER_WAS_ON=false
TMP="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP"
  if [[ "$SCHEDULER_WAS_ON" == true ]]; then
    mysql_query 'SET GLOBAL event_scheduler = ON' \
      || log "WARN: couldn't turn event_scheduler back on — do it by hand"
  fi
}
trap cleanup EXIT

# ---------- one snapshot ----------
if [[ -z "$TO" ]]; then
  log "restoring snapshot ${SNAPSHOT} (label ${LABEL})"
  # With `latest`, two --tag flags mean "either"
  restic restore "$SNAPSHOT" --retry-lock 5m --tag "$BASE_TAG" --tag "$LABEL" --target "$TMP"

  # .gz: snapshots from v0.2.x and older
  DUMP=$(find "$TMP" -type f \( -name "*.$(driver_ext)" -o -name "*.$(driver_ext).gz" \) -print -quit)
  [[ -n "$DUMP" && -s "$DUMP" ]] || fatal "no .$(driver_ext) dump in snapshot"
  log "found $(du -h "$DUMP" | cut -f1) dump — loading into ${DB_NAME} on ${DB_HOST:-DB_URI}"

  driver_restore "$DUMP" < "$DUMP"
  log "restore complete"
  exit 0
fi

# ---------- point in time ----------
[[ "$DB_ENGINE" == mysql ]] || fatal "--to needs binlogs, so it only works with MySQL"

fmt() { date -d "@$1" '+%F %T %z'; }

if [[ "$TO" == latest ]]; then
  TARGET=""
else
  [[ "$TO" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}$ ]] \
    || fatal "--to must look like \"2026-01-31 14:05:00\" (or: latest)"
  TARGET=$(date -d "$TO" +%s) || fatal "not a valid time: $TO"
  log "target: $(fmt "$TARGET") (TZ=${TZ:-UTC})"
fi

# Everything up to "loading base" only reads. A problem found there leaves the
# target database untouched.

# 1. newest base taken before the target
BASES=$(list_snapshots "$BASE_TAG")
[[ -n "$BASES" ]] || fatal "no snapshots tagged ${BASE_TAG}"
BASE="" BASE_TAGS="" BASE_TIME=""
while IFS=$'\t' read -r epoch id tags; do
  t=$(tag_value binlog-time "$tags")
  # Untagged base (tagging failed): the dump started at most 1h (--retry-lock)
  # after the snapshot's own time
  t=${t:-$(( epoch + 3600 ))}
  if [[ -z "$TARGET" ]] || (( t <= TARGET )); then
    BASE=$id BASE_TAGS=$tags BASE_TIME=$t
    break
  fi
done <<<"$BASES"
[[ -n "$BASE" ]] || fatal "no base was taken before the target — the oldest is from $(fmt "$(tail -n 1 <<<"$BASES" | cut -f1)")"

DUMP_PATH=$(restic snapshots --no-lock --json "$BASE" | jq -r '.[0].paths[0]')
# head closes the pipe early, so ignore restic's exit code; the checks below catch an empty header
HEADER=$(restic dump --retry-lock 5m "$BASE" "$DUMP_PATH" 2>/dev/null | head -n 200 || true)
SOURCE_DB=$(sed -n 's/^-- Host: .*Database: //p' <<<"$HEADER" | head -n 1)
HEADER_POS=$(sed -nE "s/.*SOURCE_LOG_FILE='([^']+)', SOURCE_LOG_POS=([0-9]+).*/\1:\2/p" <<<"$HEADER" | head -n 1)
POS=$(tag_value binlog-pos "$BASE_TAGS")
POS=${POS:-$HEADER_POS}
[[ -n "$POS" && "$POS" == "$HEADER_POS" ]] || fatal "base ${BASE:0:8}: binlog position tag '${POS}' doesn't match the dump's '${HEADER_POS}'"
# mysqlbinlog --database would silently replay nothing for any other name
[[ "$SOURCE_DB" == "$DB_NAME" ]] || fatal "the backup is of database '${SOURCE_DB}', so DB_NAME must be that too (it is '${DB_NAME}')"
BASE_FILE=${POS%:*} BASE_POS=${POS#*:}
log "base ${BASE:0:8} from $(fmt "$BASE_TIME"), binlog ${POS}"

# 2. newest binlog snapshot that covers base → target without a gap
SERVER=$(tag_value server "$BASE_TAGS")
BINLOGS="" CHAIN=() SAFE=0
while IFS=$'\t' read -r _ id tags; do
  [[ -n "$id" ]] || continue
  synced=$(tag_value synced-to "$tags")
  (( ${synced:-0} <= SAFE )) || SAFE=$synced
  [[ -z "$TARGET" ]] || (( ${synced:-0} >= TARGET )) || continue
  other=$(tag_value server "$tags")
  [[ -z "$SERVER" || -z "$other" || "$SERVER" == "$other" ]] || continue

  dir=$(restic snapshots --no-lock --json "$id" | jq -r '.[0].paths[0]')
  CHAIN=()
  while IFS= read -r f; do
    if (( ${#CHAIN[@]} == 0 )); then
      [[ "$f" == "$BASE_FILE" ]] || continue
    elif (( 10#${f##*.} != 10#${CHAIN[-1]##*.} + 1 )); then
      CHAIN=(); break
    fi
    CHAIN+=("$f")
  done < <(restic ls --no-lock "$id" | sed -n "s|^${dir}/\([^/]*\.[0-9]\{6,\}\)\$|\1|p" | sort -V)
  if (( ${#CHAIN[@]} )); then BINLOGS=$id; break; fi
done <<<"$(list_snapshots "$BINLOG_TAG")"

if [[ -z "$BINLOGS" ]]; then
  (( SAFE )) || fatal "no complete binlog snapshot tagged ${BINLOG_TAG}"
  [[ -z "$TARGET" ]] || (( SAFE >= TARGET )) \
    || fatal "binlogs are only complete up to $(fmt "$SAFE"). Run /app/binlog-upload.sh on the backup container and retry, or use --to latest to replay everything uploaded"
  fatal "no binlog snapshot covers ${BASE_FILE} onwards without a gap"
fi
log "binlogs ${BINLOGS:0:8}: ${CHAIN[0]} … ${CHAIN[-1]} (${#CHAIN[@]} files)"

INCLUDE=()
for f in "${CHAIN[@]}"; do INCLUDE+=(--include "/$f"); done
restic restore --retry-lock 5m "${BINLOGS}:${dir}" "${INCLUDE[@]}" --target "$TMP"
FILES=("${CHAIN[@]/#/$TMP/}")

# 3. the replay must decode cleanly from start to end
(( $(stat -c %s "${FILES[0]}") >= BASE_POS )) || fatal "${BASE_FILE} ends before position ${BASE_POS}"
REPLAY=(mysqlbinlog --skip-gtids --database="$DB_NAME" --start-position="$BASE_POS")
# Read in this process's time zone, the same one `date` used above. Stops at
# the first event at or after this second.
[[ -z "$TARGET" ]] || REPLAY+=(--stop-datetime="$(date -d "@$TARGET" '+%F %T')")
log "checking the binlogs decode cleanly"
"${REPLAY[@]}" "${FILES[@]}" >/dev/null || fatal "binlogs are damaged or cut off — nothing was changed"

# 4. the target must be empty: the dump doesn't drop tables created after it,
# and replaying their CREATE TABLE would then fail halfway
[[ -n "$(mysql_query "SELECT 1 FROM information_schema.schemata WHERE schema_name = '${DB_NAME}'")" ]] \
  || fatal "database ${DB_NAME} doesn't exist on ${DB_HOST} — create it first (same charset as the original)"
TABLES=$(mysql_query "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = '${DB_NAME}'")
(( TABLES == 0 )) || fatal "${DB_NAME} on ${DB_HOST} has ${TABLES} tables. --to needs an empty database: restore to another server, or drop and recreate this one"

# 5. scheduled events must not fire while we replay what they did back then
if [[ "$(mysql_query 'SELECT @@GLOBAL.event_scheduler')" == ON ]]; then
  mysql_query 'SET GLOBAL event_scheduler = OFF'
  SCHEDULER_WAS_ON=true
fi

log "loading base into ${DB_NAME} on ${DB_HOST}"
restic dump --retry-lock 5m "$BASE" "$DUMP_PATH" | driver_restore "$DUMP_PATH"

log "replaying binlogs"
"${REPLAY[@]}" "${FILES[@]}" | mysql_client --binary-mode --max-allowed-packet=1G "$DB_NAME"

log "restore complete: ${DB_NAME} is as of $([[ -n "$TARGET" ]] && fmt "$TARGET" || echo "the last uploaded binlog event")"
