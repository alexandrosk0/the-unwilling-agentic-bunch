#!/usr/bin/env bats
# tests/bats/lock_release_abandoned.bats
# ----------------------------------------------------------------------------
# agents/scripts/core/lock-release-abandoned.sh: a session may delete another
# session's plan-lock without asking only when the lock's branch is gone AND the
# lock is at least 14 days old, and every deletion is logged first.
#
# Runs the REAL script against a sandbox bare remote. Locks are written as
# commits with an explicit claim.json, so each test sets the age it needs.
#
# Requires: bash, git, python(3), bats.
# ----------------------------------------------------------------------------

SANDBOX=""

setup() {
    SCRIPTS_DIR="$(cd "$BATS_TEST_DIRNAME/../../agents/scripts/core" && pwd)"
    SCRIPT="$SCRIPTS_DIR/lock-release-abandoned.sh"
    unset SMATCHET_LOCK_BACKEND SMATCHET_AGENT_VCS LOCK_REMOTE LOCK_EXPECT_SHA
    unset PC_CONFIG_FILE SMATCHET_PROJECT_CONFIG
    SANDBOX="$(mktemp -d)"
    BARE="$SANDBOX/bare.git"
    CLONE="$SANDBOX/clone"
    export PLAN_LOCK_RELEASES_LEDGER="$SANDBOX/releases.jsonl"
    export SMATCHET_LOCK_BYPASS_REPO_CHECK=1 LOCK_RETRY_MAX=1
    git init --quiet --bare "$BARE"
    git init --quiet "$SANDBOX/seed"
    git -C "$SANDBOX/seed" -c user.email=t@t -c user.name=t commit --allow-empty --quiet -m seed
    git -C "$SANDBOX/seed" push --quiet "$BARE" HEAD:refs/heads/develop
    git -C "$BARE" symbolic-ref HEAD refs/heads/develop
    git clone --quiet "$BARE" "$CLONE"
    git -C "$CLONE" config user.email t@t
    git -C "$CLONE" config user.name t
}

teardown() {
    [ -z "$SANDBOX" ] || rm -rf "$SANDBOX"
}

# iso <seconds ago> — a UTC timestamp (GNU or BSD date).
iso() {
    local at=$(( $(date -u +%s) - $1 ))
    date -u -d "@$at" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$at" +%Y-%m-%dT%H:%M:%SZ
}

DAY=86400

# put_lock <slug> <claim.json text> — write refs/locks/<slug> on the remote only.
put_lock() {
    local blob tree commit
    blob="$(printf '%s' "$2" | git -C "$CLONE" hash-object -w --stdin)"
    tree="$(printf '100644 blob %s\tclaim.json\n' "$blob" | git -C "$CLONE" mktree)"
    commit="$(git -C "$CLONE" commit-tree "$tree" -m "lock $1")"
    git -C "$CLONE" push --quiet "$BARE" "+$commit:refs/locks/$1"
}

# lock <slug> <branch> <age in seconds> [<updated age>] — a claim that old.
lock() {
    local updated=""
    [ -z "${4:-}" ] || updated=",\"updated\":\"$(iso "$4")\""
    put_lock "$1" "{\"slug\":\"$1\",\"branch\":\"$2\",\"owner\":\"o\",\"started\":\"$(iso "$3")\"$updated,\"write_set\":[\"src/a.cpp\"]}"
}

held() { git -C "$BARE" rev-parse --verify --quiet "refs/locks/$1" >/dev/null; }
gone() { ! held "$1"; }
no_row() { [ ! -s "$PLAN_LOCK_RELEASES_LEDGER" ]; }

abandoned() {
    run bash -c 'cd "$1" && shift && bash "$@"' _ "$CLONE" "$SCRIPT" "$@"
}

@test "branch gone and 15 days old: the lock is logged and deleted" {
    lock old-lock claude/gone $((15 * DAY))
    local sha
    sha="$(git -C "$BARE" rev-parse refs/locks/old-lock)"
    abandoned old-lock
    [ "$status" -eq 0 ]
    gone old-lock
    [ "$(wc -l < "$PLAN_LOCK_RELEASES_LEDGER")" -eq 1 ]
    jq -e --arg sha "$sha" '.slug == "old-lock" and .branch == "claude/gone" and .sha == $sha
        and .age_days == 15 and .claim.write_set == ["src/a.cpp"] and .schema == 1' "$PLAN_LOCK_RELEASES_LEDGER"
}

@test "the branch still exists on the remote: kept, however old" {
    git -C "$SANDBOX/seed" push --quiet "$BARE" HEAD:refs/heads/claude/alive
    lock alive-lock claude/alive $((90 * DAY))
    abandoned alive-lock
    [ "$status" -eq 1 ]
    [[ "$output" == *"claude/alive"*"still exists"* ]]
    held alive-lock
    no_row
}

@test "the branch exists only in this checkout (never pushed): kept" {
    git -C "$CLONE" branch claude/local-only
    lock local-lock claude/local-only $((90 * DAY))
    abandoned local-lock
    [ "$status" -eq 1 ]
    [[ "$output" == *"still exists"* ]]
    held local-lock
    no_row
}

@test "the branch exists on another configured remote (a fork): kept" {
    git init --quiet --bare "$SANDBOX/fork.git"
    git -C "$SANDBOX/seed" push --quiet "$SANDBOX/fork.git" HEAD:refs/heads/claude/forked
    git -C "$CLONE" remote add fork "$SANDBOX/fork.git"
    lock fork-lock claude/forked $((90 * DAY))
    abandoned fork-lock
    [ "$status" -eq 1 ]
    [[ "$output" == *"still exists on fork"* ]]
    held fork-lock
    no_row
}

@test "the branch exists only at a remote's separate push URL: kept" {
    git init --quiet --bare "$SANDBOX/pushed.git"
    git init --quiet --bare "$SANDBOX/fork.git"
    git -C "$SANDBOX/seed" push --quiet "$SANDBOX/pushed.git" HEAD:refs/heads/claude/pushed
    git -C "$CLONE" remote add fork "$SANDBOX/fork.git"
    git -C "$CLONE" remote set-url --push fork "$SANDBOX/pushed.git"
    lock push-lock claude/pushed $((90 * DAY))
    abandoned push-lock
    [ "$status" -eq 1 ]
    [[ "$output" == *"still exists on fork (push URL)"* ]]
    held push-lock
    no_row
}

@test "a remote whose URL reads like its name is still asked: kept" {
    git init --quiet --bare "$CLONE/fork"
    git -C "$SANDBOX/seed" push --quiet "$CLONE/fork" HEAD:refs/heads/claude/beside
    git -C "$CLONE" remote add fork fork
    lock beside-lock claude/beside $((90 * DAY))
    abandoned beside-lock
    [ "$status" -eq 1 ]
    [[ "$output" == *"still exists on fork"* ]]
    held beside-lock
    no_row
}

@test "the user's own SSH command is not overridden" {
    lock old-lock claude/gone $((15 * DAY))
    mkdir "$SANDBOX/bin"
    cat > "$SANDBOX/bin/git" <<STUB
#!/usr/bin/env bash
[ -z "\${GIT_SSH_COMMAND+x}" ] || { echo "GIT_SSH_COMMAND was set" >&2; exit 128; }
exec "$(command -v git)" "\$@"
STUB
    chmod +x "$SANDBOX/bin/git"
    unset GIT_SSH_COMMAND
    PATH="$SANDBOX/bin:$PATH" abandoned old-lock
    [ "$status" -eq 0 ]
    gone old-lock
}

@test "another configured remote does not answer: kept" {
    git -C "$CLONE" remote add fork "$SANDBOX/nowhere.git"
    lock fork-lock claude/gone $((90 * DAY))
    abandoned fork-lock
    [ "$status" -eq 3 ]
    [[ "$output" == *"fork did not answer"*"cannot be checked"* ]]
    held fork-lock
    no_row
}

@test "the branch is checked out in a worktree but has no commit yet: kept" {
    git -C "$CLONE" checkout --quiet --orphan claude/unborn
    lock unborn-lock claude/unborn $((90 * DAY))
    abandoned unborn-lock
    [ "$status" -eq 1 ]
    [[ "$output" == *"still exists"* ]]
    held unborn-lock
    no_row
}

@test "just under 14 days old: kept" {
    lock young-lock claude/gone $((14 * DAY - 600))
    abandoned young-lock
    [ "$status" -eq 1 ]
    [[ "$output" == *"14"* ]]
    held young-lock
    no_row
}

@test "exactly past 14 days: deleted" {
    lock edge-lock claude/gone $((14 * DAY + 5))
    abandoned edge-lock
    [ "$status" -eq 0 ]
    gone edge-lock
}

@test "an old claim that was updated recently: kept" {
    lock bumped-lock claude/gone $((60 * DAY)) $((2 * DAY))
    abandoned bumped-lock
    [ "$status" -eq 1 ]
    held bumped-lock
    no_row
}

@test "no readable age: kept" {
    put_lock ageless-lock '{"slug":"ageless-lock","branch":"claude/gone","write_set":[]}'
    abandoned ageless-lock
    [ "$status" -eq 1 ]
    [[ "$output" == *"age"* ]]
    held ageless-lock
    put_lock ageless-lock '{"slug":"ageless-lock","branch":"claude/gone","started":"yesterday"}'
    abandoned ageless-lock
    [ "$status" -eq 1 ]
    held ageless-lock
    no_row
}

@test "one unreadable timestamp keeps the lock, whatever the other says" {
    local v
    for v in 12/24/2026 2026-12-01T00:00:00 7; do
        put_lock mixed-lock "{\"slug\":\"mixed-lock\",\"branch\":\"claude/gone\",\"started\":\"$(iso $((60 * DAY)))\",\"updated\":\"$v\"}"
        abandoned mixed-lock
        [ "$status" -eq 1 ]
        [[ "$output" == *"age"* ]]
        held mixed-lock
    done
    no_row
}

@test "a claim that is not JSON: kept" {
    put_lock broken-lock 'not json'
    abandoned broken-lock
    [ "$status" -eq 1 ]
    held broken-lock
    no_row
}

@test "a missing, detached or malformed branch name cannot be checked: kept" {
    local b
    for b in "" detached "bad..name" "ends/" "claude/*" HEAD @ refs/heads/develop origin/develop; do
        lock odd-lock "$b" $((90 * DAY))
        abandoned odd-lock
        [ "$status" -eq 1 ]
        [[ "$output" == *"cannot be checked"* ]]
        held odd-lock
    done
    no_row
}

@test "the remote answers for the lock but not for its branch: kept" {
    lock dark-lock claude/gone $((90 * DAY))
    mkdir "$SANDBOX/bin"
    cat > "$SANDBOX/bin/git" <<STUB
#!/usr/bin/env bash
case "\$*" in *ls-remote*refs/heads/*) exit 128 ;; esac
exec "$(command -v git)" "\$@"
STUB
    chmod +x "$SANDBOX/bin/git"
    PATH="$SANDBOX/bin:$PATH" abandoned dark-lock
    [ "$status" -eq 3 ]
    [[ "$output" == *"cannot be checked"* ]]
    held dark-lock
    no_row
}

@test "an unreachable remote is an error, never 'nothing to delete'" {
    lock some-lock claude/gone $((90 * DAY))
    git -C "$CLONE" remote set-url origin "$SANDBOX/nowhere.git"
    abandoned some-lock
    [ "$status" -eq 3 ]
    held some-lock
    no_row
}

@test "a lock that is not on the remote is a clean no-op" {
    abandoned never-claimed
    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing to delete"* ]]
    no_row
}

@test "the log cannot be written: the lock is kept" {
    lock old-lock claude/gone $((15 * DAY))
    mkdir "$SANDBOX/dir"
    PLAN_LOCK_RELEASES_LEDGER="$SANDBOX/dir" abandoned old-lock
    [ "$status" -eq 2 ]
    held old-lock
}

@test "re-claimed between the read and the delete: the new claim survives" {
    lock old-lock claude/gone $((15 * DAY))
    # A git that moves the lock right before the delete is pushed.
    mkdir "$SANDBOX/bin"
    cat > "$SANDBOX/bin/git" <<STUB
#!/usr/bin/env bash
case "\$*" in *push*:refs/locks/old-lock*)
    "$(command -v git)" -C "$BARE" update-ref refs/locks/old-lock "\$("$(command -v git)" -C "$BARE" rev-parse refs/heads/develop)" ;;
esac
exec "$(command -v git)" "\$@"
STUB
    chmod +x "$SANDBOX/bin/git"
    PATH="$SANDBOX/bin:$PATH" abandoned old-lock
    [ "$status" -eq 1 ]
    held old-lock
}

@test "a delete the server refuses names the workflow, pinned to the lock that was checked" {
    lock old-lock claude/gone $((15 * DAY))
    local sha
    sha="$(git -C "$BARE" rev-parse refs/locks/old-lock)"
    printf '#!/bin/sh\necho "denied by ruleset" >&2\nexit 1\n' > "$BARE/hooks/pre-receive"
    chmod +x "$BARE/hooks/pre-receive"
    abandoned old-lock
    [ "$status" -eq 3 ]
    [[ "$output" == *"lock-release-dispatch.yml"*"slug=old-lock"*"expect_sha=$sha"* ]]
    held old-lock
}

@test "the remote drops between the check and the delete: exit 3 with a message" {
    lock old-lock claude/gone $((15 * DAY))
    mkdir "$SANDBOX/bin"
    # The log row exists by then: fail every remote call after it.
    cat > "$SANDBOX/bin/git" <<STUB
#!/usr/bin/env bash
case "\$1" in ls-remote|push) [ ! -s "$PLAN_LOCK_RELEASES_LEDGER" ] || exit 128 ;; esac
exec "$(command -v git)" "\$@"
STUB
    chmod +x "$SANDBOX/bin/git"
    PATH="$SANDBOX/bin:$PATH" abandoned old-lock
    [ "$status" -eq 3 ]
    [[ "$output" == *"did not go through"* ]]
    held old-lock
}

@test "another fetch in the same checkout cannot swap the lock being judged" {
    lock old-lock claude/gone $((15 * DAY))
    lock young-lock claude/gone $((1 * DAY))
    # Every fetch leaves the OTHER lock in FETCH_HEAD.
    mkdir "$SANDBOX/bin"
    cat > "$SANDBOX/bin/git" <<STUB
#!/usr/bin/env bash
"$(command -v git)" "\$@"; rc=\$?
case "\$1" in fetch) "$(command -v git)" fetch --quiet origin refs/locks/old-lock ;; esac
exit \$rc
STUB
    chmod +x "$SANDBOX/bin/git"
    PATH="$SANDBOX/bin:$PATH" abandoned --check young-lock
    [ "$status" -eq 1 ]
    [[ "$output" == *"less than 14 days"* ]]
}

@test "--check reports and changes nothing" {
    lock old-lock claude/gone $((15 * DAY))
    abandoned --check old-lock
    [ "$status" -eq 0 ]
    [[ "$output" == *"may be deleted"* ]]
    held old-lock
    no_row
}

@test "usage errors: no slug, two slugs, a bad slug, an unknown flag, the p4 backend" {
    abandoned
    [ "$status" -eq 2 ]
    abandoned a b
    [ "$status" -eq 2 ]
    abandoned '../develop'
    [ "$status" -eq 2 ]
    abandoned --force old-lock
    [ "$status" -eq 2 ]
    SMATCHET_LOCK_BACKEND=p4-counter abandoned old-lock
    [ "$status" -eq 2 ]
    no_row
}
