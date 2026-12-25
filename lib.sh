#!/usr/bin/env bash
# Shared by every script in /app. Source it, don't run it.

STATE_DIR=/state
LABEL="${BACKUP_LABEL:-$DB_NAME}"
BASE_TAG="${LABEL}-base"
BINLOG_TAG="${LABEL}-binlog"
BINLOG_DIR="${BINLOG_DIR:-/state/binlogs}"
BINLOG_RETENTION="${BINLOG_RETENTION:-15d}"
STREAM_PID_FILE="${STATE_DIR}/mysqlbinlog.pid"

# stderr, because backup.sh --dump and the $(...) helpers own stdout
log() { echo "[${LOG_NAME:-backup} $(date '+%F %T')] $*" >&2; }

# Weekly base + binlog streaming. Everything else runs one full dump per BACKUP_CRON.
pitr_enabled() { [[ "$DB_ENGINE" == mysql && "${BINLOG_ENABLED:-true}" == true ]]; }

source "/app/drivers/${DB_ENGINE}.sh"

NOTIFIER_FILE="/app/notifiers/${NOTIFIER:-none}.sh"
[[ -f "$NOTIFIER_FILE" ]] || NOTIFIER_FILE="/app/notifiers/none.sh"
source "$NOTIFIER_FILE"

# Set FAILED_AT before each stage; the ERR trap reports it
FAILED_AT="unknown"
trap_errors() {
  trap 'log "FAILED during: ${FAILED_AT}"; notify_send fail "Failed during: ${FAILED_AT}" || true' ERR
}

# list_snapshots TAG — "epoch<TAB>id<TAB>tag,tag,…", newest first
list_snapshots() {
  local t id tags
  restic snapshots --no-lock --json --tag "$1" \
    | jq -r '(. // [])[] | [.time, .id, ((.tags // []) | join(","))] | @tsv' \
    | while IFS=$'\t' read -r t id tags; do
        printf '%s\t%s\t%s\n' "$(date -d "$t" +%s)" "$id" "$tags"
      done | sort -rn
}

# tag_value KEY "tag,KEY=value,…" — prints the value, or nothing
tag_value() { tr ',' '\n' <<<"$2" | sed -n "s/^$1=//p" | head -n 1; }

# Binlog file names held locally, oldest first
local_binlogs() {
  [[ -d "$BINLOG_DIR" ]] || return 0
  find "$BINLOG_DIR" -maxdepth 1 -type f -printf '%f\n' | { grep -E '\.[0-9]{6,}$' || true; } | sort -V
}
