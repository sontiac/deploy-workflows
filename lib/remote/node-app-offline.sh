# shellcheck shell=bash
# Remote job additions for a node-app with offline migrations
# ("migrations": "offline" on its processes in deploy.json).
#
# bin/deploy appends this file after node-app.sh, and sets OFFLINE_SCHEMA_DIR
# in the parameter block, only for such apps; every other app gets neither,
# and node-app.sh's job_main never reaches this code for them. The release
# differs from the online one like this:
#
#   preflight   refuse, before anything changes, unless the database can be
#               backed up and restored by the role the app connects as
#   build       build the new release WITHOUT migrating; the live version
#               keeps serving, untouched
#   status      `prisma migrate status`: nothing pending -> switch and restart, no pause
#   the pause   pending -> stop every process, dump the database, migrate,
#               switch to the new release, start it, health check
#   failure     once the dump exists, any failure restores it in one
#               transaction, verifies the result, then points the link back at
#               the previous release (still built) and starts it
#
# Extra parameter from the generated header:
#   OFFLINE_SCHEMA_DIR   the prisma_schema_dir of the offline processes (one database)

BACKUP_KEEP=5
BACKUP_SPACE_FACTOR=3        # free space needed, as a multiple of the database size
RESTORE_LOCK_TIMEOUT=60s     # how long the restore waits for another session's locks
FINGERPRINT_RESTRICT_KEY=deploy

# Connection settings, filled in by load_database_url.
DB_URL="" DB_HOST="" DB_PORT="" DB_USER="" DB_PASSWORD="" DB_NAME="" DB_SSLMODE=""
# What the database looked like when it was dumped, filled in by dump_database.
DB_FINGERPRINT="" DB_ROW_COUNTS="" DB_SEQUENCES=""
# The schema file (or directory) the preflight checked, relative to the repository root; prisma is
# told to use exactly it, in the new release.
OFFLINE_SCHEMA_REL=""

# Reads DATABASE_URL from the .env in the schema directory (a shared path, so
# the live release and the new one read the same file), the way prisma does, and prints it as NUL-terminated fields: url, host, port, user,
# password, database, sslmode. Refuses (exit 2, reason on stderr) what the
# PostgreSQL tools could not be given the same way prisma reads it.
read -r -d '' DATABASE_URL_READER <<'JS'
const fs = require("fs");
const util = require("util");
const file = process.argv[1];
const refuse = (message) => {
  console.error(message);
  process.exit(2);
};
// Prisma-only connection parameters; libpq rejects them, so the PostgreSQL tools never see them.
const PRISMA_ONLY = new Set([
  "connection_limit", "pool_timeout", "connect_timeout", "socket_timeout", "pgbouncer",
  "statement_cache_size", "max_connection_lifetime", "max_idle_connection_lifetime",
]);
if (typeof util.parseEnv !== "function") refuse("this node has no util.parseEnv (node 20.12 or newer is needed to read .env files)");
let text;
try { text = fs.readFileSync(file, "utf8"); } catch { refuse(`cannot read ${file}`); }
const url = util.parseEnv(text).DATABASE_URL;
if (!url) refuse(`DATABASE_URL is not set in ${file}`);
if (url.includes("$")) {
  refuse("DATABASE_URL contains '$': it may be built from other variables (prisma expands those). Write the URL out in full; a '$' inside a password is %24.");
}
let parsed, user, password, database;
try {
  parsed = new URL(url);
  user = decodeURIComponent(parsed.username);
  password = decodeURIComponent(parsed.password);
  database = decodeURIComponent(parsed.pathname.replace(/^\//, ""));
} catch {
  refuse("DATABASE_URL is not a valid URL");
}
if (parsed.protocol !== "postgresql:" && parsed.protocol !== "postgres:") refuse("DATABASE_URL is not a PostgreSQL URL");
const host = parsed.hostname.replace(/^\[|\]$/g, "");
if (!host || !user || !database || database.includes("/")) refuse("DATABASE_URL needs a host, a user and one database name");
let sslmode = "";
for (const [key, value] of parsed.searchParams) {
  if (key === "schema") {
    if (value !== "public") refuse(`DATABASE_URL has schema=${value}; only the public schema is supported`);
  } else if (key === "sslmode") {
    sslmode = value;
  } else if (!PRISMA_ONLY.has(key)) {
    refuse(`DATABASE_URL has the parameter "${key}", which the PostgreSQL tools cannot honour the way prisma does`);
  }
}
process.stdout.write([url, host, parsed.port || "5432", user, password, database, sslmode].map((field) => `${field}\0`).join(""));
JS

load_database_url() {
  local env_file="$SHARED_DIR/$OFFLINE_SCHEMA_DIR/.env" fields_file="$RUN_DIR/database-url.fields" rc
  local -a fields
  # The password passes through a mode-600 file, never an argument or the log.
  (umask 077 && node -e "$DATABASE_URL_READER" "$env_file" >"$fields_file")
  rc=$?
  if [ "$rc" -ne 0 ]; then
    rm -f "$fields_file"
    return 1
  fi
  mapfile -d '' -t fields <"$fields_file"
  rm -f "$fields_file"
  [ "${#fields[@]}" -eq 7 ] || { log "could not read DATABASE_URL from $env_file"; return 1; }
  DB_URL=${fields[0]} DB_HOST=${fields[1]} DB_PORT=${fields[2]} DB_USER=${fields[3]}
  DB_PASSWORD=${fields[4]} DB_NAME=${fields[5]} DB_SSLMODE=${fields[6]}
}

# Runs a PostgreSQL client tool against the app's database. Connection
# settings reach it through its environment only: never its arguments (ps
# shows those to every user) and never the log. Anything inherited is dropped.
db_tool() {
  (
    unset "${!PG@}"
    export PGHOST=$DB_HOST PGPORT=$DB_PORT PGUSER=$DB_USER PGDATABASE=$DB_NAME PGPASSWORD=$DB_PASSWORD PGCONNECT_TIMEOUT=10
    [ -z "$DB_SSLMODE" ] || export PGSSLMODE=$DB_SSLMODE
    exec "$@"
  )
}

# One query, one value on stdout.
sql() { db_tool psql -X -w -q -A -t -v ON_ERROR_STOP=1 -c "$1"; }

# Prisma (the new release's, with its migrations) gets exactly the URL the
# PostgreSQL tools were built from, so the backup and the migrations always
# target the same database.
prisma_tool() {
  (
    export DATABASE_URL=$DB_URL
    cd "$NEW_RELEASE/$OFFLINE_SCHEMA_DIR" && exec npx prisma "$@" --schema "$NEW_RELEASE/$OFFLINE_SCHEMA_REL"
  )
}

# A hash of the schema (objects, owners, privileges). The restrict key pins
# the random one pg_dump would otherwise put in every dump. pg_dump prints one
# GRANT or REVOKE line per entry of an object's ACL, in ACL order, and the
# order of the entries is not part of the schema: DROP OWNED leaves an object
# the role does not own (schema public) in place and the restore appends the
# role's entries again at the end of its ACL. So the privilege lines are put
# in a fixed order (C locale) and every other line keeps its place. A failed
# pg_dump gives no fingerprint.
schema_fingerprint() {
  local dump out
  dump=$(db_tool pg_dump -w --schema-only --restrict-key="$FINGERPRINT_RESTRICT_KEY") || return 1
  out=$({ awk '!/^(GRANT|REVOKE) /' <<<"$dump"; awk '/^(GRANT|REVOKE) /' <<<"$dump" | LC_ALL=C sort; } | sha256sum) || return 1
  printf '%s' "${out%% *}"
}

table_row_counts() {
  sql "select tablename || '=' || (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', schemaname, tablename), false, true, '')))[1]::text from pg_tables where schemaname = 'public' order by tablename"
}

sequence_positions() {
  sql "select schemaname || '.' || sequencename || '=' || coalesce(last_value::text, 'unused') from pg_sequences where schemaname = 'public' order by 1"
}

# Objects in schema public that the connecting role does not own. The
# restore drops what the role owns and recreates it from the dump; anything
# else could not be dropped, or recreated with the same owner.
FOREIGN_OWNER_QUERY=$(
  cat <<'SQL'
with me as (select oid from pg_roles where rolname = current_user),
public_ns as (select oid from pg_namespace where nspname = 'public')
select coalesce(string_agg(kind || ' ' || name, ', ' order by kind, name), '') from (
  select 'relation' as kind, relname::text as name from pg_class, me, public_ns where relnamespace = public_ns.oid and relowner <> me.oid
  union all select 'function', proname::text from pg_proc, me, public_ns where pronamespace = public_ns.oid and proowner <> me.oid
  union all select 'type', typname::text from pg_type, me, public_ns where typnamespace = public_ns.oid and typowner <> me.oid
  union all select 'operator', oprname::text from pg_operator, me, public_ns where oprnamespace = public_ns.oid and oprowner <> me.oid
  union all select 'collation', collname::text from pg_collation, me, public_ns where collnamespace = public_ns.oid and collowner <> me.oid
  union all select 'conversion', conname::text from pg_conversion, me, public_ns where connamespace = public_ns.oid and conowner <> me.oid
  union all select 'operator class', opcname::text from pg_opclass, me, public_ns where opcnamespace = public_ns.oid and opcowner <> me.oid
  union all select 'operator family', opfname::text from pg_opfamily, me, public_ns where opfnamespace = public_ns.oid and opfowner <> me.oid
  union all select 'text search configuration', cfgname::text from pg_ts_config, me, public_ns where cfgnamespace = public_ns.oid and cfgowner <> me.oid
  union all select 'text search dictionary', dictname::text from pg_ts_dict, me, public_ns where dictnamespace = public_ns.oid and dictowner <> me.oid
  union all select 'statistics', stxname::text from pg_statistic_ext, me, public_ns where stxnamespace = public_ns.oid and stxowner <> me.oid
) objects
SQL
)

# Reads a Prisma schema on stdin; refuses (exit 2, reason on stderr) unless its one datasource
# is `url = env("DATABASE_URL")` with no directUrl. Prisma migrates through directUrl when there
# is one, and through whatever variable `url` names, so the backup (built from DATABASE_URL)
# would otherwise be of another database than the one the migrations change.
read -r -d '' PRISMA_DATASOURCE_CHECK <<'JS'
const text = require("fs").readFileSync(0, "utf8").replace(/\/\*[\s\S]*?\*\//g, "").replace(/\/\/.*$/gm, "");
const refuse = (message) => {
  console.error(message);
  process.exit(2);
};
const blocks = [...text.matchAll(/^[ \t]*datasource[ \t]+\w+[ \t]*\{([^}]*)\}/gm)];
if (blocks.length !== 1) refuse(`the schema declares ${blocks.length} datasources; exactly one is supported`);
const body = blocks[0][1];
if (/^[ \t]*directUrl[ \t]*=/m.test(body)) refuse("the datasource has a directUrl, through which prisma migrates instead of DATABASE_URL");
if (!/^[ \t]*url[ \t]*=[ \t]*env\(\s*"DATABASE_URL"\s*\)[ \t]*$/m.test(body)) {
  refuse('the datasource url is not env("DATABASE_URL"), the variable the backup is built from');
}
JS

# The schema location configured in package.json ("prisma": { "schema": ... }), if any.
read -r -d '' PRISMA_SCHEMA_SETTING <<'JS'
let input = "";
process.stdin.on("data", (chunk) => (input += chunk)).on("end", () => {
  const setting = JSON.parse(input).prisma;
  if (setting && typeof setting.schema === "string") process.stdout.write(setting.schema.replace(/^\.\//, ""));
});
JS

# Checks the Prisma schema of the commit being deployed, the one `prisma migrate deploy` will load from
# its default locations (or from package.json), against what the backup is built from.
check_prisma_schema() {
  local prefix="$OFFLINE_SCHEMA_DIR/" setting candidate path existing=0 type
  local -a files=()
  [ "$OFFLINE_SCHEMA_DIR" != . ] || prefix=""

  if git -C "$REPO_DIR" ls-tree --name-only "$SHA" ${prefix:+"$prefix"} | grep -Eq '(^|/)prisma\.config\.[a-z]+$'; then
    log "PREFLIGHT: a prisma.config file exists in $OFFLINE_SCHEMA_DIR; it can change the schema and the datasource, which this tool does not follow"
    return 1
  fi
  if git -C "$REPO_DIR" ls-tree --name-only "$SHA" "${prefix}.config/" | grep -Eq '(^|/)prisma\.[a-z]+$'; then
    log "PREFLIGHT: a .config/prisma file exists in $OFFLINE_SCHEMA_DIR; it can change the schema and the datasource, which this tool does not follow"
    return 1
  fi
  setting=$(git -C "$REPO_DIR" show "$SHA:${prefix}package.json" 2>/dev/null | node -e "$PRISMA_SCHEMA_SETTING") ||
    { log "PREFLIGHT: could not read package.json in $OFFLINE_SCHEMA_DIR"; return 1; }
  if [ -n "$setting" ]; then
    path="$prefix$setting"
    existing=1
  else
    for candidate in "${prefix}prisma/schema.prisma" "${prefix}schema.prisma" "${prefix}prisma/schema"; do
      if git -C "$REPO_DIR" cat-file -e "$SHA:$candidate" 2>/dev/null; then
        path=$candidate
        existing=$((existing + 1))
      fi
    done
  fi
  [ "$existing" -eq 1 ] || { log "PREFLIGHT: found $existing Prisma schema locations in $OFFLINE_SCHEMA_DIR; exactly one is needed"; return 1; }

  type=$(git -C "$REPO_DIR" cat-file -t "$SHA:$path") || { log "PREFLIGHT: the Prisma schema $path is not in the commit"; return 1; }
  if [ "$type" = tree ]; then
    mapfile -t files < <(git -C "$REPO_DIR" ls-tree -r --name-only "$SHA" "$path/" | grep '\.prisma$')
  else
    files=("$path")
  fi
  [ "${#files[@]}" -gt 0 ] || { log "PREFLIGHT: no .prisma file under $path"; return 1; }
  for candidate in "${files[@]}"; do git -C "$REPO_DIR" show "$SHA:$candidate"; done |
    node -e "$PRISMA_DATASOURCE_CHECK" || { log "PREFLIGHT: the Prisma schema in $path cannot be backed up reliably (see above)"; return 1; }
  OFFLINE_SCHEMA_REL=$path # what migrate status and migrate deploy are told to load
  log "ok: the Prisma schema ($path) uses env(\"DATABASE_URL\") and no directUrl"
}

# Everything that must hold before the first change, or the backup could not be restored. Prints what it checked.
offline_preflight() {
  local backup_dir="$DEPLOY_HOME/backups/$NAME" trial="$DEPLOY_HOME/backups/$NAME/$RUN_ID.trial"
  local cmd value version server_version_num blocks block_size free size

  # An open recovery was refused already, by release_preflight (node-app.sh), for every kind of release.
  section "preflight: can the database be backed up and restored?"
  for cmd in pg_dump pg_restore psql node; do
    command -v "$cmd" >/dev/null 2>&1 || { log "PREFLIGHT: $cmd is not installed on this host"; return 1; }
  done
  log "ok: pg_dump, pg_restore, psql and node are installed"

  load_database_url || { log "PREFLIGHT: DATABASE_URL could not be used (see above)"; return 1; }
  check_prisma_schema || return 1
  log "ok: DATABASE_URL read from the shared $OFFLINE_SCHEMA_DIR/.env ($DB_USER@$DB_HOST:$DB_PORT/$DB_NAME)"

  server_version_num=$(sql 'show server_version_num') ||
    { log "PREFLIGHT: the database at $DB_HOST:$DB_PORT does not answer with this DATABASE_URL"; return 1; }
  version=$(pg_dump --version) || { log "PREFLIGHT: pg_dump --version failed"; return 1; }
  if [[ $version =~ ^pg_dump\ \(PostgreSQL\)\ ([0-9]+) ]]; then
    if [ "${BASH_REMATCH[1]}" -lt $((server_version_num / 10000)) ]; then
      log "PREFLIGHT: pg_dump is version ${BASH_REMATCH[1]} but the server is version $((server_version_num / 10000)); pg_dump must not be older"
      return 1
    fi
  else
    log "PREFLIGHT: cannot read the version pg_dump reports: $version"
    return 1
  fi
  log "ok: the database answers (server version $server_version_num); pg_dump $version"

  value=$(sql "select count(*) from pg_namespace where nspname = 'public'") || { log "PREFLIGHT: could not look for the schema public"; return 1; }
  [ "$value" = 1 ] || { log "PREFLIGHT: the database has no schema public"; return 1; }
  value=$(sql "select coalesce(string_agg(nspname, ', ' order by nspname), '') from pg_namespace where nspname not in ('public', 'information_schema') and nspname !~ '^pg_'") ||
    { log "PREFLIGHT: could not list the schemas"; return 1; }
  [ -z "$value" ] || { log "PREFLIGHT: the database has schemas besides public ($value); offline migrations support one schema"; return 1; }
  value=$(sql "select coalesce(string_agg(extname, ', ' order by extname), '') from pg_extension where extname <> 'plpgsql'") ||
    { log "PREFLIGHT: could not list the extensions"; return 1; }
  [ -z "$value" ] || { log "PREFLIGHT: the database has extensions ($value); a restore without a superuser cannot recreate them"; return 1; }
  value=$(sql 'select count(*) from pg_largeobject_metadata') || { log "PREFLIGHT: could not count large objects"; return 1; }
  [ "$value" = 0 ] || { log "PREFLIGHT: the database has $value large object(s); the restore does not support them"; return 1; }
  log "ok: the only schema is public, it holds no extension and the database has no large objects"

  value=$(sql "select count(*) from pg_database where datname = current_database() and datdba = (select oid from pg_roles where rolname = current_user)") ||
    { log "PREFLIGHT: could not read the database owner"; return 1; }
  [ "$value" = 1 ] || { log "PREFLIGHT: $DB_USER does not own the database $DB_NAME"; return 1; }
  value=$(sql "$FOREIGN_OWNER_QUERY") || { log "PREFLIGHT: could not read the owners of the objects in public"; return 1; }
  [ -z "$value" ] || { log "PREFLIGHT: objects in public owned by another role than $DB_USER: $value"; return 1; }
  # DROP OWNED also revokes what was granted to the role on shared objects (databases, tablespaces),
  # and no dump of this database could put that back.
  value=$(sql "select count(*) from pg_shdepend where dbid = 0 and deptype = 'a' and refclassid = 'pg_authid'::regclass and refobjid = (select oid from pg_roles where rolname = current_user)") ||
    { log "PREFLIGHT: could not read the privileges granted to $DB_USER"; return 1; }
  [ "$value" = 0 ] || { log "PREFLIGHT: $DB_USER was granted privileges on $value database(s) or tablespace(s); the restore would revoke them"; return 1; }
  log "ok: $DB_USER owns the database and every object in public, and holds no grant on a shared object"

  value=$(sql "select to_regclass('public._prisma_migrations') is not null") || { log "PREFLIGHT: could not look for _prisma_migrations"; return 1; }
  if [ "$value" = t ]; then
    value=$(sql 'select count(*) from public._prisma_migrations where finished_at is null and rolled_back_at is null') ||
      { log "PREFLIGHT: could not read _prisma_migrations"; return 1; }
    [ "$value" = 0 ] || { log "PREFLIGHT: $value failed migration(s) are recorded; resolve them first (prisma migrate resolve), then deploy again"; return 1; }
  fi
  log "ok: no failed migration is recorded"

  mkdir -p "$DEPLOY_HOME/backups" "$backup_dir" && chmod 700 "$DEPLOY_HOME/backups" "$backup_dir" ||
    { log "PREFLIGHT: cannot create the backup directory $backup_dir"; return 1; }
  size=$(sql 'select pg_database_size(current_database())') || { log "PREFLIGHT: could not read the database size"; return 1; }
  value=$(stat -f -c '%a %S' "$backup_dir") || { log "PREFLIGHT: cannot read the free space of $backup_dir"; return 1; }
  read -r blocks block_size <<<"$value"
  free=$((blocks * block_size))
  if [ "$free" -lt $((size * BACKUP_SPACE_FACTOR)) ]; then
    log "PREFLIGHT: $backup_dir has $free bytes free; ${BACKUP_SPACE_FACTOR}x the database ($size bytes) is required"
    return 1
  fi
  log "ok: $free bytes free in $backup_dir for a $size byte database"

  if ! { (umask 077 && db_tool pg_dump -w -Fc -f "$trial") && pg_restore -l "$trial" >/dev/null && schema_fingerprint >/dev/null; }; then
    rm -f "$trial"
    log "PREFLIGHT: a trial backup of the database failed (see above)"
    return 1
  fi
  value=$(stat -c %s "$trial")
  rm -f "$trial" || { log "PREFLIGHT: could not remove the trial backup $trial"; return 1; }
  log "ok: a trial dump of $value bytes was written, listed and deleted; the schema fingerprint can be taken"
  log "preflight passed"
}

# Backs up the database to <file> after recording what it looks like.
dump_database() {
  local file=$1 size
  DB_FINGERPRINT=$(schema_fingerprint) || { log "could not take the schema fingerprint"; return 1; }
  DB_ROW_COUNTS=$(table_row_counts) || { log "could not count the rows"; return 1; }
  DB_SEQUENCES=$(sequence_positions) || { log "could not read the sequence positions"; return 1; }
  (umask 077 && db_tool pg_dump -w -Fc -f "$file") || { log "pg_dump failed"; return 1; }
  pg_restore -l "$file" >/dev/null || { log "the dump cannot be listed by pg_restore"; return 1; }
  size=$(stat -c %s "$file") || return 1
  log "backup: $file ($size bytes); schema fingerprint ${DB_FINGERPRINT:0:16}; $(wc -l <<<"$DB_ROW_COUNTS") tables and $(wc -l <<<"$DB_SEQUENCES") sequences recorded"
}

# What a recovery (job.sh --recover) needs, kept in the run directory ($RUN_DIR/recovery). No password.
# Opened before the pause stops anything, so a job killed at any point of the pause leaves a recovery
# that the preflight refuses on and --recover finishes. Its file database-settled says the database
# needs no restore: present while nothing was migrated (before the backup is recorded), removed once
# the backup is recorded and before the migrations run, written again once a restore is verified and
# before any process starts. Every change is synced before the step it guards.
open_recovery() {
  local prev=$1 prev_release=$2 dir="$RUN_DIR/recovery"
  (
    umask 077
    mkdir -p "$dir" &&
      printf '%s\n' "$prev" >"$dir/prev" &&
      printf '%s\n' "$prev_release" >"$dir/prev-release" &&
      : >"$dir/database-settled" &&
      sync -- "$dir"/* "$dir" &&
      printf '%s\n' "$RUN_ID" >"$DEPLOY_HOME/state/$NAME.recovery" && # the preflight refuses while one is open
      sync -- "$DEPLOY_HOME/state/$NAME.recovery" "$DEPLOY_HOME/state"
  ) || { log "could not open the recovery in $dir"; return 1; }
}

# The backup exists: recorded, then (and only then) the database is marked as needing the restore.
record_backup() {
  local dump=$1 dir="$RUN_DIR/recovery"
  (
    umask 077
    printf '%s\n' "$dump" >"$dir/dump" &&
      printf '%s\n' "$DB_FINGERPRINT" >"$dir/fingerprint" &&
      printf '%s\n' "$DB_ROW_COUNTS" >"$dir/row-counts" &&
      printf '%s\n' "$DB_SEQUENCES" >"$dir/sequences" &&
      printf '%s\n' "$DB_HOST" "$DB_PORT" "$DB_NAME" "$DB_USER" >"$dir/database" &&
      sync -- "$dir"/* "$dir" &&
      rm -f -- "$dir/database-settled" &&
      sync -- "$dir"
  ) || { log "could not record the backup in $dir"; return 1; }
}

# The restore was verified: from now on --recover must not restore again (writes may follow).
mark_database_settled() {
  local dir="$RUN_DIR/recovery"
  : >"$dir/database-settled" && sync -- "$dir/database-settled" "$dir" ||
    { log "could not record in $dir that the restore finished"; return 1; }
}

database_settled() { [ -e "$RUN_DIR/recovery/database-settled" ]; }

# Written, synced, just before the new version starts on the migrated database: from then on it may
# accept writes, so a later --recover never restores the backup (it would erase them). Only this job,
# which watches the start, restores after a failed health check.
mark_candidate_started() {
  local dir="$RUN_DIR/recovery"
  : >"$dir/candidate-started" && sync -- "$dir/candidate-started" "$dir" ||
    { log "could not record in $dir that the new version starts"; return 1; }
}

candidate_started() { [ -e "$RUN_DIR/recovery/candidate-started" ]; }

# The job that watched the new version fail stopped every process to restore: nothing writes any more,
# and the restore it decided on (losing what the failed version wrote, as documented) must stay
# possible for --recover if it does not finish. Synced before the restore begins.
commit_to_restore() {
  local dir="$RUN_DIR/recovery"
  candidate_started || return 0
  rm -f -- "$dir/candidate-started" && sync -- "$dir" || { log "could not record in $dir that the restore begins"; return 1; }
}

# The recovery is over (the release ended healthy, or the previous version is back and healthy).
# Fails when the record cannot be removed: the run must not report success while it stays.
close_recovery() {
  if ! rm -f -- "$DEPLOY_HOME/state/$NAME.recovery" || [ -e "$DEPLOY_HOME/state/$NAME.recovery" ] ||
    ! sync -- "$DEPLOY_HOME/state"; then
    log "could not delete $DEPLOY_HOME/state/$NAME.recovery: every later release refuses while it exists."
    log "    The app is healthy. Delete the file by hand once you have checked it; its --recover would not restore"
    log "    the backup${1:+ ($1)}."
    record_history recovery-not-closed
    return 1
  fi
}

# Sets REC_PREV REC_PREV_RELEASE and, unless the database is settled, REC_DUMP REC_DATABASE (host, port,
# name, user) and the recorded database state, from a run's recovery state.
load_recovery_state() {
  local dir="$RUN_DIR/recovery"
  [ -f "$dir/prev" ] && [ -f "$dir/prev-release" ] || return 1
  REC_PREV=$(<"$dir/prev") && REC_PREV_RELEASE=$(<"$dir/prev-release") || return 1
  database_settled && return 0
  [ -f "$dir/dump" ] || return 1
  REC_DUMP=$(<"$dir/dump") &&
    DB_FINGERPRINT=$(<"$dir/fingerprint") &&
    DB_ROW_COUNTS=$(<"$dir/row-counts") && DB_SEQUENCES=$(<"$dir/sequences") &&
    mapfile -t REC_DATABASE <"$dir/database"
}

# Keeps the BACKUP_KEEP newest dumps of this app, the current one always among
# them. "Newest" is this host's modification time: a run id carries the
# deploying Mac's clock, which may be wrong. A failed removal is only a warning.
prune_dumps() {
  local current=$1 backup_dir="$DEPLOY_HOME/backups/$NAME" name
  local -a others
  mapfile -t others < <(find "$backup_dir" -maxdepth 1 -type f -name '*.dump' ! -name "$current" -printf '%T@ %f\n' | sort -rn | cut -d' ' -f2-)
  for name in "${others[@]:BACKUP_KEEP-1}"; do
    if rm -f -- "$backup_dir/$name"; then
      log "removed the old backup $name (the newest $BACKUP_KEEP are kept)"
    else
      log "WARNING: could not remove the old backup $backup_dir/$name"
    fi
  done
}

# Puts the database back to the dump in ONE transaction: drops everything the
# role owns (the objects of the failed release included), then replays the
# dump. COMMIT is only sent when pg_restore read the whole dump, so a
# truncated or unreadable dump rolls back and leaves the database as it was.
restore_database() {
  local file=$1 producer consumer
  {
    printf "BEGIN;\nSET LOCAL lock_timeout = '%s';\nDROP OWNED BY CURRENT_USER;\n" "$RESTORE_LOCK_TIMEOUT"
    pg_restore -f - "$file" || exit 1
    printf 'COMMIT;\n'
  } | db_tool psql -X -w -q -o /dev/null -v ON_ERROR_STOP=1 -f -
  producer=${PIPESTATUS[0]} consumer=${PIPESTATUS[1]}
  [ "$producer" -eq 0 ] || { log "pg_restore could not read the dump $file; nothing was committed"; return 1; }
  [ "$consumer" -eq 0 ] || { log "psql failed while restoring; nothing was committed"; return 1; }
}

# The restored database must be the one that was dumped.
verify_restore() {
  local fingerprint counts sequences
  fingerprint=$(schema_fingerprint) || { log "could not take the schema fingerprint after the restore"; return 1; }
  counts=$(table_row_counts) || { log "could not count the rows after the restore"; return 1; }
  sequences=$(sequence_positions) || { log "could not read the sequence positions after the restore"; return 1; }
  if [ "$fingerprint" != "$DB_FINGERPRINT" ]; then
    log "the restored schema (${fingerprint:0:16}) differs from the one that was dumped (${DB_FINGERPRINT:0:16})"
    return 1
  fi
  if [ "$counts" != "$DB_ROW_COUNTS" ]; then
    log "the restored row counts differ from the dumped ones (expected < > restored):"
    diff <(printf '%s\n' "$DB_ROW_COUNTS") <(printf '%s\n' "$counts") | sed 's/^/    /'
    return 1
  fi
  if [ "$sequences" != "$DB_SEQUENCES" ]; then
    log "the restored sequence positions differ from the dumped ones (expected < > restored):"
    diff <(printf '%s\n' "$DB_SEQUENCES") <(printf '%s\n' "$sequences") | sed 's/^/    /'
    return 1
  fi
  log "verified: the schema fingerprint, the row counts of every table and every sequence position equal the dump's"
}

# Prisma exits 0 only when the database is up to date. Its other cases (a
# migration pending, a failed one recorded, the database unreachable) all exit
# 1; the preflight has already ruled out the last two, which leaves pending.
migrations_pending() {
  section "prisma migrate status (in $OFFLINE_SCHEMA_DIR of the new release)"
  prisma_tool migrate status
  [ $? -ne 0 ]
}

# After a failed restore: the true state of every process, and the one command that finishes the job.
report_recovery() {
  local headline=$1 dump=$2 i
  log "$headline"
  log "State of the processes now, as pm2 reports it:"
  for i in "${!PROC_NAMES[@]}"; do
    log "    ${PROC_NAMES[$i]}: $(pm2_status "${PROC_NAMES[$i]}")"
  done
  log "The backup taken before the migrations: $dump"
  log "To finish (it takes the app's lock, then does the same stop, restore, verification, code rollback and"
  log "health check as this job, with the same exit codes; run it again after fixing what failed):"
  log "    bash $RUN_DIR/job.sh --recover"
}

# A failure in the pause: stop everything, restore and verify unless the database is settled, record
# that it is, then the usual code rollback. A restore is never repeated once processes may have written.
offline_restore_and_rollback() {
  local prev=$1 prev_release=$2 dump=$3 rc
  if database_settled; then
    section "the database needs no restore (nothing was migrated, or its restore was verified already)"
  else
    section "RESTORE the database from $dump"
    if stop_processes && check_app_processes stopped && commit_to_restore &&
      restore_database "$dump" && verify_restore && mark_database_settled; then
      log "RESTORED: the database is back to what it was before the migrations."
    else
      log "RESTORE FAILED: the database may not be in the state it was dumped in."
      report_recovery "The database could not be put back. Nothing was started: the old code must not run on a database in an unknown state." "$dump"
      record_history restore-failed
      return "$EXIT_ROLLBACK_FAILED"
    fi
  fi
  rollback "$prev" "$prev_release"
  rc=$?
  case $rc in
    "$EXIT_ROLLED_BACK") close_recovery "the database is settled" || rc=$EXIT_ROLLBACK_FAILED ;;
    "$EXIT_ROLLBACK_FAILED")
      report_recovery "The database is as it was before the migrations, but the code rollback failed. The app is not serving a half state of the database." "$dump" ;;
  esac
  return "$rc"
}

# The pause: open the recovery, stop, back up, migrate, switch, start, health check.
offline_window() {
  local prev=$1 prev_release=$2 dump="$DEPLOY_HOME/backups/$NAME/$RUN_ID.dump"

  section "migrations are pending: pausing $NAME"
  if ! open_recovery "$prev" "$prev_release"; then
    log "FAILED: the recovery could not be opened. Nothing was stopped; the database was not touched."
    rm -f -- "$DEPLOY_HOME/state/$NAME.recovery"
    abandon_release "$prev" "the pause could not begin" pause-failed
    return
  fi
  if ! stop_processes; then
    log "FAILED: could not stop every process. The database was not touched."
    offline_restore_and_rollback "$prev" "$prev_release" "$dump"
    return
  fi

  section "back up the database"
  if ! dump_database "$dump"; then
    log "FAILED: the backup failed. The database was not touched."
    rm -f "$dump"
    offline_restore_and_rollback "$prev" "$prev_release" "$dump"
    return
  fi
  if ! record_backup "$dump"; then
    log "FAILED: the backup could not be recorded. The database was not touched."
    offline_restore_and_rollback "$prev" "$prev_release" "$dump"
    return
  fi
  prune_dumps "$(basename "$dump")"

  # From here the database changes, so every failure restores the backup.
  section "prisma migrate deploy (in $OFFLINE_SCHEMA_DIR of the new release)"
  if prisma_tool migrate deploy && { section "switch to the new release"; switch_to "$NEW_RELEASE"; } &&
    mark_candidate_started && restart_processes; then
    section "health check"
    if check_health; then
      if ! close_recovery "the new version started on the migrated database"; then
        log "FAILED: $NAME is live and healthy on ${SHA:0:12}, but its recovery stays open (see above)."
        return "$EXIT_ROLLBACK_FAILED"
      fi
      release_succeeded "$prev" "$prev_release"
      return
    fi
    log "FAILED: the health check did not pass."
  else
    log "FAILED: the migrations, the switch or the start of the new version failed (see above)."
  fi
  offline_restore_and_rollback "$prev" "$prev_release" "$dump"
}

offline_release() {
  local prev=$1 prev_release=$2

  offline_preflight || { refuse "offline migrations cannot be run safely here (see the preflight above)"; return; }

  # No migrations yet; the database is not touched and the app is not stopped.
  build_candidate "$prev_release" || { abandon_release "$prev" "building the new release failed" build-failed; return; }

  if migrations_pending; then
    offline_window "$prev" "$prev_release"
    return
  fi

  log "no migration is pending: switching without a pause or a backup"
  switch_and_check "$prev" "$prev_release"
}

# job.sh --recover: finishes a release whose restore failed. The same sequence
# as a failure in the pause, from the state saved when the dump was taken.
job_recover() {
  local head open live
  section "RECOVER run $RUN_ID: restore the backup unless the database is settled, then put the previous code back"
  # Everything is checked before a process is stopped; any problem leaves the app as it is.
  open=$(cat "$DEPLOY_HOME/state/$NAME.recovery" 2>/dev/null)
  [ "$open" = "$RUN_ID" ] || { refuse "run $RUN_ID has no open recovery (open: ${open:-none}); it succeeded, was recovered already, or a newer release superseded it"; return; }
  load_recovery_state || { refuse "the recovery state of run $RUN_ID is missing or incomplete"; return; }
  [[ $REC_PREV =~ ^[0-9a-f]{40}$ ]] || { refuse "the recovery state of run $RUN_ID is not well formed"; return; }
  if database_settled; then
    log "the database needs no restore (nothing was migrated, or its restore was verified already): only the code goes back"
    REC_DUMP="(no restore needed)"
  else
    [[ $DB_FINGERPRINT =~ ^[0-9a-f]{64}$ ]] && [ "${#REC_DATABASE[@]}" -eq 4 ] ||
      { refuse "the recovery state of run $RUN_ID is not well formed"; return; }
  fi
  head=$(git -C "$REC_PREV_RELEASE" rev-parse HEAD 2>/dev/null) && [ "$head" = "$REC_PREV" ] ||
    { refuse "the previous release $REC_PREV_RELEASE is missing or not on ${REC_PREV:0:12}"; return; }
  live=$(current_release) || { refuse "$REMOTE_PATH is not a link to a release"; return; }
  if [ "$live" != "$NEW_RELEASE" ] && [ "$live" != "$REC_PREV_RELEASE" ]; then
    refuse "$REMOTE_PATH points at $live, not at run $RUN_ID's release or the one before it; a later deploy happened, so this backup is out of date"
    return
  fi
  if candidate_started && ! database_settled; then
    recover_started_candidate
    return
  fi
  if ! database_settled; then
    [ -f "$REC_DUMP" ] || { refuse "the backup $REC_DUMP does not exist"; return; }
    pg_restore -l "$REC_DUMP" >/dev/null || { refuse "pg_restore cannot read the backup $REC_DUMP"; return; }
    load_database_url || { refuse "DATABASE_URL could not be used (see above)"; return; }
    if [ "${REC_DATABASE[0]}" != "$DB_HOST" ] || [ "${REC_DATABASE[1]}" != "$DB_PORT" ] ||
      [ "${REC_DATABASE[2]}" != "$DB_NAME" ] || [ "${REC_DATABASE[3]}" != "$DB_USER" ]; then
      refuse "DATABASE_URL now names $DB_USER@$DB_HOST:$DB_PORT/$DB_NAME, not the database that was backed up (${REC_DATABASE[3]}@${REC_DATABASE[0]}:${REC_DATABASE[1]}/${REC_DATABASE[2]})"
      return
    fi
  fi
  offline_restore_and_rollback "$REC_PREV" "$REC_PREV_RELEASE" "$REC_DUMP"
}

# --recover after the new version started on the migrated database (the job died while it watched it):
# the backup is never restored, since the new version may have accepted writes. If the new version is
# live and healthy, the release is finished (exit 0). Otherwise only the code goes back: the previous
# version runs on the MIGRATED database, which its health check cannot vouch for (a page can answer
# while a write path fails on a renamed column). So the recovery stays open and the run ends in 30,
# leaving the decision to the operator.
recover_started_candidate() {
  local live
  log "the new version started on the migrated database; the backup is NOT restored (it would erase what was written since)"
  live=$(current_release) || { refuse "$REMOTE_PATH is not a link to a release"; return; }
  if [ "$live" = "$NEW_RELEASE" ]; then
    section "health check of the new version"
    if check_health; then
      close_recovery "the new version started on the migrated database" || return "$EXIT_ROLLBACK_FAILED"
      log "RECOVERED: $NAME is live and healthy on the new version; the release is finished."
      prune_releases "$NEW_RELEASE" "$REC_PREV_RELEASE"
      record_history recovered-deployed
      return "$EXIT_OK"
    fi
  fi
  section "the new version is not live and healthy: ONLY THE CODE goes back to ${REC_PREV:0:12}, on the migrated database"
  if switch_to "$REC_PREV_RELEASE" && restart_processes; then
    section "health check of the previous version on the migrated database (it cannot vouch for it)"
    if check_health; then log "the previous version answers its health check"; else log "the previous version does NOT answer its health check"; fi
  else
    log "the previous version could not be started (see above)"
  fi
  log "NOT RECOVERED: only the code went back. The database is MIGRATED, with everything the new version wrote;"
  log "    the previous version may fail on it where its health check does not look (a renamed or dropped column)."
  log "    The new release is kept: $NEW_RELEASE. The backup from before the migrations is $REC_DUMP;"
  log "    restoring it would erase what was written since the migrations. Decide one of:"
  log "    - keep the previous version on the migrated database (check its writes work), then close the recovery:"
  log "        rm $DEPLOY_HOME/state/$NAME.recovery"
  log "    - fix and deploy a new version (it refuses until the recovery is closed as above)"
  log "    - restore the backup by hand (pg_restore), accepting the loss, then close the recovery as above"
  record_history recover-code-only
  return "$EXIT_ROLLBACK_FAILED"
}

# Entry point of an offline app's job: the normal one, plus --recover.
offline_entry() {
  local rc
  case ${1:-} in
    --recover)
      mkdir -p "$DEPLOY_HOME/locks"
      flock -n -o -E "$EXIT_LOCKED" "$DEPLOY_HOME/locks/$NAME.lock" bash "$RUN_DIR/job.sh" --recover-locked
      rc=$?
      if [ "$rc" -eq "$EXIT_LOCKED" ]; then
        log "REFUSED: another deploy of $NAME is running; nothing was changed."
      fi
      printf '%s\n' "$rc" >"$RUN_DIR/recover-exit-code"
      exit "$rc" ;;
    --recover-locked)
      printf 'run:   %s (recover)\nby:    %s\nsince: %s\n' "$RUN_ID" "$DEPLOYED_BY" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        >"$DEPLOY_HOME/locks/$NAME.holder"
      job_recover
      exit $? ;;
    *) job_entry "$@" ;;
  esac
}
