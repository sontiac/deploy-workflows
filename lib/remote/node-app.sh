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
#   LEAVE_BEHIND   setup only: paths outside git, not shared, that the owner confirmed stay in the old checkout
#   PROC_NAMES PROC_PORTS PROC_DIRS PROC_BUILDS PROC_PRISMA (parallel arrays, one entry per process)
#   SHARED_PATHS   the shared paths, relative to the repository root
# Only for an app with an offline-migrations process, together with node-app-offline.sh:
#   OFFLINE_SCHEMA_DIR

APP_HOME="$REMOTE_PATH-deploy"
REPO_DIR="$APP_HOME/repo.git"
RELEASES_DIR="$APP_HOME/releases"
SHARED_DIR="$APP_HOME/shared"
LEGACY_CHECKOUT="$APP_HOME/pre-release-checkout" # where --setup-releases leaves the old checkout
# Exists from the moment a setup's final copy made shared/ the only current copy of the shared paths
# until that setup ended healthy or was undone. Holds the run id. While it exists, a deploy refuses
# and the next --setup-releases first finishes undoing that setup.
SETUP_MARKER="$APP_HOME/setup-switching"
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

# The new release in its own directory, installed and built. Nothing live is touched.
create_release() {
  section "new release $NEW_RELEASE (${SHA:0:12}); the live version keeps serving, untouched"
  git -C "$REPO_DIR" worktree add --quiet --detach "$NEW_RELEASE" "$SHA" &&
    link_shared "$NEW_RELEASE" &&
    install_and_build "$NEW_RELEASE"
}

# Online migrations of the new release, once per prisma_schema_dir, after every process built: the
# database only changes for a release that is ready to go live.
run_online_migrations() {
  local i dir done_dirs=" "
  for i in "${!PROC_NAMES[@]}"; do
    dir=${PROC_PRISMA[$i]}
    [ -n "$dir" ] || continue
    [[ $done_dirs != *" $dir "* ]] || continue
    done_dirs+="$dir "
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
  log "PREFLIGHT: the release of run ${run:-?} is not settled: its database restore or code rollback did not finish."
  log "    Finish it with: bash $DEPLOY_HOME/runs/${run:-<run id>}/job.sh --recover"
  log "    If you settled the database by hand instead, delete $DEPLOY_HOME/state/$NAME.recovery and deploy again."
  return 1
}

# Everything a release in this layout needs, checked before anything changes. Sets LIVE_RELEASE.
release_preflight() {
  section "preflight: release layout"
  check_open_recovery || return 1
  if [ -e "$SETUP_MARKER" ]; then
    log "PREFLIGHT: the setup of run $(cat "$SETUP_MARKER" 2>/dev/null) was interrupted during its switch. Finish it first: deploy --setup-releases"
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

  create_release || { abandon_release "$prev" "building the new release failed" build-failed; return; }
  run_online_migrations || { abandon_release "$prev" "a migration failed; the database may be partly migrated" migration-failed; return; }
  switch_and_check "$prev" "$prev_release"
}

# ---------------------------------------------------------------- deploy --setup-releases

# Copies the shared paths from the plain checkout at <app> into $SHARED_DIR, replacing what is there.
copy_shared_from_checkout() {
  local path
  for path in "${SHARED_PATHS[@]}"; do
    rm -rf -- "${SHARED_DIR:?}/$path" &&
      mkdir -p "$(dirname "$SHARED_DIR/$path")" &&
      cp -a -- "$REMOTE_PATH/$path" "$SHARED_DIR/$path" || { log "could not copy $path into $SHARED_DIR"; return 1; }
  done
}

# Copies the shared paths from $SHARED_DIR back into the plain checkout at <app>: after the switch,
# shared/ holds everything the app wrote, and an undo must not go back to the older copies.
copy_shared_to_checkout() {
  local path
  for path in "${SHARED_PATHS[@]}"; do
    rm -rf -- "${REMOTE_PATH:?}/$path" &&
      mkdir -p "$(dirname "$REMOTE_PATH/$path")" &&
      cp -a -- "$SHARED_DIR/$path" "$REMOTE_PATH/$path" || { log "could not copy $path back into $REMOTE_PATH"; return 1; }
  done
  [ "${#SHARED_PATHS[@]}" -eq 0 ] || log "copied ${SHARED_PATHS[*]} from $SHARED_DIR back into $REMOTE_PATH"
}

# A shared path is copied from the checkout to shared/. A symbolic link whose meaning depends on where
# it sits would point elsewhere there: the shared path itself being a link, or a link inside it that
# leads out of it relatively or into the checkout absolutely. Refused, with the link named.
check_shared_sources() {
  local checkout=$1 path src base link text target
  for path in "${SHARED_PATHS[@]}"; do
    src="$checkout/$path"
    if [ -L "$src" ]; then
      log "PREFLIGHT: $src is a symbolic link (to $(readlink "$src")); copied to $SHARED_DIR it could point elsewhere."
      log "    Replace it with what it points to, then run the setup again."
      return 1
    fi
    [ -d "$src" ] || continue
    base=$(realpath -m -- "$src")
    while IFS= read -r -d '' link; do
      text=$(readlink "$link")
      if [[ $text == /* ]]; then
        target=$(realpath -m -- "$text")
        [[ $target != "$REMOTE_PATH" && $target != "$REMOTE_PATH"/* ]] || [[ $target == "$base" || $target == "$base"/* ]] && continue
      else
        target=$(realpath -m -- "$(dirname "$link")/$text")
        [[ $target == "$base" || $target == "$base"/* ]] && continue
      fi
      log "PREFLIGHT: $link -> $text leads out of the shared path $path; copied to $SHARED_DIR it would point elsewhere."
      log "    Replace it with what it points to (or make it point inside $path), then run the setup again."
      return 1
    done < <(find "$src" -type l -print0)
  done
}

# The paths `git status` shows in a checkout or release, one per line: untracked, ignored and changed
# tracked files (whole directories collapsed, the way git shows them).
status_paths() {
  local entry
  while IFS= read -r -d '' entry; do
    case ${entry:0:1} in R | C) IFS= read -r -d '' _ ;; esac # a rename's or copy's source path follows
    entry=${entry:3}
    printf '%s\n' "${entry%/}"
  done < <(git -C "$1" status --porcelain=v1 -z --ignored=traditional --untracked-files=normal)
}

# What the plain checkout holds that the release will not: paths git shows in the checkout that are
# neither shared (nor inside a shared path) nor shown in the freshly built release (dependencies,
# build output). Local edits of tracked files are among them.
unclaimed_paths() {
  local checkout=$1 release=$2 path shared
  local -A in_release=()
  while IFS= read -r path; do in_release[$path]=1; done < <(status_paths "$release")
  while IFS= read -r path; do
    [ -z "${in_release[$path]:-}" ] || continue
    for shared in "${SHARED_PATHS[@]}"; do
      [ "$path" != "$shared" ] && [[ $path != "$shared"/* ]] || continue 2
    done
    printf '%s\n' "$path"
  done < <(status_paths "$checkout")
}

# Every unclaimed path must be confirmed with --leave-behind: it stays in $LEGACY_CHECKOUT and the
# release runs without it. Persistent data the app needs belongs in "shared" instead.
check_disposition() {
  local path kept missing=()
  local -a unclaimed
  mapfile -t unclaimed < <(unclaimed_paths "$REMOTE_PATH" "$NEW_RELEASE")
  for path in "${unclaimed[@]}"; do
    for kept in "${LEAVE_BEHIND[@]}"; do [ "$path" != "$kept" ] || continue 2; done
    missing+=("$path")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    log "PREFLIGHT: $REMOTE_PATH holds what the release would not have (outside git or changed, not shared, not made by the build):"
    for path in "${missing[@]}"; do log "    $path"; done
    log "    Add what the app needs or writes (settings, databases, uploads) to \"shared\" in deploy.json. Confirm the rest stays"
    log "    behind in $LEGACY_CHECKOUT by naming each: deploy --setup-releases$(printf ' --leave-behind %q' "${missing[@]}")"
    return 1
  fi
  [ "${#unclaimed[@]}" -eq 0 ] || log "ok: confirmed to stay behind in the old checkout: ${unclaimed[*]}"
  [ "${#unclaimed[@]}" -gt 0 ] || log "ok: the checkout holds nothing outside git besides the shared paths and what the build makes"
}

# Puts the plain checkout back at <app> and starts it: after a failed setup, or to finish one that
# was interrupted during its switch. When the marker exists, shared/ holds the current copy of the
# shared paths (the app may have written to it since the switch), so it is copied back first.
undo_setup() {
  local ok=1
  section "UNDO: put the plain checkout back at $REMOTE_PATH"
  stop_processes || log "WARNING: not every process stopped (see above)"
  if [ -L "$REMOTE_PATH" ]; then rm -f "$REMOTE_PATH" || log "could not remove the link $REMOTE_PATH"; fi
  if [ ! -e "$REMOTE_PATH" ] && [ -d "$LEGACY_CHECKOUT" ]; then
    mv -T "$LEGACY_CHECKOUT" "$REMOTE_PATH" || log "could not move $LEGACY_CHECKOUT back"
  fi
  [ -d "$REMOTE_PATH" ] && [ ! -L "$REMOTE_PATH" ] || { log "$REMOTE_PATH is not the plain checkout"; ok=0; }
  if [ "$ok" -eq 1 ] && [ -e "$SETUP_MARKER" ]; then copy_shared_to_checkout || ok=0; fi
  if [ "$ok" -eq 1 ] && restart_processes && { section "health check after undo"; check_health; }; then
    rm -f "$SETUP_MARKER" || log "WARNING: could not delete $SETUP_MARKER; delete it by hand (the checkout is current)"
    log "UNDONE: $NAME runs from the plain checkout at $REMOTE_PATH again and is healthy."
    prune_releases # nothing is live in the release layout
    record_history setup-undone
    return "$EXIT_ROLLED_BACK"
  fi
  log "UNDO FAILED: $NAME may be down. Look now: pm2 status; ls -l $REMOTE_PATH $APP_HOME"
  log "    The plain checkout should be at $REMOTE_PATH (or still at $LEGACY_CHECKOUT)."
  [ ! -e "$SETUP_MARKER" ] || log "    $SHARED_DIR holds the current copy of: ${SHARED_PATHS[*]}. Running deploy --setup-releases again finishes the undo."
  record_history setup-undo-failed
  return "$EXIT_ROLLBACK_FAILED"
}

# deploy --setup-releases: moves a plain checkout to the release layout, keeping the live commit.
# Idempotent: an app already set up is left alone. Until its switch, a setup never modifies the
# checkout, so a run that stopped before it is simply started over. A run interrupted during its
# switch leaves $SETUP_MARKER; the next run undoes it (from whatever state the switch reached) and
# then sets up again.
setup_main() {
  local head origin path rc
  section "set up releases for $NAME at $REMOTE_PATH, keeping the live commit ${SHA:0:12} (run $RUN_ID, by $DEPLOYED_BY)"
  check_open_recovery || { refuse "an offline release must be recovered first (see above)"; return; }
  if [ -e "$SETUP_MARKER" ]; then
    section "the setup of run $(cat "$SETUP_MARKER" 2>/dev/null) was interrupted during its switch: undoing it first"
    undo_setup
    rc=$?
    [ "$rc" -eq "$EXIT_ROLLED_BACK" ] || return "$rc"
    log "the interrupted setup is undone; setting up again"
  elif LIVE_RELEASE=$(current_release); then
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
  check_shared_sources "$REMOTE_PATH" || { refuse "a shared path cannot be copied as it is (see above)"; return; }
  check_pm2_processes || { refuse "pm2 does not run the processes from $REMOTE_PATH (see above)"; return; }

  section "prepare $APP_HOME"
  mkdir -p "$RELEASES_DIR" "$SHARED_DIR" || { refuse "cannot create $APP_HOME"; return; }
  check_space "$REMOTE_PATH" || { refuse "not enough free space (see above)"; return; }
  if [ ! -d "$REPO_DIR" ]; then git init --quiet --bare "$REPO_DIR" || { refuse "cannot create $REPO_DIR"; return; }; fi
  { git -C "$REPO_DIR" remote get-url origin >/dev/null 2>&1 && git -C "$REPO_DIR" remote set-url origin "$origin"; } ||
    git -C "$REPO_DIR" remote add origin "$origin" || { refuse "cannot set the origin of $REPO_DIR"; return; }
  fetch_commit || { refuse "could not fetch ${SHA:0:12} from origin"; return; }
  prune_releases # what an earlier, unfinished setup left; nothing is live in this layout yet
  # A first copy for the build (Next.js reads .env while building); the final one is taken while the app is stopped.
  copy_shared_from_checkout || { refuse "could not copy the shared paths (see above)"; return; }

  create_release || { abandon_release "$head" "building the release failed" build-failed; return; }
  section "what the checkout holds that the release will not"
  if ! check_disposition; then
    remove_release "$NEW_RELEASE"
    refuse "the checkout holds paths whose fate is not settled (see above)"
    return
  fi

  # Checked again once stopped, since the app may have written new paths since. From the marker on,
  # shared/ holds the only current copy of the shared paths, and an undo copies it back.
  section "switch: stop, final copy of the shared paths, move the checkout aside, link the release, start"
  if stop_processes && check_disposition && check_shared_sources "$REMOTE_PATH" && copy_shared_from_checkout &&
    printf '%s\n' "$RUN_ID" >"$SETUP_MARKER" &&
    mv -T "$REMOTE_PATH" "$LEGACY_CHECKOUT" && log "moved the plain checkout to $LEGACY_CHECKOUT" &&
    switch_to "$NEW_RELEASE" && restart_processes; then
    section "health check"
    if check_health; then
      rm -f "$SETUP_MARKER" ||
        log "WARNING: could not delete $SETUP_MARKER. Delete it by hand: deploys refuse while it exists, and a setup would undo this one."
      log "SET UP: $NAME runs from $REMOTE_PATH -> $NEW_RELEASE, on the same commit ${SHA:0:12}."
      [ "${#LEAVE_BEHIND[@]}" -eq 0 ] || log "Left behind in $LEGACY_CHECKOUT, as confirmed: ${LEAVE_BEHIND[*]}"
      log "Once nothing there is needed, delete the old checkout: rm -rf $LEGACY_CHECKOUT"
      record_history releases-set-up
      return "$EXIT_OK"
    fi
    log "FAILED: the health check did not pass."
  else
    log "FAILED: a step of the switch failed (see above)."
  fi
  undo_setup
}
