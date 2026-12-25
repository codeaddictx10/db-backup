driver_ext() { echo "dump"; }

# -Z0: restic compresses and deduplicates; compressing first defeats dedup
driver_dump() {
  PGPASSWORD="$DB_PASSWORD" pg_dump \
    -h "$DB_HOST" -p "${DB_PORT:-5432}" -U "$DB_USER" \
    -Fc -Z0 "$DB_NAME"
}

driver_restore() {
  local opts=(--clean --if-exists)
  # Test restores into a fresh server lack production's roles
  [[ "${RESTORE_SKIP_ROLES:-false}" == "true" ]] && opts+=(--no-owner --no-acl)
  PGPASSWORD="$DB_PASSWORD" pg_restore \
    -h "$DB_HOST" -p "${DB_PORT:-5432}" -U "$DB_USER" \
    -d "$DB_NAME" "${opts[@]}"
}
