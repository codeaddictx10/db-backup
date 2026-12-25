driver_ext() { echo "sql"; }

mysql_client() {
  MYSQL_PWD="$DB_PASSWORD" mysql --connect-timeout=10 \
    -h "$DB_HOST" -P "${DB_PORT:-3306}" -u "$DB_USER" "$@"
}

mysql_query() { mysql_client -N -B -e "$1"; }

driver_dump() {
  # 9.x mysqldump also dumps masking policies, which a least-privilege user
  # can't read, so it logs an error every run. 8.4 rejects the flag outright.
  local opts=()
  [[ $(mysqldump --help) == *--masking-policies* ]] && opts+=(--skip-masking-policies)

  # --source-data records the binlog position the dump is consistent with. It
  # takes a short global read lock, and while that lock waits behind a long
  # query every write on the server waits too. So give up after 30s: a failed
  # base is better than a stalled application.
  pitr_enabled && opts+=(--source-data=2 --init-command="SET SESSION lock_wait_timeout=30")

  # Not compressed, no date, rows in key order: unchanged data gives the same
  # bytes every run, which is what lets restic deduplicate (it compresses too).
  # One row changing length moves every later INSERT boundary, so use the
  # biggest INSERTs mysqldump allows: a 100-row change in a 126MB table then
  # re-uploads 10MB instead of 68MB.
  MYSQL_PWD="$DB_PASSWORD" mysqldump \
    -h "$DB_HOST" -P "${DB_PORT:-3306}" -u "$DB_USER" \
    --single-transaction --quick --routines --triggers --events \
    --skip-dump-date --order-by-primary --net-buffer-length=16M \
    --no-tablespaces --set-gtid-purged=OFF "${opts[@]}" \
    "$DB_NAME"
}

driver_restore() {
  if [[ "${1:-}" == *.gz ]]; then gunzip -c; else cat; fi \
    | mysql_client --max-allowed-packet=1G "$DB_NAME"
}
