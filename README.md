# deploy-workflows

`deploy`: ship an app's `origin/main` to the `sontiac` VPS from your Mac.

Since Nov 9, 2026 apps no longer deploy through GitHub Actions. Pushing does
not deploy anything. Run `deploy` from the app's repository instead.

## Install (once per Mac)

```bash
gh repo clone sontiac/deploy-workflows ~/Code/deploy-workflows
ln -s ~/Code/deploy-workflows/bin/deploy ~/.local/bin/deploy   # ~/.local/bin must be on PATH
```

Needs `git`, `jq`, `npm`, `ssh` (with a working `ssh sontiac`) and, for
static sites, `rsync`. Install `gitleaks` (`brew install gitleaks`) to get the
secret scan; without it `deploy` says the scan was skipped.

## Use

```bash
cd ~/Code/<app>
deploy --dry-run   # the plan: what ships, what is live now, every step. Changes nothing.
deploy             # do it
```

A node-app needs the [release layout](#releases) on the host; set it up once
per app with `deploy --setup-releases`.

`deploy` always ships the current `origin/main`, never your working tree or
branch. It refuses when local `main` has commits that are not pushed.

What happens:

1. **On the Mac:** `git fetch`, read `deploy.json` from the commit being
   deployed, print the plan, then run `npm audit --omit=dev` (blocking at
   `audit_fail_on`) and `gitleaks` over a clean export of that commit.
2. **On the VPS**, as a job detached from your terminal, holding the lock
   `~/.deploy/locks/<name>.lock` so two deploys of one app can never overlap:
   - **node-app:** check production is still on the commit the plan saw,
     then build the commit as a new [release](#releases) in its own
     directory (`npm ci` and the build per process, then `prisma migrate
     deploy` if configured) while the live version keeps serving, untouched. Then the
     switch: point `remote_path` at the new release (one rename), `pm2
     restart --update-env` every process, `pm2 save`. With `"migrations":
     "offline"` the order is different, see [Offline migrations](#offline-migrations).
   - **static-site:** the site is built on the Mac from the clean export and
     uploaded first; the job keeps a copy of the live files and publishes the
     new ones with `rsync --delete`.
3. **Health check:** `health_url` must answer 2xx/3xx (node-app: and every
   process must be `online` in pm2 and accepting connections on its port).
   6 tries, 5 seconds apart.
4. **Rollback** on any failure after production was touched: node-app points
   `remote_path` back at the previous release, which is still built, and
   restarts it; nothing is rebuilt (migrations are not reverted, unless the
   app uses offline migrations, which restore a database backup first). A
   failed build or migration never stops or restarts anything: the new
   release is removed and the live version is health-checked (exit 20 when
   healthy, 30 when not, since a migration may have changed the database
   under it). static-site
   restores the previous files.

Ctrl-C, a sleeping laptop or a dropped connection only detaches your
terminal; the job finishes on the VPS. Each run keeps its job script, log and
exit code in `~/.deploy/runs/<run-id>/` on the VPS (kept 30 days, or as long as an
open offline recovery names the run, since its `job.sh --recover` lives there;
nothing is deleted when `~/.deploy/state` cannot be listed or a recovery file read), and
`~/.deploy/history.tsv` lists every run and its outcome.

### Exit codes

| Code | Meaning |
|---|---|
| 0 | deployed and healthy |
| 1 | refused on the Mac (unpushed commits, bad config, failed security check, failed static build); nothing changed |
| 10 | refused on the VPS (production moved since the plan, fetch failed, ...); nothing changed |
| 11 | another deploy of this app is running; nothing changed |
| 20 | the deploy failed and production is on the previous version: after a failed build or migration the live version (never restarted) passed its health check; a failure after the switch was rolled back and the previous version is healthy (offline migrations: the database was restored too). `--setup-releases`: the setup failed, or an interrupted setup was undone, and the plain checkout serves as before |
| 30 | the deploy failed **and** the rollback failed; production may be down. With offline migrations also: the database restore failed and nothing was started on purpose (see "When the restore fails") |
| 40 | lost the connection (or Ctrl-C); the deploy keeps running on the VPS |
| 99 | the remote job ended unexpectedly; read its log |

## `deploy.json`

One file at the repository root, committed like code. `deploy` reads it from
the commit it deploys. Every key shown is required unless marked optional;
unknown keys are rejected.

### node-app (Next.js, NestJS, any process pm2 runs from a release of a git repository)

```json
{
  "name": "mythology",
  "type": "node-app",
  "host": "sontiac",
  "remote_path": "/home/kenneth/apps/mythology",
  "health_url": "https://mythology.sontiac.com/",
  "audit_fail_on": "critical",
  "shared": [".env"],
  "processes": [
    {
      "pm2_name": "mythology-frontend",
      "port": 3100,
      "working_dir": ".",
      "build_cmd": "npm run build",
      "prisma_schema_dir": "."
    },
    {
      "pm2_name": "mythology-backend",
      "port": 4100,
      "working_dir": "backend",
      "build_cmd": "npm run build"
    }
  ]
}
```

| Key | Meaning |
|---|---|
| `name` | Identifies the app for the lock, run ids and history. Lowercase, digits, dashes. |
| `host` | The ssh host (an alias from `~/.ssh/config`). |
| `remote_path` | The path pm2 runs the app from: a link to the live release (see [Releases](#releases)). No trailing slash. |
| `shared` | The paths, relative to the repo root, that live outside the releases and are linked into each one: the server's `.env` files and any directory the app writes data to. `[]` for none. The commit must not track them. |
| `health_url` | Public URL that must answer 2xx/3xx after the restart. |
| `audit_fail_on` | `never`, `low`, `moderate`, `high` or `critical`: the `npm audit` level that blocks a deploy. |
| `processes[].pm2_name` | The pm2 process to restart. |
| `processes[].port` | The port it listens on; checked during the health check. |
| `processes[].working_dir` | Where its `package.json` is, relative to the repo root. |
| `processes[].build_cmd` | Shell command run there after `npm ci`. |
| `processes[].prisma_schema_dir` | Optional. Where to run `npx prisma migrate deploy`; leave it out when there is no prisma. |
| `processes[].migrations` | Optional, `"online"` (default) or `"offline"`. `"offline"` needs `prisma_schema_dir`, with `<prisma_schema_dir>/.env` in `shared`, and releases with a short pause and a database backup; see [Offline migrations](#offline-migrations). |
| `processes[].carry` | Optional. Caches to keep across releases, relative to `working_dir`, e.g. `[".next/cache/images"]`; see [Carried caches](#carried-caches). |

### static-site (Vite or other pre-built files served by Caddy `file_server`)

```json
{
  "name": "genesis",
  "type": "static-site",
  "host": "sontiac",
  "remote_path": "/home/kenneth/apps/genesis/dist",
  "health_url": "https://genesis.sontiac.com/",
  "audit_fail_on": "critical",
  "working_dir": ".",
  "build_cmd": "npm run build",
  "dist_dir": "dist"
}
```

`remote_path` is the directory Caddy serves; `dist_dir` is the build output
relative to `working_dir`. The live commit is recorded on the VPS in
`~/.deploy/state/<name>.commit`.

## Releases

A node-app is never built where it runs. Each deploy builds the commit in a
new directory while the live version keeps serving from its own, untouched;
then one rename switches the app over and pm2 restarts it. Building in place
(the tool did until Dec 2026) replaced the files and `node_modules` of the
running server: mindstory.ai answered 500 on every page for minutes during a
build (`Failed to load static file for page: / ENOENT .../.next/server/pages/index.html`).

### Layout

For `"remote_path": "/home/kenneth/apps/mindstory"`:

```
apps/mindstory                   -> link to the live release
apps/mindstory-deploy/repo.git   bare repository; every release is a git worktree of it
apps/mindstory-deploy/releases/  <run id>/ per release: the live one, the one before it,
                                 and the one being built while a deploy runs
apps/mindstory-deploy/shared/    the "shared" paths (.env, data); each release links them
```

`git -C apps/mindstory rev-parse HEAD` still gives the live commit (a worktree
is a checkout). A release is built, and runs, at its own real path, so nothing
in it depends on the link.

### A deploy

1. **Preflight**, changing nothing: no offline release is waiting for its
   recovery (`~/.deploy/state/<name>.recovery`; this holds for every release,
   offline or not, so none can remove the release a recovery goes back to); no
   setup was interrupted (its marker exists); `remote_path` is a link to a
   release; every shared path exists in `shared/` and is still a link in the
   live release; pm2 restarts every process from `remote_path` (below); free
   space for one more release the size of the live one, plus 2 GiB.
2. `git worktree add` the commit as `releases/<run id>`, then per process
   `npm ci` and the build. **The build never sees the live state:** the
   candidate's shared links point into `<remote_path>-deploy/build-shared/`,
   which holds a read-only copy of each shared *file* (an `.env`) and, for
   each shared *directory*, an empty private one (a build may write under it;
   nothing reaches the app's data). After the build each link must
   still be the one the build got (a build that replaced it with a file or
   another link fails the release, which never starts); it is then pointed at
   `shared/`, and every shared path of the candidate is checked to be exactly
   its link to `shared/`. Then the [carried caches](#carried-caches), if any,
   are copied from the live release. Once every process
   built: `prisma migrate deploy` (online migrations), once per
   `prisma_schema_dir`, so the database only changes for a release that is
   ready. The live version keeps serving, untouched. A failure here removes the
   new release, then health-checks the live version: exit 20 when it is
   healthy, 30 when not (a failed migration may have changed the database
   under it).
3. **The switch:** a new link renamed over `remote_path` (atomic), `pm2
   restart --update-env` every process, `pm2 save`. The only interruption is
   the restart itself.
4. **Health check.** Healthy: the new release and the one before it are kept,
   older ones removed (only now: a failed release never costs the older
   fallback). Not healthy: `remote_path` points back at the previous
   release, which is still built, and it is restarted (nothing is rebuilt;
   online migrations are not reverted). Exit 20, or 30 if that is not healthy either.

The previous release stays on disk until a newer release is live and healthy. While a deploy
builds, three releases can exist. To go back to
it by hand: `ln -s <release> <remote_path>.tmp && mv -T <remote_path>.tmp
<remote_path> && pm2 restart <process>`.

### Carried caches

A release starts from a clean checkout, so whatever the app caches inside it
starts empty with every deploy. Next.js keeps its optimized images in
`.next/cache/images`: with an empty cache every image is optimized again on
its first view (1.2-1.3 s instead of 0.5 s). `"carry": [".next/cache/images"]`
on a process keeps such a cache: after the candidate's build succeeded (and its
shared links were checked), and before anything migrates or starts, each path
is **copied** (`cp -a --reflink=auto`) from the live release into the
candidate. A copy, never a move or a hard link, so the previous release keeps
its own and stays a clean rollback target. Per path:

1. The path must not be, or be reached through, a symbolic link in either
   release (nothing is read from outside the live release or written outside
   the candidate). A path the live release does not have is skipped.
2. Its size (`du`) is measured; it is carried only if the candidate's file
   system has more free space than that plus the preflight's 2 GiB margin.
3. It is copied next to its place in the candidate. Measuring and copying share
   a deadline of 120 seconds (`CARRY_TIMEOUT_SECONDS` in `node-app.sh`); a copy
   that runs past it is stopped and removed.
4. A copy that holds a symbolic link (or cannot be searched for one) is removed.
5. What the build left at the path is renamed aside whole, the copy renamed into
   place, then the build's version deleted. If the first rename fails the
   build's version stays as it was; if the second fails it is renamed back.

It is only a cache, so carrying never fails a release: each refusal or failure
above is a `WARNING` in the log, removes the staged copy, keeps the build's own
version, and the release goes on without the live cache. The setup
(`--setup-releases`) carries nothing; the first deploy after it does.
`deploy.json` is refused when a carry path is absolute, has `.`, `..` or empty
segments, is, holds or lies inside a shared path, or overlaps another carry
path (all compared from the repository root).

The live app may write to its cache while it is copied. A file removed during
the copy makes `cp` fail, so that cache is not carried this time; a file
written during the copy may be carried half written, and served as is until
its cache entry expires.

### pm2 must run each process from `remote_path`

pm2 records a process's directory when it is started and keeps it as a plain
string (pm2 6.0.14 `lib/Common.js`: `path.resolve(app.cwd)`, no symlink
resolution). With `--cwd /home/kenneth/apps/mindstory` every `pm2 restart`
enters the link again and so starts the live release, while a running process
keeps the release it started in (the kernel resolves the link when the process
enters the directory). Started without `--cwd`, pm2 records the real
directory, a release, and every later restart would run that release forever.
The preflight refuses a process whose recorded directory is not `remote_path`
or inside it, or whose script path is inside `<remote_path>-deploy`. To
create or re-create a process:

```bash
pm2 start npm --name mindstory --cwd /home/kenneth/apps/mindstory -- start   # plus the app's own options
pm2 save
```

(MindStory's process must also not inherit a sourced `.env`: start it with
`env -i HOME="$HOME" PATH="$PATH" PORT=3400 pm2 start ...` as its CLAUDE.md
says, adding `--cwd`.)

### Shared files

The server's settings stay where they were for the app: `apps/mindstory/.env`
is the link `releases/<live>/.env` -> `shared/.env`. Edit `shared/.env`
directly. Editing through the link works with editors that keep links, but
`sed -i`, `cp` over it and some editors replace the link with a plain file,
which the running app reads until the next deploy and the next release would
not: the preflight refuses then and prints the two commands that put it right.
A setting takes effect at the next restart, as before.

### Set up once per app: `deploy --setup-releases`

Moves a plain checkout to this layout, keeping the commit that is live (no new
code ships, so there are no security checks). Needs `shared` in `deploy.json`
on `origin/main`. `--dry-run` prints the plan. The shared paths are the app's
writable state, so the setup **moves** them by renaming (never a copy: a rename
that would cross file systems fails instead): at every moment each exists once,
in the checkout or in `shared/`. On the host, under the app's lock:

1. Checks, changing nothing: no offline recovery is open; `remote_path` is a
   plain checkout on the live commit with an origin (a link to anything but a
   release of this layout is refused); every shared path exists in it, is not
   a symbolic link nor reached through one, and holds no link that would lead
   elsewhere once moved (one resolving into the checkout or
   `<remote_path>-deploy` outside the shared path, or a relative one whose
   text leaves the shared path, even if it comes back through another link);
   pm2 runs every process from it, and no pm2 process runs from the checkout
   that `deploy.json` does not list.
2. **What stays behind.** Every path `git status` shows in the checkout
   (untracked, ignored, or a changed tracked file) that is not a shared path
   must be named with `--leave-behind <path>`: it stays in the old checkout
   and the release runs without it. That includes `node_modules` and build
   output: nothing is assumed rebuilt because of its name, since a directory
   the build makes (`public/uploads/`) may also hold what production wrote.
   Otherwise the setup refuses (exit 10, nothing changed), lists each path
   with its size and prints the command with every `--leave-behind`. Data the
   app needs or writes (a SQLite file, uploads) belongs in `shared` instead.
   If `git status` (or any listing) fails, the setup refuses.
3. Creates `<remote_path>-deploy/` (`repo.git`, bare, the checkout's origin).
   Checks that every rename will be one: the checkout, its shared paths,
   `<remote_path>-deploy` and `shared/` on one device, and no mount point at or
   below the checkout or `shared/`. `shared/` must hold none of the shared
   paths. Removes any release an earlier setup left (before measuring free
   space), checks the space, fetches the live commit and builds the release
   (worktree, `npm ci`, build, no migrations) while the checkout serves. **The
   build never sees the live state:** its shared links point into
   `<remote_path>-deploy/build-shared/`, which holds a read-only copy of each
   shared *file* (an `.env`) and, for each shared *directory*, an empty private
   one (a build may write under it; nothing reaches the app's data). A failure removes the release.
4. Writes the marker `<remote_path>-deploy/setup-switching/` (written whole,
   then renamed into place, and synced): this run's id, release, shared paths,
   processes and health URL. From here any failure, and any later
   `deploy --setup-releases`, undoes the setup with what the marker recorded,
   whatever `deploy.json` says by then.
5. The switch: `pm2 stop` every process, then check that every pm2 process
   running from `remote_path` or `<remote_path>-deploy` is stopped; checks 1,
   2 and 3 again (the app may have written new paths while stopping); each
   shared link of the candidate must still be the one the build got (a build
   that replaced it with a file or another link is refused here, before the
   candidate ever starts) and is pointed at `shared/`; rename each shared
   path into `shared/` and the checkout to
   `<remote_path>-deploy/pre-release-checkout`; link `remote_path` to the
   release; check that every link inside the shared paths still leads where
   it led in the checkout, and that every shared path of the candidate is
   exactly its link to `shared/`; record `started` in the marker; `pm2
   restart`; `pm2 save`. The interruption is a stop and a start.
6. Health check. Healthy: the marker is retired (renamed away, then deleted),
   exit 0, and the log prints the command to delete the old checkout. If the
   marker cannot be retired, the setup does not report success (exit 30): it
   says to keep the old checkout and to retire the marker by hand once the app
   is confirmed healthy.

**The undo** (a failure after step 4, or the next `deploy --setup-releases`
after an interruption) first checks the whole layout, read-only, so that an
undo that could not finish never stops an app that serves (exit 30, nothing
stopped or changed). Then it stops every recorded process and checks that every
pm2 process running from the app is stopped, or changes nothing (exit 30), and
checks the layout again before its first change: where the checkout is
(the old checkout must exist while `remote_path` is the link), where each
shared path is (a path in both places or in neither stops it), and, if the
candidate was started, that it did not replace a shared link with a file of
its own. Any state it cannot explain stops it with exit 30, the marker in
place, nothing changed. Otherwise it removes the link, renames the checkout
back and every shared path back into it, starts it, health-checks, retires
the marker and removes the release (exit 20; 30 when not healthy, or the
marker cannot be retired). Each step looks where things are, so an undo
interrupted at any point simply runs again, and nothing is ever overwritten.

**After an interruption** `deploy --setup-releases` looks for the marker
before anything else, without fetching origin or validating the config, at
every host and `remote_path` it knows of: the ones the clone recorded when it
last started a setup (`.git/deploy-setup-pending`, kept until a setup or undo
ends with 0 or 20), and the ones in the `deploy.json` of the `origin/main` the
clone already has, if it can be read. (The full plan of a setup looks there
too, with the fetched config.) When the marker exists it only undoes (exit 20,
or 30), with what the marker recorded, and under the lock of the app name the
marker records, whatever `deploy.json` says now (a marker written before markers
named their app takes the name the clone's record and `deploy.json` give for
that host and `remote_path`; when they disagree, or neither does, it stops); run it again to set up, with the
`deploy.json` of the time. Meanwhile every `deploy` refuses on the Mac and
names the run. Before step 4 a setup changes nothing that matters, so a run
that ends there is simply started over.

**On an app that is set up** `deploy --setup-releases` changes nothing, but it
still runs on the host under the lock: it refuses (exit 10) while an offline
recovery is open, naming its recover command, and checks health (exit 0
healthy, 30 not). The setup deletes no old checkout itself. pm2 keeps its recorded directory (the same path, now a
link), so existing processes need no change.

The shared paths of the node apps on `sontiac` (read from the host on Dec 1, 2026):

| App | `shared` |
|---|---|
| mindstory | `[".env"]` |
| mythology | `[".env"]` |
| sarasota-city-soccer | `[".env"]` |
| brain-dashboard | `["typescript-version/.env"]` |
| getsarge | `["server/.env", "data"]` (`data/` holds the SQLite signups database) |
| sontiac-landing | `[]` |

## Offline migrations

By default migrations run while the old version keeps serving (`online`). That
only works while the old code survives the new schema. When a release drops a
column, replaces an enum, or has a migration that assumes nothing is writing,
set `"migrations": "offline"` on the app's processes. The release then builds
first and pauses the app only for the migrations, with a database backup to go
back to:

```json
{ "pm2_name": "mindstory", "port": 3400, "working_dir": ".", "build_cmd": "npm run build",
  "prisma_schema_dir": ".", "migrations": "offline" }
```

One offline process makes the whole app offline: all its processes stop and
start together, as they already restart together. Every process that has a
`prisma_schema_dir` must then be offline and they must name the same one (one
database). `deploy --dry-run` prints the order below and, as always, changes
nothing.

### The order

1. **Preflight**, before anything changes (the Prisma schema is read from the new commit). Any failure is a refusal (exit 10,
   "Production was not changed") and the log says which check failed:
   - `pg_dump`, `pg_restore`, `psql` and `node` are installed;
   - `DATABASE_URL` can be read from `.env` in `prisma_schema_dir` and the
     database answers; `pg_dump` is not older than the server;
   - the only schema is `public`, no extension is installed (besides
     `plpgsql`), there are no large objects;
   - the connecting role owns the database and every object in `public` (the
     restore recreates them without a superuser);
   - no failed migration is recorded in `_prisma_migrations` (Prisma would
     refuse to migrate; fix it with `prisma migrate resolve` first);
   - the Prisma schema's datasource is `env("DATABASE_URL")` with no `directUrl`;
   - `~/.deploy/backups/<name>/` has at least three times the database size
     free, and a trial dump is written, listed with `pg_restore -l`, and deleted.
2. Build the new [release](#releases) **without migrating**. The live
   version keeps serving, untouched. A failure here removes the release; the
   database was never touched and the app was never stopped (exit 20).
3. `npx prisma migrate status` in `prisma_schema_dir` of the new release. Exit 0 means up to date:
   the switch, `pm2 restart` and the health check as for any release, no pause, no dump. Any other
   exit means pending (Prisma exits 1 for pending, for a recorded failed
   migration and for an unreachable database alike; the preflight already
   excluded the last two).
4. **The pause.** Open the recovery first (below; the database is recorded as
   untouched), so a job killed anywhere in the pause leaves one that `--recover`
   finishes. `pm2 stop` every process; take a schema fingerprint (a hash
   of `pg_dump --schema-only`, with its GRANT and REVOKE lines sorted, since the order of an
   object's privilege entries is not part of the schema and a restore can change it), the row count of every table and the position of
   every sequence; dump the
   database (`pg_dump -Fc`) to `~/.deploy/backups/<name>/<run id>.dump`, record
   the backup and only then mark the database as needing a restore; `prisma
   migrate deploy` (the new release's); point `remote_path` at the new
   release; `pm2 restart` every process (which starts a stopped one); health check. The log prints the dump's path and size. The newest five
   dumps by the host's file modification time are kept, never removing the current one.
5. **Any failure once the dump exists:** stop the processes, restore the dump
   in **one transaction** (`DROP OWNED BY CURRENT_USER`, which removes
   everything the failed release created, then the dump replayed; `COMMIT` is
   only sent when `pg_restore` read the whole dump, so an unreadable dump
   changes nothing), check that the schema fingerprint, every table's row
   count and every sequence position equal the recorded ones, record (synced) that
   the database is restored, and only then the usual rollback: point
   `remote_path` back at the previous release (still built) and restart it, health check. Exit 20 when it all works.

### When the restore fails (exit 30)

Nothing is started: the old code must not run on a database in an unknown
state. The log says what pm2 reports for each process at that moment, prints the
backup's path, and prints the one command that finishes the job:

```bash
ssh <host> 'bash ~/.deploy/runs/<run id>/job.sh --recover'
```

`--recover` takes the app's lock and runs the same sequence as a failure in the
pause, from the state saved in the run directory (dump path, previous
commit and release, schema fingerprint, row counts and sequence positions; no password):
stop the processes, restore the dump in one transaction, verify it, point
`remote_path` at the previous release, restart, health check. The file
`recovery/database-settled` decides whether it restores: present while nothing was
migrated (the job died before the backup was recorded) and from the moment a
restore was verified, before any process starts again. Then `--recover` only puts
the code back: a restore is never repeated once the previous version may have
written (a restore that worked followed by a failed code rollback, exit 30, keeps
what was written since). Likewise `recovery/candidate-started` is written, synced,
just before the new version starts on the migrated database: only the job that
watches that start restores after a failed health check (it stops every
process, checks that all are stopped, and removes the file, synced, before
restoring, so that if the restore fails `--recover` still finishes it). A later `--recover`
never restores then (the new version may have accepted writes): if the new
version is live and healthy it finishes the release (exit 0). Otherwise it puts
only the code back, on the migrated database, which the previous version's
health check cannot vouch for (a page may answer while a write fails on a
renamed column): it keeps the recovery open, keeps the new release, ends in 30
and prints your choices (keep the previous version and close the recovery, deploy
a fix, or restore the backup by hand accepting the loss). Same exit codes
(20 when it works, 30 when it does not). A failed restore changes nothing (the
transaction rolls back), so run it again after fixing what failed. Only an
unfinished release can be recovered. A recovery opened by an older version of this tool
(schema fingerprint taken without sorting the privilege lines) is finished with that version:
the fingerprint recorded then is compared by this version's method, and a database with
several roles holding privileges would not match. Each app has one open recovery
(`~/.deploy/state/<name>.recovery`, the run id): it opens when a run's pause
begins, before anything stops, and closes only when that run ends healthy on the new version, when a
restore ends healthy on the previous one (automatic or by `--recover`), or when
you delete the file by hand after settling the database yourself. If it cannot
be closed, the run does not report success (exit 30), even with the new version
healthy. While one is
open the preflight of every later release refuses (exit 10, nothing changed)
and names the run, its recover command and the file to delete. `--recover` refuses
(exit 10, nothing changed) unless it names that run, unless the saved state is
fine and, when a restore is needed, the dump and `pg_restore -l` are fine, the previous release is still there on its commit, and (for a restore) `.env` still names the database that
was backed up, and if `remote_path` points at another release than the failed run's or the one before it. `history.tsv`
records the failed run as `restore-failed`; the recovery's exit code lands in
`~/.deploy/runs/<run id>/recover-exit-code`.

### Limits

- PostgreSQL through Prisma, one database, one schema (`public`), no
  extensions, no large objects. Each is refused in the preflight, not
  half-supported. Static sites have no offline mode.
- The Prisma schema of the commit being deployed (found where Prisma looks:
  `prisma/schema.prisma`, `schema.prisma`, `prisma/schema/`, or the path in
  `package.json`'s `prisma.schema`; exactly one) must declare one datasource
  with `url = env("DATABASE_URL")` and no `directUrl`, and there must be no
  `prisma.config` or `.config/prisma` file. `migrate status` and `migrate
  deploy` are given that same file with `--schema`. Why: Prisma migrates through `directUrl` when there is
  one, and through whatever variable `url` names. The backup is built from
  `DATABASE_URL`, so any other setup could back up one database and migrate
  another. The preflight refuses it.
- The datasource must use `env("DATABASE_URL")`, with `DATABASE_URL` written
  out in `.env` in `prisma_schema_dir` (a shared path, so the live release and the new one read the same file): no `$` (variable expansion), no
  `schema` other than `public`. Besides `schema` and Prisma's own parameters
  (`connection_limit`, `pool_timeout`, `connect_timeout`, `socket_timeout`,
  `pgbouncer`, `statement_cache_size`, `max_connection_lifetime`,
  `max_idle_connection_lifetime`) only `sslmode` is accepted. The job passes
  Prisma exactly the URL the backup uses, so both always target one database.
- The password reaches `pg_dump`, `pg_restore` and `psql` through their
  environment only, never an argument or the log. Prisma itself passes the
  database URL to its engine on a command line (every deploy, online ones too;
  seen with Prisma 6.19), so other users of the host can see it in `ps` while
  Prisma runs. That is Prisma's behaviour; this tool cannot change it.
- The new version takes traffic as soon as it starts. If it then fails its
  health check, anything users wrote in those seconds is lost when the
  backup is restored.
- If the host reboots during the pause, pm2 may start the new code against a
  database in any state. Stop it (`pm2 stop`) and run the recover command.
- There is no maintenance page: while the app is stopped, requests fail. The
  pause lasts the dump, the migrations and the start (seconds for a small
  database; the dump of a large one takes longer).
- A release that changes the owner, privileges or comment of schema `public`
  itself is not undone by the restore; the verification notices and the run
  ends in exit 30.
- The app is stopped from the dump until the new version starts, so it writes
  nothing before then. From the start on, the new version takes traffic, and
  anything it or anything else (a script, an admin tool) writes until a failed
  release is restored is lost by the restore.
- The role the app connects as must not hold grants on other databases or
  tablespaces: `DROP OWNED` would revoke them and no dump of this database can
  put them back. The preflight refuses.
- `pm2 restart` of a stopped process starts it (checked against pm2 7), so the
  start after the pause is the same call as the normal restart.

## Layout

- `bin/deploy`: the command (bash, also runs on macOS's bash 3.2).
- `lib/validate-config.jq`: the `deploy.json` checks.
- `lib/remote/`: the job that runs on the VPS; `common.sh` plus one file per type. `node-app.sh` holds the release layout and `--setup-releases`; `node-app-offline.sh` is appended after it only for apps with an offline process.
- `test/unit.sh`: unit tests of remote job functions that need no host (online migrations once per directory, the checkout inventory failing closed, the validation of `carry`, run retention failing closed, a setup that cannot retire its marker). Run it as a user other than root. Needs bash 4.4+ (Homebrew bash on macOS).
- `test/e2e.sh`: end-to-end test against a Docker container standing in for the VPS (the setup, its undo and its interruptions, the old version answering during a whole build, the switch, failed build, failed health check and rollback without a rebuild, carried caches, retention, refusals, lock, static site, and the offline-migrations scenarios against a real PostgreSQL 16 and Prisma). Run it after changing the tool; it never touches the real VPS. `E2E_SCENARIOS=legacy|offline` runs one half. The header of the file says what it does and does not cover.

The reusable GitHub Actions workflows this repository used to hold
(`node-app.yml`, `static-site.yml`) were removed on Nov 9, 2026; they are in
the git history.
