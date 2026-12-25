driver_ext() { echo "archive"; }

# No --gzip: restic compresses and deduplicates; compressing first defeats dedup
driver_dump() {
  mongodump --uri="$DB_URI" --archive
}

driver_restore() {
  local opts=(--archive --drop)
  [[ "${1:-}" == *.gz ]] && opts+=(--gzip)   # snapshots from v0.2.x and older
  # Test restores keep the fresh server's own users instead of production's
  [[ "${RESTORE_SKIP_ROLES:-false}" == "true" ]] && opts+=(--nsExclude='admin.*')
  mongorestore --uri="$DB_URI" "${opts[@]}"
}
