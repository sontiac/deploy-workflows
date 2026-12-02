#!/usr/bin/env bash
# Unit tests of remote job functions that need no host: they source lib/remote/common.sh and
# node-app.sh in this shell, with stand-ins for the commands they call. Needs bash 4.4 or newer
# (the job's own requirement; on macOS the Homebrew bash), git and find. Run: test/unit.sh
#
# Covers: online migrations run once per distinct prisma_schema_dir, also when one directory name
# ends another's after a space; the inventory of the checkout fails (and is not empty) when git
# status fails; old run directories are kept while an open recovery names them, and none is
# deleted when a recovery marker cannot be read or state/ cannot be listed; a setup whose marker
# cannot be retired reports no success and gives no advice to delete the old checkout; deploy.json's
# carry paths are validated (the copy itself is covered by test/e2e.sh: it needs GNU cp and mv).

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/deploy-unit.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
FAILURES=0

pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAILURES=$((FAILURES + 1)); }
expect_equal() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected '$3', got '$2'"; fi; }

# The parameters the generated job header would set.
DEPLOY_HOME="$WORK/home/.deploy" RUN_ID=unit-run RUN_DIR="$DEPLOY_HOME/runs/unit-run" NAME=unit-app SHA=0000000
EXPECTED_PREV=0000000 HEALTH_URL=http://127.0.0.1:1/ REMOTE_PATH="$WORK/app" DEPLOYED_BY=unit MODE=deploy
LEAVE_BEHIND=() SHARED_PATHS=() CARRY_PATHS=() PROC_NAMES=() PROC_PORTS=() PROC_DIRS=() PROC_BUILDS=() PROC_PRISMA=() OFFLINE_SCHEMA_DIR=""
# shellcheck source=../lib/remote/common.sh
source "$ROOT/lib/remote/common.sh"
# shellcheck source=../lib/remote/node-app.sh
source "$ROOT/lib/remote/node-app.sh"
log() { :; }

# ----- online migrations: once per directory, compared as whole names
PROC_NAMES=(api worker web) PROC_PRISMA=("services/a b" b "services/a b")
mkdir -p "$NEW_RELEASE/services/a b" "$NEW_RELEASE/b"
release_real=$(cd "$NEW_RELEASE" && pwd -P)
npx() { local here; here=$(pwd -P); printf '%s\n' "${here#"$release_real/"}" >>"$WORK/migrated"; }
run_online_migrations
expect_equal "online migrations: each distinct prisma_schema_dir once, 'b' not taken for 'services/a b'" \
  "$(paste -sd'|' - <"$WORK/migrated")" "services/a b|b"
unset -f npx

# ----- the inventory of the checkout fails closed
mkdir -p "$REMOTE_PATH" && git -C "$REMOTE_PATH" init -q && echo note >"$REMOTE_PATH/notes.md"
expect_equal "inventory: lists an untracked file" "$(unshared_paths "$REMOTE_PATH" | tr '\0' ' ')" "notes.md "
echo broken >"$REMOTE_PATH/.git/index"
if unshared_paths "$REMOTE_PATH" >/dev/null 2>&1; then fail "inventory: a failing git status must fail it"; else pass "inventory: a failing git status fails it"; fi
LEAVE_BEHIND=(notes.md)
if check_disposition >/dev/null 2>&1; then fail "disposition: refuses when the inventory fails"; else pass "disposition: refuses when the inventory fails, even with every path confirmed"; fi

# ----- run retention
mkdir -p "$DEPLOY_HOME/state" "$DEPLOY_HOME/runs/old-recovering" "$DEPLOY_HOME/runs/old-done" "$DEPLOY_HOME/runs/new"
touch -t 202001010000 "$DEPLOY_HOME/runs/old-recovering" "$DEPLOY_HOME/runs/old-done"
echo old-recovering >"$DEPLOY_HOME/state/other-app.recovery"
prune_runs
expect_equal "run retention: keeps an old run an open recovery names, and new runs" "$(ls "$DEPLOY_HOME/runs" | paste -sd' ' -)" "new old-recovering"
mkdir -p "$DEPLOY_HOME/runs/old-done" && touch -t 202001010000 "$DEPLOY_HOME/runs/old-done"
: >"$DEPLOY_HOME/state/third-app.recovery" # unreadable as a run id
prune_runs
expect_equal "run retention: deletes nothing while a recovery marker cannot be read" "$(ls "$DEPLOY_HOME/runs" | paste -sd' ' -)" "new old-done old-recovering"

# state/ that can be searched but not listed: the glob of markers would match nothing; nothing may go.
rm -f "$DEPLOY_HOME/state/third-app.recovery"
chmod 300 "$DEPLOY_HOME/state"
prune_runs
chmod 700 "$DEPLOY_HOME/state"
if [ "$(id -u)" -eq 0 ]; then fail "run retention: this test needs a user other than root (root reads any directory)"; else
  expect_equal "run retention: deletes nothing while state/ cannot be listed" "$(ls "$DEPLOY_HOME/runs" | paste -sd' ' -)" "new old-done old-recovering"
fi

# ----- the setup reports success, and advises deleting the old checkout, only once its marker is retired
remove_setup_marker() { return 1; }
record_history() { :; }
out=$(log() { printf '%s\n' "$*"; }; finish_setup)
rc=$?
expect_equal "setup end: a marker that cannot be retired is not success" "$rc" "$EXIT_ROLLBACK_FAILED"
expect_equal "setup end: ...and no advice to delete the old checkout" "$(grep -c "rm -rf $LEGACY_CHECKOUT" <<<"$out")" 0
expect_equal "setup end: ...says the marker stays" "$(grep -c "SET UP, BUT NOT FINISHED" <<<"$out")" 1

# ----- deploy.json: processes[].carry
carry_problems() { # the validation errors of a node-app whose first process carries $1 (in working_dir $2, default ".")
  jq -n --argjson carry "$1" --arg dir "${2:-.}" '{name: "a", type: "node-app", host: "h", remote_path: "/srv/a",
    health_url: "http://x/", audit_fail_on: "never", shared: [".env", "data"],
    processes: [{pm2_name: "w", port: 1, working_dir: $dir, build_cmd: "b", carry: $carry},
                {pm2_name: "v", port: 2, working_dir: "api", build_cmd: "b", carry: ["cache"]}]}' |
    jq -r -f "$ROOT/lib/validate-config.jq" | paste -sd'|' -
}
expect_equal "carry: a path below working_dir is valid" "$(carry_problems '[".next/cache/images"]')" ""
expect_equal "carry: an absolute path, \"..\", \".\" or a non-array is refused" \
  "$(for c in '["/abs"]' '["a/../b"]' '["./a"]' '"a"'; do carry_problems "$c" | grep -c 'carry: paths relative to working_dir'; done | paste -sd' ' -)" "1 1 1 1"
expect_equal "carry: a shared path or one inside it is refused, a path that only starts with its name is not" \
  "$(for c in '[".env"]' '["data/cache"]' '["database"]'; do carry_problems "$c" | grep -c 'overlaps the shared path'; done | paste -sd' ' -)" "1 1 0"
expect_equal "carry: overlap is judged from the repository root" "$(carry_problems '["cache"]' data | grep -c 'overlaps the shared path "data"')" 1
expect_equal "carry: two processes carrying the same path, or one inside the other, is refused" \
  "$(carry_problems '["cache/x"]' api | grep -c 'two carry paths')" 1

printf '\n'
if [ "$FAILURES" -eq 0 ]; then echo "unit: all passed"; else echo "unit: $FAILURES failure(s)"; exit 1; fi
