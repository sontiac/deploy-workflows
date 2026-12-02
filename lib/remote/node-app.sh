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
#   PROC_NAMES PROC_PORTS PROC_DIRS PROC_BUILDS PROC_PRISMA (parallel arrays, one entry per process)
#   SHARED_PATHS   the shared paths, relative to the repository root
# Only for an app with an offline-migrations process, together with node-app-offline.sh:
#   OFFLINE_SCHEMA_DIR

APP_HOME="$REMOTE_PATH-deploy"
REPO_DIR="$APP_HOME/repo.git"
RELEASES_DIR="$APP_HOME/releases"
SHARED_DIR="$APP_HOME/shared"
LEGACY_CHECKOUT="$APP_HOME/pre-release-checkout" # where --setup-releases leaves the old checkout
NEW_RELEASE="$RELEASES_DIR/$RUN_ID"               # the release this run builds
SPACE_MARGIN_KB=$((2 * 1024 * 1024))              # free space kept beyond the size of a release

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

# Links every shared path of a release to its copy in $SHARED_DIR.
link_shared() {
  local release=$1 path
  for path in "${SHARED_PATHS[@]}"; do
    if [ -e "$release/$path" ] || [ -L "$release/$path" ]; then
      log "the commit has $path, which deploy.json lists as shared; remove it from the repository"
      return 1
    fi
    mkdir -p "$(dirname "$release/$path")" && ln -s "$SHARED_DIR/$path" "$release/$path" ||
      { log "could not link $path into the release"; return 1; }
  done
  [ "${#SHARED_PATHS[@]}" -eq 0 ] || log "linked from $SHARED_DIR: ${SHARED_PATHS[*]}"
}

# install_and_build <release> migrate|no-migrate
install_and_build() {
  local release=$1 mode=$2 i name dir
  for i in "${!PROC_NAMES[@]}"; do
    name=${PROC_NAMES[$i]}
    dir="$release/${PROC_DIRS[$i]}"
    section "$name: npm ci (in ${PROC_DIRS[$i]})"
    (cd "$dir" && npm ci --no-audit --no-fund) || return 1
    if [ "$mode" = migrate ] && [ -n "${PROC_PRISMA[$i]}" ]; then
      section "$name: prisma migrate deploy (in ${PROC_PRISMA[$i]})"
      (cd "$release/${PROC_PRISMA[$i]}" && npx prisma migrate deploy) || return 1
    fi
    section "$name: build: ${PROC_BUILDS[$i]}"
    (cd "$dir" && bash -eo pipefail -c "${PROC_BUILDS[$i]}") || return 1
  done
}

# create_release migrate|no-migrate: the new release in its own directory. Nothing live is touched.
create_release() {
  section "new release $NEW_RELEASE (${SHA:0:12}); the live version keeps serving, untouched"
  git -C "$REPO_DIR" worktree add --quiet --detach "$NEW_RELEASE" "$SHA" &&
    link_shared "$NEW_RELEASE" &&
    install_and_build "$NEW_RELEASE" "$1"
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
    (cd "$REMOTE_PATH/${PROC_DIRS[$i]}" && pm2 stop "${PROC_NAMES[$i]}") || return 1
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

# Everything a release in this layout needs, checked before anything changes. Sets LIVE_RELEASE.
release_preflight() {
  section "preflight: release layout"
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

# The new release failed to build: it is removed, and nothing else changed.
build_failed() {
  local prev=$1
  log "FAILED: building the new release failed (see above). Production was not touched: ${prev:0:12} kept serving throughout."
  remove_release "$NEW_RELEASE"
  record_history build-failed
  return "$EXIT_ROLLED_BACK"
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
  if [ "$MODE" = setup ]; then
    setup_main
    return
  fi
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

  # At most two releases at a time: the live one and the new one.
  prune_releases "$prev_release"
  create_release migrate || { build_failed "$prev"; return; }
  switch_and_check "$prev" "$prev_release"
}

# ---------------------------------------------------------------- deploy --setup-releases

# Puts the setup back: the plain checkout at <app> again, started as before.
undo_setup() {
  section "UNDO: put the plain checkout back at $REMOTE_PATH"
  stop_processes
  if [ -L "$REMOTE_PATH" ]; then rm -f "$REMOTE_PATH" || log "could not remove the link $REMOTE_PATH"; fi
  if [ ! -e "$REMOTE_PATH" ] && [ -d "$LEGACY_CHECKOUT" ]; then mv -T "$LEGACY_CHECKOUT" "$REMOTE_PATH" || log "could not move $LEGACY_CHECKOUT back"; fi
  if [ -d "$REMOTE_PATH" ] && [ ! -L "$REMOTE_PATH" ] && restart_processes && { section "health check after undo"; check_health; }; then
    log "UNDONE: $NAME runs from the plain checkout at $REMOTE_PATH again and is healthy."
    rm -rf -- "$NEW_RELEASE"
    git -C "$REPO_DIR" worktree prune
    record_history setup-undone
    return "$EXIT_ROLLED_BACK"
  fi
  log "UNDO FAILED: $NAME may be down. Look now: pm2 status; ls -l $REMOTE_PATH $APP_HOME"
  log "    The plain checkout should be at $REMOTE_PATH (or still at $LEGACY_CHECKOUT); the new release is $NEW_RELEASE."
  record_history setup-undo-failed
  return "$EXIT_ROLLBACK_FAILED"
}

# Copies the shared paths from the plain checkout into $SHARED_DIR, replacing what is there.
copy_shared_from_checkout() {
  local path
  for path in "${SHARED_PATHS[@]}"; do
    rm -rf -- "${SHARED_DIR:?}/$path" &&
      mkdir -p "$(dirname "$SHARED_DIR/$path")" &&
      cp -a -- "$REMOTE_PATH/$path" "$SHARED_DIR/$path" || { log "could not copy $path into $SHARED_DIR"; return 1; }
  done
}

# Files the plain checkout has outside git, other than the shared paths and dependencies: left in
# $LEGACY_CHECKOUT, so someone should look at them before deleting it.
report_leftovers() {
  local entry path shared listed=0
  while IFS= read -r entry; do
    path=${entry:3}
    path=${path%/}
    case $path in node_modules | */node_modules) continue ;; esac
    for shared in "${SHARED_PATHS[@]}"; do [ "$path" != "$shared" ] || continue 2; done
    [ "$listed" -eq 1 ] || log "Not tracked by git and not shared, so left behind in $LEGACY_CHECKOUT (build output, backups, notes?):"
    listed=1
    log "    $path"
  done < <(git -C "$LEGACY_CHECKOUT" status --porcelain --ignored 2>/dev/null)
  log "Once nothing there is needed, delete the old checkout: rm -rf $LEGACY_CHECKOUT"
}

# deploy --setup-releases: moves a plain checkout to the release layout, keeping the live commit.
# Idempotent: an app already set up is left alone; an interrupted setup is started over (until
# the switch, the plain checkout keeps serving and is never modified).
setup_main() {
  local head origin
  section "set up releases for $NAME at $REMOTE_PATH, keeping the live commit ${SHA:0:12} (run $RUN_ID, by $DEPLOYED_BY)"
  if LIVE_RELEASE=$(current_release); then
    log "ALREADY SET UP: $REMOTE_PATH -> $LIVE_RELEASE. Nothing to do."
    return "$EXIT_OK"
  fi
  [ -d "$REMOTE_PATH" ] && [ ! -L "$REMOTE_PATH" ] || { refuse "$REMOTE_PATH is neither a plain checkout nor a link to a release"; return; }
  head=$(git -C "$REMOTE_PATH" rev-parse HEAD) || { refuse "$REMOTE_PATH is not a git checkout"; return; }
  [ "$head" = "$EXPECTED_PREV" ] || { refuse "production is at ${head:0:12}, but the setup was planned against ${EXPECTED_PREV:0:12}; run it again to see the new plan"; return; }
  [ ! -e "$LEGACY_CHECKOUT" ] || { refuse "$LEGACY_CHECKOUT exists; move it away first (an earlier setup that was undone by hand?)"; return; }
  origin=$(git -C "$REMOTE_PATH" remote get-url origin) || { refuse "the checkout has no origin remote"; return; }
  for path in "${SHARED_PATHS[@]}"; do
    [ -e "$REMOTE_PATH/$path" ] || { refuse "$REMOTE_PATH/$path does not exist, but deploy.json lists it as shared"; return; }
  done
  check_pm2_processes || { refuse "pm2 does not run the processes from $REMOTE_PATH (see above)"; return; }

  section "prepare $APP_HOME"
  mkdir -p "$RELEASES_DIR" "$SHARED_DIR" || { refuse "cannot create $APP_HOME"; return; }
  check_space "$REMOTE_PATH" || { refuse "not enough free space (see above)"; return; }
  if [ ! -d "$REPO_DIR" ]; then git init --quiet --bare "$REPO_DIR" || { refuse "cannot create $REPO_DIR"; return; }; fi
  { git -C "$REPO_DIR" remote get-url origin >/dev/null 2>&1 && git -C "$REPO_DIR" remote set-url origin "$origin"; } ||
    git -C "$REPO_DIR" remote add origin "$origin" || { refuse "cannot set the origin of $REPO_DIR"; return; }
  fetch_commit || { refuse "could not fetch ${SHA:0:12} from origin"; return; }
  prune_releases # what an interrupted setup left; nothing is live in this layout yet
  # A first copy for the build (Next.js reads .env while building); the final one is taken while the app is stopped.
  copy_shared_from_checkout || { refuse "could not copy the shared paths (see above)"; return; }

  create_release no-migrate || { build_failed "$head"; return; }

  section "switch: stop, final copy of the shared paths, move the checkout aside, link the release, start"
  if stop_processes && copy_shared_from_checkout &&
    mv -T "$REMOTE_PATH" "$LEGACY_CHECKOUT" && log "moved the plain checkout to $LEGACY_CHECKOUT" &&
    switch_to "$NEW_RELEASE" && restart_processes; then
    section "health check"
    if check_health; then
      log "SET UP: $NAME runs from $REMOTE_PATH -> $NEW_RELEASE, on the same commit ${SHA:0:12}."
      report_leftovers
      record_history releases-set-up
      return "$EXIT_OK"
    fi
    log "FAILED: the health check did not pass."
  else
    log "FAILED: a step of the switch failed (see above)."
  fi
  undo_setup
}
