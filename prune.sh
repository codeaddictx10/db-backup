#!/usr/bin/env bash
# Retention. `prune.sh --dry-run` shows what would go without removing anything.
set -euo pipefail
LOG_NAME=prune
source /app/lib.sh

[[ "${BACKUP_PAUSED:-false}" != "true" ]] || { log "BACKUP_PAUSED=true — skipping"; exit 0; }

trap_errors
FAILED_AT="restic forget/prune"

# Prune needs an exclusive lock, so a lock left by a restic process killed
# mid-run (e.g. container stopped) would block it forever. `unlock` only
# removes stale locks (no refresh for 30 min, or dead PID on this host), so
# live locks from other clients are untouched; --retry-lock waits for those.
restic unlock

# --group-by '': one group per --tag filter. The default (host + path) and
# `tags` would both split snapshots up — every base carries its own binlog-pos
# tag — and each rule always keeps the newest of a group, so nothing would go.
forget() { restic forget --retry-lock 30m --group-by '' --tag "$@"; }

if pitr_enabled; then
  # Restore window (7d) + base interval (7d) = 14d: the oldest moment we can
  # restore to needs the base taken before it. --keep-last alone would let an
  # extra base (manual, after an upgrade) push that one out early.
  log "bases: keep last ${BASE_KEEP_LAST:-2}, and all within 14d"
  forget "$BASE_TAG" --keep-last "${BASE_KEEP_LAST:-2}" --keep-within 14d "$@"
  log "binlogs: keep within ${BINLOG_RETENTION}"
  forget "$BINLOG_TAG" --keep-within "$BINLOG_RETENTION" "$@"
else
  log "keep within ${RETENTION:-7d}"
  forget "$LABEL" --keep-within "${RETENTION:-7d}" "$@"
fi

restic prune --retry-lock 30m "$@"
log "done"
