#!/usr/bin/env bash
set -euo pipefail

log() { echo "[entrypoint] $*"; }

# ---------- 1. validate ----------
missing=()

for bin in restic supercronic flock curl jq; do
  command -v "$bin" >/dev/null || { log "FATAL: required binary not found: $bin"; exit 1; }
done

for var in DB_ENGINE DB_NAME RESTIC_REPOSITORY RESTIC_PASSWORD; do
  [[ -z "${!var:-}" ]] && missing+=("$var")
done

# R2 needs S3 credentials
if [[ "$RESTIC_REPOSITORY" == s3:* ]]; then
  for var in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; do
    [[ -z "${!var:-}" ]] && missing+=("$var")
  done
fi

if (( ${#missing[@]} )); then
  log "FATAL: missing required env: ${missing[*]}"
  exit 1
fi

[[ -f "/app/drivers/${DB_ENGINE}.sh" ]] || {
  log "FATAL: unknown DB_ENGINE '${DB_ENGINE}'. Available: $(ls /app/drivers | sed 's/\.sh//' | tr '\n' ' ')"
  exit 1
}

if [[ ! -f "/app/notifiers/${NOTIFIER}.sh" ]]; then
  log "WARN: unknown NOTIFIER '${NOTIFIER}' — falling back to none"
  export NOTIFIER=none
fi

# ---------- 2. init repo ----------
export RESTIC_CACHE_DIR="${RESTIC_CACHE_DIR:-/cache/restic}"
mkdir -p "$RESTIC_CACHE_DIR" /state

if restic cat config >/dev/null 2>&1; then
  log "restic repository OK"
else
  log "no repository found — initialising"
  restic init || { log "FATAL: restic init failed (check credentials / bucket)"; exit 1; }
fi

# ---------- 3. write crontab ----------
source /app/lib.sh   # for pitr_enabled
LOG_NAME=entrypoint

CRONTAB=/state/crontab
if pitr_enabled; then
  command -v mysqlbinlog >/dev/null || { log "FATAL: required binary not found: mysqlbinlog"; exit 1; }
  [[ "$BINLOG_RETENTION" =~ ^[0-9]+d$ ]] || { log "FATAL: BINLOG_RETENTION must be in days, like 15d"; exit 1; }
  for var in BACKUP_CRON RETENTION; do
    [[ -z "${!var:-}" ]] || log "WARN: ${var} is ignored while binlog backups are on (see BASE_CRON, PRUNE_CRON, BASE_KEEP_LAST, BINLOG_RETENTION). Set BINLOG_ENABLED=false for plain dumps."
  done
  cat > "$CRONTAB" <<CRON
${BASE_CRON:-3 3 * * 0} /bin/bash /app/backup.sh
${BINLOG_UPLOAD_CRON:-7 * * * *} /bin/bash /app/binlog-upload.sh
${PRUNE_CRON:-23 2 * * *} /bin/bash /app/prune.sh
CRON
else
  echo "${BACKUP_CRON:-0 4,18 * * *} /bin/bash /app/backup.sh" > "$CRONTAB"
fi
[[ -s "$CRONTAB" ]] || { log "FATAL: failed to write $CRONTAB"; exit 1; }

supercronic -test "$CRONTAB" || { log "FATAL: invalid crontab"; exit 1; }
log "schedule (TZ=${TZ:-UTC}):"
cat "$CRONTAB"

[[ "${BACKUP_PAUSED:-false}" == "true" ]] && \
  log "WARN: BACKUP_PAUSED=true — no backups will run until this is unset"

# ---------- 4. run ----------
if ! pitr_enabled; then
  if [[ "${RUN_ON_START:-true}" == "true" ]]; then
    log "startup catch-up check"
    /app/backup.sh --startup || log "WARN: startup backup failed — cron will retry"
  fi
  log "handing off to supercronic"
  exec /usr/local/bin/supercronic "$CRONTAB"
fi

# The streamer and supercronic both have to stay up. If either one exits, exit
# too, so Docker's restart policy brings back both.
/app/binlog-stream.sh & STREAM=$!
/usr/local/bin/supercronic "$CRONTAB" & CRON=$!
BASE=""
trap 'kill $STREAM $CRON $BASE 2>/dev/null; wait $STREAM $CRON; exit 143' TERM INT

if [[ "${RUN_ON_START:-true}" == "true" ]]; then
  # In the background: a long first dump must not hold up binlog uploads
  { /app/backup.sh --startup || log "WARN: startup base failed — fix the cause, then run: /app/backup.sh --force"; } & BASE=$!
else
  log "WARN: RUN_ON_START=false — without a base there is no point-in-time recovery until BASE_CRON runs"
fi

wait -n "$STREAM" "$CRON" || true
log "FATAL: the binlog streamer or supercronic stopped — exiting so Docker restarts the container"
kill $STREAM $CRON $BASE 2>/dev/null || true
exit 1
