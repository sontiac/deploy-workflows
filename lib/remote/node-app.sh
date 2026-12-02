# shellcheck shell=bash
# Remote job for type "node-app": processes pm2 runs from a release of the
# app's repository. One repository can hold several processes (mythology runs
# a frontend and a backend from one repo); they are built together, restarted
# together, health-checked together and rolled back together.
#
# Layout on the host, for remote_path /home/kenneth/apps/<app>:
#
#   <app>                     symlink to the live release; pm2 runs every process from this path
#   <app>-deploy/repo.git     bare repository; every release is a git worktree of it
#   <app>-deploy/releases/    one directory per release (named after the run that built it):
#                             the live one and the one before it, plus the one being built
#                             (older ones are removed only once a new release is live and healthy)
#   <app>-deploy/shared/      the "shared" paths of deploy.json (.env, data the app writes);
#                             every release links them, so they outlive releases
#
# A release is built in its own directory while the live one keeps serving,
# untouched. The switch is one rename of the <app> symlink followed by pm2
# restart. pm2 keeps the cwd it was started with as a plain string, so a
# process started with --cwd <app> follows the link at every restart, while a
# running process keeps the release it started in (the kernel resolves the
# link when the process enters the directory). A failed release points the
# link back at the previous release, which is still built: nothing is rebuilt.
#
# Extra parameters from the generated header:
#   MODE           deploy | setup (deploy --setup-releases: move a plain checkout to this layout)
#                  | undo (deploy --setup-releases after an interrupted setup: undo it, from its marker only)
#   LEAVE_BEHIND   setup only: paths outside git, not shared, that the owner confirmed stay in the old checkout
#   PROC_NAMES PROC_PORTS PROC_DIRS PROC_BUILDS PROC_PRISMA (parallel arrays, one entry per process)
#   SHARED_PATHS   the shared paths, relative to the repository root
#   CARRY_PATHS    caches each deploy copies from the live release into the new one (processes[].carry),
#                  relative to the repository root
# Only for an app with an offline-migrations process, together with node-app-offline.sh:
#   OFFLINE_SCHEMA_DIR

APP_HOME="$REMOTE_PATH-deploy"
REPO_DIR="$APP_HOME/repo.git"
RELEASES_DIR="$APP_HOME/releases"
SHARED_DIR="$APP_HOME/shared"
LEGACY_CHECKOUT="$APP_HOME/pre-release-checkout" # where --setup-releases leaves the old checkout
# A directory that exists from just before a setup stops the app until that setup ended healthy or
# was undone; it records what an undo needs (see "deploy --setup-releases" below). While it exists,
# a deploy refuses and the next --setup-releases undoes that setup.
SETUP_MARKER="$APP_HOME/setup-switching"
BUILD_SHARED="$APP_HOME/build-shared" # what a setup's build reads instead of the shared paths (copies of the files)
NEW_RELEASE="$RELEASES_DIR/$RUN_ID"               # the release this run builds
SPACE_MARGIN_KB=$((2 * 1024 * 1024))              # free space kept beyond the size of a release
CARRY_TIMEOUT_SECONDS=120                          # the most a carried cache may delay a release (measure and copy)

# Prints the live release (the target of the <app> link); fails unless the
# link exists and points at a directory directly inside $RELEASES_DIR.
current_release() {
  local target
  [ -L "$REMOTE_PATH" ] || return 1
  target=$(readlink "$REMOTE_PATH") || return 1
  [[ $target == "$RELEASES_DIR"/* ]] && [[ ${target#"$RELEASES_DIR"/} != */* ]] && [ -d "$target" ] || return 1
  printf '%s' "$target"
}

# Points <app> at a release with one rename, so the path never dangles or names a half state.
switch_to() {
  local release=$1 tmp="$APP_HOME/.switch-$RUN_ID"
  rm -f "$tmp"
  ln -s "$release" "$tmp" && mv -T "$tmp" "$REMOTE_PATH" || { rm -f "$tmp"; log "could not point $REMOTE_PATH at $release"; return 1; }
  log "$REMOTE_PATH -> $release"
}

# Deletes a release directory and its worktree entry. Never the live one.
remove_release() {
  local release=$1 live
  live=$(current_release) || live=""
  [ -e "$release" ] || return 0
  [ "$release" != "$live" ] || { log "not removing $release: it is live"; return 1; }
  # rm does not follow the shared links, so the shared files are never touched.
  rm -rf -- "$release" || { log "WARNING: could not remove $release"; return 1; }
  git -C "$REPO_DIR" worktree prune
}

# Removes every release except the ones named (and the live one, always).
prune_releases() {
  local release keep removed
  for release in "$RELEASES_DIR"/*; do
    [ -d "$release" ] || continue
    removed=1
    for keep in "$@"; do [ "$release" != "$keep" ] || removed=0; done
    [ "$removed" -eq 1 ] || continue
    remove_release "$release" && log "removed the old release $(basename "$release")"
  done
  git -C "$REPO_DIR" worktree prune
  git -C "$REPO_DIR" gc --auto --quiet || log "WARNING: git gc in $REPO_DIR failed"
}

# Links every shared path of a release to its copy in $2 (default $SHARED_DIR).
link_shared() {
  local release=$1 to=${2:-$SHARED_DIR} path
  for path in "${SHARED_PATHS[@]}"; do
    if [ -e "$release/$path" ] || [ -L "$release/$path" ]; then
      log "the commit has $path, which deploy.json lists as shared; remove it from the repository"
      return 1
    fi
    mkdir -p "$(dirname "$release/$path")" && ln -s "$to/$path" "$release/$path" ||
      { log "could not link $path into the release"; return 1; }
  done
  [ "${#SHARED_PATHS[@]}" -eq 0 ] || log "linked from $to: ${SHARED_PATHS[*]}"
}

install_and_build() {
  local release=$1 i name dir
  for i in "${!PROC_NAMES[@]}"; do
    name=${PROC_NAMES[$i]}
    dir="$release/${PROC_DIRS[$i]}"
    section "$name: npm ci (in ${PROC_DIRS[$i]})"
    (cd "$dir" && npm ci --no-audit --no-fund) || return 1
    section "$name: build: ${PROC_BUILDS[$i]}"
    (cd "$dir" && bash -eo pipefail -c "${PROC_BUILDS[$i]}") || return 1
  done
}

# The new release in its own directory, installed and built, its shared paths linked to $1 (default
# $SHARED_DIR). Nothing live is touched. A deploy builds through build_candidate.
create_release() {
  section "new release $NEW_RELEASE (${SHA:0:12}); the live version keeps serving, untouched"
  git -C "$REPO_DIR" worktree add --quiet --detach "$NEW_RELEASE" "$SHA" &&
    link_shared "$NEW_RELEASE" "${1:-$SHARED_DIR}" &&
    install_and_build "$NEW_RELEASE"
}

# The candidate of a deploy, built against $BUILD_SHARED (copies of the shared files, nothing of the
# shared directories), then linked to shared/ and verified before anything else runs in it. Then it
# gets the caches of the live release $1.
build_candidate() {
  local rc=0
  prepare_build_copies "$SHARED_DIR" && create_release "$BUILD_SHARED" &&
    point_candidate_at_shared && check_candidate_links || rc=1
  rm -rf -- "$BUILD_SHARED"
  [ "$rc" -ne 0 ] || carry_caches "$1"
  return "$rc"
}

# Succeeds unless a component of the relative path $2 below the directory $1 is a symbolic link
# (components that do not exist are not links).
no_link_below() {
  local at=$1 part
  local -a parts
  IFS=/ read -ra parts <<<"$2"
  for part in "${parts[@]}"; do
    at="$at/$part"
    [ ! -L "$at" ] || return 1
    [ -e "$at" ] || return 0
  done
}

# Copies each CARRY_PATHS path of the live release $1 into the candidate, replacing what the build left
# there: a cache (Next.js's optimized images) that would otherwise start empty with every release. A
# copy, never a move nor a hard link, so the live release stays intact as the rollback target. Never
# through a symbolic link, on either side, and no symbolic link in what is copied. The measure and the
# copy of each path share one deadline. It is only a cache: whatever goes wrong is a warning, nothing
# of the build's own copy is lost, and the release goes on without the live cache.
carry_caches() {
  local live=$1 path dst tmp old size free deadline left links
  for path in "${CARRY_PATHS[@]}"; do
    dst="$NEW_RELEASE/$path"
    if ! no_link_below "$live" "$path" || ! no_link_below "$NEW_RELEASE" "$path"; then
      log "WARNING: not carrying $path: it is, or is reached through, a symbolic link in the live or the new release"
      continue
    fi
    if [ ! -e "$live/$path" ]; then
      log "carry: the live release has no $path; nothing to carry"
      continue
    fi
    tmp="$(dirname -- "$dst")/.carry-$RUN_ID" old="$(dirname -- "$dst")/.carry-old-$RUN_ID"
    deadline=$((SECONDS + CARRY_TIMEOUT_SECONDS))
    if ! mkdir -p -- "$(dirname -- "$dst")" || ! rm -rf -- "$tmp" "$old"; then
      log "WARNING: could not prepare $(dirname -- "$dst") for $path (see above); the new release starts without the live copy"
      continue
    fi
    if ! size=$(timeout "$CARRY_TIMEOUT_SECONDS" du -sk -- "$live/$path" | cut -f1) || [ -z "$size" ] ||
      ! free=$(df -Pk -- "$(dirname -- "$dst")" | awk 'NR == 2 { print $4 }') || [ -z "$free" ]; then
      log "WARNING: could not measure $path or the free space for it in time; not carried"
      continue
    fi
    if [ "$free" -le $((size + SPACE_MARGIN_KB)) ]; then
      log "WARNING: not carrying $path: $((free / 1024)) MiB free, it needs $((size / 1024)) MiB plus $((SPACE_MARGIN_KB / 1024)) MiB"
      continue
    fi
    left=$((deadline - SECONDS))
    if [ "$left" -le 0 ] || ! timeout "$left" cp -a --reflink=auto -- "$live/$path" "$tmp"; then
      rm -rf -- "$tmp"
      log "WARNING: could not copy $path from the live release within ${CARRY_TIMEOUT_SECONDS}s (see above); not carried"
      continue
    fi
    if ! links=$(find "$tmp" -type l -print -quit) || [ -n "$links" ]; then
      rm -rf -- "$tmp"
      log "WARNING: not carrying $path: the live copy holds a symbolic link (or could not be searched)"
      continue
    fi
    # Replace without a partial delete: the build's copy goes aside whole, and comes back if the swap fails.
    if [ -e "$dst" ] && ! mv -T -- "$dst" "$old"; then
      rm -rf -- "$tmp"
      log "WARNING: could not move the build's $path aside; it is kept and the live copy is not carried"
      continue
    fi
    if ! mv -T -- "$tmp" "$dst"; then
      rm -rf -- "$tmp"
      if [ -e "$old" ] && ! mv -T -- "$old" "$dst"; then
        log "WARNING: could not put the build's $path back; the new release starts without it"
      fi
      log "WARNING: could not put the live copy of $path in place; not carried"
      continue
    fi
    rm -rf -- "$old" || log "WARNING: could not remove $old"
    log "carried $path from the live release ($((size / 1024)) MiB)"
  done
  return 0
}

# Online migrations of the new release, once per prisma_schema_dir, after every process built: the
# database only changes for a release that is ready to go live.
run_online_migrations() {
  local i dir
  local -A done_dirs=()
  for i in "${!PROC_NAMES[@]}"; do
    dir=${PROC_PRISMA[$i]}
    [ -n "$dir" ] || continue
    [ -z "${done_dirs[$dir]:-}" ] || continue
    done_dirs[$dir]=1
    section "prisma migrate deploy (in $dir of the new release; the live version keeps serving)"
    (cd "$NEW_RELEASE/$dir" && npx prisma migrate deploy) || return 1
  done
}

restart_processes() {
  local i
  for i in "${!PROC_NAMES[@]}"; do
    section "pm2 restart ${PROC_NAMES[$i]}"
    (cd "$REMOTE_PATH/${PROC_DIRS[$i]}" && pm2 restart "${PROC_NAMES[$i]}" --update-env) || return 1
  done
  section "pm2 save"
  pm2 save || return 1
}

stop_processes() {
  local i status
  for i in "${!PROC_NAMES[@]}"; do
    section "pm2 stop ${PROC_NAMES[$i]}"
    # No cd into remote_path: it may be missing while an interrupted setup is undone.
    pm2 stop "${PROC_NAMES[$i]}" || return 1
    status=$(pm2_status "${PROC_NAMES[$i]}")
    [ "$status" = stopped ] || { log "${PROC_NAMES[$i]} is $status after pm2 stop, expected stopped"; return 1; }
  done
}

# Prints, for the pm2 process named in $2, the field $1 of its pm2 environment ("missing" when there is no such process).
pm2_field() {
  pm2 jlist 2>/dev/null | node -e '
    let input = "";
    process.stdin.on("data", (chunk) => (input += chunk)).on("end", () => {
      let value = "unknown";
      try {
        const proc = JSON.parse(input).find((p) => p.name === process.argv[2]);
        value = proc ? String(proc.pm2_env[process.argv[1]] ?? "") : "missing";
      } catch {}
      console.log(value);
    });' "$1" "$2"
}

pm2_status() { pm2_field status "$1"; }

# Every process must be one pm2 restarts from the <app> path: started there with --cwd, so that its
# recorded directory follows the link. A process recorded with a release's own directory would be
# restarted on the old code forever.
check_pm2_processes() {
  local i name cwd script
  for i in "${!PROC_NAMES[@]}"; do
    name=${PROC_NAMES[$i]}
    cwd=$(pm2_field pm_cwd "$name")
    script=$(pm2_field pm_exec_path "$name")
    case $cwd in
      missing) log "PREFLIGHT: pm2 has no process named $name"; return 1 ;;
      unknown) log "PREFLIGHT: could not read pm2's process list"; return 1 ;;
    esac
    if [ "$cwd" != "$REMOTE_PATH" ] && [[ $cwd != "$REMOTE_PATH"/* ]]; then
      log "PREFLIGHT: pm2 runs $name from $cwd, which is not $REMOTE_PATH or inside it; a restart would not pick up a new release."
      log "    Start it again from the link: pm2 delete $name, then pm2 start ... --cwd $REMOTE_PATH/${PROC_DIRS[$i]}, then pm2 save"
      return 1
    fi
    if [[ $script == "$APP_HOME"/* ]]; then
      log "PREFLIGHT: pm2 runs $name's script from $script, a fixed release; a restart would keep running that code."
      log "    Start it again with a script path under $REMOTE_PATH: pm2 delete $name, pm2 start ..., pm2 save"
      return 1
    fi
  done
  log "ok: pm2 restarts ${PROC_NAMES[*]} from $REMOTE_PATH"
}

# The shared paths exist in $SHARED_DIR, and the live release still links each of them. A shared
# path that became a regular file was replaced by something that does not keep links (sed -i, cp
# over the link); its content would silently be lost with the next release.
check_shared() {
  local live=$1 path
  for path in "${SHARED_PATHS[@]}"; do
    if [ ! -e "$SHARED_DIR/$path" ]; then
      log "PREFLIGHT: $SHARED_DIR/$path does not exist; create it (it is listed in deploy.json's shared)"
      return 1
    fi
    if [ -e "$live/$path" ] || [ -L "$live/$path" ]; then
      if [ ! -L "$live/$path" ] || [ "$(readlink "$live/$path")" != "$SHARED_DIR/$path" ]; then
        log "PREFLIGHT: $REMOTE_PATH/$path is no longer the link to $SHARED_DIR/$path: something replaced it"
        log "    (sed -i, cp over the link, an editor that does not keep links). Its content would be lost with this release."
        log "    Compare the two; if $REMOTE_PATH/$path holds what you want, move it into place:"
        log "    mv $live/$path $SHARED_DIR/$path && ln -s $SHARED_DIR/$path $live/$path"
        return 1
      fi
    fi
  done
  [ "${#SHARED_PATHS[@]}" -eq 0 ] || log "ok: shared ${SHARED_PATHS[*]} in $SHARED_DIR, linked by the live release"
}

# Free space for one more release the size of <dir>, plus a margin for everything else on the disk.
check_space() {
  local size free
  size=$(du -sk "$1" | cut -f1) || { log "PREFLIGHT: could not measure $1"; return 1; }
  free=$(df -Pk "$APP_HOME" | awk 'NR == 2 { print $4 }') || { log "PREFLIGHT: could not read the free space of $APP_HOME"; return 1; }
  if [ "$free" -lt $((size + SPACE_MARGIN_KB)) ]; then
    log "PREFLIGHT: $((free / 1024)) MiB free; a new release needs about $((size / 1024)) MiB (the size of $1) plus $((SPACE_MARGIN_KB / 1024)) MiB"
    return 1
  fi
  log "ok: $((free / 1024)) MiB free for a release of about $((size / 1024)) MiB"
}

# An offline release whose restore or rollback did not finish (node-app-offline.sh opens it) blocks
# every later release and setup, offline or not: they could restart the app on a database in an
# unknown state, or remove the release the recovery goes back to.
check_open_recovery() {
  local run
  [ -e "$DEPLOY_HOME/state/$NAME.recovery" ] || return 0
  run=$(cat "$DEPLOY_HOME/state/$NAME.recovery" 2>/dev/null)
  log "PREFLIGHT: the release of run ${run:-?} is not settled: it stopped the app for offline migrations, and its pause, restore or code rollback did not finish."
  log "    Finish it with: bash $DEPLOY_HOME/runs/${run:-<run id>}/job.sh --recover"
  log "    If you settled the database by hand instead, delete $DEPLOY_HOME/state/$NAME.recovery and deploy again."
  return 1
}

# Everything a release in this layout needs, checked before anything changes. Sets LIVE_RELEASE.
release_preflight() {
  section "preflight: release layout"
  check_open_recovery || return 1
  if [ -e "$SETUP_MARKER" ]; then
    log "PREFLIGHT: the setup of run $(cat "$SETUP_MARKER/run" 2>/dev/null) was interrupted during its switch. Undo it first: deploy --setup-releases"
    return 1
  fi
  if ! LIVE_RELEASE=$(current_release); then
    if [ -d "$REMOTE_PATH" ] && [ ! -L "$REMOTE_PATH" ]; then
      log "PREFLIGHT: $REMOTE_PATH is a plain checkout, not yet a link to a release. Set the layout up once with: deploy --setup-releases"
    else
      log "PREFLIGHT: $REMOTE_PATH is not a link to a release in $RELEASES_DIR"
    fi
    return 1
  fi
  [ -d "$REPO_DIR" ] || { log "PREFLIGHT: the repository $REPO_DIR is missing"; return 1; }
  log "ok: $REMOTE_PATH -> $LIVE_RELEASE"
  check_shared "$LIVE_RELEASE" && check_pm2_processes && check_space "$LIVE_RELEASE"
}

port_listening() {
  timeout 3 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1"' _ "$1" 2>/dev/null
}

# Healthy = every process is online in pm2 and accepting connections on its
# port, and health_url answers 2xx/3xx.
health_probe() {
  local failed=0 i status port code detail=""
  for i in "${!PROC_NAMES[@]}"; do
    status=$(pm2_status "${PROC_NAMES[$i]}")
    port=${PROC_PORTS[$i]}
    if port_listening "$port"; then
      detail+="${PROC_NAMES[$i]}=$status,:$port open  "
    else
      detail+="${PROC_NAMES[$i]}=$status,:$port closed  "
      failed=1
    fi
    [ "$status" = online ] || failed=1
  done
  code=$(http_status "$HEALTH_URL")
  http_ok "$code" || failed=1
  printf '%sHTTP %s' "$detail" "$code"
  return "$failed"
}

# A new release that never went live (its build or its online migrations failed) is removed. The
# live version was never stopped or restarted, but a migration may have changed the database under
# it, so it is checked before the run reports it healthy.
abandon_release() {
  local prev=$1 what=$2 outcome=$3
  log "FAILED: $what (see above). The live version was not stopped or restarted."
  remove_release "$NEW_RELEASE"
  section "health check of the live version (${prev:0:12})"
  if check_health; then
    log "Production is on ${prev:0:12} and healthy."
    record_history "$outcome"
    return "$EXIT_ROLLED_BACK"
  fi
  log "THE LIVE VERSION IS NOT HEALTHY: production may be down. Look now: pm2 status; pm2 logs <process>"
  record_history "$outcome-unhealthy"
  return "$EXIT_ROLLBACK_FAILED"
}

# Points the link back at the previous release, which is still built, and restarts it.
rollback() {
  local prev=$1 prev_release=$2
  section "ROLLBACK to ${prev:0:12} ($prev_release, still built; nothing is rebuilt)"
  if switch_to "$prev_release" && restart_processes && { section "health check after rollback"; check_health; }; then
    log "ROLLED BACK: production is on ${prev:0:12} again and healthy."
    remove_release "$NEW_RELEASE"
    record_history rolled-back
    return "$EXIT_ROLLED_BACK"
  fi
  log "ROLLBACK FAILED: production may be down. Look now: pm2 status; pm2 logs <process>; ls -l $REMOTE_PATH"
  log "    The previous release is $prev_release, the failed one $NEW_RELEASE."
  record_history rollback-failed
  return "$EXIT_ROLLBACK_FAILED"
}

# The new release is live and healthy: keep it and the one before it.
release_succeeded() {
  local prev=$1 prev_release=$2
  log "DEPLOYED: $NAME is on ${SHA:0:12} and healthy (was ${prev:0:12})."
  prune_releases "$NEW_RELEASE" "$prev_release"
  record_history deployed
  return "$EXIT_OK"
}

# Switch, restart, health check; rolls back on failure.
switch_and_check() {
  local prev=$1 prev_release=$2
  section "switch to the new release"
  if switch_to "$NEW_RELEASE" && restart_processes; then
    section "health check"
    if check_health; then
      release_succeeded "$prev" "$prev_release"
      return
    fi
    log "FAILED: the health check did not pass."
  else
    log "FAILED: the switch or the restart failed (see above)."
  fi
  rollback "$prev" "$prev_release"
}

fetch_commit() {
  section "git fetch ${SHA:0:12}"
  git -C "$REPO_DIR" fetch --quiet --depth=1 origin "$SHA" && git -C "$REPO_DIR" cat-file -e "$SHA^{commit}"
}

job_main() {
  local prev prev_release
  case $MODE in
    setup) setup_main; return ;;
    undo) undo_main; return ;;
  esac
  section "deploy $NAME ${SHA:0:12} to $REMOTE_PATH (run $RUN_ID, by $DEPLOYED_BY)"

  release_preflight || { refuse "the release layout is not ready (see the preflight above)"; return; }
  prev_release=$LIVE_RELEASE
  prev=$(git -C "$prev_release" rev-parse HEAD) || { refuse "$prev_release is not a git worktree"; return; }
  if [ "$prev" != "$EXPECTED_PREV" ]; then
    refuse "production is at ${prev:0:12}, but this deploy was planned against ${EXPECTED_PREV:0:12}. Someone deployed in between; run deploy again to see the new plan."
    return
  fi
  fetch_commit || { refuse "could not fetch ${SHA:0:12} from origin"; return; }

  # Offline migrations (node-app-offline.sh, appended by bin/deploy for such apps only) change the order of the release.
  if [ -n "${OFFLINE_SCHEMA_DIR:-}" ]; then
    offline_release "$prev" "$prev_release"
    return
  fi

  build_candidate "$prev_release" || { abandon_release "$prev" "building the new release failed" build-failed; return; }
  run_online_migrations || { abandon_release "$prev" "a migration failed; the database may be partly migrated" migration-failed; return; }
  switch_and_check "$prev" "$prev_release"
}

# ---------------------------------------------------------------- deploy --setup-releases
#
# Moves a plain checkout to the release layout, once, keeping the live commit. The shared paths are
# the app's writable state, so they are MOVED (one rename each), never copied: at every moment each
# has exactly one copy, in the checkout or in $SHARED_DIR, and an undo moves back whatever is where.
#
#   1. Checks and the build, while the checkout serves; nothing of it changes. The candidate's shared
#      links point into $BUILD_SHARED, which holds read-only copies of the shared FILES and nothing of
#      the shared directories: the build never sees, and cannot change, the live state.
#   2. $SETUP_MARKER is written, durably, with what an undo needs: the release, the shared paths, the
#      processes and the health URL of this run.
#   3. The outage: stop every process and verify that every pm2 process running from the app's
#      directories is stopped (none changed before that); the checks again; each shared link of the
#      candidate must still be the one the build got, and is pointed at shared/; rename the shared
#      paths into shared/ and the checkout aside; link the release; verify the links inside the shared
#      paths still lead where they led and every shared path of the candidate is exactly its link to
#      shared/; record "started"; start; health check; retire the marker.
#
# A failure in 3 undoes the setup. So does the next --setup-releases after an interruption anywhere
# from 2 on: it reads the marker, not today's deploy.json, and only undoes (exit 20), so that a setup
# with today's configuration starts from a known state. Every step of the undo checks where things
# are, so an undo interrupted at any point can be run again.

# True when path $1 is $2 or inside it.
inside() { [ "$1" = "$2" ] || [[ $1 == "$2"/* ]]; }

# Writes its arguments to file $1, NUL-terminated.
write_list() {
  local file=$1
  shift
  : >"$file" || return 1
  [ $# -eq 0 ] || printf '%s\0' "$@" >"$file"
}

# Prints "<name>\0<status>\0" for every pm2 process whose directory or script is one of the given
# paths or inside one. Fails when pm2's list cannot be read or parsed.
pm2_processes_in() {
  local list
  list=$(pm2 jlist) || return 1
  node -e '
    let input = "";
    process.stdin.on("data", (chunk) => (input += chunk)).on("end", () => {
      const list = JSON.parse(input);
      if (!Array.isArray(list)) throw new Error("pm2 jlist did not print a list");
      const roots = process.argv.slice(1);
      const under = (p) => typeof p === "string" && roots.some((r) => p === r || p.startsWith(r + "/"));
      for (const proc of list) {
        const env = proc.pm2_env || {};
        if (under(env.pm_cwd) || under(env.pm_exec_path)) process.stdout.write(`${proc.name}\0${env.status}\0`);
      }
    });' "$@" <<<"$list"
}

# Every pm2 process that runs from the app's directories (<app>, what it resolves to, <app>-deploy)
# must be one of PROC_NAMES: another would go on writing while the state moves. With "stopped",
# each of them must be stopped too. Fails closed when pm2's list cannot be read.
check_app_processes() {
  local want=${1:-} real tmp name status bad=0
  local -A listed=()
  for name in "${PROC_NAMES[@]}"; do listed[$name]=1; done
  real=$(realpath -m -- "$REMOTE_PATH") && tmp=$(mktemp) || { log "could not resolve $REMOTE_PATH"; return 1; }
  if ! pm2_processes_in "$REMOTE_PATH" "$real" "$APP_HOME" >"$tmp"; then
    rm -f "$tmp"
    log "could not read pm2's process list"
    return 1
  fi
  while IFS= read -r -d '' name && IFS= read -r -d '' status; do
    if [ -z "$name" ] || [ -z "${listed[$name]:-}" ]; then
      log "pm2 runs '$name' from $REMOTE_PATH or $APP_HOME, but it is not one of this app's processes (${PROC_NAMES[*]}):"
      log "    it would go on running through the switch. List it in deploy.json's processes, or remove it: pm2 delete $name; pm2 save"
      bad=1
    elif [ "$want" = stopped ] && [ "$status" != stopped ]; then
      log "$name is $status, expected stopped"
      bad=1
    fi
  done <"$tmp"
  rm -f "$tmp"
  return "$bad"
}

# The marker: a directory written whole under another name, then renamed into place, so it is
# either complete or absent. Lists are NUL-separated.
write_setup_marker() {
  local tmp="$APP_HOME/.setup-switching-$RUN_ID"
  rm -rf -- "$tmp"
  if mkdir -- "$tmp" &&
    printf '%s\n' "$RUN_ID" >"$tmp/run" &&
    printf '%s\n' "$NAME" >"$tmp/name" &&
    printf '%s\n' "$NEW_RELEASE" >"$tmp/release" &&
    printf '%s\n' "$HEALTH_URL" >"$tmp/health-url" &&
    write_list "$tmp/shared" "${SHARED_PATHS[@]}" &&
    write_list "$tmp/proc-names" "${PROC_NAMES[@]}" &&
    write_list "$tmp/proc-dirs" "${PROC_DIRS[@]}" &&
    write_list "$tmp/proc-ports" "${PROC_PORTS[@]}" &&
    sync -- "$tmp"/* "$tmp" &&
    mv -T -- "$tmp" "$SETUP_MARKER" &&
    sync -- "$APP_HOME"; then
    log "wrote $SETUP_MARKER (what an undo of this run needs)"
    return 0
  fi
  log "could not write $SETUP_MARKER"
  # Nothing was stopped yet, so the marker must not stay half-trusted.
  rm -rf -- "$tmp" "$SETUP_MARKER"
  return 1
}

# Renamed away first, so an interruption never leaves half a marker.
remove_setup_marker() {
  local gone="$APP_HOME/.setup-switching-$RUN_ID-done"
  rm -rf -- "$gone" && mv -T -- "$SETUP_MARKER" "$gone" || return 1
  sync -- "$APP_HOME" || log "WARNING: could not sync $APP_HOME after retiring the marker"
  rm -rf -- "$gone" || log "WARNING: could not delete $gone (the marker, already retired)"
}

# Replaces this run's configuration with the interrupted run's, from its marker: the processes, the
# shared paths and the health URL that run moved and stopped. Sets MARKER_RUN and MARKER_RELEASE.
load_setup_marker() {
  local f
  if [ ! -d "$SETUP_MARKER" ] || [ -L "$SETUP_MARKER" ]; then
    log "$SETUP_MARKER is not a marker directory written by this tool"
    return 1
  fi
  for f in run release health-url shared proc-names proc-dirs proc-ports; do
    [ -f "$SETUP_MARKER/$f" ] || { log "$SETUP_MARKER/$f is missing"; return 1; }
  done
  MARKER_RUN=$(<"$SETUP_MARKER/run") && MARKER_RELEASE=$(<"$SETUP_MARKER/release") &&
    HEALTH_URL=$(<"$SETUP_MARKER/health-url") &&
    mapfile -d '' -t SHARED_PATHS <"$SETUP_MARKER/shared" &&
    mapfile -d '' -t PROC_NAMES <"$SETUP_MARKER/proc-names" &&
    mapfile -d '' -t PROC_DIRS <"$SETUP_MARKER/proc-dirs" &&
    mapfile -d '' -t PROC_PORTS <"$SETUP_MARKER/proc-ports" || { log "could not read $SETUP_MARKER"; return 1; }
  MARKER_STARTED=0
  [ ! -e "$SETUP_MARKER/started" ] || MARKER_STARTED=1
  if [ ! -e "$SETUP_MARKER/name" ]; then
    # A marker written before markers named their app: bin/deploy sends this name only when the
    # clone's record and its deploy.json agree on it for this host and remote_path.
    log "$SETUP_MARKER names no app (written by an older version); using '$NAME', as this clone knows the app at $REMOTE_PATH"
  elif [ "$(<"$SETUP_MARKER/name")" != "$NAME" ]; then
    log "$SETUP_MARKER is the setup of app '$(<"$SETUP_MARKER/name")', but this run holds the lock of '$NAME'"
    return 1
  fi
  if [ "${#PROC_NAMES[@]}" -eq 0 ] || [ "${#PROC_DIRS[@]}" -ne "${#PROC_NAMES[@]}" ] ||
    [ "${#PROC_PORTS[@]}" -ne "${#PROC_NAMES[@]}" ] || [ -z "$MARKER_RUN" ] ||
    [[ $MARKER_RELEASE != "$RELEASES_DIR"/* ]] || [[ ${MARKER_RELEASE#"$RELEASES_DIR"/} == */* ]]; then
    log "$SETUP_MARKER is not well formed"
    return 1
  fi
  log "using the configuration run $MARKER_RUN recorded: processes ${PROC_NAMES[*]}; shared ${SHARED_PATHS[*]:-(none)}; health $HEALTH_URL"
}

# A shared path moves from the checkout to shared/, so a symbolic link that depends on where it sits
# would lead elsewhere there. Refused, naming the link: the shared path itself being a link or under
# a linked directory; a link inside it that resolves into the checkout (or <app>-deploy) outside the
# shared path; a relative link whose text leaves the shared path, even if it comes back through
# another link. (After the move, verify_shared_links checks every link again in its new place.)
check_shared_sources() {
  local checkout=$1 path src real checkout_real home_real tmp link text physical lexical bad=0
  checkout_real=$(realpath -e -- "$checkout") && home_real=$(realpath -m -- "$APP_HOME") ||
    { log "PREFLIGHT: could not resolve $checkout"; return 1; }
  for path in "${SHARED_PATHS[@]}"; do
    src="$checkout/$path"
    if [ -L "$src" ]; then
      log "PREFLIGHT: $src is a symbolic link (to $(readlink -- "$src")); moved to $SHARED_DIR it could lead elsewhere."
      log "    Replace it with what it points to, then run the setup again."
      return 1
    fi
    real=$(realpath -e -- "$src") || { log "PREFLIGHT: could not resolve $src"; return 1; }
    if [ "$real" != "$checkout_real/$path" ]; then
      log "PREFLIGHT: $src is reached through a symbolic link (it is $real); the setup can only move it where it is."
      return 1
    fi
    [ -d "$src" ] || continue
    tmp=$(mktemp) || return 1
    find "$src" -type l -print0 >"$tmp" || { rm -f "$tmp"; log "PREFLIGHT: could not list the symbolic links in $src"; return 1; }
    while IFS= read -r -d '' link; do
      text=$(readlink -- "$link") && physical=$(realpath -m -- "$link") || { bad=1; log "PREFLIGHT: could not resolve $link"; break; }
      if [[ $text != /* ]]; then
        lexical=$(realpath -m -s -- "$(dirname -- "$link")/$text") || { bad=1; log "PREFLIGHT: could not resolve $link"; break; }
        if ! inside "$lexical" "$src"; then
          bad=1
          log "PREFLIGHT: $link -> $text leaves the shared path $path; moved to $SHARED_DIR it would lead elsewhere."
          continue
        fi
      fi
      inside "$physical" "$real" && continue
      if inside "$physical" "$checkout_real" || inside "$physical" "$home_real"; then
        bad=1
        log "PREFLIGHT: $link -> $text leads to $physical, outside the shared path $path but inside $checkout or $APP_HOME, which the setup moves."
      fi
    done <"$tmp"
    rm -f "$tmp"
    if [ "$bad" -ne 0 ]; then
      log "    Replace each with what it points to (or make it point inside $path), then run the setup again."
      return 1
    fi
  done
}

# Prints, sorted, "<link>\t<target>\0" for every symbolic link inside the shared paths under $1 (the
# checkout before the move, shared/ after it): a target inside the shared path as "=<path>/<rest>",
# any other as its absolute path. The same lines before and after mean every link still leads where it did.
shared_link_map() {
  local root=$1 root_real path base link target links lines rc=0
  root_real=$(realpath -e -- "$root") || return 1
  links=$(mktemp) && lines=$(mktemp) || return 1
  for path in "${SHARED_PATHS[@]}"; do
    [ -d "$root/$path" ] || continue
    base="$root_real/$path"
    find "$root/$path" -type l -print0 >"$links" || { rc=1; break; }
    while IFS= read -r -d '' link; do
      target=$(realpath -m -- "$link") || { rc=1; break 2; }
      inside "$target" "$base" && target="=$path${target#"$base"}"
      printf '%s\t%s\0' "${link#"$root/"}" "$target" >>"$lines"
    done <"$links"
  done
  [ "$rc" -ne 0 ] || sort -z "$lines" || rc=1
  rm -f "$links" "$lines"
  return "$rc"
}

# After the move and the switch: every link inside the shared paths leads where it led in the checkout.
verify_shared_links() {
  local before=$1 after
  after=$(mktemp) || return 1
  if ! shared_link_map "$SHARED_DIR" >"$after"; then
    rm -f "$after"
    log "could not list the symbolic links in $SHARED_DIR"
    return 1
  fi
  if ! cmp -s "$before" "$after"; then
    log "a symbolic link inside the shared paths leads elsewhere since the move (<link> <target>, before then after):"
    diff <(tr '\0' '\n' <"$before") <(tr '\0' '\n' <"$after") | sed -n 's/^[<>] /    /p' | head -n 20 | while IFS= read -r line; do log "$line"; done
    rm -f "$after"
    return 1
  fi
  rm -f "$after"
}

# Prints, NUL-terminated, every path `git status` shows in the checkout (untracked, ignored, or a
# changed tracked file) that is not a shared path or inside one. A directory git shows whole that
# holds a shared path is listed by its other entries instead. Fails when git or find fails (and
# says so on stderr: stdout is the list).
unshared_paths() {
  local checkout=$1 tmp entry rc=0
  tmp=$(mktemp) || return 1
  if ! git -C "$checkout" status --porcelain=v1 -z --ignored=traditional --untracked-files=normal >"$tmp"; then
    rm -f "$tmp"
    log "PREFLIGHT: git status failed in $checkout" >&2
    return 1
  fi
  while IFS= read -r -d '' entry; do
    case ${entry:0:1} in R | C) IFS= read -r -d '' _ ;; esac # a rename's or copy's source path follows
    entry=${entry:3}
    unshared_entry "$checkout" "${entry%/}" || { rc=1; break; }
  done <"$tmp"
  rm -f "$tmp"
  return "$rc"
}

unshared_entry() {
  local checkout=$1 path=$2 shared tmp child rc=0
  for shared in "${SHARED_PATHS[@]}"; do
    inside "$path" "$shared" && return 0
  done
  for shared in "${SHARED_PATHS[@]}"; do
    [[ $shared == "$path"/* ]] || continue
    # path holds a shared path: its other entries, one level down at a time
    tmp=$(mktemp) || return 1
    find "$checkout/$path" -mindepth 1 -maxdepth 1 -print0 >"$tmp" || { rm -f "$tmp"; log "PREFLIGHT: could not list $checkout/$path" >&2; return 1; }
    while IFS= read -r -d '' child; do
      unshared_entry "$checkout" "$path/${child##*/}" || { rc=1; break; }
    done <"$tmp"
    rm -f "$tmp"
    return "$rc"
  done
  printf '%s\0' "$path"
}

# Everything the checkout holds outside git that is not shared stays in $LEGACY_CHECKOUT, and the
# release runs without it. Nothing is assumed to be rebuilt or disposable, whatever its name: each
# such path must be confirmed with --leave-behind, or the setup refuses and lists it with its size.
check_disposition() {
  local path kept tmp size
  local -a unshared missing=()
  tmp=$(mktemp) || return 1
  if ! unshared_paths "$REMOTE_PATH" >"$tmp"; then
    rm -f "$tmp"
    log "PREFLIGHT: could not list what $REMOTE_PATH holds outside git"
    return 1
  fi
  mapfile -d '' -t unshared <"$tmp"
  rm -f "$tmp"
  for path in "${unshared[@]}"; do
    for kept in "${LEAVE_BEHIND[@]}"; do [ "$path" != "$kept" ] || continue 2; done
    missing+=("$path")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    log "PREFLIGHT: $REMOTE_PATH holds paths outside git (untracked, ignored or changed) that are not shared:"
    for path in "${missing[@]}"; do
      size=$(du -sk -- "$REMOTE_PATH/$path" 2>/dev/null | cut -f1)
      log "    $path    (${size:-?} KiB)"
    done
    log "    The release is built from git and links only the shared paths; each of these stays behind in $LEGACY_CHECKOUT"
    log "    and the release runs WITHOUT it. Data the app writes (a database, uploads) belongs in \"shared\" in deploy.json."
    log "    What the build makes again (node_modules, .next) or what is not needed, confirm by naming each:"
    log "    deploy --setup-releases$(printf ' --leave-behind %q' "${LEAVE_BEHIND[@]}" "${missing[@]}")"
    return 1
  fi
  if [ "${#unshared[@]}" -gt 0 ]; then log "ok: confirmed to stay behind in the old checkout: ${unshared[*]}"; else
    log "ok: the checkout holds nothing outside git besides the shared paths"
  fi
}


# Renames $1 to $2, which must not exist. A rename only: it fails rather than copy (GNU mv copies and
# deletes across file systems, and a copy interrupted midway leaves two partial versions).
rename_path() {
  if [ -e "$2" ] || [ -L "$2" ]; then
    log "$2 exists; not renaming $1 over it"
    return 1
  fi
  node -e 'require("fs").renameSync(process.argv[1], process.argv[2])' "$1" "$2" ||
    { log "could not rename $1 to $2 (renamed only, never copied)"; return 1; }
}

MOUNTINFO=/proc/self/mountinfo

# Prints the mount points of this host, one per line (the escapes of mountinfo decoded).
mount_points() {
  local points
  # mountinfo writes a space as \040 and a backslash as \134; printf %b reads octal as \0NNN.
  points=$(set -o pipefail; awk '{ print $5 }' "$MOUNTINFO" | sed 's/\\/\\0/g') || return 1
  [ -n "$points" ] || return 1
  printf '%b\n' "$points"
}

# Every move of the setup and its undo is a rename, which needs the source and the destination on one
# file system: the checkout, its shared paths, <app>-deploy and shared/ on one device, with no mount
# point at or below the checkout or shared/ (a mount inside a moved tree would not move with it).
check_renames() {
  local dev path d mounts point root real
  mounts=$(mount_points) || { log "PREFLIGHT: could not read the mount points ($MOUNTINFO)"; return 1; }
  dev=$(stat -c %d -- "$APP_HOME") || { log "PREFLIGHT: could not stat $APP_HOME"; return 1; }
  for path in "$SHARED_DIR" "$REMOTE_PATH" "${SHARED_PATHS[@]/#/$REMOTE_PATH/}"; do
    d=$(stat -c %d -- "$path") || { log "PREFLIGHT: could not stat $path"; return 1; }
    if [ "$d" != "$dev" ]; then
      log "PREFLIGHT: $path is not on the file system of $APP_HOME; the setup moves it by renaming, which needs one file system"
      return 1
    fi
  done
  for root in "$REMOTE_PATH" "$SHARED_DIR"; do
    real=$(realpath -e -- "$root") || { log "PREFLIGHT: could not resolve $root"; return 1; }
    while IFS= read -r point; do
      if inside "$point" "$real"; then
        log "PREFLIGHT: $point is a mount point inside $root; the setup moves that tree by renaming, and a mount would not move with it"
        return 1
      fi
    done <<<"$mounts"
  done
}

# Before the marker, shared/ holds none of the shared paths: they reach it only by the move. Anything
# there is someone else's, and the setup replaces nothing.
check_shared_dir_empty() {
  local path
  for path in "${SHARED_PATHS[@]}"; do
    if [ -e "$SHARED_DIR/$path" ] || [ -L "$SHARED_DIR/$path" ]; then
      log "PREFLIGHT: $SHARED_DIR/$path exists. The setup moves $REMOTE_PATH/$path there and replaces nothing. Look at it and move it away."
      return 1
    fi
  done
}

# What the candidate's build may read of the shared paths, in $BUILD_SHARED (its links point there
# while it builds): a read-only copy of each shared FILE (an .env) found under $1 (the checkout during
# a setup, $SHARED_DIR for a deploy), and for each shared DIRECTORY an empty private one, so a build
# that writes under it (a cache, a placeholder) works without reaching the app's data. The build never
# sees the live state, and nothing it does there is kept.
prepare_build_copies() {
  local from=$1 path
  rm -rf -- "$BUILD_SHARED" && mkdir -p -- "$BUILD_SHARED" || { log "could not create $BUILD_SHARED"; return 1; }
  for path in "${SHARED_PATHS[@]}"; do
    if [ -d "$from/$path" ]; then
      mkdir -p -- "$BUILD_SHARED/$path" || { log "could not create an empty $path for the build"; return 1; }
      continue
    fi
    [ -f "$from/$path" ] || continue
    mkdir -p -- "$(dirname -- "$BUILD_SHARED/$path")" && cp -- "$from/$path" "$BUILD_SHARED/$path" &&
      chmod 0400 -- "$BUILD_SHARED/$path" || { log "could not copy $path for the build"; return 1; }
  done
}

# Once the build is over (for a setup: at the switch, the processes stopped): each shared path of the
# candidate must still be exactly the link the build got (a build that replaced it with a file or
# another link is refused), and is then pointed at $SHARED_DIR.
point_candidate_at_shared() {
  local path link tmp
  for path in "${SHARED_PATHS[@]}"; do
    link="$NEW_RELEASE/$path"
    if [ ! -L "$link" ] || [ "$(readlink -- "$link")" != "$BUILD_SHARED/$path" ]; then
      log "the build replaced $link (expected the link to $BUILD_SHARED/$path); the candidate is not started"
      return 1
    fi
    tmp="$(dirname -- "$link")/.shared-link-$RUN_ID"
    rm -f -- "$tmp" && ln -s -- "$SHARED_DIR/$path" "$tmp" && mv -T -- "$tmp" "$link" ||
      { rm -f -- "$tmp"; log "could not point $link at $SHARED_DIR/$path"; return 1; }
  done
}

# Before the candidate starts: every shared path of the candidate is exactly the link to its original in shared/.
check_candidate_links() {
  local path link
  for path in "${SHARED_PATHS[@]}"; do
    link="$NEW_RELEASE/$path"
    if [ ! -L "$link" ] || [ "$(readlink -- "$link")" != "$SHARED_DIR/$path" ] || [ ! -e "$link" ]; then
      log "$link is not the link to $SHARED_DIR/$path; the candidate is not started"
      return 1
    fi
  done
  log "ok: every shared path of the candidate links to $SHARED_DIR"
}

# Recorded, durably, just before the candidate is first started: from then on it may have written.
mark_started() {
  : >"$SETUP_MARKER/started" && sync -- "$SETUP_MARKER/started" "$SETUP_MARKER" || { log "could not write $SETUP_MARKER/started"; return 1; }
}

# Moves each shared path from the checkout into shared/: one rename each, while every process is stopped.
move_shared_out() {
  local path
  for path in "${SHARED_PATHS[@]}"; do
    mkdir -p -- "$(dirname -- "$SHARED_DIR/$path")" && rename_path "$REMOTE_PATH/$path" "$SHARED_DIR/$path" || return 1
  done
  [ "${#SHARED_PATHS[@]}" -eq 0 ] || log "moved into $SHARED_DIR: ${SHARED_PATHS[*]}"
}

# Puts the plain checkout back at <app> and starts it, from whatever state a setup with a marker
# reached. Nothing changes unless every process that runs from the app's directories is stopped
# first, and nothing changes unless the whole state is understood. Each step checks where things are,
# so an undo that is interrupted can simply run again.
undo_setup() {
  section "UNDO: put the plain checkout back at $REMOTE_PATH"
  # Read-only first: an undo that could not finish must not stop an app that serves.
  if ! plan_restore; then
    log "UNDO NOT STARTED: the layout cannot be undone as it is (see above). Nothing was stopped or changed."
    undo_failed
    return
  fi
  if ! { stop_processes && check_app_processes stopped; }; then
    log "UNDO STOPPED before changing anything: not every process that could write is stopped (see above)."
    undo_failed
    return
  fi
  # Again, now that nothing writes: the state may have moved while the processes stopped.
  plan_restore && apply_restore || { undo_failed; return; }
  if ! { restart_processes && { section "health check after undo"; check_health; }; }; then
    log "the checkout is back in place, but it did not start healthy."
    undo_failed
    return
  fi
  if ! remove_setup_marker; then
    log "UNDO NOT FINISHED: $NAME runs from the plain checkout at $REMOTE_PATH and is healthy, but $SETUP_MARKER could not be retired."
    log "    Deploys refuse while it exists. Delete it by hand: rm -rf $SETUP_MARKER"
    record_history setup-undo-unretired
    return "$EXIT_ROLLBACK_FAILED"
  fi
  log "UNDONE: $NAME runs from the plain checkout at $REMOTE_PATH again and is healthy."
  rm -rf -- "$BUILD_SHARED"
  prune_releases # nothing is live in the release layout
  record_history setup-undone
  return "$EXIT_ROLLED_BACK"
}

undo_failed() {
  log "UNDO FAILED: $NAME may be down. Look now: pm2 status; ls -l $REMOTE_PATH $APP_HOME $SHARED_DIR"
  log "    $SETUP_MARKER stays: running deploy --setup-releases again continues the undo from where it is."
  record_history setup-undo-failed
  return "$EXIT_ROLLBACK_FAILED"
}

# The filesystem part of the undo, in two halves. plan_restore only reads: it checks the whole state
# and sets RESTORE_FROM (where the checkout is) and RESTORE_BACK (the shared paths to rename back);
# any state it cannot explain fails it. apply_restore then removes the link, renames the checkout back
# to <app> and every shared path back into it.
plan_restore() {
  local path checkout in_checkout in_shared
  RESTORE_FROM="" RESTORE_BACK=()
  if [ -L "$REMOTE_PATH" ]; then
    if [ "$(readlink -- "$REMOTE_PATH")" != "$MARKER_RELEASE" ]; then
      log "$REMOTE_PATH links to $(readlink -- "$REMOTE_PATH"), not to $MARKER_RELEASE, the release of run $MARKER_RUN"
      return 1
    fi
    [ -d "$LEGACY_CHECKOUT" ] && [ ! -L "$LEGACY_CHECKOUT" ] || { log "$REMOTE_PATH is the link, but the checkout $LEGACY_CHECKOUT is missing"; return 1; }
    checkout=$LEGACY_CHECKOUT
  elif [ -d "$REMOTE_PATH" ]; then
    [ ! -e "$LEGACY_CHECKOUT" ] && [ ! -L "$LEGACY_CHECKOUT" ] || { log "both $REMOTE_PATH and $LEGACY_CHECKOUT exist; which is the checkout must be decided by hand"; return 1; }
    checkout=$REMOTE_PATH
  elif [ ! -e "$REMOTE_PATH" ]; then
    [ -d "$LEGACY_CHECKOUT" ] && [ ! -L "$LEGACY_CHECKOUT" ] || { log "neither $REMOTE_PATH nor $LEGACY_CHECKOUT is the checkout"; return 1; }
    checkout=$LEGACY_CHECKOUT
  else
    log "$REMOTE_PATH is neither the link, the checkout nor absent"
    return 1
  fi
  # A candidate that ran and replaced a shared link with a file of its own holds newer data than shared/.
  if [ "$MARKER_STARTED" -eq 1 ] && [ -d "$MARKER_RELEASE" ]; then
    for path in "${SHARED_PATHS[@]}"; do
      if [ ! -L "$MARKER_RELEASE/$path" ] || [ "$(readlink -- "$MARKER_RELEASE/$path")" != "$SHARED_DIR/$path" ]; then
        log "$MARKER_RELEASE/$path is no longer the link to $SHARED_DIR/$path, and the release ran; which copy is current must be decided by hand."
        return 1
      fi
    done
  fi
  for path in "${SHARED_PATHS[@]}"; do
    in_checkout=0 in_shared=0
    [ ! -e "$checkout/$path" ] && [ ! -L "$checkout/$path" ] || in_checkout=1
    [ ! -e "$SHARED_DIR/$path" ] && [ ! -L "$SHARED_DIR/$path" ] || in_shared=1
    case $in_checkout$in_shared in
      10) ;;
      01) RESTORE_BACK+=("$path") ;;
      11) log "$path is both in $checkout and in $SHARED_DIR; which copy is current must be decided by hand"; return 1 ;;
      00) log "$path is neither in $checkout nor in $SHARED_DIR"; return 1 ;;
    esac
  done
  RESTORE_FROM=$checkout
}

apply_restore() {
  local path
  if [ -L "$REMOTE_PATH" ]; then rm -f -- "$REMOTE_PATH" || { log "could not remove the link $REMOTE_PATH"; return 1; }; fi
  if [ "$RESTORE_FROM" = "$LEGACY_CHECKOUT" ]; then
    rename_path "$LEGACY_CHECKOUT" "$REMOTE_PATH" || return 1
    log "moved the checkout back to $REMOTE_PATH"
  fi
  for path in "${RESTORE_BACK[@]}"; do
    mkdir -p -- "$(dirname -- "$REMOTE_PATH/$path")" && rename_path "$SHARED_DIR/$path" "$REMOTE_PATH/$path" || return 1
    log "moved $path back into $REMOTE_PATH"
  done
}

# Undoes the setup its marker records, with the configuration recorded there. Exit 20 when undone.
undo_interrupted_setup() {
  local rc
  section "a setup was interrupted after it wrote $SETUP_MARKER: undoing it"
  if ! load_setup_marker; then
    log "UNDO NOT STARTED: the marker cannot be read, so what that setup moved and stopped is unknown. Nothing was changed by this run."
    log "    $NAME may be down. Look: pm2 status; ls -l $REMOTE_PATH $APP_HOME $SHARED_DIR"
    record_history setup-undo-failed
    return "$EXIT_ROLLBACK_FAILED"
  fi
  undo_setup
  rc=$?
  [ "$rc" -ne "$EXIT_ROLLED_BACK" ] || log "The interrupted setup of run $MARKER_RUN is undone. Run deploy --setup-releases again to set up."
  return "$rc"
}

# deploy --setup-releases after an interruption, sent by bin/deploy from the marker alone (it neither
# fetches nor reads today's deploy.json, which may be unreachable or changed).
undo_main() {
  section "undo the interrupted setup of $NAME at $REMOTE_PATH (run $RUN_ID, by $DEPLOYED_BY)"
  check_open_recovery || { refuse "an offline release must be recovered first (see above)"; return; }
  if [ ! -e "$SETUP_MARKER" ] && [ ! -L "$SETUP_MARKER" ]; then
    refuse "there is no interrupted setup at $SETUP_MARKER (another run undid it?); run deploy --setup-releases to see the plan"
    return
  fi
  undo_interrupted_setup
}

# The candidate is live and healthy. The setup is over only once its marker is retired: until then it
# reports no success and gives no advice to delete the old checkout, which an undo would need.
finish_setup() {
  if ! remove_setup_marker; then
    log "SET UP, BUT NOT FINISHED: $NAME runs healthy from $REMOTE_PATH -> $NEW_RELEASE, but $SETUP_MARKER could not be retired."
    log "    While it exists, deploys refuse and the next --setup-releases would undo this setup. Keep $LEGACY_CHECKOUT."
    log "    Once the app is confirmed healthy, retire the marker by hand: rm -rf $SETUP_MARKER"
    record_history setup-unretired
    return "$EXIT_ROLLBACK_FAILED"
  fi
  rm -rf -- "$BUILD_SHARED"
  log "SET UP: $NAME runs from $REMOTE_PATH -> $NEW_RELEASE, on the same commit ${SHA:0:12}."
  [ "${#LEAVE_BEHIND[@]}" -eq 0 ] || log "Left behind in $LEGACY_CHECKOUT, as confirmed: ${LEAVE_BEHIND[*]}"
  log "Once nothing there is needed, delete the old checkout: rm -rf $LEGACY_CHECKOUT"
  record_history releases-set-up
  return "$EXIT_OK"
}

# deploy --setup-releases. On an app set up already it only checks: no offline recovery is open, and
# the app is healthy (exit 0; 30 if not). After an interrupted setup it only undoes it.
setup_main() {
  local head origin path links
  section "set up releases for $NAME at $REMOTE_PATH, keeping the live commit ${SHA:0:12} (run $RUN_ID, by $DEPLOYED_BY)"
  check_open_recovery || { refuse "an offline release must be recovered first (see above)"; return; }
  if [ -e "$SETUP_MARKER" ] || [ -L "$SETUP_MARKER" ]; then
    undo_interrupted_setup
    return
  fi
  if LIVE_RELEASE=$(current_release); then
    section "set up already: $REMOTE_PATH -> $LIVE_RELEASE; health check"
    if check_health; then
      log "ALREADY SET UP and healthy. Nothing to do."
      return "$EXIT_OK"
    fi
    log "SET UP, BUT NOT HEALTHY: $NAME may be down. Look now: pm2 status; pm2 logs <process>"
    record_history setup-check-unhealthy
    return "$EXIT_ROLLBACK_FAILED"
  fi
  [ -d "$REMOTE_PATH" ] && [ ! -L "$REMOTE_PATH" ] || { refuse "$REMOTE_PATH is neither a plain checkout nor a link to a release in $RELEASES_DIR"; return; }
  head=$(git -C "$REMOTE_PATH" rev-parse HEAD) || { refuse "$REMOTE_PATH is not a git checkout"; return; }
  [ "$head" = "$EXPECTED_PREV" ] || { refuse "production is at ${head:0:12}, but the setup was planned against ${EXPECTED_PREV:0:12}; run it again to see the new plan"; return; }
  [ ! -e "$LEGACY_CHECKOUT" ] || { refuse "$LEGACY_CHECKOUT exists; move it away first (an earlier setup that was undone by hand?)"; return; }
  origin=$(git -C "$REMOTE_PATH" remote get-url origin) || { refuse "the checkout has no origin remote"; return; }
  for path in "${SHARED_PATHS[@]}"; do
    [ -e "$REMOTE_PATH/$path" ] || { refuse "$REMOTE_PATH/$path does not exist, but deploy.json lists it as shared"; return; }
  done
  check_shared_sources "$REMOTE_PATH" || { refuse "a shared path cannot be moved as it is (see above)"; return; }
  check_pm2_processes || { refuse "pm2 does not run the processes from $REMOTE_PATH (see above)"; return; }
  check_app_processes || { refuse "pm2 runs a process from the app that the setup would not stop (see above)"; return; }
  section "what the checkout holds outside git"
  check_disposition || { refuse "the checkout holds paths whose fate is not settled (see above)"; return; }

  section "prepare $APP_HOME"
  mkdir -p "$RELEASES_DIR" "$SHARED_DIR" || { refuse "cannot create $APP_HOME"; return; }
  check_renames || { refuse "the setup cannot move the shared paths by renaming (see above)"; return; }
  check_shared_dir_empty || { refuse "shared/ holds something the setup would replace (see above)"; return; }
  rm -rf -- "$APP_HOME"/.setup-switching-* # a marker that was never complete (nothing was stopped) or already retired
  if [ ! -d "$REPO_DIR" ]; then git init --quiet --bare "$REPO_DIR" || { refuse "cannot create $REPO_DIR"; return; }; fi
  { git -C "$REPO_DIR" remote get-url origin >/dev/null 2>&1 && git -C "$REPO_DIR" remote set-url origin "$origin"; } ||
    git -C "$REPO_DIR" remote add origin "$origin" || { refuse "cannot set the origin of $REPO_DIR"; return; }
  # What an earlier setup left (a release whose build was killed): nothing is live in this layout yet,
  # and its space counts for this one.
  prune_releases
  check_space "$REMOTE_PATH" || { refuse "not enough free space (see above)"; return; }
  fetch_commit || { refuse "could not fetch ${SHA:0:12} from origin"; return; }
  links=$(mktemp) || { refuse "cannot create a temporary file"; return; }
  prepare_build_copies "$REMOTE_PATH" || { rm -f "$links"; refuse "could not prepare what the build reads (see above)"; return; }

  create_release "$BUILD_SHARED" || { rm -f "$links"; abandon_release "$head" "building the release failed" build-failed; return; }
  if ! write_setup_marker; then
    rm -f "$links"
    remove_release "$NEW_RELEASE"
    refuse "could not prepare the switch (see above)"
    return
  fi

  # From here on the marker exists: any failure, or the next --setup-releases after an interruption, undoes.
  section "switch: stop, check again, move the shared paths to $SHARED_DIR and the checkout aside, link the release, start"
  MARKER_RUN=$RUN_ID MARKER_RELEASE=$NEW_RELEASE MARKER_STARTED=0
  if stop_processes && check_app_processes stopped && check_disposition &&
    check_shared_sources "$REMOTE_PATH" && check_renames && check_shared_dir_empty &&
    { shared_link_map "$REMOTE_PATH" >"$links" || { log "could not list the symbolic links in the shared paths"; false; }; } &&
    point_candidate_at_shared && move_shared_out &&
    rename_path "$REMOTE_PATH" "$LEGACY_CHECKOUT" && log "moved the plain checkout to $LEGACY_CHECKOUT" &&
    switch_to "$NEW_RELEASE" && verify_shared_links "$links" && check_candidate_links &&
    mark_started && MARKER_STARTED=1 && restart_processes; then
    rm -f "$links"
    section "health check"
    if check_health; then
      finish_setup
      return
    fi
    log "FAILED: the health check did not pass."
  else
    rm -f "$links"
    log "FAILED: a step of the switch failed (see above)."
  fi
  undo_setup
}
