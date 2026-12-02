#!/usr/bin/env bash
# End-to-end test of bin/deploy against a Docker container standing in for
# the VPS. Nothing touches the real VPS.
#
# A fake `ssh` on PATH routes every ssh call (the deploy's own and git's)
# into the container; pm2 is a stub that runs `node server.js`; git, npm,
# flock, setsid, GNU tail, rsync, PostgreSQL 16 (pg_dump, pg_restore, psql)
# and prisma are real.
#
# Covers, for a node-app (releases, see README.md "Releases"):
#   - a plain checkout is refused until `deploy --setup-releases`; its dry run
#     changes nothing; a remote_path that links outside the layout is refused;
#     the setup refuses a shared path that is a symbolic link or holds one that
#     would lead elsewhere once moved (also one that comes back through a link
#     in the checkout), another pm2 process running from the checkout, a git
#     status that fails, and every path outside git that is not shared until
#     it is confirmed with --leave-behind, whatever its name (an ignored
#     directory the build makes too, holding production's data, is listed);
#     a path the app writes while stopping undoes the setup; an unhealthy
#     setup is undone, moving back what the release wrote
#   - interruptions (the job killed by the pm2 test double): before the first
#     stop (the marker exists already), at the start after the move and the
#     switch, and after an undo restarted the checkout (newer writes kept);
#     deploys refuse meanwhile; the next setup only undoes, with the shared
#     paths and processes the interrupted run recorded, not today's deploy.json;
#     an undo that cannot stop a process changes nothing (exit 30)
#   - the setup: an abandoned release removed before the space check, the live
#     commit kept, data/ moved (same inode) with every write, the confirmed
#     paths left in pre-release-checkout; a second setup does nothing
#   - an ordinary deploy's build is isolated the same way (a hostile build: the
#     live state untouched; a replaced link: refused before the start, exit 20)
#   - the candidate's build reads a copy of .env and nothing of data/: what a
#     build writes there is never live, and a build that replaces a shared link
#     is refused at the switch before the candidate starts
#   - an undo checks the whole state before it stops anything (old checkout
#     gone: no stop, nothing changes); after an interruption it neither fetches
#     origin nor reads today's deploy.json: the marker is found from what the
#     clone recorded (deploy.json broken, renamed, moved in the test) and the
#     lock is taken under the name in the marker, or, for a marker without one
#     (an older version's), the name the clone recorded
#   - --setup-releases on a set-up app checks on the host: healthy (0), down
#     (30), an open offline recovery (10)
#   - renames never copy across file systems; a mount inside a shared path or
#     shared/ is refused (with mountinfo's escapes decoded)
#   - run directories older than 30 days are deleted, except one an open
#     offline recovery of any app names
#   - a good deploy: the old version answers, unchanged and without an error,
#     during the whole build (a probe polls it every 0.1 s); then one restart
#     switches to the new release
#   - a failed build: never stopped or restarted, the failed release removed, the
#     older fallback kept, the live version health-checked (30 when unhealthy)
#   - a failed health check: back on the previous release, nothing rebuilt
#   - retention: the live release and the one before it
#   - an open offline recovery blocks an online release
#   - refusals: a shared link replaced by a plain file, a pm2 process recorded
#     with a release's own directory, a shared path the commit tracks, a held
#     lock, unpushed commits, an invalid deploy.json
#   - an OFFLINE_SCHEMA_DIR in the remote environment does not turn an online
#     app offline
#   - carry: the plan names it; a live release without the cache deploys; the cache is copied (the
#     previous release keeps its own); a symbolic link on either side is not followed and a failed
#     copy is a warning, the release deploys and is healthy without the cache; on the host: a copy
#     holding a link, too little free space, the deadline and both failed renames each leave the
#     build's copy whole and no staged copy
#   - a static site's deploy and rollback
#
# Covers, for an app with "migrations": "offline" (a tiny real prisma app on a
# real PostgreSQL 16, the database owned by a role that is not a superuser
# and cannot create databases, like production's):
#   - the dry run prints the offline plan and changes nothing
#   - nothing pending: no stop, no dump, a restart
#   - pending migrations succeed: the app was stopped while they ran, the
#     dump exists (modes 700/600), the new schema is live and healthy
#   - the second of two pending migrations fails: the database is restored
#     exactly (schema fingerprint, every table's contents, _prisma_migrations),
#     the previous code is healthy, exit 20
#   - the migrations succeed (one drops a column that holds data) but the new
#     version fails its health check: the column and its data come back, exit 20
#   - the build fails: the app was never stopped, the database is untouched, exit 20
#   - every failed release goes back to the previous release without rebuilding it
#   - the same app with online migrations: a failed build runs no migration; a
#     failed migration restarts nothing and checks the live version; an open
#     recovery blocks it although its deploy.json is no longer offline
#   - preflight refusals, each exit 10 with nothing changed: an extra schema,
#     a missing pg_dump, an object another role owns, a failed migration
#     already recorded, a DATABASE_URL parameter the tools cannot honour, a
#     schema other than public in it, a grant on a shared object, a large object
#   - the password appears neither in the run logs and job scripts nor in the
#     process list during the three pauses, and never reaches the app's environment
#   - retention keeps the newest five dumps
#   - the restore fails (the dump is damaged after it was taken): exit 30, nothing
#     is started, the true process state and `job.sh --recover` are printed,
#     nothing is half restored; recovering with the dump still damaged ends in
#     30 with nothing changed; with the good dump back it ends in 20 and the
#     database is exact
#   - once a restore is verified it is recorded before anything starts, and
#     --recover then only puts the code back: a write made after the restore
#     survives; a job killed in the pause leaves an open recovery (deploys and
#     --setup-releases refuse) that --recover finishes without a restore; a job
#     killed after the new version started: --recover never restores, and
#     finishes the healthy release keeping its writes (exit 0), and with an
#     unhealthy one puts only the code back, keeps the recovery open and the
#     migrated database with its writes (exit 30); a recovery that
#     cannot be closed after a healthy release fails the deploy (exit 30)
#   - recovery is only possible for an unfinished release: refused after a release
#     that succeeded and after a recovery that succeeded (a later write survives),
#     refused for another database in .env, a missing or unreadable dump (the app
#     is left as it was); when the restore works but the code rollback fails, the
#     log has the state and the recover command
#   - an open recovery blocks the next release (exit 10) until it is recovered
#   - retention picks by the host's modification time and never removes the current dump
#   - the Prisma schema of the new commit must use env("DATABASE_URL") and no directUrl
#   - an OFFLINE_SCHEMA_DIR in the remote environment does not turn an online app offline
#   - sequence positions are restored too
#   - deploy.json validation of "migrations"
#
# Not covered: a real pm2 (its stop/restart-from-stopped behaviour was checked
# by hand against pm2 7, and how it records a process's directory was read in
# pm2 6.0.14's lib/Common.js; the stub copies both), a non-root deploy user, a
# database on another host, TLS (sslmode), a database larger than a few
# kilobytes (free-space and timing limits are read, not exercised), macOS.
#
# Needs docker and network access (image pull, apt, npm, prisma engines,
# npm audit). Run: test/e2e.sh
# E2E_SCENARIOS=legacy|offline runs only that half while developing.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DEPLOY="$ROOT/bin/deploy"
CONTAINER="deploy-e2e-$$"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/deploy-e2e.XXXXXX")
FAILURES=0
SCENARIOS=${E2E_SCENARIOS:-all}

cleanup() {
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

on_box() { docker exec -i -w /root "$CONTAINER" bash -c "$1"; }

pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAILURES=$((FAILURES + 1)); }

# expect_deploy <description> <expected exit code> [deploy args...]; run in the app repo
expect_deploy() {
  local description=$1 expected=$2 rc=0
  shift 2
  # DEPLOY_VIA=/bin/bash runs the command under macOS's bash 3.2.
  "${DEPLOY_VIA:-$DEPLOY}" ${DEPLOY_VIA:+"$DEPLOY"} "$@" >"$WORK/last.log" 2>&1 || rc=$?
  cat "$WORK/last.log" >>"$WORK/all.log"
  if [ "$rc" -eq "$expected" ]; then pass "$description (exit $rc)"; else
    fail "$description: expected exit $expected, got $rc"
    sed 's/^/      /' "$WORK/last.log"
  fi
}

expect_equal() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected '$3', got '$2'"; fi
}

# expect_log <description> <fixed text>: the last deploy's output contains the text
expect_log() {
  if grep -qF -- "$2" "$WORK/last.log"; then pass "$1"; else
    fail "$1: the output does not contain '$2'"
    sed 's/^/      /' "$WORK/last.log"
  fi
}

expect_no_log() {
  if grep -qF -- "$2" "$WORK/last.log"; then fail "$1: the output contains '$2'"; else pass "$1"; fi
}

commit_and_push() { git add -A && git commit -qm "$1" && git push -q origin main; }

# ------------------------------------------------------------- the fake VPS

mkdir -p "$WORK/bin"
cat >"$WORK/bin/ssh" <<EOF
#!/usr/bin/env bash
# Test double for ssh: run the remote command in the container, from the home directory.
while [ \$# -gt 0 ]; do
  case \$1 in
    -o | -e | -i | -p | -l) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
shift # the host
exec docker exec -i -w /root \${E2E_DOCKER_ARGS:-} $CONTAINER bash -c "\$*"
EOF
chmod +x "$WORK/bin/ssh"
export PATH="$WORK/bin:$PATH"

docker run -d --init --name "$CONTAINER" node:22-bookworm sleep infinity >/dev/null
on_box 'apt-get update -qq >/dev/null && apt-get install -y -qq rsync >/dev/null'
on_box 'cat >/usr/local/bin/pm2 && chmod +x /usr/local/bin/pm2' <<'EOF'
#!/usr/bin/env bash
# Test double for pm2: one `node server.js` per name. Like pm2 (lib/Common.js of 6.0.14; pm2 7
# checked by hand): `start` records --cwd as given (a path through a symlink stays that path) or
# else the real directory it is run from, and `restart` starts the process again from the
# recorded directory; restart also starts a stopped process; stop keeps the entry with status
# "stopped"; both fail for an unknown name. Every call is logged to calls.log.
# Test hooks: kill-on "<command> <n>" kills the deploy job (as a host restart would) at the n-th
# call of <command> from now, before that call does anything; fail-stop makes every stop fail.
state=/tmp/fake-pm2
mkdir -p "$state"
printf '%s %s\n' "$(date +%s.%N)" "$*" >>"$state/calls.log"
# run-on "<command> <n>" runs the script run-on.sh at the n-th call of <command> from now, then goes on.
if [ -f "$state/run-on" ]; then
  read -r run_command run_count <"$state/run-on"
  if [ "$run_command" = "$1" ]; then
    if [ "$run_count" -le 1 ]; then rm -f "$state/run-on"; bash "$state/run-on.sh"
    else echo "$run_command $((run_count - 1))" >"$state/run-on"; fi
  fi
fi
if [ -f "$state/kill-on" ]; then
  read -r kill_command kill_count <"$state/kill-on"
  if [ "$kill_command" = "$1" ]; then
    if [ "$kill_count" -le 1 ]; then
      rm -f "$state/kill-on"
      pkill -KILL -f '[.]deploy/runs/.*/job[.]sh'
      exit 137
    fi
    echo "$kill_command $((kill_count - 1))" >"$state/kill-on"
  fi
fi

alive() {
  local pid stat
  [ -f "$state/$1.pid" ] || return 1
  pid=$(cat "$state/$1.pid")
  stat=$(ps -o stat= -p "$pid" 2>/dev/null) || return 1
  [ -n "$stat" ] && [ "${stat:0:1}" != Z ]
}
terminate() {
  alive "$1" || return 0
  kill "$(cat "$state/$1.pid")"
  while alive "$1"; do sleep 0.1; done
}
launch() {
  (cd "$(cat "$state/$1.cwd")" && { setsid nohup node server.js >"$state/$1.log" 2>&1 </dev/null & echo $! >"$state/$1.pid"; })
}
known() { [ -f "$state/$1.cwd" ] || { echo "[PM2][ERROR] Process or Namespace $1 not found" >&2; exit 1; }; }

case $1 in
  start) # pm2 start --name <name> [--cwd <dir>]; the script is always server.js
    shift
    name="" cwd=""
    while [ $# -gt 0 ]; do
      case $1 in --name) name=$2; shift 2 ;; --cwd) cwd=$2; shift 2 ;; *) shift ;; esac
    done
    [ -n "$cwd" ] || cwd=$(pwd -P)
    terminate "$name"
    printf '%s\n' "$cwd" >"$state/$name.cwd"
    launch "$name" ;;
  restart)
    known "$2"
    terminate "$2"
    launch "$2" ;;
  stop)
    known "$2"
    [ ! -e "$state/fail-stop" ] || { echo "fake pm2: stop fails on purpose" >&2; exit 1; }
    terminate "$2" ;;
  save) ;;
  jlist)
    printf '['; sep=''
    for f in "$state"/*.cwd; do
      [ -e "$f" ] || continue
      name=$(basename "$f" .cwd)
      cwd=$(cat "$f")
      if alive "$name"; then s=online; else s=stopped; fi
      printf '%s{"name":"%s","pm2_env":{"status":"%s","pm_cwd":"%s","pm_exec_path":"%s/server.js"}}' "$sep" "$name" "$s" "$cwd" "$cwd"; sep=,
    done
    printf ']\n' ;;
  *) echo "fake pm2: unsupported: $*" >&2; exit 1 ;;
esac
EOF
# A probe of an app during a deploy: every 0.1 s, "<time> <body> <HTTP status>" into /tmp/probe.log.
on_box 'cat >/usr/local/bin/probe && chmod +x /usr/local/bin/probe' <<'EOF'
#!/usr/bin/env bash
: >/tmp/probe.log
rm -f /tmp/probe.stop /tmp/probe.done
while [ ! -e /tmp/probe.stop ]; do
  printf '%s %s\n' "$(date +%s.%N)" "$(curl -s -m 2 -w ' %{http_code}' "$1")" >>/tmp/probe.log
  sleep 0.1
done
touch /tmp/probe.done
EOF
# Serves /srv/site; answers 500 when index.html says BROKEN.
on_box 'cat >/srv/static-server.js' <<'EOF'
const http = require("http"), fs = require("fs");
http.createServer((req, res) => {
  let body;
  try { body = fs.readFileSync("/srv/site/index.html", "utf8"); } catch { res.writeHead(404); return res.end(); }
  res.writeHead(body.includes("BROKEN") ? 500 : 200); res.end(body);
}).listen(4124, "127.0.0.1");
EOF
on_box 'git config --global init.defaultBranch main && git config --global safe.directory "*" &&
  git init -q --bare /srv/origin/app.git && git init -q --bare /srv/origin/site.git && git init -q --bare /srv/origin/offapp.git &&
  mkdir -p /srv/site && echo "site v0" >/srv/site/index.html &&
  (setsid nohup node /srv/static-server.js >/dev/null 2>&1 </dev/null &)'

live() { on_box 'git -C /srv/app rev-parse HEAD'; }
releases() { on_box 'ls /srv/app-deploy/releases | wc -l' | tr -d ' '; }
http_code() { on_box "curl -s -o /dev/null -w '%{http_code}' $1"; }
reset_pm2_calls() { on_box ': >/tmp/fake-pm2/calls.log'; }
pm2_call_count() { on_box "awk '\$2 == \"$1\"' /tmp/fake-pm2/calls.log | wc -l" | tr -d ' '; }
# The time of the last pm2 call of a kind, by the box's clock.
last_pm2_call() { on_box "awk '\$2 == \"$1\" { t = \$1 } END { print t }' /tmp/fake-pm2/calls.log"; }
start_probe() { docker exec -d -w /root "$CONTAINER" probe "$1"; sleep 0.5; }
stop_probe() { on_box 'touch /tmp/probe.stop; for _ in $(seq 50); do [ -e /tmp/probe.done ] && exit 0; sleep 0.1; done; exit 1'; }

# ------------------------------------------------------------- node-app and static-site

legacy_scenarios() {
  mkdir -p "$WORK/app" && cd "$WORK/app"
  git init -q -b main && git remote add origin box:/srv/origin/app.git
  cat >package.json <<'EOF'
{ "name": "e2e-app", "version": "1.0.0", "private": true, "scripts": { "build": "node build.js" } }
EOF
  npm install --package-lock-only --silent
  # The build removes its output first, then takes three seconds: built in place, the running
  # version would answer 500 meanwhile, then the new version's text before its own restart.
  cat >build.js <<'EOF'
const fs = require("fs");
fs.rmSync("built.txt", { force: true });
if (fs.existsSync("fail-build")) { console.error("build fails on purpose"); process.exit(1); }
// an ignored directory the build makes, which production also fills with data of its own
fs.mkdirSync("uploads", { recursive: true });
fs.writeFileSync("uploads/placeholder", "");
// test double: a build that tries to change the shared state, when the .env it reads asks for it
const env = fs.existsSync(".env") ? fs.readFileSync(".env", "utf8") : "";
if (env.includes("HOSTILE_BUILD")) {
  // .env is a read-only copy: as root (this test) the write lands in the copy, as any other user it fails
  try { fs.appendFileSync(".env", "WRITTEN_BY_BUILD=1\n"); } catch {}
  // data/ is an empty private directory: a build may write under it, and nothing reaches the app's data
  fs.appendFileSync("data/notes.txt", "written by the build\n");
  fs.writeFileSync("build-wrote-data", fs.readFileSync("data/notes.txt", "utf8"));
  if (env.includes("HOSTILE_BUILD_REPLACES")) { fs.writeFileSync(".env.tmp", env); fs.renameSync(".env.tmp", ".env"); }
}
Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 3000);
fs.writeFileSync("built.txt", fs.readFileSync("status.txt", "utf8").trim());
EOF
  # Answers "<version> <SECRET from .env>" with the status its build recorded; logs every start in data/.
  cat >server.js <<'EOF'
const http = require("http"), fs = require("fs");
const env = fs.readFileSync(".env", "utf8");
const secret = (env.match(/^SECRET=(.*)$/m) || [])[1];
// test double: a release (not the plain checkout) writes to the shared data, then fails to start, while .env asks for it
if (env.includes("FAIL_IN_RELEASE") && process.cwd().includes("/releases/")) {
  fs.appendFileSync("data/notes.txt", "written by the failed release\n");
  process.exit(1);
}
// test double: writes a new file while it is being stopped, when asked to
process.on("SIGTERM", () => {
  if (fs.existsSync("write-on-stop")) fs.writeFileSync("late.log", "written while stopping\n");
  process.exit(0);
});
fs.appendFileSync("data/starts.log", fs.readFileSync("version.txt", "utf8").trim() + "\n");
http.createServer((req, res) => {
  let code = 500, body = "";
  try {
    code = Number(fs.readFileSync("built.txt", "utf8"));
    body = fs.readFileSync("version.txt", "utf8").trim() + " " + secret;
  } catch {}
  res.writeHead(code);
  res.end(body);
}).listen(4123, "127.0.0.1");
EOF
  echo 200 >status.txt
  echo A >version.txt
  printf 'built.txt\nnode_modules\n.env\ndata\nuploads\n' >.gitignore
  cat >deploy.json <<'EOF'
{
  "name": "e2e-app",
  "type": "node-app",
  "host": "box",
  "remote_path": "/srv/app",
  "health_url": "http://127.0.0.1:4123/",
  "audit_fail_on": "critical",
  "shared": [".env", "data"],
  "processes": [
    { "pm2_name": "e2e-web", "port": 4123, "working_dir": ".", "build_cmd": "npm run build && echo \"it's built\"" }
  ]
}
EOF
  commit_and_push "A: initial"
  local A
  A=$(git rev-parse HEAD)
  # The layout from before releases: a plain checkout built in place, pm2 started inside it.
  on_box 'git clone -q file:///srv/origin/app.git /srv/app && cd /srv/app && echo SECRET=s1 >.env && mkdir data &&
    npm ci --silent && npm run build --silent && pm2 start --name e2e-web'
  body() { on_box "curl -s http://127.0.0.1:4123/"; }
  starts() { on_box 'wc -l </srv/app/data/starts.log' | tr -d ' '; }

  expect_deploy "plain checkout: dry run" 0 --dry-run
  expect_log "plain checkout: the plan says the layout is not set up" "NOT SET UP"
  echo B >version.txt && commit_and_push "B: good"
  local B
  B=$(git rev-parse HEAD)
  expect_deploy "plain checkout: deploy refuses until the setup" 1
  expect_log "plain checkout: says how to set up" "deploy --setup-releases"
  expect_equal "plain checkout: live commit unchanged" "$(live)" "$A"

  # ----- deploy --setup-releases
  expect_deploy "setup: dry run" 0 --setup-releases --dry-run
  expect_log "setup: the dry run prints the setup plan" "Plan: set up releases for e2e-app"
  expect_equal "setup: the dry run changes nothing" "$(on_box 'test -L /srv/app || test -e /srv/app-deploy || echo plain')" plain

  # remote_path a link to an ordinary checkout elsewhere: neither set up nor plain.
  on_box 'mv /srv/app /srv/app-real && ln -s /srv/app-real /srv/app'
  expect_deploy "setup: remote_path linking to a checkout outside the layout refuses" 1 --setup-releases
  expect_log "...and says why" "neither a plain checkout nor a link to a release in /srv/app-deploy/releases"
  expect_deploy "deploy: remote_path linking to a checkout outside the layout refuses" 1
  expect_log "...and says why" "is not a link to a release in /srv/app-deploy/releases"
  on_box 'rm /srv/app && mv /srv/app-real /srv/app'

  # A shared path must not be a symbolic link, nor hold one that would lead elsewhere once moved.
  on_box 'cd /srv/app && mv .env env.real && ln -s env.real .env'
  expect_deploy "setup: a shared path that is a symbolic link refuses" 10 --setup-releases
  expect_log "...and names it" "/srv/app/.env is a symbolic link"
  on_box 'cd /srv/app && rm .env && mv env.real .env'
  on_box 'ln -s ../version.txt /srv/app/data/version-link'
  expect_deploy "setup: a link leading out of a shared directory refuses" 10 --setup-releases
  expect_log "...and names it" "/srv/app/data/version-link -> ../version.txt leaves the shared path data"
  on_box 'rm /srv/app/data/version-link'
  # data/asset resolves inside data/ only through alias -> data in the checkout; in shared/ there is no alias.
  on_box 'cd /srv/app && ln -s data alias && echo x >data/file && ln -s ../alias/file data/asset'
  expect_deploy "setup: a relative link that comes back into the shared directory through the checkout refuses" 10 --setup-releases
  expect_log "...and names it" "/srv/app/data/asset -> ../alias/file leaves the shared path data"
  on_box 'cd /srv/app && rm alias data/file data/asset'
  expect_equal "setup refusals: still the plain checkout" "$(on_box 'test -d /srv/app && ! test -L /srv/app && echo plain')" plain

  # Every pm2 process that runs from the app must be one the setup stops.
  on_box 'echo /srv/app/worker >/tmp/fake-pm2/e2e-stray.cwd'
  expect_deploy "setup: another pm2 process running from the checkout refuses" 10 --setup-releases
  expect_log "...and names it" "pm2 runs 'e2e-stray' from /srv/app"
  on_box 'rm /tmp/fake-pm2/e2e-stray.cwd'

  # An inventory that fails is not an empty one.
  on_box 'cp /srv/app/.git/index /tmp/index.good && echo broken >/srv/app/.git/index'
  expect_deploy "setup: git status failing in the checkout refuses" 10 --setup-releases
  expect_log "...and says so" "git status failed in /srv/app"
  on_box 'cp /tmp/index.good /srv/app/.git/index'

  # Everything outside git that is not shared must be confirmed, whatever its name: the build makes
  # uploads/ too, but production also wrote a customer's file there.
  on_box 'echo "notes of the owner" >/srv/app/notes.md && echo customer-photo >/srv/app/uploads/customer.jpg'
  reset_pm2_calls
  expect_deploy "setup: unconfirmed paths outside git refuse" 10 --setup-releases
  expect_log "...and lists notes.md" "    notes.md"
  expect_log "...and uploads, although the build makes a directory of that name too" "    uploads"
  expect_log "...and the build output, which is not assumed disposable" "    built.txt"
  expect_log "...and the dependencies" "    node_modules"
  expect_no_log "...but not the shared paths" "    data"
  expect_log "...and prints the command that confirms them" "deploy --setup-releases --leave-behind"
  expect_equal "...decided before anything was built or stopped" \
    "$(pm2_call_count stop)$(pm2_call_count restart)/$(on_box 'ls /srv/app-deploy/releases 2>/dev/null | wc -l' | tr -d ' ')" "00/0"
  local LB=(--leave-behind notes.md --leave-behind uploads --leave-behind built.txt --leave-behind node_modules)

  # Checked again once stopped: a path the app writes while stopping is caught, and the setup undone.
  on_box 'touch /srv/app/write-on-stop'
  expect_deploy "setup: a path written while stopping: undone" 20 --setup-releases "${LB[@]}" --leave-behind write-on-stop
  expect_log "...and lists it" "    late.log"
  expect_equal "...the plain checkout serves again, with its shared paths" \
    "$(on_box 'test -d /srv/app && ! test -L /srv/app && test -f /srv/app/.env && test -d /srv/app/data && echo plain')/$(body)" "plain/A s1"
  on_box 'rm /srv/app/write-on-stop /srv/app/late.log'

  # A setup whose release does not come up healthy is undone, keeping what the release wrote meanwhile.
  on_box 'echo FAIL_IN_RELEASE=1 >>/srv/app/.env'
  expect_deploy "setup with an unhealthy release: undone" 20 --setup-releases "${LB[@]}"
  expect_log "setup undone: says so" "UNDONE: e2e-app runs from the plain checkout"
  expect_equal "setup undone: /srv/app is the plain checkout again" "$(on_box 'test -d /srv/app && ! test -L /srv/app && git -C /srv/app rev-parse HEAD')" "$A"
  expect_equal "setup undone: no release, no old checkout aside, no marker" \
    "$(on_box 'ls /srv/app-deploy/releases | wc -l; test -e /srv/app-deploy/pre-release-checkout && echo aside; test -e /srv/app-deploy/setup-switching && echo marker' | tr -d ' ' | paste -sd' ' -)" 0
  expect_equal "setup undone: shared/ holds nothing; everything moved back" "$(on_box 'ls -A /srv/app-deploy/shared | wc -l' | tr -d ' ')" 0
  expect_equal "setup undone: what the release wrote after the switch is in the checkout" \
    "$(on_box 'grep -c "written by the failed release" /srv/app/data/notes.txt')" 1
  expect_equal "setup undone: the app answers" "$(body)" "A s1"

  # The same, but the job dies after the undo restarted the checkout (at its pm2 save), before it
  # deleted the marker. The app then writes to the checkout; the next undo must keep that.
  on_box 'echo "save 2" >/tmp/fake-pm2/kill-on'
  expect_deploy "setup, unhealthy, interrupted after its undo restarted the checkout" 99 --setup-releases "${LB[@]}"
  expect_equal "...the marker stays, the checkout serves" "$(on_box 'test -d /srv/app-deploy/setup-switching && echo marker')/$(body)" "marker/A s1"
  on_box 'echo "written after the undo restarted" >>/srv/app/data/notes.txt && sed -i "/FAIL_IN_RELEASE/d" /srv/app/.env'
  expect_deploy "interrupted setup: a deploy refuses on the Mac" 1
  expect_log "...and says how to undo it" "was interrupted. Undo it with: deploy --setup-releases"
  expect_deploy "interrupted setup: the setup's dry run" 0 --setup-releases --dry-run
  expect_log "...says it only undoes" "This run only undoes it."
  expect_deploy "interrupted setup: the next setup only undoes it" 20 --setup-releases "${LB[@]}"
  expect_log "...and says to run it again" "Run deploy --setup-releases again to set up."
  expect_equal "...every write is in the checkout (both failed releases', and the one after the undo)" \
    "$(on_box 'grep -c "written by the failed release" /srv/app/data/notes.txt; grep -c "written after the undo restarted" /srv/app/data/notes.txt' | paste -sd' ' -)" "2 1"
  expect_equal "...plain checkout, no marker, no release" \
    "$(on_box 'test -L /srv/app && echo link; test -e /srv/app-deploy/setup-switching && echo marker; ls /srv/app-deploy/releases | wc -l' | tr -d ' ' | paste -sd' ' -)/$(body)" "0/A s1"

  # Interrupted after the marker, before anything stopped: the next setup's undo restarts nothing it needs to fix.
  on_box 'echo "stop 1" >/tmp/fake-pm2/kill-on'
  expect_deploy "setup interrupted at its first stop" 99 --setup-releases "${LB[@]}"
  expect_equal "...the marker was written before the outage began" "$(on_box 'grep -c e2e-app /srv/app-deploy/setup-switching/run')" 1
  expect_equal "...the app still serves from the checkout" "$(body)" "A s1"
  expect_equal "...this clone recorded where it ran" "$(cat .git/deploy-setup-pending | paste -sd' ' -)" "box /srv/app e2e-app"
  # deploy.json on origin/main is not even JSON now: the undo is found from what this clone recorded.
  echo '{ broken' >deploy.json && commit_and_push "B1: deploy.json broken"
  # ...and the marker is one an older version wrote, without the app's name: the record supplies it.
  on_box 'rm /srv/app-deploy/setup-switching/name'
  expect_deploy "...the next setup undoes it, with deploy.json broken" 20 --setup-releases "${LB[@]}"
  expect_log "...found from the record, locked under the recorded name" "holding the lock ~/.deploy/locks/e2e-app.lock"
  expect_log "...the host says the marker named no app" "names no app (written by an older version); using 'e2e-app'"
  expect_equal "...the record is gone once undone" "$(test -e .git/deploy-setup-pending && echo record || echo none)" none
  git revert --no-edit HEAD >/dev/null && git push -q origin main
  expect_equal "...plain checkout serving, no marker, no release" \
    "$(on_box 'test -L /srv/app && echo link; test -e /srv/app-deploy/setup-switching && echo marker; ls /srv/app-deploy/releases | wc -l' | tr -d ' ' | paste -sd' ' -)/$(body)" "0/A s1"

  # Interrupted after the move and the switch, at the start: the app is down, its state in shared/.
  on_box 'echo "written before the setup" >>/srv/app/data/notes.txt'
  on_box 'echo "restart 1" >/tmp/fake-pm2/kill-on'
  expect_deploy "setup interrupted at its start" 99 --setup-releases "${LB[@]}"
  expect_equal "...the checkout is aside, the link in place, data/ moved (no copy left behind)" \
    "$(on_box 'test -L /srv/app && test -d /srv/app-deploy/pre-release-checkout && test -d /srv/app-deploy/shared/data && ! test -e /srv/app-deploy/pre-release-checkout/data && echo moved')" moved
  on_box 'echo "written to shared/ after the switch" >>/srv/app-deploy/shared/data/notes.txt'
  # An undo that cannot establish that every process stopped changes nothing.
  on_box 'touch /tmp/fake-pm2/fail-stop'
  expect_deploy "undo when a process cannot be stopped: changes nothing" 30 --setup-releases "${LB[@]}"
  expect_log "...says so" "UNDO STOPPED before changing anything"
  expect_equal "...link, data and marker as they were" \
    "$(on_box 'test -L /srv/app && test -d /srv/app-deploy/shared/data && test -d /srv/app-deploy/setup-switching && test -d /srv/app-deploy/pre-release-checkout && echo unchanged')" unchanged
  on_box 'rm /tmp/fake-pm2/fail-stop'
  # The whole state is checked before the first change: with the checkout gone, the link stays.
  on_box 'mv /srv/app-deploy/pre-release-checkout /root/checkout.away'
  reset_pm2_calls
  expect_deploy "undo with the old checkout gone: changes nothing" 30 --setup-releases
  expect_log "...says so" "the checkout /srv/app-deploy/pre-release-checkout is missing"
  expect_log "...before stopping anything" "UNDO NOT STARTED"
  expect_equal "...no stop was even tried" "$(pm2_call_count stop)" 0
  expect_equal "...the link and the data stay" "$(on_box 'test -L /srv/app && test -d /srv/app-deploy/shared/data && echo unchanged')" unchanged
  on_box 'mv /root/checkout.away /srv/app-deploy/pre-release-checkout'
  # The undo uses what the interrupted run recorded, never today's origin or deploy.json: here origin
  # cannot be reached, and deploy.json on origin/main is invalid, names the app differently, puts it at
  # another remote_path, no longer shares data/ but shares uploads/. Undone with today's, data/ would
  # stay in shared/ and uploads/ would be emptied; locked under today's name, it could race a deploy.
  jq '.shared = [".env", "uploads"] | .bogus = true | .name = "e2e-renamed" | .remote_path = "/srv/elsewhere"' deploy.json >deploy.tmp &&
    mv deploy.tmp deploy.json && commit_and_push "B2: invalid, renamed, moved, other shared paths"
  on_box 'mv /srv/origin/app.git /srv/origin/app.git.away'
  expect_deploy "undo with origin unreachable and deploy.json changed: uses what the interrupted run recorded" 20 --setup-releases
  expect_log "...without reading today's deploy.json" "not today's deploy.json"
  expect_log "...under the marker's app name" "holding the lock ~/.deploy/locks/e2e-app.lock"
  expect_log "...says so on the host" "using the configuration run"
  on_box 'mv /srv/origin/app.git.away /srv/origin/app.git'
  expect_equal "...data/ is back in the checkout with every write" \
    "$(on_box 'grep -c -e "written before the setup" -e "written to shared/ after the switch" /srv/app/data/notes.txt')" 2
  expect_equal "...uploads/ untouched" "$(on_box 'cat /srv/app/uploads/customer.jpg')" customer-photo
  expect_equal "...shared/ holds nothing" "$(on_box 'ls -A /srv/app-deploy/shared | wc -l' | tr -d ' ')" 0
  git revert --no-edit HEAD >/dev/null && git push -q origin main
  B=$(git rev-parse HEAD) # the same tree as B

  # The candidate's build never sees the live state: it reads a copy of .env and nothing of data/. A build
  # that replaces its shared link is caught at the switch, before the candidate ever starts.
  on_box 'echo HOSTILE_BUILD_REPLACES=1 >>/srv/app/.env'
  reset_pm2_calls
  expect_deploy "setup whose build replaces a shared link: undone, the candidate never started" 20 --setup-releases "${LB[@]}"
  expect_log "...says so" "the build replaced /srv/app-deploy/releases/"
  expect_equal "...one start, the checkout's (the undo)" "$(pm2_call_count restart)" 1
  expect_equal "...the live .env and data untouched by the build" \
    "$(on_box 'grep -c WRITTEN_BY_BUILD /srv/app/.env; grep -c "written by the build" /srv/app/data/notes.txt' | paste -sd' ' -)" "0 0"
  on_box 'sed -i "/HOSTILE_BUILD/d" /srv/app/.env && echo HOSTILE_BUILD=1 >>/srv/app/.env'

  # ----- the setup, start to end. A release an earlier setup left half built is removed before the space check.
  on_box 'mkdir -p /srv/app-deploy/releases/abandoned-build && echo partial >/srv/app-deploy/releases/abandoned-build/file'
  local data_inode
  data_inode=$(on_box 'stat -c %i /srv/app/data')
  reset_pm2_calls
  expect_deploy "setup" 0 --setup-releases "${LB[@]}"
  expect_equal "setup: the abandoned release was removed before the free space was measured" \
    "$(awk '/removed the old release abandoned-build/ { r = NR } /MiB free/ { f = NR } END { print (r && f && r < f) ? "yes" : "no" }' "$WORK/last.log")" yes
  expect_equal "setup: /srv/app links to a release" "$(on_box 'readlink /srv/app | sed "s|/releases/.*|/releases/|"')" /srv/app-deploy/releases/
  expect_equal "setup: the marker is gone" "$(on_box 'test -e /srv/app-deploy/setup-switching && echo marker || echo none')" none
  expect_equal "setup: the live commit is kept" "$(live)" "$A"
  expect_equal "setup: the app answers from the release, with the shared .env" "$(body)" "A s1"
  expect_equal "setup: .env is a link to shared/" "$(on_box 'readlink "$(readlink /srv/app)/.env"')" /srv/app-deploy/shared/.env
  expect_equal "setup: data/ was moved to shared/, not copied (the same inode)" "$(on_box 'stat -c %i /srv/app-deploy/shared/data')" "$data_inode"
  expect_equal "setup: every write of the interrupted setups is in shared/" \
    "$(on_box 'grep -c -e "written by the failed release" -e "written after the undo restarted" -e "written before the setup" -e "written to shared/ after the switch" /srv/app-deploy/shared/data/notes.txt')" 5
  expect_equal "setup: the old checkout is kept aside" "$(on_box 'git -C /srv/app-deploy/pre-release-checkout rev-parse HEAD')" "$A"
  expect_equal "setup: the confirmed paths stay there" \
    "$(on_box 'cat /srv/app-deploy/pre-release-checkout/notes.md /srv/app-deploy/pre-release-checkout/uploads/customer.jpg' | paste -sd' ' -)" "notes of the owner customer-photo"
  expect_log "setup: names what was left behind" "Left behind in /srv/app-deploy/pre-release-checkout, as confirmed: notes.md uploads built.txt node_modules"
  expect_log "setup: says how to delete the old checkout" "rm -rf /srv/app-deploy/pre-release-checkout"
  expect_equal "setup: one stop, one start" "$(pm2_call_count stop)/$(pm2_call_count restart)" "1/1"
  expect_equal "setup: pm2 still records the path of the link" "$(on_box 'cat /tmp/fake-pm2/e2e-web.cwd')" /srv/app
  expect_equal "setup: what the build wrote to its copies is not in shared/; the copies are gone" \
    "$(on_box 'grep -c WRITTEN_BY_BUILD /srv/app-deploy/shared/.env; grep -c "written by the build" /srv/app-deploy/shared/data/notes.txt; test -e /srv/app-deploy/build-shared && echo copies' | paste -sd' ' -)" "0 0"
  on_box 'sed -i "/HOSTILE_BUILD/d" /srv/app-deploy/shared/.env'
  expect_deploy "setup a second time: checks, changes nothing" 0 --setup-releases
  expect_log "setup a second time: says so" "set up already"
  expect_log "...checked on the host, under the lock" "ALREADY SET UP and healthy"
  on_box 'pm2 stop e2e-web'
  expect_deploy "setup on a set-up app that is down: says so" 30 --setup-releases
  expect_log "...says so" "SET UP, BUT NOT HEALTHY"
  on_box 'cd /srv/app && pm2 restart e2e-web'
  local starts_after_setup
  starts_after_setup=$(starts)

  # ----- the setup's renames, on the host: never a copy across file systems; no mount inside a moved tree
  docker cp "$ROOT/lib" "$CONTAINER:/tmp/deploy-lib" >/dev/null
  lib_box() { # runs $1 with the remote job's functions loaded, for an app at /srv/libtest/app sharing data/
    on_box "DEPLOY_HOME=/tmp/lib-home RUN_ID=t RUN_DIR=/tmp/lib-home/runs/t NAME=t SHA=0 EXPECTED_PREV=0 HEALTH_URL=x
      REMOTE_PATH=/srv/libtest/app DEPLOYED_BY=t MODE=deploy LEAVE_BEHIND=() SHARED_PATHS=(data) PROC_NAMES=() PROC_PORTS=()
      PROC_DIRS=() PROC_BUILDS=() PROC_PRISMA=() OFFLINE_SCHEMA_DIR=
      source /tmp/deploy-lib/remote/common.sh; source /tmp/deploy-lib/remote/node-app.sh; $1"
  }
  on_box 'mkdir -p /srv/libtest/app/data /srv/libtest/app-deploy/shared && echo keep >/root/rename-source'
  expect_equal "rename: refuses across file systems (/dev/shm) instead of copying" \
    "$({ lib_box 'rename_path /root/rename-source /dev/shm/rename-target >/dev/null 2>&1 && echo renamed || echo refused'; on_box 'cat /root/rename-source; test -e /dev/shm/rename-target && echo copied'; } | paste -sd' ' -)" "refused keep"
  expect_equal "rename check: passes for one file system without mounts inside" "$(lib_box 'check_renames >/dev/null && echo ok')" ok
  on_box 'cp /proc/self/mountinfo /tmp/mounts-data && echo "999 1 0:99 / /srv/libtest/app/data rw - tmpfs tmpfs rw" >>/tmp/mounts-data &&
    cp /proc/self/mountinfo /tmp/mounts-shared && echo "999 1 0:99 / /srv/libtest/app-deploy/shared/my\\040disk rw - tmpfs tmpfs rw" >>/tmp/mounts-shared'
  expect_equal "rename check: refuses a mount inside a shared path" \
    "$(lib_box 'MOUNTINFO=/tmp/mounts-data; check_renames | grep -c "/srv/libtest/app/data is a mount point inside /srv/libtest/app"')" 1
  expect_equal "rename check: refuses a mount inside shared/ (an escaped name decoded)" \
    "$(lib_box 'MOUNTINFO=/tmp/mounts-shared; check_renames | grep -c "shared/my disk is a mount point inside /srv/libtest/app-deploy/shared"')" 1

  # ----- carry_caches on the host: limits, and a replace that never deletes the build's copy halfway.
  # The live release L holds cache/images/a, the candidate N what its build left (cache/images/b). $1 runs
  # first, with the fake commands of /tmp/carry-bin (when made) first on PATH; prints the log, then N's cache.
  carry_box() {
    on_box 'rm -rf /srv/libtest/L /srv/libtest/N && mkdir -p /srv/libtest/L/cache/images /srv/libtest/N/cache/images &&
      echo live >/srv/libtest/L/cache/images/a && echo build >/srv/libtest/N/cache/images/b'
    lib_box "NEW_RELEASE=/srv/libtest/N CARRY_PATHS=(cache/images); $1; PATH=/tmp/carry-bin:\$PATH carry_caches /srv/libtest/L;
      echo \"N: \$(ls -A /srv/libtest/N/cache | paste -sd, -) / \$(ls -A /srv/libtest/N/cache/images 2>/dev/null | paste -sd, -)\""
    on_box 'rm -rf /tmp/carry-bin'
  }
  fake() { printf '#!/bin/bash\n%s\n' "$2" | on_box "mkdir -p /tmp/carry-bin && cat >/tmp/carry-bin/$1 && chmod +x /tmp/carry-bin/$1"; }
  expect_equal "carry: replaces the build's copy whole, nothing left aside" "$(carry_box : | tail -n 1)" "N: images / a"
  expect_equal "carry: a copy holding a symbolic link is dropped, the build's copy kept" \
    "$(carry_box 'ln -s /etc /srv/libtest/L/cache/images/etc' | grep -c -e "holds a symbolic link" -e "^N: images / b$")" 2
  fake df 'echo "Filesystem 1024-blocks Used Available Capacity Mounted"; echo "x 100 99 1 99% /"'
  expect_equal "carry: not without room for the copy plus the margin; the build's copy kept" \
    "$(carry_box : | grep -c -e "WARNING: not carrying cache/images: 0 MiB free" -e "^N: images / b$")" 2
  fake cp 'exec sleep 5'
  expect_equal "carry: a copy past the deadline is stopped and dropped, the build's copy kept" \
    "$(carry_box CARRY_TIMEOUT_SECONDS=1 | grep -c -e "within 1s" -e "^N: images / b$")" 2
  # mv -T -- <from> <to>: $3 is what moves, $4 where to.
  fake mv 'case $4 in */.carry-old-*) exit 1 ;; esac; exec /bin/mv "$@"'
  expect_equal "carry: the build's copy cannot be moved aside: kept, the staged copy dropped" \
    "$(carry_box : | grep -c -e "could not move the build" -e "^N: images / b$")" 2
  fake mv 'case $3 in */.carry-t) exit 1 ;; esac; exec /bin/mv "$@"'
  expect_equal "carry: the live copy cannot be put in place: the build's copy is moved back" \
    "$(carry_box : | grep -c -e "could not put the live copy" -e "^N: images / b$")" 2

  # ----- a good deploy: the old version answers, untouched, until the one restart
  expect_deploy "dry run" 0 --dry-run
  expect_log "dry run: names the live release" "/srv/app -> /srv/app-deploy/releases/"
  reset_pm2_calls
  start_probe http://127.0.0.1:4123/
  expect_deploy "good deploy" 0
  stop_probe
  local restart_ts before_restart old_answers
  restart_ts=$(last_pm2_call restart)
  before_restart=$(on_box "awk -v r=$restart_ts '\$1 < r' /tmp/probe.log | wc -l" | tr -d ' ')
  old_answers=$(on_box "awk -v r=$restart_ts '\$1 < r && \$2 == \"A\" && \$3 == \"s1\" && \$4 == \"200\"' /tmp/probe.log | wc -l" | tr -d ' ')
  expect_equal "good deploy: live commit" "$(live)" "$B"
  expect_equal "good deploy: the new version answers" "$(body)" "B s1"
  expect_equal "good deploy: one restart, no stop" "$(pm2_call_count restart)/$(pm2_call_count stop)" "1/0"
  expect_equal "good deploy: until the restart, every answer was the old version's, 200 ($before_restart polls)" "$old_answers" "$before_restart"
  expect_equal "good deploy: the probe polled through the whole build (30 polls or more)" "$([ "$before_restart" -ge 30 ] && echo yes || echo "no: $before_restart")" yes
  expect_equal "good deploy: after the restart the probe sees the new version" "$(on_box 'tail -n 1 /tmp/probe.log | cut -d" " -f2-')" "B s1 200"
  expect_equal "good deploy: two releases (the live one and the one before it)" "$(releases)" 2
  expect_equal "good deploy: the shared data carried over (one more start)" "$(starts)" "$((starts_after_setup + 1))"

  # An OFFLINE_SCHEMA_DIR in the remote user's environment must not turn the offline path on for an app that did not opt in.
  E2E_DOCKER_ARGS='-e OFFLINE_SCHEMA_DIR=.' expect_deploy "online app with OFFLINE_SCHEMA_DIR exported on the host" 0
  expect_no_log "online app with OFFLINE_SCHEMA_DIR exported: no offline preflight ran" "preflight: can the database"
  expect_equal "redeploy: still two releases" "$(releases)" 2
  local B_RELEASE
  B_RELEASE=$(on_box 'readlink /srv/app')

  touch fail-build && echo C >version.txt && commit_and_push "C: build fails"
  reset_pm2_calls
  expect_deploy "failed build" 20
  expect_equal "failed build: never stopped or restarted" "$(pm2_call_count stop)$(pm2_call_count restart)" "00"
  expect_equal "failed build: the same release is live" "$(on_box 'readlink /srv/app')" "$B_RELEASE"
  expect_equal "failed build: app answers" "$(body)" "B s1"
  expect_equal "failed build: the failed release is removed; the live one and the one before it are kept" "$(releases)" 2
  expect_log "failed build: the live version was health-checked before reporting it healthy" "health check of the live version"
  expect_equal "failed build: history says build-failed" "$(on_box 'tail -n 1 ~/.deploy/history.tsv | cut -f4')" build-failed
  # The live version is checked, not assumed: unhealthy (here made so by hand), the failed build ends in 30.
  on_box 'echo 500 >"$(readlink /srv/app)/built.txt"'
  expect_deploy "failed build while the live version is unhealthy" 30
  expect_log "...says so" "THE LIVE VERSION IS NOT HEALTHY"
  on_box 'echo 200 >"$(readlink /srv/app)/built.txt"'

  git rm -q fail-build && echo 500 >status.txt && echo D >version.txt && commit_and_push "D: serves 500"
  expect_deploy "failed health check rolls back" 20
  expect_equal "failed health check: back on the previous release" "$(on_box 'readlink /srv/app')" "$B_RELEASE"
  expect_equal "failed health check: live commit is B again" "$(live)" "$B"
  expect_equal "failed health check: app answers" "$(body)" "B s1"
  expect_equal "failed health check: nothing was rebuilt (one npm ci, the new release's)" "$(grep -c 'npm ci (in' "$WORK/last.log")" 1
  expect_equal "failed health check: the failed release is removed, the older fallback kept" "$(releases)" 2

  echo 200 >status.txt && echo E >version.txt && commit_and_push "E: fixed"

  # ----- refusals before anything changes
  # An offline release waiting for its recovery blocks every release, even one whose deploy.json is not offline.
  on_box 'mkdir -p ~/.deploy/state && echo some-run >~/.deploy/state/e2e-app.recovery'
  reset_pm2_calls
  expect_deploy "an open recovery blocks an online release" 10
  expect_log "...and names the recover command" "some-run/job.sh --recover"
  expect_equal "...and nothing restarted or removed" "$(pm2_call_count restart)/$(releases)" "0/2"
  on_box 'rm ~/.deploy/state/e2e-app.recovery'
  on_box 'cp --remove-destination /srv/app-deploy/shared/.env /srv/app/.env'
  reset_pm2_calls
  expect_deploy "a shared link replaced by a plain file refuses" 10
  expect_log "...and says what happened" "is no longer the link to /srv/app-deploy/shared/.env"
  expect_equal "...and restarts nothing" "$(pm2_call_count restart)" 0
  on_box 'ln -sfn /srv/app-deploy/shared/.env "$(readlink /srv/app)/.env"'
  on_box 'readlink /srv/app >/tmp/fake-pm2/e2e-web.cwd'
  expect_deploy "a pm2 process recorded with a release's own directory refuses" 10
  expect_log "...and says how to start it again" "--cwd /srv/app/."
  on_box 'echo /srv/app >/tmp/fake-pm2/e2e-web.cwd'
  jq '.shared += ["status.txt"]' deploy.json >deploy.tmp && mv deploy.tmp deploy.json && commit_and_push "E2: shares a tracked file"
  expect_deploy "a shared path the commit tracks refuses on the Mac" 1 --dry-run
  expect_log "...and says why" 'lists "status.txt" as shared, but commit'
  git revert --no-edit HEAD >/dev/null && git push -q origin main
  expect_equal "refusals: the live release is unchanged" "$(on_box 'readlink /srv/app')" "$B_RELEASE"

  # ----- retention: the live release and the one before it
  local E E_RELEASE
  E=$(git rev-parse HEAD)
  # Old run directories go, except one that an open offline recovery (of any app) needs.
  on_box 'mkdir -p ~/.deploy/runs/old-recovering ~/.deploy/runs/old-done && touch -d 2020-01-01 ~/.deploy/runs/old-recovering ~/.deploy/runs/old-done &&
    echo old-recovering >~/.deploy/state/other-app.recovery'
  expect_deploy "deploy E" 0
  expect_equal "run retention: an old run an open recovery names is kept, another old one deleted" \
    "$(on_box 'ls -d ~/.deploy/runs/old-*' | xargs -n1 basename | paste -sd' ' -)" old-recovering
  on_box 'rm -rf ~/.deploy/state/other-app.recovery ~/.deploy/runs/old-recovering'
  E_RELEASE=$(on_box 'readlink /srv/app')
  echo F >version.txt && commit_and_push "F"
  expect_deploy "deploy F" 0
  expect_equal "retention: two releases" "$(releases)" 2
  expect_equal "retention: the one before is E's" "$(on_box "test -d $E_RELEASE && git -C $E_RELEASE rev-parse HEAD")" "$E"
  expect_equal "retention: git lists only those two worktrees" "$(on_box 'git -C /srv/app-deploy/repo.git worktree list | grep -vc "(bare)"' | tr -d ' ')" 2
  expect_equal "retention: the app answers F" "$(body)" "F s1"
  local F
  F=$(git rev-parse HEAD)

  # An ordinary deploy's build reads a copy of .env and nothing of data/ either; a build that replaces a
  # shared link is refused before the candidate ever starts.
  on_box 'echo HOSTILE_BUILD_REPLACES=1 >>/srv/app-deploy/shared/.env'
  reset_pm2_calls
  expect_deploy "deploy whose build replaces a shared link: refused before the start" 20
  expect_log "...says so" "the build replaced /srv/app-deploy/releases/"
  expect_equal "...nothing stopped or restarted, the same release live" "$(pm2_call_count stop)$(pm2_call_count restart)/$(live)" "00/$F"
  on_box 'sed -i "/HOSTILE_BUILD/d" /srv/app-deploy/shared/.env && echo HOSTILE_BUILD=1 >>/srv/app-deploy/shared/.env'
  expect_deploy "deploy whose build writes to the shared paths: deployed, the live state untouched" 0
  expect_equal "...the build's write under data/ worked, in its own empty data/" "$(on_box 'cat "$(readlink /srv/app)/build-wrote-data"')" "written by the build"
  expect_equal "...what the build wrote is not in shared/, the copies are gone, the release links to shared/" \
    "$(on_box 'grep -c WRITTEN_BY_BUILD /srv/app-deploy/shared/.env; grep -c "written by the build" /srv/app-deploy/shared/data/notes.txt; test -e /srv/app-deploy/build-shared && echo copies; readlink "$(readlink /srv/app)/.env"' | paste -sd' ' -)" "0 0 /srv/app-deploy/shared/.env"
  on_box 'sed -i "/HOSTILE_BUILD/d" /srv/app-deploy/shared/.env'

  # ----- carry: a cache copied from the live release into the new one after its build
  jq '.processes[0].carry = ["cache/images"]' deploy.json >deploy.tmp && mv deploy.tmp deploy.json
  echo cache >>.gitignore
  # test double: a build that puts something of its own where the carried cache goes, when .env asks for it
  cat >>build.js <<'EOF2'
if (env.includes("CARRY_ESCAPE")) fs.symlinkSync("/tmp/build-target", "cache");
if (env.includes("CARRY_BLOCKED")) fs.writeFileSync("cache", "a file where the cache's directory goes\n");
EOF2
  commit_and_push "H: carries cache/images"
  expect_deploy "carry: dry run" 0 --dry-run
  expect_log "...the plan names it" "Carried      cache/images"
  expect_deploy "carry: the live release has no cache yet: deployed" 0
  expect_log "...says there is nothing to carry" "the live release has no cache/images; nothing to carry"
  on_box 'mkdir -p "$(readlink /srv/app)/cache/images/k1" && echo img >"$(readlink /srv/app)/cache/images/k1/a.webp"'
  local carried_from
  carried_from=$(on_box 'readlink /srv/app')
  expect_deploy "carry: deploy with a cache in the live release" 0
  expect_log "...says so" "carried cache/images from the live release"
  expect_equal "...the new release has the cache" "$(on_box 'cat "$(readlink /srv/app)/cache/images/k1/a.webp"')" img
  expect_equal "...copied: the previous release keeps its own (another inode)" \
    "$(on_box "cat $carried_from/cache/images/k1/a.webp; test \$(stat -c %i $carried_from/cache/images/k1/a.webp) != \$(stat -c %i \"\$(readlink /srv/app)/cache/images/k1/a.webp\") && echo copy" | paste -sd' ' -)" "img copy"
  # Never through a symbolic link: not out of the live release, not into somewhere the build pointed at.
  on_box 'live=$(readlink /srv/app) && mkdir -p /tmp/outside-cache && echo outside >/tmp/outside-cache/x &&
    rm -rf "$live/cache/images" && ln -s /tmp/outside-cache "$live/cache/images"'
  expect_deploy "carry: the live cache is a symbolic link: deployed without it" 0
  expect_log "...warns" "WARNING: not carrying cache/images"
  expect_equal "...nothing followed the link" "$(on_box 'test -e "$(readlink /srv/app)/cache/images" && echo carried || echo none')" none
  on_box 'mkdir -p "$(readlink /srv/app)/cache/images" && echo img2 >"$(readlink /srv/app)/cache/images/b.webp" &&
    mkdir -p /tmp/build-target && echo CARRY_ESCAPE=1 >>/srv/app-deploy/shared/.env'
  expect_deploy "carry: the build made the cache's directory a symbolic link: deployed without it" 0
  expect_log "...warns" "WARNING: not carrying cache/images"
  expect_equal "...nothing was written where the link leads" "$(on_box 'ls -A /tmp/build-target | wc -l' | tr -d ' ')" 0
  # The live release is now the one whose build made cache a link: a real cache directory in its place.
  on_box 'sed -i "/CARRY_ESCAPE/d" /srv/app-deploy/shared/.env && rm -rf /tmp/build-target && rm "$(readlink /srv/app)/cache" &&
    mkdir -p "$(readlink /srv/app)/cache/images" && echo img3 >"$(readlink /srv/app)/cache/images/c.webp" &&
    echo CARRY_BLOCKED=1 >>/srv/app-deploy/shared/.env'
  expect_deploy "carry: the copy fails: a warning, deployed and healthy without it" 0
  expect_log "...warns" "WARNING: could not prepare /srv/app-deploy/releases/"
  expect_equal "...the app answers, and no temporary copy is left" "$(body) $(on_box 'ls -A "$(readlink /srv/app)" | grep -c "^\.carry-"')" "F s1 0"
  on_box 'sed -i "/CARRY_BLOCKED/d" /srv/app-deploy/shared/.env'
  F=$(git rev-parse HEAD)

  echo G >version.txt && commit_and_push "G"
  docker exec -d -w /root "$CONTAINER" bash -c 'mkdir -p ~/.deploy/locks && flock ~/.deploy/locks/e2e-app.lock sleep 15'
  sleep 1
  expect_deploy "held lock refuses" 11
  expect_equal "held lock: live commit unchanged" "$(live)" "$F"
  sleep 15

  echo "// local" >>server.js && git commit -qam "local only"
  expect_deploy "unpushed main refuses" 1 --dry-run
  git reset -q --hard origin/main

  jq '.processes[0].port = "x" | .has_prisma = true' deploy.json >deploy.tmp && mv deploy.tmp deploy.json
  commit_and_push "F: invalid config"
  expect_deploy "invalid deploy.json refuses" 1 --dry-run

  # ----- static-site

  mkdir -p "$WORK/site" && cd "$WORK/site"
  git init -q -b main && git remote add origin box:/srv/origin/site.git
  cat >package.json <<'EOF'
{ "name": "e2e-site", "version": "1.0.0", "private": true, "scripts": { "build": "node build.js" } }
EOF
  npm install --package-lock-only --silent
  cat >build.js <<'EOF'
const fs = require("fs");
fs.mkdirSync("dist", { recursive: true });
fs.writeFileSync("dist/index.html", fs.readFileSync("content.txt", "utf8"));
EOF
  echo "site v1" >content.txt
  printf 'dist\nnode_modules\n' >.gitignore
  cat >deploy.json <<'EOF'
{
  "name": "e2e-site",
  "type": "static-site",
  "host": "box",
  "remote_path": "/srv/site",
  "health_url": "http://127.0.0.1:4124/",
  "audit_fail_on": "critical",
  "working_dir": ".",
  "build_cmd": "npm run build",
  "dist_dir": "dist"
}
EOF
  commit_and_push "S1"
  local S1
  S1=$(git rev-parse HEAD)
  site_commit() { on_box 'cat ~/.deploy/state/e2e-site.commit'; }
  site_body() { on_box 'cat /srv/site/index.html'; }

  expect_deploy "static site deploy" 0
  expect_equal "static site: files published" "$(site_body)" "site v1"
  expect_equal "static site: live commit recorded" "$(site_commit)" "$S1"

  echo "BROKEN v2" >content.txt && commit_and_push "S2: broken"
  expect_deploy "static site failed health check rolls back" 20
  expect_equal "static site rollback: previous files" "$(site_body)" "site v1"
  expect_equal "static site rollback: live commit" "$(site_commit)" "$S1"
}

# ------------------------------------------------------------- offline migrations

# The database role the offline app connects as: owns its database, no superuser, no CREATEDB.
readonly DB_PASSWORD='Zq7-p@ss/w:rd#9Xk'
readonly DB_PASSWORD_ENCODED='Zq7-p%40ss%2Fw%3Ard%239Xk'

install_postgres() {
  # Debian bookworm ships PostgreSQL 15; production runs 16 (from the PostgreSQL apt repository).
  on_box 'install -d /usr/share/postgresql-common/pgdg &&
    curl -fsSL -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc https://www.postgresql.org/media/keys/ACCC4CF8.asc &&
    echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt bookworm-pgdg main" >/etc/apt/sources.list.d/pgdg.list &&
    apt-get update -qq >/dev/null && apt-get install -y -qq postgresql-16 >/dev/null 2>&1'
  on_box 'pg_ctlcluster 16 main start && for _ in $(seq 100); do pg_isready -q && exit 0; sleep 0.1; done; exit 1'
  on_box "su postgres -c 'psql -X -q -v ON_ERROR_STOP=1'" <<SQL
CREATE ROLE appuser LOGIN PASSWORD '$DB_PASSWORD';
CREATE DATABASE offdb OWNER appuser;
SQL
  # offsql: SQL on stdin or -c, as the app's role. offsnapshot: what the database looks like, for exact comparisons.
  on_box 'cat >/usr/local/bin/offsql && chmod +x /usr/local/bin/offsql' <<EOF
#!/usr/bin/env bash
export PGPASSWORD='$DB_PASSWORD'
exec psql -X -q -h 127.0.0.1 -U appuser -d offdb -A -t -v ON_ERROR_STOP=1 "\$@"
EOF
  on_box 'cat >/usr/local/bin/offsnapshot && chmod +x /usr/local/bin/offsnapshot' <<EOF
#!/usr/bin/env bash
export PGPASSWORD='$DB_PASSWORD' PGHOST=127.0.0.1 PGUSER=appuser PGDATABASE=offdb
echo "schema: \$(pg_dump --schema-only --restrict-key=snapshot | sha256sum)"
psql -X -q -A -t -c "select 'table ' || tablename || ' rows=' || (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I', tablename), false, true, '')))[1]::text || ' content=' || md5(query_to_xml(format('select * from %I order by 1', tablename), true, false, '')::text) from pg_tables where schemaname = 'public' order by tablename"
psql -X -q -A -t -c "select 'sequence ' || sequencename || ' ' || coalesce(last_value::text, 'unused') from pg_sequences where schemaname = 'public' order by sequencename"
psql -X -q -A -t -c "select 'owner ' || nspowner::regrole || ' ' || coalesce(nspacl::text, '') from pg_namespace where nspname = 'public'"
EOF
  # A sampler of the process list: every 50 ms, lines naming the password (raw or percent-encoded) go to /tmp/ps-hits.
  printf '%s\n%s\n' "$DB_PASSWORD" "$DB_PASSWORD_ENCODED" | on_box 'cat >/tmp/needles'
  on_box 'cat >/usr/local/bin/pssample && chmod +x /usr/local/bin/pssample' <<'EOF'
#!/usr/bin/env bash
: >/tmp/ps-hits
rm -f /tmp/ps-stop /tmp/ps-done
while [ ! -e /tmp/ps-stop ]; do
  ps -eo args= | grep -F -f /tmp/needles >>/tmp/ps-hits
  sleep 0.05
done
touch /tmp/ps-done
EOF
}

# recover_run <run id>: runs that run's recovery; its exit code is left in $rc
recover_run() { rc=0; on_box "bash ~/.deploy/runs/$1/job.sh --recover" >"$WORK/last.log" 2>&1 || rc=$?; }
snapshot() { on_box offsnapshot; }
offsql() { on_box offsql; }
backup_dumps() { on_box 'ls ~/.deploy/backups/e2e-offline/ 2>/dev/null | grep -c "\.dump$" || true' | tr -d ' '; }

offline_scenarios() {
  install_postgres

  mkdir -p "$WORK/offapp" && cd "$WORK/offapp"
  git init -q -b main && git remote add origin box:/srv/origin/offapp.git
  cat >package.json <<'EOF'
{
  "name": "e2e-offapp",
  "version": "1.0.0",
  "private": true,
  "scripts": { "build": "node build.js" },
  "dependencies": { "pg": "8.13.1" },
  "devDependencies": { "prisma": "6.19.3" }
}
EOF
  npm install --package-lock-only --silent
  mkdir -p prisma/migrations/20260101000000_init
  # write_schema [datasource lines...]: the schema, with the datasource's url line unless others are given
  write_schema() {
    mkdir -p prisma
    {
      printf 'datasource db {\n  provider = "postgresql"\n'
      if [ $# -eq 0 ]; then printf '  url      = env("DATABASE_URL")\n'; else printf '  %s\n' "$@"; fi
      printf '}\n\nmodel Note {\n  id    Int     @id @default(autoincrement())\n  title String\n  body  String?\n}\n'
    } >prisma/schema.prisma
  }
  write_schema
  printf 'provider = "postgresql"\n' >prisma/migrations/migration_lock.toml
  cat >prisma/migrations/20260101000000_init/migration.sql <<'EOF'
CREATE TABLE "Note" ("id" SERIAL NOT NULL, "title" TEXT NOT NULL, "body" TEXT, CONSTRAINT "Note_pkey" PRIMARY KEY ("id"));
INSERT INTO "Note" ("title", "body") SELECT 'note ' || g, 'body ' || g FROM generate_series(1, 40) g;
EOF
  cat >build.js <<'EOF'
const fs = require("fs");
if (fs.existsSync("fail-build")) { console.error("build fails on purpose"); process.exit(1); }
fs.writeFileSync("built.txt", fs.readFileSync("status.txt", "utf8").trim());
EOF
  # Healthy (the HTTP status the build recorded) only when the database has the column this version needs.
  cat >server.js <<'EOF'
const http = require("http"), fs = require("fs"), os = require("os"), path = require("path");
const { Client } = require("pg");
process.loadEnvFile(".env");
const column = fs.readFileSync("column.txt", "utf8").trim();
const status = Number(fs.readFileSync("built.txt", "utf8"));
if (fs.existsSync("sabotage-rollback")) { // test double: every other release now fails its health check
  const releases = path.dirname(process.cwd());
  for (const release of fs.readdirSync(releases)) {
    if (path.join(releases, release) !== process.cwd()) fs.writeFileSync(path.join(releases, release, "built.txt"), "500");
  }
}
if (fs.existsSync("sabotage-backup")) { // test double: something damages the backups while this version starts
  const dir = path.join(os.homedir(), ".deploy/backups/e2e-offline");
  const good = path.join(os.homedir(), "good-dumps"); // the test keeps a good copy to hand back
  fs.mkdirSync(good, { recursive: true });
  for (const file of fs.readdirSync(dir)) {
    if (!file.endsWith(".dump")) continue;
    fs.copyFileSync(path.join(dir, file), path.join(good, file));
    fs.truncateSync(path.join(dir, file), 0);
  }
}
http.createServer(async (req, res) => {
  const client = new Client({ connectionString: process.env.DATABASE_URL });
  let code = 500;
  try {
    await client.connect();
    await client.query(`SELECT "${column}" FROM "Note" LIMIT 1`);
    code = status;
  } catch {
    // the database does not have what this version needs
  } finally {
    await client.end().catch(() => {});
  }
  res.writeHead(code);
  res.end();
}).listen(4125, "127.0.0.1");
EOF
  echo body >column.txt
  echo 200 >status.txt
  printf 'built.txt\nnode_modules\n.env\n' >.gitignore
  cat >deploy.json <<'EOF'
{
  "name": "e2e-offline",
  "type": "node-app",
  "host": "box",
  "remote_path": "/srv/offapp",
  "health_url": "http://127.0.0.1:4125/",
  "audit_fail_on": "critical",
  "shared": [".env"],
  "processes": [
    { "pm2_name": "e2e-off", "port": 4125, "working_dir": ".", "build_cmd": "npm run build", "prisma_schema_dir": ".", "migrations": "offline" }
  ]
}
EOF
  commit_and_push "O1: initial"
  on_box 'git clone -q file:///srv/origin/offapp.git /srv/offapp'
  on_box 'cat >/srv/offapp/.env' <<EOF
DATABASE_URL="postgresql://appuser:$DB_PASSWORD_ENCODED@127.0.0.1:5432/offdb?schema=public&connection_limit=5"
EOF
  on_box 'cd /srv/offapp && cp .env /root/env.good && npm ci --silent --no-audit --no-fund && npx prisma migrate deploy >/dev/null && npm run build --silent && pm2 start --name e2e-off'
  live_off() { on_box 'git -C /srv/offapp rev-parse HEAD'; }
  expect_equal "offline app: starts healthy on the initial schema" "$(http_code http://127.0.0.1:4125/)" 200
  expect_deploy "offline app: setup of the releases" 0 --setup-releases --leave-behind built.txt --leave-behind node_modules
  expect_equal "offline app: .env is shared" "$(on_box 'readlink "$(readlink /srv/offapp)/.env"')" /srv/offapp-deploy/shared/.env
  expect_equal "offline app: healthy after the setup" "$(http_code http://127.0.0.1:4125/)" 200
  # The .env every release reads; edited here, never through the link (sed -i would replace the link).
  local ENV_FILE=/srv/offapp-deploy/shared/.env

  # ----- the dry run
  local runs_before
  runs_before=$(on_box 'ls ~/.deploy/runs 2>/dev/null | wc -l' | tr -d ' ')
  reset_pm2_calls
  expect_deploy "offline dry run" 0 --dry-run
  cp "$WORK/last.log" "$WORK/plan.txt"
  DEPLOY_VIA=/bin/bash expect_deploy "offline dry run under /bin/bash ($(/bin/bash -c 'echo $BASH_VERSION'))" 0 --dry-run
  expect_equal "offline dry run: the same plan under /bin/bash" "$(cat "$WORK/last.log")" "$(cat "$WORK/plan.txt")"
  expect_log "offline dry run: prints the offline plan" "Migrations are OFFLINE"
  expect_log "offline dry run: names the pause" "pm2 stop every process; dump the database"
  expect_equal "offline dry run: starts no job" "$(on_box 'ls ~/.deploy/runs 2>/dev/null | wc -l' | tr -d ' ')" "$runs_before"
  expect_equal "offline dry run: pm2 untouched" "$(pm2_call_count restart)$(pm2_call_count stop)" "00"

  # ----- nothing pending: no stop, no dump
  echo "// O2: code only" >>server.js && commit_and_push "O2: code only"
  local O2
  O2=$(git rev-parse HEAD)
  reset_pm2_calls
  expect_deploy "offline, nothing pending" 0
  expect_log "nothing pending: said so" "no migration is pending"
  expect_equal "nothing pending: live commit" "$(live_off)" "$O2"
  expect_equal "nothing pending: never stopped" "$(pm2_call_count stop)" 0
  expect_equal "nothing pending: restarted once" "$(pm2_call_count restart)" 1
  expect_equal "nothing pending: no dump" "$(backup_dumps)" 0
  expect_equal "nothing pending: no trial dump left" "$(on_box 'ls ~/.deploy/backups/e2e-offline | wc -l' | tr -d ' ')" 0
  expect_equal "nothing pending: app answers" "$(http_code http://127.0.0.1:4125/)" 200

  # ----- pending migrations succeed
  mkdir prisma/migrations/20260102000000_add_tag
  cat >prisma/migrations/20260102000000_add_tag/migration.sql <<'EOF'
ALTER TABLE "Note" ADD COLUMN "tag" TEXT;
UPDATE "Note" SET "tag" = 'tag-' || "id";
EOF
  echo tag >column.txt
  commit_and_push "O3: add the tag column"
  local O3
  O3=$(git rev-parse HEAD)
  docker exec -d -w /root "$CONTAINER" pssample
  reset_pm2_calls
  DEPLOY_VIA=/bin/bash expect_deploy "offline, pending migrations succeed (run by /bin/bash $(/bin/bash -c 'echo $BASH_VERSION'))" 0
  expect_log "pending: preflight passed" "preflight passed"
  expect_log "pending: said it paused" "migrations are pending: pausing e2e-offline"
  expect_equal "pending: live commit" "$(live_off)" "$O3"
  expect_equal "pending: app answers" "$(http_code http://127.0.0.1:4125/)" 200
  expect_equal "pending: the new column holds data" "$(offsql <<<'select count(*) from "Note" where "tag" is not null')" 40
  expect_equal "pending: one dump" "$(backup_dumps)" 1
  expect_equal "pending: modes of backups/, its app directory and the dump (700 700 600)" \
    "$(on_box 'stat -c %a ~/.deploy/backups ~/.deploy/backups/e2e-offline ~/.deploy/backups/e2e-offline/*.dump' | paste -sd' ' -)" "700 700 600"
  expect_log "pending: the log names the dump and its size" "bytes); schema fingerprint"
  local stop_ts migration_times restart_ts
  stop_ts=$(on_box "awk '\$2 == \"stop\" { print \$1; exit }' /tmp/fake-pm2/calls.log")
  restart_ts=$(on_box "awk '\$2 == \"restart\" { t = \$1 } END { print t }' /tmp/fake-pm2/calls.log")
  migration_times=$(offsql <<<"select extract(epoch from started_at) || ' ' || extract(epoch from finished_at) from _prisma_migrations where migration_name = '20260102000000_add_tag'")
  expect_equal "pending: stopped before the migration ran and started after it finished" \
    "$(on_box "awk -v s=$stop_ts -v r=$restart_ts -v m='$migration_times' 'BEGIN { split(m, t, \" \"); print (s < t[1] && t[2] < r) ? \"yes\" : \"no\" }'")" yes
  expect_equal "pending: one stop, one start" "$(pm2_call_count stop)/$(pm2_call_count restart)" "1/1"
  expect_equal "pending: the app's environment holds no database credentials" \
    "$(on_box 'tr "\0" "\n" </proc/$(cat /tmp/fake-pm2/e2e-off.pid)/environ | grep -c -E "^(PG|DATABASE_URL)" || true' | tr -d ' ')" 0

  # ----- the second of two pending migrations fails
  mkdir prisma/migrations/20260103000000_extra prisma/migrations/20260104000000_bad
  cat >prisma/migrations/20260103000000_extra/migration.sql <<'EOF'
CREATE TYPE "Kind" AS ENUM ('a', 'b');
CREATE TABLE "Extra" ("id" SERIAL NOT NULL, "kind" "Kind" NOT NULL DEFAULT 'a', CONSTRAINT "Extra_pkey" PRIMARY KEY ("id"));
INSERT INTO "Extra" ("kind") VALUES ('a'), ('b');
INSERT INTO "Note" ("title", "body") VALUES ('made by the failed release', 'x'), ('and another', 'y');
ALTER TABLE "Note" ADD COLUMN "extra" INTEGER;
UPDATE "Note" SET "extra" = 0;
EOF
  cat >prisma/migrations/20260104000000_bad/migration.sql <<'EOF'
ALTER TABLE "Note" ADD COLUMN "doomed" TEXT;
SELECT * FROM a_table_that_does_not_exist;
EOF
  commit_and_push "O4: two migrations, the second fails"
  local before sequence_before
  before=$(snapshot)
  sequence_before=$(offsql <<<"select last_value from pg_sequences where sequencename = 'Note_id_seq'")
  reset_pm2_calls
  expect_deploy "offline, second migration fails: restored, rolled back" 20
  expect_log "second migration fails: the restore ran" "RESTORED: the database is back to what it was"
  expect_log "second migration fails: the restore was verified" "verified: the schema fingerprint, the row counts of every table and every sequence position"
  expect_equal "second migration fails: database identical (schema, every table's contents, _prisma_migrations)" "$(snapshot)" "$before"
  expect_equal "second migration fails: the Note sequence is back where it was ($sequence_before)" \
    "$(offsql <<<"select last_value from pg_sequences where sequencename = 'Note_id_seq'")" "$sequence_before"
  expect_equal "second migration fails: no row of the failed release" "$(offsql <<<'select count(*) from "Note"')" 40
  expect_equal "second migration fails: no table of the failed release" "$(offsql <<<"select count(*) from pg_tables where tablename = 'Extra'")" 0
  expect_equal "second migration fails: no type of the failed release" "$(offsql <<<"select count(*) from pg_type where typname = 'Kind'")" 0
  expect_equal "second migration fails: live commit is O3 again" "$(live_off)" "$O3"
  expect_equal "second migration fails: nothing was rebuilt (one npm ci, the new release's)" "$(grep -c 'npm ci (in' "$WORK/last.log")" 1
  expect_equal "second migration fails: previous code healthy" "$(http_code http://127.0.0.1:4125/)" 200
  expect_equal "second migration fails: the dump is kept" "$(backup_dumps)" 2

  # ----- migrations succeed, drop a column that holds data, the new version fails its health check
  git rm -rq prisma/migrations/20260103000000_extra prisma/migrations/20260104000000_bad
  mkdir prisma/migrations/20260105000000_drop_tag
  cat >prisma/migrations/20260105000000_drop_tag/migration.sql <<'EOF'
ALTER TABLE "Note" DROP COLUMN "tag";
ALTER TABLE "Note" ADD COLUMN "slug" TEXT;
EOF
  echo slug >column.txt
  echo 500 >status.txt
  commit_and_push "O5: drops a column, serves 500"
  before=$(snapshot)
  expect_deploy "offline, migrated but unhealthy: restored, rolled back" 20
  expect_equal "unhealthy: the dropped column and its data are back" "$(offsql <<<'select count(*) from "Note" where "tag" is not null')" 40
  expect_equal "unhealthy: the new column is gone" "$(offsql <<<"select count(*) from information_schema.columns where table_name = 'Note' and column_name = 'slug'")" 0
  expect_equal "unhealthy: database identical" "$(snapshot)" "$before"
  expect_equal "unhealthy: live commit is O3 again" "$(live_off)" "$O3"
  expect_equal "unhealthy: previous code healthy" "$(http_code http://127.0.0.1:4125/)" 200

  # Control: the sampler does see a password on a command line. (Prisma's own schema-engine child is
  # known to put the URL on its command line during its connection check, in every release mode,
  # online or offline; that is prisma's, so it is left out of the assertion below.)
  on_box "psql 'postgresql://appuser:$DB_PASSWORD_ENCODED@127.0.0.1:5432/offdb' -X -q -c 'select pg_sleep(0.5)'"
  on_box 'touch /tmp/ps-stop; for _ in $(seq 100); do [ -e /tmp/ps-done ] && exit 0; sleep 0.1; done; exit 1'
  expect_equal "the sampler sees a password on a command line (control)" "$(on_box 'grep -q pg_sleep /tmp/ps-hits && echo yes || echo no')" yes
  expect_equal "the password was on no command line of ours during three pauses (prisma's schema-engine aside)" \
    "$(on_box 'grep -v -e schema-engine -e pg_sleep /tmp/ps-hits | wc -c' | tr -d ' ')" 0
  expect_equal "the password is in no run log or job script" "$(on_box 'grep -rlF -f /tmp/needles ~/.deploy/runs | wc -l' | tr -d ' ')" 0
  expect_equal "the password is in no output of the deploy command" "$(grep -cF -f <(printf '%s\n%s\n' "$DB_PASSWORD" "$DB_PASSWORD_ENCODED") "$WORK/all.log" || true)" 0
  expect_equal "no credentials file is left in a run directory" "$(on_box 'ls ~/.deploy/runs/*/database-url.fields 2>/dev/null | wc -l' | tr -d ' ')" 0

  # ----- the build fails: never stopped, database untouched
  git rm -rq prisma/migrations/20260105000000_drop_tag
  mkdir prisma/migrations/20260106000000_unused
  echo 'CREATE TABLE "Unused" ("id" INTEGER NOT NULL);' >prisma/migrations/20260106000000_unused/migration.sql
  echo tag >column.txt
  echo 200 >status.txt
  touch fail-build
  commit_and_push "O6: build fails, a migration is pending"
  before=$(snapshot)
  reset_pm2_calls
  expect_deploy "offline, build fails: rolled back" 20
  expect_equal "build fails: the app was never stopped or restarted" "$(pm2_call_count stop)$(pm2_call_count restart)" "00"
  expect_equal "build fails: database untouched" "$(snapshot)" "$before"
  expect_equal "build fails: live commit is O3 again" "$(live_off)" "$O3"
  expect_equal "build fails: previous code healthy" "$(http_code http://127.0.0.1:4125/)" 200

  # ----- preflight refusals: exit 10, nothing changed
  git rm -q fail-build
  git rm -rq prisma/migrations/20260106000000_unused
  echo "// O7: a clean commit to refuse" >>server.js
  commit_and_push "O7: refusals"
  before=$(snapshot)
  refusal() { # <description> <text the log must contain>
    reset_pm2_calls
    expect_deploy "preflight refuses: $1" 10
    expect_log "preflight refuses: $1: says why" "$2"
    expect_equal "preflight refuses: $1: nothing stopped or restarted" "$(pm2_call_count stop)$(pm2_call_count restart)" "00"
    expect_equal "preflight refuses: $1: live commit unchanged" "$(live_off)" "$O3"
  }
  untouched() { expect_equal "preflight refuses: $1: database untouched" "$(snapshot)" "$before"; }
  on_box "su postgres -c 'psql -X -q -d offdb -c \"CREATE SCHEMA extra\"'"
  refusal "an extra schema" "schemas besides public (extra)"
  on_box "su postgres -c 'psql -X -q -d offdb -c \"DROP SCHEMA extra\"'"
  untouched "an extra schema"

  on_box 'mv /usr/bin/pg_dump /usr/bin/pg_dump.off'
  refusal "pg_dump missing" "pg_dump is not installed"
  on_box 'mv /usr/bin/pg_dump.off /usr/bin/pg_dump'
  untouched "pg_dump missing"

  on_box "su postgres -c 'psql -X -q -d offdb -c \"CREATE TABLE foreign_owned (i int); GRANT ALL ON foreign_owned TO appuser\"'"
  refusal "an object another role owns" "owned by another role than appuser: relation foreign_owned"
  on_box "su postgres -c 'psql -X -q -d offdb -c \"DROP TABLE foreign_owned\"'"
  untouched "an object another role owns"

  offsql <<<"insert into _prisma_migrations (id, checksum, migration_name, started_at, applied_steps_count) values ('failed-one', 'x', '20260199000000_failed', now(), 0)"
  refusal "a failed migration is already recorded" "1 failed migration(s) are recorded"
  offsql <<<"delete from _prisma_migrations where id = 'failed-one'"
  untouched "a failed migration is already recorded"

  on_box "sed -i 's/connection_limit=5/connection_limit=5\&sslcert=x/' $ENV_FILE"
  refusal "a DATABASE_URL parameter the tools cannot honour" 'has the parameter "sslcert"'
  on_box "cp /root/env.good $ENV_FILE"

  on_box "sed -i 's/?schema=public/?schema=other/' $ENV_FILE"
  refusal "a schema other than public in DATABASE_URL" "only the public schema is supported"
  on_box "cp /root/env.good $ENV_FILE"
  untouched "a bad DATABASE_URL"

  on_box "su postgres -c 'psql -X -q -c \"GRANT CONNECT ON DATABASE postgres TO appuser\"'"
  refusal "a privilege on a shared object" "was granted privileges on 1 database(s)"
  on_box "su postgres -c 'psql -X -q -c \"REVOKE CONNECT ON DATABASE postgres FROM appuser\"'"
  untouched "a privilege on a shared object"

  offsql <<<"select lo_create(424242)" >/dev/null
  refusal "a large object" "1 large object(s)"
  offsql <<<"select lo_unlink(424242)" >/dev/null
  untouched "a large object"

  # ----- the schema Prisma will load must be the one the backup is built from (checked on the new commit)
  write_schema 'url       = env("DATABASE_URL")' 'directUrl = env("DIRECT_URL")'
  commit_and_push "O7a: directUrl"
  refusal "a directUrl in the Prisma schema" "has a directUrl"
  git revert --no-edit HEAD >/dev/null && git push -q origin main
  write_schema 'url      = env("OTHER_URL")'
  commit_and_push "O7b: another variable"
  refusal "a datasource url from another variable" 'is not env("DATABASE_URL")'
  git revert --no-edit HEAD >/dev/null && git push -q origin main
  write_schema '/*' 'url = env("DATABASE_URL")' '*/' 'url = env("OTHER_URL")'
  commit_and_push "O7b2: the right url only inside a block comment"
  refusal "a url that is only in a block comment" 'is not env("DATABASE_URL")'
  git revert --no-edit HEAD >/dev/null && git push -q origin main
  mkdir -p .config && echo "export default {}" >.config/prisma.ts
  commit_and_push "O7b3: .config/prisma"
  refusal "a .config/prisma file" "a .config/prisma file exists"
  git revert --no-edit HEAD >/dev/null && git push -q origin main
  echo "export default {}" >prisma.config.ts
  commit_and_push "O7c: prisma.config"
  refusal "a prisma.config file" "a prisma.config file exists"
  git revert --no-edit HEAD >/dev/null && git push -q origin main
  untouched "a Prisma schema that differs"

  # ----- retention: the newest five dumps are kept
  mkdir prisma/migrations/20260107000000_audit
  echo 'CREATE TABLE "Audit" ("id" SERIAL NOT NULL, "note" TEXT, CONSTRAINT "Audit_pkey" PRIMARY KEY ("id"));' >prisma/migrations/20260107000000_audit/migration.sql
  commit_and_push "O8: a harmless migration"
  local O8 n
  O8=$(git rev-parse HEAD)
  for n in 1 2 3 4 5 6 7; do
    # names that sort AFTER this run's id, modification times long before it: only the time may decide
    on_box "install -m 600 /dev/null ~/.deploy/backups/e2e-offline/9999010100000${n}Z-fake-$n.dump && touch -d 2020-01-0$n ~/.deploy/backups/e2e-offline/9999010100000${n}Z-fake-$n.dump"
  done
  expect_equal "retention: ten dumps before the run (three real, seven made up)" "$(backup_dumps)" 10
  expect_deploy "offline, a harmless migration" 0
  expect_equal "retention: the newest five are kept" "$(backup_dumps)" 5
  expect_equal "retention: the dump with the oldest time is gone" "$(on_box 'ls ~/.deploy/backups/e2e-offline | grep -c 99990101000001Z || true' | tr -d ' ')" 0
  expect_equal "retention: the newest-by-time of the made-up dumps stays" "$(on_box 'ls ~/.deploy/backups/e2e-offline | grep -c 99990101000007Z || true' | tr -d ' ')" 1
  expect_equal "retention: this run's dump stays although its name sorts before the made-up ones" \
    "$(on_box 'ls ~/.deploy/backups/e2e-offline/"$(basename "$(ls -d ~/.deploy/runs/*/ | tail -n 1)")".dump | wc -l' | tr -d ' ')" 1

  # ----- a release that succeeded cannot be "recovered" (that would put an old backup over live data)
  local ok_run
  ok_run=$(on_box 'basename "$(ls -d ~/.deploy/runs/*/ | tail -n 1)"')
  before=$(snapshot)
  reset_pm2_calls
  recover_run "$ok_run"
  expect_equal "recover on a release that succeeded: refused (exit 10)" "$rc" 10
  expect_log "recover on a release that succeeded: says why" "has no open recovery"
  expect_equal "recover on a release that succeeded: nothing stopped" "$(pm2_call_count stop)" 0
  expect_equal "recover on a release that succeeded: database unchanged" "$(snapshot)" "$before"
  expect_equal "recover on a release that succeeded: app still answers" "$(http_code http://127.0.0.1:4125/)" 200

  # ----- the restore works but the code rollback fails (exit 30): recoverable, and --recover validates before it acts
  mkdir prisma/migrations/20260108000000_rbk
  echo 'ALTER TABLE "Audit" ADD COLUMN "late" TEXT;' >prisma/migrations/20260108000000_rbk/migration.sql
  echo 500 >status.txt
  touch sabotage-rollback
  commit_and_push "O8b: serves 500 and makes the previous release fail its health check"
  before=$(snapshot)
  expect_deploy "offline, restore works but the code rollback fails" 30
  expect_log "rollback fails: the restore had worked" "RESTORED: the database is back"
  expect_log "rollback fails: says the code rollback failed" "the code rollback failed"
  expect_log "rollback fails: prints the recover command" "job.sh --recover"
  expect_log "rollback fails: reports the process state" "e2e-off: online"
  expect_equal "rollback fails: database exact" "$(snapshot)" "$before"
  local run_id dump_name after_failure rc
  run_id=$(on_box 'basename "$(ls -d ~/.deploy/runs/*/ | tail -n 1)"')
  expect_equal "rollback fails: the recovery stays open" "$(on_box 'cat ~/.deploy/state/e2e-offline.recovery')" "$run_id"
  reset_pm2_calls
  expect_deploy "an open recovery blocks the next release: refused (exit 10)" 10
  expect_log "an open recovery blocks the next release: names the run's recover command" "$run_id/job.sh --recover"
  expect_log "an open recovery blocks the next release: names the way out" "delete /root/.deploy/state/e2e-offline.recovery"
  expect_equal "an open recovery blocks the next release: nothing stopped or restarted" "$(pm2_call_count stop)$(pm2_call_count restart)" "00"
  expect_equal "an open recovery blocks the next release: database unchanged" "$(snapshot)" "$before"
  expect_equal "rollback fails: the restore is recorded as done" "$(on_box "test -e ~/.deploy/runs/$run_id/recovery/database-settled && echo settled")" settled
  expect_deploy "an open recovery blocks --setup-releases on a set-up app: refused (exit 10)" 10 --setup-releases
  expect_log "...and names the recover command" "$run_id/job.sh --recover"
  # The previous version was restarted on the restored database and accepted a write: --recover must not restore again.
  offsql <<<"insert into \"Note\" (title) values ('written after the restore')"
  on_box "echo 200 >\"\$(cat ~/.deploy/runs/$run_id/recovery/prev-release)/built.txt\""
  reset_pm2_calls
  recover_run "$run_id"
  expect_equal "recover after the cause is fixed: exit 20" "$rc" 20
  expect_log "recover: no second restore" "the database needs no restore"
  expect_no_log "recover: ...none ran" "RESTORE the database"
  expect_equal "recover: the write after the restore is kept" "$(offsql <<<"select count(*) from \"Note\" where title = 'written after the restore'")" 1
  offsql <<<"delete from \"Note\" where title = 'written after the restore'"
  expect_equal "recover: database exact (but for the sequence the kept write advanced)" \
    "$(snapshot | grep -v '^sequence Note_id_seq')" "$(grep -v '^sequence Note_id_seq' <<<"$before")"
  expect_equal "recover: previous code healthy" "$(http_code http://127.0.0.1:4125/)" 200
  expect_equal "recover: the recovery is closed" "$(on_box 'ls ~/.deploy/state/e2e-offline.recovery 2>/dev/null | wc -l' | tr -d ' ')" 0
  offsql <<<"insert into \"Note\" (title) values ('written after the recovery')"
  recover_run "$run_id"
  expect_equal "recover a second time: refused (exit 10)" "$rc" 10
  expect_equal "recover a second time: what was written since is still there" "$(offsql <<<"select count(*) from \"Note\" where title = 'written after the recovery'")" 1
  offsql <<<"delete from \"Note\" where title = 'written after the recovery'"
  git rm -q sabotage-rollback
  git rm -rq prisma/migrations/20260108000000_rbk

  # ----- the restore fails: exit 30, nothing started, one command to finish
  mkdir prisma/migrations/20260109000000_more
  echo 'ALTER TABLE "Audit" ADD COLUMN "extra" TEXT;' >prisma/migrations/20260109000000_more/migration.sql
  echo 500 >status.txt
  touch sabotage-backup
  commit_and_push "O9: serves 500 and damages the backup"
  local O9
  O9=$(git rev-parse HEAD)
  before=$(snapshot)
  expect_deploy "offline, restore fails" 30
  expect_log "after the recovery was closed, the next deploy gets through its preflight" "preflight passed"
  expect_log "restore fails: says so" "RESTORE FAILED"
  expect_log "restore fails: pg_restore's own failure is named" "pg_restore could not read the dump"
  expect_log "restore fails: names the dump" "/root/.deploy/backups/e2e-offline/"
  expect_log "restore fails: reports the process state as pm2 sees it" "e2e-off: stopped"
  expect_log "restore fails: prints the one recovery command" "job.sh --recover"
  expect_equal "restore fails: the process stays stopped" "$(on_box 'pm2 jlist' | grep -c '"status":"stopped"')" 1
  expect_equal "restore fails: nothing answers on the port" "$(http_code http://127.0.0.1:4125/)" 000
  expect_equal "restore fails: the aborted restore left the data in place (one transaction rolled back)" "$(offsql <<<'select count(*) from "Note"')" 40
  expect_equal "restore fails: history says restore-failed" "$(on_box 'tail -n 1 ~/.deploy/history.tsv | cut -f4')" restore-failed
  expect_equal "restore fails: the code was not rolled back" "$(live_off)" "$O9"

  run_id=$(on_box 'basename "$(ls -d ~/.deploy/runs/*/ | tail -n 1)"')
  dump_name="$run_id.dump"
  after_failure=$(snapshot)
  recover_run "$run_id"
  expect_equal "recover with the dump still damaged: refused before anything is stopped or restored (exit 10)" "$rc" 10
  expect_log "recover with the dump still damaged: says why" "pg_restore cannot read the backup"
  expect_equal "recover with the dump still damaged: database unchanged" "$(snapshot)" "$after_failure"
  expect_equal "recover with the dump still damaged: still stopped, code untouched" \
    "$(on_box 'pm2 jlist' | grep -c '"status":"stopped"')/$(live_off)" "1/$O9"
  on_box "install -m 600 ~/good-dumps/$dump_name ~/.deploy/backups/e2e-offline/$dump_name"
  on_box "sed -i 's/@127.0.0.1/@localhost/' $ENV_FILE"
  recover_run "$run_id"
  expect_equal "recover with another database in .env: refused (exit 10)" "$rc" 10
  expect_log "recover with another database in .env: says why" "not the database that was backed up"
  on_box "cp /root/env.good $ENV_FILE"
  on_box "mv ~/.deploy/backups/e2e-offline/$dump_name /root/dump.away"
  recover_run "$run_id"
  expect_equal "recover with the dump missing: refused (exit 10)" "$rc" 10
  expect_log "recover with the dump missing: says why" "does not exist"
  on_box "mv /root/dump.away ~/.deploy/backups/e2e-offline/$dump_name"
  expect_equal "recover refusals: the app was left as it was (stopped)" "$(on_box 'pm2 jlist' | grep -c '"status":"stopped"')" 1
  recover_run "$run_id"
  expect_equal "recover with the good dump back: exit 20" "$rc" 20
  expect_log "recover: the restore was verified" "verified: the schema fingerprint, the row counts of every table and every sequence position"
  expect_equal "recover: database exact (as before the failed release)" "$(snapshot)" "$before"
  expect_equal "recover: previous code is live" "$(live_off)" "$O8"
  expect_equal "recover: previous code healthy" "$(http_code http://127.0.0.1:4125/)" 200
  expect_equal "recover: exit code recorded beside the run" "$(on_box "cat ~/.deploy/runs/$run_id/recover-exit-code")" 20
  expect_equal "recover: the recovery state holds no password" "$(on_box 'grep -rlF -f /tmp/needles ~/.deploy/runs | wc -l' | tr -d ' ')" 0

  # ----- another role holds privileges: the order of an ACL's entries is not part of the schema
  # DROP OWNED leaves schema public (owned by pg_database_owner) in place, so the restore appends appuser's
  # entry at the end of its ACL: the same privileges in another order. That must not fail the verification.
  git rm -q sabotage-backup
  echo 200 >status.txt
  on_box "su postgres -c 'psql -X -q -v ON_ERROR_STOP=1 -d offdb'" <<'SQL'
CREATE ROLE reader NOLOGIN;
GRANT USAGE, CREATE ON SCHEMA public TO appuser;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO reader;
GRANT SELECT ("title") ON "Note" TO reader;
SQL
  local acl_before reader_before
  acl_before=$(offsql <<<"select string_agg(a::text, ',' order by a::text) from (select unnest(nspacl) a from pg_namespace where nspname = 'public') x")
  reader_before=$(offsql <<<"select attacl from pg_attribute where attrelid = '\"Note\"'::regclass and attname = 'title'")
  expect_equal "other role: reader holds usage on public and select on Note.title" \
    "$(offsql <<<"select has_schema_privilege('reader', 'public', 'USAGE') and has_column_privilege('reader', '\"Note\"', 'title', 'SELECT')")" t
  mkdir prisma/migrations/20260110000000_acl_fails
  echo 'SELECT * FROM a_table_that_does_not_exist;' >prisma/migrations/20260110000000_acl_fails/migration.sql
  commit_and_push "O9b: a failing migration while another role holds privileges"
  reset_pm2_calls
  expect_deploy "offline, failed release with another role holding privileges: restored, rolled back" 20
  expect_log "other role: the restore was verified" "verified: the schema fingerprint, the row counts of every table and every sequence position"
  expect_equal "other role: reader still holds its privileges" \
    "$(offsql <<<"select has_schema_privilege('reader', 'public', 'USAGE') and has_column_privilege('reader', '\"Note\"', 'title', 'SELECT')")" t
  expect_equal "other role: the column grant is the same" \
    "$(offsql <<<"select attacl from pg_attribute where attrelid = '\"Note\"'::regclass and attname = 'title'")" "$reader_before"
  expect_equal "other role: schema public holds the same set of ACL entries" \
    "$(offsql <<<"select string_agg(a::text, ',' order by a::text) from (select unnest(nspacl) a from pg_namespace where nspname = 'public') x")" "$acl_before"
  expect_equal "other role: previous code healthy" "$(http_code http://127.0.0.1:4125/)" 200
  git rm -rq prisma/migrations/20260110000000_acl_fails
  on_box "su postgres -c 'psql -X -q -v ON_ERROR_STOP=1 -d offdb'" <<'SQL'
DROP OWNED BY reader;
DROP ROLE reader;
REVOKE ALL ON SCHEMA public FROM appuser;
SQL

  # ----- the same app with online migrations ("migrations" left out): every process builds before any migration runs

  local live_release
  live_release=$(on_box 'readlink /srv/offapp')
  jq 'del(.processes[0].migrations)' deploy.json >deploy.tmp && mv deploy.tmp deploy.json
  mkdir prisma/migrations/20260111000000_online
  echo 'CREATE TABLE "OnlineOnly" ("id" INTEGER NOT NULL);' >prisma/migrations/20260111000000_online/migration.sql
  touch fail-build
  commit_and_push "O12: online, a migration pending, the build fails"
  before=$(snapshot)
  reset_pm2_calls
  expect_deploy "online migrations, the build fails" 20
  expect_equal "online, build fails: the migration did not run (builds come first)" "$(snapshot)" "$before"
  expect_equal "online, build fails: nothing stopped or restarted" "$(pm2_call_count stop)$(pm2_call_count restart)" "00"
  expect_equal "online, build fails: previous code healthy" "$(http_code http://127.0.0.1:4125/)" 200
  git rm -q fail-build
  echo 'SELECT * FROM a_table_that_does_not_exist;' >prisma/migrations/20260111000000_online/migration.sql
  commit_and_push "O13: online, the migration fails"
  reset_pm2_calls
  expect_deploy "online migrations, the migration fails" 20
  expect_log "online, migration fails: says the database may be partly migrated" "a migration failed; the database may be partly migrated"
  expect_log "online, migration fails: the live version was health-checked" "health check of the live version"
  expect_equal "online, migration fails: nothing stopped or restarted" "$(pm2_call_count stop)$(pm2_call_count restart)" "00"
  expect_equal "online, migration fails: the same release is live" "$(on_box 'readlink /srv/offapp')" "$live_release"
  expect_equal "online, migration fails: history says migration-failed" "$(on_box 'tail -n 1 ~/.deploy/history.tsv | cut -f4')" migration-failed
  offsql <<<"delete from _prisma_migrations where migration_name = '20260111000000_online'"

  # An open recovery blocks the release even after deploy.json stopped saying offline: it must not prune or restart.
  local releases_before
  releases_before=$(on_box 'ls /srv/offapp-deploy/releases')
  on_box 'echo some-run >~/.deploy/state/e2e-offline.recovery'
  reset_pm2_calls
  expect_deploy "an open recovery blocks a release whose config is no longer offline" 10
  expect_log "...and names the recover command" "some-run/job.sh --recover"
  expect_equal "...nothing restarted" "$(pm2_call_count restart)" 0
  expect_equal "...no release removed" "$(on_box 'ls /srv/offapp-deploy/releases')" "$releases_before"
  on_box 'rm ~/.deploy/state/e2e-offline.recovery'
  git rm -rq prisma/migrations/20260111000000_online
  jq '.processes[0].migrations = "offline"' deploy.json >deploy.tmp && mv deploy.tmp deploy.json
  commit_and_push "O14: offline again"

  # ----- the job dies in the pause, at its first stop: the recovery is open already, nothing is lost
  mkdir prisma/migrations/20260112000000_killed
  echo 'ALTER TABLE "Audit" ADD COLUMN "killed" TEXT;' >prisma/migrations/20260112000000_killed/migration.sql
  commit_and_push "O15: a migration; the job dies in the pause"
  before=$(snapshot)
  on_box 'echo "stop 1" >/tmp/fake-pm2/kill-on'
  expect_deploy "offline, killed at the first stop of the pause" 99
  run_id=$(on_box 'basename "$(ls -d ~/.deploy/runs/*/ | tail -n 1)"')
  expect_equal "killed pause: the recovery was opened before the stop, the database marked as untouched" \
    "$(on_box "cat ~/.deploy/state/e2e-offline.recovery; test -e ~/.deploy/runs/$run_id/recovery/database-settled && echo settled" | paste -sd' ' -)" "$run_id settled"
  expect_deploy "killed pause: the next release refuses" 10
  expect_deploy "killed pause: --setup-releases refuses too, instead of reporting success" 10 --setup-releases
  expect_log "...and names the recover command" "$run_id/job.sh --recover"
  recover_run "$run_id"
  expect_equal "killed pause: recover puts the code back without a restore (exit 20)" "$rc" 20
  expect_log "...says no restore is needed" "the database needs no restore"
  expect_equal "killed pause: database untouched" "$(snapshot)" "$before"
  expect_equal "killed pause: the app answers" "$(http_code http://127.0.0.1:4125/)" 200
  expect_deploy "after the recovery, --setup-releases on the set-up app checks it healthy" 0 --setup-releases
  git rm -rq prisma/migrations/20260112000000_killed
  commit_and_push "O16: no killed migration"

  # ----- the job dies after the new version started (at its pm2 save): --recover must not restore
  mkdir prisma/migrations/20260113000000_started
  echo 'ALTER TABLE "Audit" ADD COLUMN "started" TEXT;' >prisma/migrations/20260113000000_started/migration.sql
  commit_and_push "O17: a migration; the job dies once the new version started"
  local O17
  O17=$(git rev-parse HEAD)
  on_box 'echo "save 1" >/tmp/fake-pm2/kill-on'
  expect_deploy "offline, killed after the new version started" 99
  run_id=$(on_box 'basename "$(ls -d ~/.deploy/runs/*/ | tail -n 1)"')
  expect_equal "killed after start: the start was recorded before it, the restore not yet ruled out" \
    "$(on_box "cd ~/.deploy/runs/$run_id/recovery && ls candidate-started database-settled 2>/dev/null" | paste -sd' ' -)" candidate-started
  offsql <<<"insert into \"Note\" (title) values ('written by the new version')"
  expect_deploy "killed after start: the next release refuses" 10
  recover_run "$run_id"
  expect_equal "killed after start: recover finishes the release, healthy, without a restore (exit 0)" "$rc" 0
  expect_log "...says the backup is not restored" "the backup is NOT restored"
  expect_no_log "...none ran" "RESTORE the database"
  expect_equal "...the write is kept, the new version live" \
    "$(offsql <<<"select count(*) from \"Note\" where title = 'written by the new version'")/$(live_off)" "1/$O17"
  expect_equal "...the recovery is closed" "$(on_box 'ls ~/.deploy/state/e2e-offline.recovery 2>/dev/null | wc -l' | tr -d ' ')" 0
  offsql <<<"delete from \"Note\" where title = 'written by the new version'"

  # ----- the recovery cannot be closed after a healthy release: the deploy fails, it does not report success
  mkdir prisma/migrations/20260114000000_unclosed
  echo 'ALTER TABLE "Audit" ADD COLUMN "unclosed" TEXT;' >prisma/migrations/20260114000000_unclosed/migration.sql
  commit_and_push "O18: a migration; its recovery cannot be closed"
  on_box 'printf "rm -f ~/.deploy/state/e2e-offline.recovery && mkdir -p ~/.deploy/state/e2e-offline.recovery/blocked\n" >/tmp/fake-pm2/run-on.sh && echo "save 1" >/tmp/fake-pm2/run-on'
  expect_deploy "offline, healthy but the recovery cannot be closed: not success" 30
  expect_log "...says why" "its recovery stays open"
  expect_equal "...the new version is live and healthy" "$(http_code http://127.0.0.1:4125/)" 200
  on_box 'rm -rf ~/.deploy/state/e2e-offline.recovery'

  # ----- the job dies once an UNHEALTHY new version started: --recover puts only the code back, and says so
  mkdir prisma/migrations/20260115000000_unhealthy
  echo 'ALTER TABLE "Audit" ADD COLUMN "unhealthy" TEXT;' >prisma/migrations/20260115000000_unhealthy/migration.sql
  echo 500 >status.txt
  commit_and_push "O19: a migration; serves 500; the job dies once it started"
  local before_o19
  before_o19=$(live_off)
  on_box 'echo "save 1" >/tmp/fake-pm2/kill-on'
  expect_deploy "offline, killed after an unhealthy new version started" 99
  run_id=$(on_box 'basename "$(ls -d ~/.deploy/runs/*/ | tail -n 1)"')
  offsql <<<"insert into \"Note\" (title) values ('written on the migrated database')"
  recover_run "$run_id"
  expect_equal "unhealthy after start: recover is not a success (exit 30)" "$rc" 30
  expect_log "...says only the code went back" "NOT RECOVERED: only the code went back. The database is MIGRATED"
  expect_log "...and how to close the recovery once decided" "rm /root/.deploy/state/e2e-offline.recovery"
  expect_no_log "...no restore ran" "RESTORE the database"
  expect_equal "...the recovery stays open, the previous code is live" \
    "$(on_box 'cat ~/.deploy/state/e2e-offline.recovery')/$(live_off)" "$run_id/$before_o19"
  expect_equal "...the database stays migrated, with the write" \
    "$(offsql <<<"select count(*) from information_schema.columns where table_name = 'Audit' and column_name = 'unhealthy'")/$(offsql <<<"select count(*) from \"Note\" where title = 'written on the migrated database'")" "1/1"
  on_box 'rm ~/.deploy/state/e2e-offline.recovery'
  offsql <<<"delete from \"Note\" where title = 'written on the migrated database'"

  # ----- configuration
  cd "$WORK/offapp"
  jq 'del(.processes[0].prisma_schema_dir)' deploy.json >deploy.tmp && mv deploy.tmp deploy.json
  commit_and_push "O10: offline without prisma_schema_dir"
  expect_deploy "migrations offline without prisma_schema_dir refuses" 1 --dry-run
  expect_log "...and says why" 'needs prisma_schema_dir'
  jq '.processes[0].prisma_schema_dir = "." | .processes[0].migrations = "sideways"' deploy.json >deploy.tmp && mv deploy.tmp deploy.json
  commit_and_push "O11: migrations sideways"
  expect_deploy "migrations with another value refuses" 1 --dry-run
}

case $SCENARIOS in
  all | legacy) legacy_scenarios ;;
esac
case $SCENARIOS in
  all | offline) offline_scenarios ;;
esac

printf '\n'
if [ "$FAILURES" -eq 0 ]; then echo "e2e: all passed"; else echo "e2e: $FAILURES failure(s)"; exit 1; fi
