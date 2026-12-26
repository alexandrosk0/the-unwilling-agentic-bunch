#!/usr/bin/env bats
# tests/bats/merge_snapshot_holes.bats
# ----------------------------------------------------------------------------
# Bats tests for agents/scripts/core/merge-snapshot-holes.sh — the SessionStart
# detector for merges with no merge-snapshot ledger row while git-janitor can
# still backfill them (process/2026-08-18-merge-snapshot-ledger-28-pr-hole).
#
# Stubs `gh` on PATH: `gh api repos/<r>/pulls?...&page=N` prints
# $HOLES_DATA/page_N.json (else []), and every call is logged to
# $HOLES_DATA/gh.log. The ledger is a fixture file via MERGE_SNAPSHOT_LEDGER
# (the appender's own seam), and "now" is pinned with
# MERGE_SNAPSHOT_HOLES_NOW_EPOCH = 2026-10-04T12:00:00Z.
#
# The tail of the file pins merge-snapshot-append.sh's gatesVerdict token
# check, the ledger's writer-side contract.
#
# Requires: bash, jq (on PATH), bats.
# ----------------------------------------------------------------------------

# Empty until set: teardown deletes them, also when setup skips or fails.
HOLES_DATA=""
STUB_BIN_DIR=""

setup() {
    REPO_ROOT="$(git rev-parse --show-toplevel)"
    export REPO_ROOT
    SCRIPT="$REPO_ROOT/agents/scripts/core/merge-snapshot-holes.sh"
    export SCRIPT

    HOLES_DATA="$(mktemp -d)"
    export HOLES_DATA
    export REPO="test/repo"
    export MERGE_SNAPSHOT_LEDGER="$HOLES_DATA/ledger.jsonl"
    : > "$MERGE_SNAPSHOT_LEDGER"
    export MERGE_SNAPSHOT_HOLES_NOW_EPOCH=1791115200   # 2026-10-04T12:00:00Z
    unset SMATCHET_JANITOR_SNAPSHOT_MAX_AGE_HOURS MERGE_SNAPSHOT_HOLES_BASE
    unset MERGE_SNAPSHOT_HOLES_PER_PAGE MERGE_SNAPSHOT_HOLES_MAX_PAGES

    STUB_BIN_DIR="$(mktemp -d)"
    export STUB_BIN_DIR
    cat > "$STUB_BIN_DIR/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HOLES_DATA/gh.log"
case "$1" in
    auth) exit 0 ;;
    api)
        if [ -n "${STUB_GH_FAIL:-}" ]; then
            echo "HTTP 504: 504 Gateway Timeout (https://api.github.com/repos/x)" >&2
            exit 1
        fi
        page="${2##*page=}"; page="${page%%&*}"
        if [ -f "$HOLES_DATA/page_${page}.json" ]; then cat "$HOLES_DATA/page_${page}.json"; else echo '[]'; fi
        exit 0 ;;
esac
echo "stub-gh: unhandled args: $*" >&2
exit 99
STUB
    chmod +x "$STUB_BIN_DIR/gh"
    PATH="$STUB_BIN_DIR:$PATH"
    export PATH
}

teardown() {
    rm -rf "$HOLES_DATA" "$STUB_BIN_DIR"
}

# page <n> — write the page-N fixture from stdin (a JSON array of pulls).
page() { cat > "$HOLES_DATA/page_$1.json"; }

@test "--selftest passes" {
    run bash "$SCRIPT" --selftest
    [ "$status" -eq 0 ]
    [[ "$output" == *"merge-snapshot-holes --selftest: PASS"* ]]
}

@test "an in-window merge with no ledger row is a hole; one with a row is not" {
    page 1 <<'JSON'
[{"number":2301,"merged_at":"2026-10-04T11:30:00Z","updated_at":"2026-10-04T11:30:05Z"},
 {"number":2300,"merged_at":"2026-10-04T09:00:00Z","updated_at":"2026-10-04T09:00:05Z"}]
JSON
    echo '{"pr":2300,"mergeCommit":"m2300","gates":"GATES_PASSED","mergeActor":"orchestrator-automerge","schema":2}' > "$MERGE_SNAPSHOT_LEDGER"
    run bash "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"merge-snapshot hole: PR #2301 merged 2026-10-04T11:30:00Z — no ledger row (backfill window 6h)"* ]]
    [[ "$output" != *"PR #2300"* ]]
}

@test "a merge older than the backfill window is not reported (permanent hole, not repairable)" {
    page 1 <<'JSON'
[{"number":2290,"merged_at":"2026-10-04T05:59:59Z","updated_at":"2026-10-04T06:10:00Z"}]
JSON
    run bash "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #2290"* ]]
    [[ "$output" == *"no ledger holes among the 0 PR(s) merged into develop in the last 6h"* ]]
}

@test "SMATCHET_JANITOR_SNAPSHOT_MAX_AGE_HOURS (the janitor's own knob) sets the window" {
    page 1 <<'JSON'
[{"number":2280,"merged_at":"2026-10-04T03:00:00Z","updated_at":"2026-10-04T03:00:05Z"}]
JSON
    export SMATCHET_JANITOR_SNAPSHOT_MAX_AGE_HOURS=12
    run bash "$SCRIPT" --list
    [[ "$output" == *"merge-snapshot hole: PR #2280"* ]]
    [[ "$output" == *"(backfill window 12h)"* ]]
    export SMATCHET_JANITOR_SNAPSHOT_MAX_AGE_HOURS=2
    run bash "$SCRIPT" --list
    [[ "$output" != *"PR #2280"* ]]
}

@test "a closed-unmerged PR (merged_at null) is never a hole" {
    page 1 <<'JSON'
[{"number":2270,"merged_at":null,"updated_at":"2026-10-04T11:00:00Z"}]
JSON
    run bash "$SCRIPT" --list
    [[ "$output" != *"PR #2270"* ]]
    [[ "$output" == *"no ledger holes"* ]]
}

@test "--nudge is silent when nothing is owed" {
    page 1 <<'JSON'
[{"number":2260,"merged_at":"2026-10-04T11:00:00Z","updated_at":"2026-10-04T11:00:05Z"}]
JSON
    echo '{"pr":2260,"mergeCommit":"m"}' > "$MERGE_SNAPSHOT_LEDGER"
    run bash "$SCRIPT" --nudge
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "--nudge prints a SessionStart block naming the hole and the repair" {
    page 1 <<'JSON'
[{"number":2250,"merged_at":"2026-10-04T11:00:00Z","updated_at":"2026-10-04T11:00:05Z"}]
JSON
    run bash "$SCRIPT" --nudge
    [ "$status" -eq 0 ]
    [[ "$output" == *"## === merge-snapshot holes (1) ==="* ]]
    [[ "$output" == *"  - PR #2250 merged 2026-10-04T11:00:00Z"* ]]
    [[ "$output" == *"git-janitor.sh --post-merge <N>"* ]]
}

@test "a failed fetch says window NOT scanned (stderr) and never prints the clean line" {
    export STUB_GH_FAIL=1
    run bash "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"merged-PR fetch failed (HTTP 504: 504 Gateway Timeout"*"window NOT scanned"* ]]
    [[ "$output" != *"no ledger holes"* ]]
    run bash "$SCRIPT" --nudge
    [ "$status" -eq 0 ]
    [[ "$output" == *"NOT scanned"* ]]
    [[ "$output" != *"=== merge-snapshot holes"* ]]
}

@test "queries the REST pulls endpoint for the configured base branch (no GraphQL)" {
    run bash "$SCRIPT" --list
    [ "$status" -eq 0 ]
    grep -q '^api repos/test/repo/pulls?state=closed&base=develop&sort=updated&direction=desc&per_page=100&page=1$' "$HOLES_DATA/gh.log"
    # Counted, not `! grep`: bats ignores a negated status anywhere but the
    # last line of a test, which made these absence checks no-ops.
    [ "$(grep -c 'graphql' "$HOLES_DATA/gh.log")" -eq 0 ]
    export MERGE_SNAPSHOT_HOLES_BASE=main
    run bash "$SCRIPT" --list
    grep -q 'base=main&' "$HOLES_DATA/gh.log"
}

@test "pages until a page predates the window, bounded by MAX_PAGES" {
    export MERGE_SNAPSHOT_HOLES_PER_PAGE=2
    page 1 <<'JSON'
[{"number":2244,"merged_at":"2026-10-04T11:00:00Z","updated_at":"2026-10-04T11:00:05Z"},
 {"number":2243,"merged_at":null,"updated_at":"2026-10-04T10:00:00Z"}]
JSON
    page 2 <<'JSON'
[{"number":2242,"merged_at":"2026-10-04T08:00:00Z","updated_at":"2026-10-04T08:00:05Z"},
 {"number":2241,"merged_at":"2026-10-03T08:00:00Z","updated_at":"2026-10-03T08:00:05Z"}]
JSON
    page 3 <<'JSON'
[{"number":2240,"merged_at":"2026-10-04T10:30:00Z","updated_at":"2026-10-02T00:00:00Z"}]
JSON
    run bash "$SCRIPT" --list
    [[ "$output" == *"PR #2244"* ]]
    [[ "$output" == *"PR #2242"* ]]
    [[ "$output" != *"PR #2241"* ]]
    # page 2's oldest updated_at predates the cutoff → page 3 is never fetched.
    # Anchored on `&page=N$`: with PER_PAGE=2 every URL carries `per_page=2`,
    # so a bare 'page=2' matches page 1 too (the old `! grep` hid that).
    grep -q '&page=2$' "$HOLES_DATA/gh.log"
    [ "$(grep -c '&page=3$' "$HOLES_DATA/gh.log")" -eq 0 ]
    # and MAX_PAGES=1 stops after the first page.
    : > "$HOLES_DATA/gh.log"
    export MERGE_SNAPSHOT_HOLES_MAX_PAGES=1
    run bash "$SCRIPT" --list
    grep -q '&page=1$' "$HOLES_DATA/gh.log"
    [ "$(grep -c '&page=2$' "$HOLES_DATA/gh.log")" -eq 0 ]
    [[ "$output" != *"PR #2242"* ]]
}

@test "unresolvable repo / gh missing degrades to an advisory skip (exit 0)" {
    unset REPO
    run bash "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipped (advisory)"* ]]
    run bash "$SCRIPT" --nudge
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "with no ledger seam the ledger is read from the host tree (PROJECT_ROOT), not the layer" {
    # In a host checkout this script lives in agent-layer/, and the ledger is host
    # content: project-config.sh's PROJECT_ROOT names the tree to read it from.
    local host="$HOLES_DATA/host"
    mkdir -p "$host/docs/self-improvement"
    git init -q "$host"
    echo '{"pr":2310,"mergeCommit":"m2310","gates":"GATES_PASSED","mergeActor":"orchestrator-automerge","schema":2}' \
        > "$host/docs/self-improvement/merge-snapshots.jsonl"
    page 1 <<'JSON'
[{"number":2311,"merged_at":"2026-10-04T11:30:00Z","updated_at":"2026-10-04T11:30:05Z"},
 {"number":2310,"merged_at":"2026-10-04T11:00:00Z","updated_at":"2026-10-04T11:00:05Z"}]
JSON
    unset MERGE_SNAPSHOT_LEDGER
    PROJECT_ROOT="$host" SMATCHET_PROJECT_ROOT_OVERRIDE=1 run bash "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"merge-snapshot hole: PR #2311 "* ]]
    [[ "$output" != *"PR #2310"* ]]
}

# stranded_host — a host repo whose origin/develop ledger holds #1, and a linked worktree
# ($HOLES_DATA/wt) whose uncommitted ledger adds #2 and a half-written line.
stranded_host() {
    HOST="$HOLES_DATA/host"
    local l=docs/self-improvement/merge-snapshots.jsonl
    git init -q -b develop "$HOST"
    git -C "$HOST" config user.email t@t
    git -C "$HOST" config user.name t
    mkdir -p "$HOST/docs/self-improvement"
    echo '{"pr":1,"mergeCommit":"aaa1"}' > "$HOST/$l"
    git -C "$HOST" add -A
    git -C "$HOST" commit -qm base
    git -C "$HOST" update-ref refs/remotes/origin/develop HEAD
    git -C "$HOST" worktree add -q -b feat "$HOLES_DATA/wt"
    WT_LEDGER="$HOLES_DATA/wt/$l"
    printf '%s\n' '{"pr":2,"mer' '{"pr":2,"mergeCommit":"bbb2"}' >> "$WT_LEDGER"
    unset MERGE_SNAPSHOT_LEDGER
    export PROJECT_ROOT="$HOST" SMATCHET_PROJECT_ROOT_OVERRIDE=1
}

@test "a row only a worktree's uncommitted ledger holds is reported as stranded, without the network" {
    stranded_host
    STUB_GH_FAIL=1 run bash "$SCRIPT" --nudge
    [ "$status" -eq 0 ]
    [[ "$output" == *"merge-snapshot rows not on develop (1)"* ]]
    [[ "$output" == *"PR #2 (bbb2) — row only in "*"/wt/docs/self-improvement/merge-snapshots.jsonl"* ]]
    [[ "$output" != *"PR #1 "* ]]
}

# rolling_row <row> — add that row to $HOST's origin/chore/ledger-rows only.
rolling_row() {
    git -C "$HOST" switch -qc rolling
    echo "$1" >> "$HOST/docs/self-improvement/merge-snapshots.jsonl"
    git -C "$HOST" commit -qam rolling
    git -C "$HOST" update-ref refs/remotes/origin/chore/ledger-rows HEAD
    git -C "$HOST" switch -q develop
}

@test "a row pushed to the rolling ledger branch is not stranded" {
    stranded_host
    printf '%s\n' '{"pr":1,"mergeCommit":"aaa1"}' '{"pr":2,"mergeCommit":"bbb2"}' > "$WT_LEDGER"
    run bash "$SCRIPT" --stranded "$HOLES_DATA/wt"
    [ "$status" -eq 3 ]
    rolling_row '{"pr":2,"mergeCommit":"bbb2"}'
    run bash "$SCRIPT" --stranded "$HOLES_DATA/wt"
    [ "$status" -eq 0 ]
}

@test "a row only on the rolling ledger branch is not a hole" {
    stranded_host
    echo '[{"number":21,"merged_at":"2026-10-04T11:00:00Z","updated_at":"2026-10-04T11:00:05Z"},
           {"number":22,"merged_at":"2026-10-04T11:00:00Z","updated_at":"2026-10-04T11:00:05Z"}]' > "$HOLES_DATA/page_1.json"
    run bash "$SCRIPT" --list
    [[ "$output" == *"hole: PR #21 "* ]]
    rolling_row '{"pr":21,"mergeCommit":"ccc3"}'
    run bash "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"hole: PR #22 "* ]]
    [[ "$output" != *"hole: PR #21 "* ]]
}

@test "one malformed row on develop does not hide the stranded ones" {
    stranded_host
    printf '%s\n' '{"pr":7,"bad' >> "$HOST/docs/self-improvement/merge-snapshots.jsonl"
    git -C "$HOST" commit -qam bad
    git -C "$HOST" update-ref refs/remotes/origin/develop HEAD
    run bash "$SCRIPT" --stranded "$HOST"
    [ "$status" -eq 0 ]
    run bash "$SCRIPT" --stranded "$HOLES_DATA/wt"
    [ "$status" -eq 3 ]
}

@test "--stranded <worktree>: exit 3 when it holds a stranded row, 0 when it does not, 4 when unknown" {
    stranded_host
    run bash "$SCRIPT" --stranded "$HOLES_DATA/wt"
    [ "$status" -eq 3 ]
    [[ "$output" == *"PR #2 (bbb2)"* ]]
    run bash "$SCRIPT" --stranded "$HOST"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    # A relative path, a subdirectory and the ledger seam still read that worktree.
    cd "$HOLES_DATA/wt/docs"
    run bash "$SCRIPT" --stranded .
    [ "$status" -eq 3 ]
    MERGE_SNAPSHOT_LEDGER="$HOST/x" run bash "$SCRIPT" --stranded ..
    [ "$status" -eq 3 ]
    # A row it cannot read, or a path that is no worktree, is unknown and never "none".
    sed -i.bak '/bbb2/d' "$WT_LEDGER"
    run bash "$SCRIPT" --stranded "$HOLES_DATA/wt"
    [ "$status" -eq 4 ]
    [[ "$output" == *"does not parse"* ]]
    run bash "$SCRIPT" --stranded "$HOLES_DATA/absent"
    [ "$status" -eq 4 ]
    git -C "$HOST" update-ref -d refs/remotes/origin/develop
    # Nothing to lose in a worktree without a ledger, whatever develop holds.
    mv "$WT_LEDGER" "$WT_LEDGER.off"
    run bash "$SCRIPT" --stranded "$HOLES_DATA/wt"
    [ "$status" -eq 0 ]
    mv "$WT_LEDGER.off" "$WT_LEDGER"
    run bash "$SCRIPT" --stranded "$HOLES_DATA/wt"
    [ "$status" -eq 4 ]
}

@test "the SessionStart template wires --nudge" {
    # The template launches SessionStart scripts through layer-run.sh: `layer-run.sh" agents/scripts/core/<script> --nudge`.
    grep -q 'agents/scripts/core/merge-snapshot-holes.sh --nudge' "$REPO_ROOT/docs/harness/claude-code/settings.json.tmpl"
}

@test "a GATES_SKIPPED or unfamiliar-verdict row is a row, not a hole (the detector never reads the verdict)" {
    page 1 <<'JSON'
[{"number":2251,"merged_at":"2026-10-04T11:00:00Z","updated_at":"2026-10-04T11:00:05Z"},
 {"number":2250,"merged_at":"2026-10-04T10:00:00Z","updated_at":"2026-10-04T10:00:05Z"}]
JSON
    printf '%s\n' '{"pr":2251,"mergeCommit":"m1","gates":"GATES_SKIPPED"}' \
        '{"pr":2250,"mergeCommit":"m0","gates":"GATES_FUTURE_TOKEN"}' > "$MERGE_SNAPSHOT_LEDGER"
    run bash "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" != *"merge-snapshot hole"* ]]
    [[ "$output" == *"no ledger holes"* ]]
}

# ---------- merge-snapshot-append.sh: the gatesVerdict token check ----------
# The appender shares this file's ledger seam (MERGE_SNAPSHOT_LEDGER), so its
# verdict-token validation is pinned here beside the ledger's other reader.

append_row() {
    SNAPSHOT_REQUIRED_CONTEXTS="" bash "$REPO_ROOT/agents/scripts/core/merge-snapshot-append.sh" "$@"
}

@test "append: GATES_SKIPPED is a canonical verdict (written, no WARN)" {
    run append_row 2401 m2401 h2401 GATES_SKIPPED "" "" orchestrator-automerge
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(jq -r '.gates' "$MERGE_SNAPSHOT_LEDGER")" = "GATES_SKIPPED" ]
}

@test "append: a malformed verdict is refused (exit 2, no row)" {
    run append_row 2402 m2402 h2402 gates_passed "" "" orchestrator
    [ "$status" -eq 2 ]
    [[ "$output" == *"UPPER_SNAKE token"* ]]
    run append_row 2402 m2402 h2402 "GATES PASSED" "" "" orchestrator
    [ "$status" -eq 2 ]
    [ ! -s "$MERGE_SNAPSHOT_LEDGER" ]
}

@test "append: a well-formed unknown verdict is written with a WARN (fail open: a row beats a hole)" {
    run append_row 2403 m2403 h2403 GATES_SOMETHING_NEW "" "" orchestrator
    [ "$status" -eq 0 ]
    [[ "$output" == *"not a canonical token"* ]]
    [ "$(jq -r '.gates' "$MERGE_SNAPSHOT_LEDGER")" = "GATES_SOMETHING_NEW" ]
}

@test "append: --selftest passes (covers the verdict check)" {
    run bash "$REPO_ROOT/agents/scripts/core/merge-snapshot-append.sh" --selftest
    [ "$status" -eq 0 ]
    [[ "$output" == *"merge-snapshot-append --selftest: PASS"* ]]
}
