# db-backup

Scheduled, encrypted database backups to any S3-compatible storage (built for Cloudflare R2), with Telegram/Slack notifications and a tested restore path.

One image per database engine.

- **MySQL 8.4 and 9.7:** a full dump once a week plus continuous binlog streaming, so you can restore to any second of the last 7 days.
- **PostgreSQL and MongoDB:** full dumps twice a day, kept for 7 days.

---

## What it does

- Dumps your database on a cron schedule from a sidecar container
- For MySQL, streams the binlogs all the time and uploads them hourly ([how it works](#mysql-weekly-base--binlogs))
- Deduplicates, compresses, **encrypts client-side**, and uploads via [restic](https://restic.net) to R2/S3
- Prunes anything older than the retention window
- Notifies Telegram or Slack on start, success, and failure — naming the stage that failed
- Catches up a missed backup on container start, so a host reboot doesn't silently skip a window
- Restores to any target with one command

**Engines:** MySQL, PostgreSQL, MongoDB (adding one is one small file — see [Drivers](#drivers))

---

## Why it's built this way

Three decisions drive everything else. Understanding them will save you from breaking it later.

**Engine-specific code lives in one file per engine.** `backup.sh` never knows what database it's talking to — it calls `driver_dump` and `driver_ext`. That's why adding Mongo didn't require touching the backup logic, and why you can point this at a managed database in another datacentre without changing the image.

**The dump streams straight into restic, and a failed dump saves nothing.** restic runs the dump command itself (`--stdin-from-command`), so it sees the exit code. If `mysqldump` dies at 80%, restic exits with an error and creates no snapshot. Piping the usual way (`mysqldump | restic backup --stdin`) would archive half a database and report success. There is no temp file, so you don't need free disk space the size of your database.

**Dumps are not compressed before restic gets them.** restic cuts data into chunks and only uploads chunks it hasn't seen. After `gzip`, one changed row changes every byte that follows, so every snapshot is a full copy. restic compresses the chunks itself.

**Retention is `restic forget`, never an S3 lifecycle rule.** restic's pack files don't map one-to-one onto daily snapshots. A lifecycle rule that deletes objects by age will silently corrupt the repository. Leave R2 lifecycle rules **off**.

---

## MySQL: weekly base + binlogs

A full dump reads the whole database, however little has changed. MySQL already writes every change to its binary logs, so:

```
MySQL ──(weekly)──── mysqldump ────────────────────► restic, tag <label>-base
  └────(always)───── mysqlbinlog ─► /state/binlogs ──(hourly)─► restic, tag <label>-binlog
```

- **Base** (`BASE_CRON`, Sundays 03:03): a full dump, tagged with the exact binlog position it matches (`binlog-pos=mysql-bin.000014:48213`).
- **Streamer** (always running): copies binlogs from the server as they are written. It reconnects by itself and continues from the newest file it has.
- **Upload** (`BINLOG_UPLOAD_CRON`, hourly): checks the streamer has caught up with the server, then snapshots the binlogs. It tells you if the streamer is behind. The snapshot is tagged `synced-to=<time>`, and restore refuses to go past that time.
- **Prune** (`PRUNE_CRON`, daily 02:23): applies retention. Pruning locks the repository, so it runs once a day at a quiet hour.

To restore, it loads the newest base before your target time, then replays the binlogs from that base's position up to the target.

If the streamer or the scheduler dies, the container exits and Docker restarts it, so keep `restart: unless-stopped`.

### Why keep 14 days to restore the last 7

Binlogs are useless without the base they start from. To restore to 7 days ago you need the base taken *before* that moment, and that base can itself be almost 7 days older:

> retention = restore window (7 days) + time between bases (7 days) = 14 days

With a flat 7-day rule, the base is deleted on day 8 and every binlog that depends on it becomes useless. So there are two rules:

| Tag | Rule |
|---|---|
| `<label>-base` | the last `BASE_KEEP_LAST` (2), and everything within 14 days |
| `<label>-binlog` | everything within `BINLOG_RETENTION` (15 days) |

The 14-day part protects you when you take an extra base by hand. Counting alone would push out an older base you still need.

**If you change `BASE_CRON` to less often than weekly, this no longer adds up.** More often is fine.

### What the server needs

`log_bin` on, `binlog_format=ROW`, `binlog_row_image=FULL` (all MySQL 8.4 defaults), and `binlog_expire_logs_seconds` well above the longest time the backup container could be down. 7 days (`604800`) is a good value.

### Pitfalls

- **Binlogs must outlive a streamer outage.** If the server deletes a binlog before it was copied, there is a gap that nothing can replay across. You get a "binlog chain broken" alert with the command to take a new base.
- **Take a new base right after** a MySQL major upgrade, a server rebuild, or a production restore: `docker compose exec backup /app/backup.sh --force`.
- **Binlogs cover the whole server**, not one database. Restore replays only `DB_NAME`. Everything in the binlogs is uploaded though, including other databases on that server.
- **Run schema changes with the database selected.** The replay filter looks at the *current* database, so `CREATE TABLE app.x` run without `USE app` is skipped, and later rows for that table make the restore fail. A normal app connection or migration tool always selects it.
- **The base takes a short global read lock** to record its position. If a long query blocks that lock, the dump gives up after 30 seconds instead of stalling every write, and you get a failure alert. Keep long reports away from `BASE_CRON`.

### Turning it off

`BINLOG_ENABLED=false` gives you plain full dumps on `BACKUP_CRON`, kept for `RETENTION`.

---

## Upgrading from v0.2.x (MySQL)

1. Add the new grants **first**, or backups fail:
   ```sql
   GRANT REPLICATION SLAVE, REPLICATION CLIENT, RELOAD ON *.* TO 'backup'@'%';
   ```
2. Remove `BACKUP_CRON` and `RETENTION` from `.env`. They are ignored now, with a warning in the log.
3. Make sure `/state` is on a volume with room for 15 days of binlogs.
4. Start the new version. It takes the first base straight away, and point-in-time restore works from then on.
5. Old snapshots (tag `<label>`, `.sql.gz`) still restore with `restore.sh <id>`. Nothing deletes them automatically. Once you have 14 days of new backups:
   ```bash
   docker compose exec backup restic forget --tag <label> --unsafe-allow-remove-all --prune --dry-run   # check, then drop --dry-run
   ```

For every engine, `post-backup.sh` no longer gets `$DUMP_FILE`, because there is no dump file any more. Use `$SNAPSHOT_ID` with `restic dump`.

---

## Quick start

### 1. Create the R2 bucket

Cloudflare dashboard → R2 → create bucket → **Manage API Tokens** → create an **Object Read & Write** token scoped to that single bucket. Don't use an account-wide token.

### 2. Create the backup DB user

Least privilege — root is unnecessary.

```sql
-- MySQL
CREATE USER 'backup'@'%' IDENTIFIED BY 'change-me';
GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES ON app_production.* TO 'backup'@'%';
GRANT SHOW_ROUTINE, REPLICATION SLAVE, REPLICATION CLIENT, RELOAD ON *.* TO 'backup'@'%';
```

`SHOW VIEW` covers views and `TRIGGER` covers `--triggers`; omit either and the dump fails partway through. `SHOW_ROUTINE` covers `--routines`, and it's the dangerous one to miss: without it the dump **succeeds but silently leaves out every stored procedure and function**. It's a global privilege (MySQL 8.0.20+), so it has to be granted `ON *.*`.

The last three are for point-in-time recovery: `REPLICATION SLAVE` lets the streamer read binlogs, `REPLICATION CLIENT` lets it ask the server which binlogs exist, and `RELOAD` is needed for the short lock that records the base's binlog position. Skip them only with `BINLOG_ENABLED=false`. Restores run as a separate admin user.

On MySQL 9, masking policies (`CREATE MASKING POLICY`) are not backed up: reading them needs access to the `mysql` system schema, which a backup user shouldn't have. If you use them, recreate them from your migrations after a restore.

```sql
-- PostgreSQL
CREATE USER backup WITH PASSWORD 'change-me';
GRANT CONNECT ON DATABASE app_production TO backup;
GRANT USAGE ON SCHEMA public TO backup;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO backup;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO backup;
```

### 3. Generate a restic passphrase

```bash
openssl rand -base64 32
```

> **Store this in a password manager before you run anything.** Encryption is client-side. Lose this passphrase and every snapshot in R2 is permanently unreadable. Cloudflare cannot recover it.

### 4. Write your `.env`

```bash
# ---------- timezone ----------
# Without this, cron times are UTC
TZ=Africa/Lagos

# ---------- database ----------
DB_ENGINE=mysql
DB_HOST=mysql                      # compose service name, IP, or managed-DB endpoint
DB_PORT=3306
DB_USER=backup
DB_PASSWORD=change-me
DB_NAME=app_production

# ---------- schedule & retention ----------
# MySQL
BINLOG_ENABLED=true                # false = plain dumps with the two settings below
BASE_CRON=3 3 * * 0                # weekly full dump
BINLOG_UPLOAD_CRON=7 * * * *       # hourly
PRUNE_CRON=23 2 * * *              # daily; keep it away from BASE_CRON
BASE_KEEP_LAST=2
BINLOG_RETENTION=15d               # restore window (7d) + base interval (7d) + 1
BINLOG_DIR=/state/binlogs          # must be on a volume
BINLOG_SERVER_ID=1001              # must differ from every server and replica
# PostgreSQL, MongoDB, or BINLOG_ENABLED=false
# BACKUP_CRON=0 4,18 * * *
# RETENTION=7d
MIN_INTERVAL_HOURS=10              # MUST be below the shortest gap between dumps
RUN_ON_START=true
BACKUP_LABEL=idice-prod            # restic tag; scopes retention per database

# ---------- restic -> Cloudflare R2 ----------
RESTIC_REPOSITORY=s3:https://<ACCOUNT_ID>.r2.cloudflarestorage.com/<BUCKET_NAME>
AWS_ACCESS_KEY_ID=<R2_ACCESS_KEY_ID>
AWS_SECRET_ACCESS_KEY=<R2_SECRET_ACCESS_KEY>
RESTIC_PASSWORD=<long-random-passphrase>
RESTIC_CACHE_DIR=/cache/restic

# ---------- notifications ----------
NOTIFIER=telegram
TELEGRAM_BOT_TOKEN=1234567890:AAxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
TELEGRAM_CHAT_ID=-1001234567890

# NOTIFIER=slack
# SLACK_WEBHOOK_URL=https://hooks.slack.com/services/xxx/yyy/zzz
```

```bash
chmod 600 .env
echo ".env" >> .gitignore
```

### 5. Deploy

```yaml
services:
  backup:
    image: ghcr.io/<you>/db-backup:mysql8
    restart: unless-stopped
    env_file: .env
    networks: [backend]
    volumes:
      - restic-cache:/cache
      - backup-state:/state
      - ./hooks:/app/hooks:ro

volumes:
  restic-cache:
  backup-state:

networks:
  backend:
    external: true
```

```bash
docker compose up -d backup
docker compose logs -f backup
```

You should see: config validated → repository initialised → schedule → streamer started → first base → Telegram success. (Without binlogs: startup backup → Telegram success → handoff to supercronic.)

### 6. Run the restore drill

Do this **today**. Until a restore has produced correct row counts, you have an upload job, not a backup.

On any machine with Docker — no clone needed:

```bash
VERSION=v0.3.0   # the release your backup container runs
curl -fsSLO https://raw.githubusercontent.com/codeaddictx10/db-backup/$VERSION/restore-test.sh
ENV_FILE=/path/to/your/.env RESTORE_VERSION=$VERSION bash restore-test.sh
```

It restores a snapshot you pick into a throwaway local database and leaves it running for you to check. Production is never touched. See [The drill](#the-drill--never-rehearse-against-production).

---

## Configuration reference

### Runtime (environment variables)

| Variable | Default | Notes |
|---|---|---|
| `TZ` | `UTC` | Set it, or cron times are UTC |
| `DB_ENGINE` | `mysql` | `mysql` \| `postgres` \| `mongodb` |
| `DB_HOST` | — | Service name, IP, or remote endpoint |
| `DB_PORT` | engine default | |
| `DB_USER` | — | |
| `DB_PASSWORD` | — | |
| `DB_NAME` | — | Required |
| `DB_URI` | — | MongoDB only |
| `BINLOG_ENABLED` | `true` | MySQL only. `false` = plain full dumps on `BACKUP_CRON` |
| `BASE_CRON` | `3 3 * * 0` | MySQL full dump. Weekly or more often |
| `BINLOG_UPLOAD_CRON` | `7 * * * *` | Binlog upload and streamer check |
| `PRUNE_CRON` | `23 2 * * *` | Retention |
| `BASE_KEEP_LAST` | `2` | Bases always kept, on top of everything within 14 days |
| `BINLOG_RETENTION` | `15d` | In days. Applies to snapshots and local files |
| `BINLOG_DIR` | `/state/binlogs` | Must be on a volume |
| `BINLOG_SERVER_ID` | `1001` | Must differ from every server, replica and other backup container |
| `BACKUP_CRON` | `0 4,18 * * *` | PostgreSQL, MongoDB, or `BINLOG_ENABLED=false`. Ignored otherwise |
| `RETENTION` | `7d` | Same; passed to `restic forget --keep-within` |
| `MIN_INTERVAL_HOURS` | `10` | Gate: skip a dump if one succeeded this recently |
| `RUN_ON_START` | `true` | Catch-up on container start. With binlogs on, takes a base only if there is none or the newest is over 7 days old |
| `BACKUP_PAUSED` | `false` | `true` skips every dump, upload and prune, and sends a "paused" notification for skipped dumps. Binlogs keep streaming |
| `BACKUP_LABEL` | `$DB_NAME` | restic tag, or its prefix (`-base`, `-binlog`); scopes retention |
| `RESTIC_REPOSITORY` | — | Required |
| `RESTIC_PASSWORD` | — | Required. Irrecoverable if lost |
| `AWS_ACCESS_KEY_ID` | — | Required for `s3:` repositories |
| `AWS_SECRET_ACCESS_KEY` | — | Required for `s3:` repositories |
| `RESTIC_CACHE_DIR` | `/cache/restic` | Persist this volume |
| `NOTIFIER` | `telegram` | `telegram` \| `slack` \| `none` |
| `TELEGRAM_BOT_TOKEN` | — | |
| `TELEGRAM_CHAT_ID` | — | Negative for groups |
| `SLACK_WEBHOOK_URL` | — | |

**`MIN_INTERVAL_HOURS` must sit below your shortest gap between dumps.** With `BACKUP_CRON` at 04:00 and 18:00 the gaps are 10h and 14h, so `10` is correct. Set it to `20` and your 18:00 backup is skipped every day.

### Build-time (build args, not env vars)

`ARG` values exist only while the image is built. Setting them in compose's `environment:` does nothing — the binaries are already baked in.

| Arg | Default | Purpose |
|---|---|---|
| `BASE_IMAGE` | `mysql:8.4` | Supplies the DB client at the right version |
| `SUPERCRONIC_VERSION` | `v0.2.33` | |
| `SUPERCRONIC_SHA1` | — | Must match your target arch |
| `TARGETARCH` | `amd64` | `arm64` on ARM hosts |

```yaml
  backup:
    build:
      context: ./db-backup
      args:
        BASE_IMAGE: ${BASE_IMAGE:-mysql:8.4}
```

Changing a build arg requires `docker compose build`, not `up`.

**Why the base image is the version selector:** `mysqldump` and `pg_dump` must match their server's major version, or dumps fail or silently drop objects. The official `mysql:8.4` and `postgres:16` images ship exactly the right client. That's why this publishes one tag per engine version rather than one fat image: `mysql8` (8.4) and `mysql9` (9.7) for MySQL — pick the one matching your server.

---

## Deployment topologies

The only hard requirement is that the backup container can reach the database over a network.

### Separate stacks, shared external network — recommended

Keeps backups independently deployable: `docker compose down` on your app doesn't take backups with it.

```bash
docker network create backend
```

Both compose files then declare:

```yaml
networks:
  backend:
    external: true
```

`DB_HOST=mysql` still resolves — Docker DNS works across stacks on a shared network.

Trade-off: `depends_on: condition: service_healthy` doesn't work across stacks, so the startup backup may fire before the database is ready. On a box that reboots often, set `RUN_ON_START=false`; cron picks up the next window either way.

### Same compose file

Simplest, and gives you a proper readiness gate:

```yaml
  mysql:
    healthcheck:
      test: ["CMD", "mysqladmin", "ping", "-h", "localhost"]
      interval: 10s
      timeout: 5s
      retries: 5

  backup:
    depends_on:
      mysql:
        condition: service_healthy
```

Plain `depends_on` only waits for the container to *start*, not for MySQL to accept connections — you'll get a spurious failure notification on every reboot.

### Database on the host, or not in Docker

```yaml
  backup:
    extra_hosts:
      - "host.docker.internal:host-gateway"
```

with `DB_HOST=host.docker.internal`. Preferred over `network_mode: host`, which discards network isolation for the whole container.

### Managed database

Just set `DB_HOST` to the endpoint. No other changes.

---

## Drivers

Each driver exposes three functions. `backup.sh` sources `drivers/$DB_ENGINE.sh` and never knows which engine it got.

```bash
driver_ext()      # file extension
driver_dump()     # writes an uncompressed dump to stdout
driver_restore()  # reads a dump from stdin, loads into target ($1 = its file name)
```

Adding an engine is one file — no changes to `backup.sh`:

```bash
# drivers/mariadb.sh
driver_ext()  { echo "sql"; }
driver_dump() {
  MYSQL_PWD="$DB_PASSWORD" mariadb-dump \
    -h "$DB_HOST" -P "${DB_PORT:-3306}" -u "$DB_USER" \
    --single-transaction --quick "$DB_NAME"
}
driver_restore() {
  MYSQL_PWD="$DB_PASSWORD" mariadb \
    -h "$DB_HOST" -P "${DB_PORT:-3306}" -u "$DB_USER" "$DB_NAME"
}
```

---

## Notifiers

Same pattern. One function:

```bash
notify_send <start|success|fail> <message>
```

Two rules built into every implementation:

- **A notifier never fails the backup.** Telegram being down is not a backup failure. Every call ends in `|| true`.
- **Payloads are JSON-escaped.** An unescaped quote in a DB name silently breaks the request — no notification, no error.

An unknown `NOTIFIER` value falls back to `none` rather than erroring: a typo should cost you notifications, not backups.

### Failure messages name the stage

```
❌ idice-prod — fail
Failed during: database dump / restic backup
```

The stage is tracked through the run, so you know whether it was the dump, the binlog upload, or the prune before you SSH in.

### Getting Telegram credentials

1. Message `@BotFather`, send `/newbot` → you get the token
2. Send any message to your new bot (bots can't message you first)
3. `curl https://api.telegram.org/bot<TOKEN>/getUpdates` → read `result[0].message.chat.id`

For a group: add the bot, send a message there, hit `getUpdates` again. Group IDs are negative, usually starting `-100`.

### Custom notifier

```yaml
    volumes:
      - ./notifiers:/app/notifiers:ro
    environment:
      NOTIFIER: discord
```

This shadows *all* notifiers, so your mounted directory must include `none.sh` or the fallback breaks.

---

## Hooks

Optional extension points. Absent = no-op.

| Hook | When | On failure |
|---|---|---|
| `pre-backup.sh` | After gate and lock, before dump | **Aborts the run** |
| `post-backup.sh` | After the dump is uploaded | Warns only |

That asymmetry is deliberate. A failed quiesce means you don't want the dump that follows. A failed mirror-to-secondary doesn't undo a backup that's already safely in R2 — flipping it to "failed" would page you for nothing.

Hooks inherit the environment, including `$DB_NAME` and, for `post-backup.sh`, `$SNAPSHOT_ID`.

```yaml
    volumes:
      - ./hooks:/app/hooks:ro
```

Mount the **directory**, not individual files, so adding a hook later needs no compose change.

> **The exec-bit trap:** the image's `chmod +x` does not apply to bind-mounted files. Permissions come from the host. Run `chmod +x hooks/post-backup.sh` or the hook is silently skipped forever.

### Bind-mounting scripts

You *can* mount over `/app/backup.sh` to patch behaviour. Avoid it outside debugging: your running behaviour then lives on one VPS, outside the image, and pulling a new tag won't change it. Fold the fix back into the image and rebuild. If your VPS is running a script that isn't in the image, that's a bug you haven't hit yet.

---

## Retention

The rules for MySQL are [above](#why-keep-14-days-to-restore-the-last-7). PostgreSQL, MongoDB and `BINLOG_ENABLED=false` keep everything within `RETENTION` and prune after each dump. Both go through `prune.sh`:

```bash
docker compose exec backup /app/prune.sh --dry-run   # shows what would be removed
```

**`restic unlock` runs before every prune.** Prune needs an exclusive lock on the repository. If the container is stopped while any restic command is running, that command never removes its lock, and every later prune fails with `repository is already locked by PID … on <old container id>`. Restic treats a lock as stale once it goes 30 minutes without a refresh, or when its process is dead on the same host, but it never removes stale locks by itself. The hostname changes each time the container is recreated, so the dead-process check can't match either. `restic unlock` removes only stale locks, so a live lock from another client stays in place, and `--retry-lock` waits for that one to clear. On an image built before this change, clear the lock by hand: `docker exec <container> restic unlock`.

**`--group-by ''` is what makes retention delete anything.** restic applies each rule per group of snapshots, and always keeps the newest of a group. By default it groups by host and path. Even `--group-by tags` is wrong here: every base carries its own `binlog-pos` tag, so each one would be alone in its group and kept forever. An empty group-by puts everything matching `--tag` into one group.

**Use `--keep-within`, not `--keep-daily`.** `--keep-daily 7` keeps the last snapshot of each of the last 7 days — with two runs a day it silently discards your 04:00 backup every day. `--keep-within 7d` keeps everything inside the window: all 14 snapshots.

`--tag` scopes pruning. Several containers can share one bucket with different labels and each prunes only its own snapshots. Get this wrong and one database's retention deletes another's.

Storage plateaus rather than growing: each prune removes anything past the window. Because restic deduplicates, 14 snapshots of a slowly-changing database cost well under 14× one dump.

---

## Restoring

Two different jobs. Don't mix them up:

- **Checking a backup works?** Use [the drill](#the-drill--never-rehearse-against-production): `restore-test.sh`. It restores into a throwaway copy and is safe to run any time.
- **Production is broken and you need the data back?** Use [Restore](#restore) below. It **overwrites the live database**.

### List snapshots

```bash
docker compose exec backup restic snapshots --tag idice-prod-base --tag idice-prod   # MySQL bases, and dumps from older versions
```

### Restore to a point in time (MySQL)

Someone dropped a table at 14:05:30 and you want the database as it was just before.

1. **Stop the application**, so nothing else is written.
2. **Upload the latest binlogs**, so the backup reaches the moment you want:
   ```bash
   docker compose exec backup /app/binlog-upload.sh
   ```
3. **Restore into an empty database**, best on a separate server, so you can check it while production stays as it is. It needs the same name and charset as the original, and an admin user:
   ```bash
   docker compose run --rm \
     -e DB_HOST=new-mysql -e DB_USER=root -e DB_PASSWORD=... \
     -e I_UNDERSTAND_THIS_OVERWRITES=yes \
     --entrypoint /app/restore.sh backup --to "2026-01-31 14:05:30"
   ```
   The time is in the container's `TZ`, and the log shows it with its UTC offset. The restore stops at the **start** of that second: changes made during 14:05:30 are not included.
4. **Check the data**, then point the application at it.
5. **Take a new base** of the database you now run: `docker compose exec backup /app/backup.sh --force`.

If the server is gone and you just want everything there is, use `--to latest`. It replays every uploaded binlog. If the backup container still runs, do step 2 first: it holds changes up to the moment the server died. It will warn that it can't reach MySQL, and that's fine.

Before it writes anything, the restore checks that the binlogs run from the base to your target without a gap, that they decode cleanly, and that the target database is empty. If a check fails, nothing has been changed.

It must be empty because the dump doesn't remove tables created after the base, and replaying their `CREATE TABLE` would fail halfway. The event scheduler is switched off on the target server during the replay, so scheduled events don't run twice.

### Restore one dump

```bash
docker compose run --rm \
  -e I_UNDERSTAND_THIS_OVERWRITES=yes \
  --entrypoint /app/restore.sh backup latest
```

Pass a snapshot ID instead of `latest` for a specific dump. For MySQL this loads only the base, without the changes since. The target database can have tables in it.

The `I_UNDERSTAND_THIS_OVERWRITES` guard isn't theatre. Restore is the one destructive operation here, and it gets run by someone tired at 3am during an outage.

### The drill — never rehearse against production

One file, any machine with Docker (your laptop or the server) — no clone needed. Download it from the release you run in production, so the drill tests the same code:

```bash
VERSION=v0.3.0   # the release your backup container runs
curl -fsSLO https://raw.githubusercontent.com/codeaddictx10/db-backup/$VERSION/restore-test.sh

RESTORE_VERSION=$VERSION bash restore-test.sh                           # uses .env in the current folder
ENV_FILE=/srv/backup/.env RESTORE_VERSION=$VERSION bash restore-test.sh  # or point at your deploy's .env
```

Download it with `curl -O`, as above. Don't pipe it into `bash`: the script reads your answers from the keyboard, and with `curl | bash` it would read its own source code instead.

`.env` is looked up in the folder you run the command from, not next to the script. With no env file, the script just asks for everything.

Which backup image it restores with:

| `RESTORE_VERSION` | Image | Use it for |
|---|---|---|
| `v0.1.0` (any release) | `ghcr.io/codeaddictx10/db-backup:mysql8-v0.1.0` etc. | testing exactly what production runs |
| unset | the moving tag, e.g. `:mysql8` (latest `main`) | quick checks |
| `local` | built from the clone the script is in | testing unreleased changes |

The script works out the image name from the version you type: `<prefix><major>`, so MySQL `8.4` uses `mysql8`, MySQL `9.7` uses `mysql9`, PostgreSQL `17` uses `pg17` and MongoDB `8` uses `mongo8`. Add a version to the `publish.yml` matrix with a tag following that pattern, and the drill finds it with no change to the script. If the image isn't published, the script builds it from the clone it's in. Outside a clone it stops with an error, and it never swaps a named `RESTORE_VERSION` for a local build.

Needs only Docker — it stops and tells you if Docker is missing or not running. It reads `RESTIC_REPOSITORY`, `RESTIC_PASSWORD` and the R2 keys from the env file (shell env wins; anything missing is prompted for), then:

1. lists the dumps and asks which one to restore (Enter = latest)
2. for a MySQL base, asks whether to restore to a point in time instead
3. detects the engine from the dump's extension and asks for the server version and target database name
4. starts a throwaway `restore-test-db` container on `127.0.0.1` — MySQL `3307`, Postgres `5433`, Mongo `27018` (override with `RESTORE_PORT`)
5. pulls the matching backup image (or builds it, see the table above) and runs the same `restore.sh` production uses against it
6. prints every table with its row count, plus the connection URL, a shell command, and the teardown command

The target is always the throwaway container — `DB_HOST` from your `.env` is never used. Compare the row counts against production, test by hand, then:

```bash
docker rm -f restore-test-db && docker network rm restore-test
```

#### Into a database you already run

After you pick the snapshot, the script asks where to restore. Choose `2) an existing database` and it asks for host, port, user, password and database name, asks you to type `yes`, creates the database if it's missing, and restores straight into it — no throwaway container. For a database on your own machine (in Docker with a published port, or not), keep the default host `host.docker.internal`; `localhost` is mapped to it, since inside the restore container `localhost` is the container itself. This **overwrites** that database.

Test restores set `RESTORE_SKIP_ROLES=true`: Postgres restores with `--no-owner --no-acl` (the fresh server doesn't have production's roles) and Mongo skips the `admin` database (so production's users don't replace the throwaway server's root login). Production restores are unchanged.

#### By hand

```bash
# throwaway target
docker run -d --name restore-test --network backend \
  -e MYSQL_ROOT_PASSWORD=test -e MYSQL_DATABASE=app_production \
  mysql:8.4

# restore into it
docker compose run --rm \
  -e DB_HOST=restore-test -e DB_USER=root -e DB_PASSWORD=test \
  -e I_UNDERSTAND_THIS_OVERWRITES=yes \
  --entrypoint /app/restore.sh backup latest

# verify with row counts, not "no errors"
docker exec -it restore-test mysql -uroot -ptest app_production \
  -e "SHOW TABLES; SELECT COUNT(*) FROM users;"

docker rm -f restore-test
```

Overriding `DB_HOST` on the command line works because it's an env var rather than a hardcoded service name — the same image restores anywhere.

### Pausing backups while you test

Set `BACKUP_PAUSED=true` on the `backup` service and `docker compose up -d backup`. The container stays up and `restore.sh` still works, but every scheduled run (and the startup catch-up) exits immediately and sends a ⏸️ "paused" notification instead of dumping — so a 04:00 backup can't land mid-drill and you can't forget it's off. Set it back to `false` and restart to resume.

**Repeat quarterly.** Put it in a calendar.

### Recovery window

**MySQL:** any second of the last 7 days. Binlogs reach the backup container within about a second and storage every hour, so losing the database server costs you seconds, and losing the backup host with it costs up to an hour. To shorten that, run `BINLOG_UPLOAD_CRON` more often.

**PostgreSQL and MongoDB:** you can only go back to a dump, so worst-case loss is whatever was written since the last run: up to 14 hours across the overnight gap.

---

## Building and publishing

```bash
echo "$GITHUB_TOKEN" | docker login ghcr.io -u <you> --password-stdin

docker build --build-arg BASE_IMAGE=mysql:8.4 -t ghcr.io/<you>/db-backup:mysql8 .
docker push ghcr.io/<you>/db-backup:mysql8

docker build --build-arg BASE_IMAGE=postgres:16 -t ghcr.io/<you>/db-backup:pg16 .
docker push ghcr.io/<you>/db-backup:pg16
```

**Tag by engine version. Never publish `:latest`.** A consumer pulling `:latest` and silently getting a `mysqldump` that no longer matches their server is exactly the failure this design exists to avoid.

On ARM hosts, pass the matching `SUPERCRONIC_SHA1` and `TARGETARCH=arm64` — the checksum verification fails the build loudly rather than shipping the wrong binary.

### Tests

```bash
tests/pitr.sh mysql:8.4       # base, streaming, restarts, broken chain, retention, restore
tests/pitr.sh mysql:9.7
tests/engines.sh postgres
tests/engines.sh mongodb
```

They need Docker and `jq`, and clean up after themselves.

---

## Operations

### Health checks

```bash
docker compose logs -f backup                                    # live
docker compose exec backup restic snapshots --tag idice-prod-base     # what exists
docker compose exec backup restic stats --mode raw-data               # storage used
docker compose exec backup ls -l --time-style=full-iso /state/binlogs # binlogs held locally
```

### Force a run

```bash
docker compose exec backup /app/backup.sh --force
```

### Weekly integrity check

Verifies stored data still decrypts correctly — catches silent corruption long before you need it. Add as a second cron line or a host cron:

```bash
docker compose exec backup restic check --read-data-subset=5%
```

---

## Troubleshooting

**Backup runs at the wrong hour** — `TZ` isn't set. Supercronic reads the container timezone; without it, every schedule is UTC.

**Container starts, no backup, no error** — the gate. If a dump succeeded within `MIN_INTERVAL_HOURS`, or with binlogs on there is a base from the last 7 days, it correctly skips. Use `backup.sh --force` to run anyway.

**`config file already exists` at startup** — wrong `RESTIC_PASSWORD` against an existing repository. It's telling you the password is wrong. Don't delete the bucket.

**Prune gets slower every week** — the `/cache` volume isn't persisted, so restic re-downloads repository metadata each run.

**Hook never runs** — missing exec bit on the host file. `chmod +x hooks/*.sh`.

**Notifications stopped, backups fine** — expected behaviour. Notifier failures never fail a run; check `docker logs` for `[notify] ... send failed`.

**Failed during: database dump / restic backup** — the dump tool's own error is in `docker compose logs backup`. `Access denied` means a missing grant. `Lock wait timeout exceeded` means a long query was blocking the base's lock: run it again at a quieter time.

**Streamer keeps retrying** — `can't read binlogs` means the server is unreachable or the `REPLICATION` grants are missing. `A replica with the same server_uuid/server_id` means something else uses the same `BINLOG_SERVER_ID`.

**`binlogs are only complete up to …` on restore** — your target is newer than the last complete upload. Run `/app/binlog-upload.sh` on the backup container and try again.

**Loading a dump by hand fails with `Got a packet bigger than 'max_allowed_packet'`** — dumps use INSERTs of up to 16MB so that they deduplicate well. Use `mysql --max-allowed-packet=1G`. `restore.sh` already does.

**Spurious failure on every reboot** — the startup backup is racing the database. Add a healthcheck with `condition: service_healthy`, or set `RUN_ON_START=false`.

**Dump fails on `SHOW CREATE VIEW` or triggers** — missing `SHOW VIEW` / `TRIGGER` grants on the backup user.

**Restored database has no stored procedures or functions** — the backup user lacks `SHOW_ROUTINE`, so `mysqldump` skipped them without an error. Run `GRANT SHOW_ROUTINE ON *.* TO 'backup'@'%';`. Snapshots taken before the grant don't contain the routines, so take a fresh backup.

**`Plugin 'mysql_native_password' is not loaded` on MySQL 9** — 9.x removed that auth plugin, so a backup user created with it can't log in. Switch it on the server: `ALTER USER 'backup'@'%' IDENTIFIED WITH caching_sha2_password BY '...';`.

---

## Security notes

- **Encryption is client-side.** R2 stores ciphertext. Someone with your R2 keys gets unreadable bytes. Someone with your `RESTIC_PASSWORD` gets everything — treat it as the crown jewel.
- **No Docker socket is mounted anywhere.** The container reaches the database over the network as an ordinary client. Mounting `/var/run/docker.sock` grants root-equivalent host access, and `:ro` on the socket does nothing to prevent it — the Docker API is HTTP over that socket, so read-only on the *file* doesn't make the *API* read-only.
- **Least-privilege DB user.** No root required.
- **Scope R2 tokens to one bucket.**
- `chmod 600 .env`, and keep it out of git.

---

## What you end up with

One sidecar container per database, encrypted snapshots in R2, and Telegram alerts that name the failing stage. For MySQL: restore to any second of the last 7 days. For PostgreSQL and MongoDB: 14 rolling snapshots over 7 days. And a restore path you've actually tested.
