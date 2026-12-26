#!/usr/bin/env bats
# tests/bats/postmortem_owed.bats
# ----------------------------------------------------------------------------
# Bats tests for agents/scripts/core/postmortem-owed.sh — the gate-escape
# detector. Covers the three signal-cleanup fixes (backlog tooling.md):
#   1. postmortem-owed-overreports-nonblocking-and-cancelled-twins (P1) — the
#      curated rollup: latest-run-per-context dedupe + terminal-verdict +
#      blocking-scope, so CANCELLED twins / advisory lanes / in-progress checks
#      no longer over-report. A CANCELLED that IS the latest run for a blocking
#      context (no later SUCCESS) owes (perf-pr-fast cancelled-escape, #1566).
#   2. postmortem-owed-moot-override-false-positive (P2) — a non-load-bearing
#      override (its gate passed anyway) owes no postmortem.
#   3. postmortem-owed-direct-push-blindspot (P2) — trigger 4 catches PR-less
#      direct pushes to develop (commits/{sha}/pulls == 0).
#
# Stubs `gh` and `git` on PATH; drives everything through env seams the script
# exposes (POSTMORTEM_LEDGER / POSTMORTEM_REQUIRED_CONTEXTS /
# POSTMORTEM_OVERRIDE_LABELS / SNAPSHOT_LEDGER / POSTMORTEM_DIRECTPUSH_*).
# Real `jq` is used (same dependency as the script under test).
#
# Requires: bash, jq (on PATH), bats.
# ----------------------------------------------------------------------------

# Empty until set: teardown deletes them, also when setup skips or fails.
PM_DATA=""
STUB_BIN_DIR=""

setup() {
    REPO_ROOT="$(git rev-parse --show-toplevel)"
    export REPO_ROOT
    SCRIPT="$REPO_ROOT/agents/scripts/core/postmortem-owed.sh"
    export SCRIPT
    REAL_GIT="$(command -v git)"
    export REAL_GIT

    # Per-test data dir (fixtures the stubs read).
    PM_DATA="$(mktemp -d)"
    export PM_DATA

    # --- script env seams ---------------------------------------------------
    export REPO="test/repo"
    export POSTMORTEM_LEDGER="$PM_DATA/ledger.md"
    : > "$POSTMORTEM_LEDGER"                       # empty → has_entry always false
    export SNAPSHOT_LEDGER="$PM_DATA/snapshots.jsonl"
    : > "$SNAPSHOT_LEDGER"                         # empty → live fallback path
    export POSTMORTEM_REQUIRED_CONTEXTS="Test-delta gate,Windows + MSVC,Perf PR-fast (windows-2022)"
    export POSTMORTEM_OVERRIDE_LABELS="tests-out-of-band perf-out-of-band cr-out-of-band coverage-out-of-band intent-out-of-band"
    export POSTMORTEM_DIRECTPUSH_SINCE="7 days ago"
    # Required-ABSENT detector OFF by default in this suite. Every fixture below is
    # a MINIMAL synthetic rollup carrying only the one or two contexts its own test
    # is about — none of them model the full POSTMORTEM_REQUIRED_CONTEXTS set above,
    # so the absence detector would (correctly, per production semantics) fire on
    # all of them and drown the signal each test is actually asserting. An absurd
    # grace makes every fixture "still inside the run-creation lag window" and so
    # not judged for absence. This is a TEST-fixture accommodation, NOT a production
    # default (production default is 3600s, exercised live) — the § required-absent
    # tests below opt back in with POSTMORTEM_ABSENT_GRACE_SECONDS=0.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=99999999999

    # --- fixture defaults (tests overwrite as needed) -----------------------
    export PM_PRLIST_FIXTURE="$PM_DATA/prlist.json"
    echo '[]' > "$PM_PRLIST_FIXTURE"              # no merged PRs by default
    : > "$PM_DATA/gitlog_revert.txt"              # no reverts
    : > "$PM_DATA/gitlog_directpush.txt"          # no commits

    # --- stub gh ------------------------------------------------------------
    STUB_BIN_DIR="$(mktemp -d)"
    export STUB_BIN_DIR
    cat > "$STUB_BIN_DIR/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
    auth) exit 0 ;;
    repo)
        # `gh repo view --json nameWithOwner --jq .nameWithOwner` (resolve-repo.sh).
        # Emit $STUB_REPO_SLUG when set; otherwise fail (unresolvable) so the
        # advisory degrade path can be exercised with REPO unset.
        if [ -n "${STUB_REPO_SLUG:-}" ]; then echo "$STUB_REPO_SLUG"; exit 0; fi
        exit 1 ;;
    pr)
        case "${2:-}" in
            list)
                f=""; lim=""; prev=""
                for a in "$@"; do
                    case "$prev" in --jq) f="$a" ;; --limit) lim="$a" ;; esac
                    prev="$a"
                done
                # Failure seams (postmortem-owed-graphql-504-reads-as-clean):
                # STUB_PRLIST_FAIL = stderr text for an unconditional exit 1;
                # STUB_PRLIST_FAIL_ABOVE = 504 only while --limit exceeds it.
                printf '%s\n' "$lim" >> "$PM_DATA/prlist_limits.log"
                if [ -n "${STUB_PRLIST_FAIL:-}" ]; then echo "$STUB_PRLIST_FAIL" >&2; exit 1; fi
                if [ -n "${STUB_PRLIST_FAIL_ABOVE:-}" ] && [ "$lim" -gt "$STUB_PRLIST_FAIL_ABOVE" ]; then
                    echo "HTTP 504: 504 Gateway Timeout (https://api.github.com/graphql)" >&2
                    exit 1
                fi
                if [ -n "$f" ]; then jq -r "$f" "$PM_PRLIST_FIXTURE"; else cat "$PM_PRLIST_FIXTURE"; fi
                exit 0 ;;
            view)
                pr="$3"; fields=""; jqf=""; prev=""
                for a in "$@"; do
                    case "$prev" in --json) fields="$a" ;; --jq) jqf="$a" ;; esac
                    prev="$a"
                done
                case "$fields" in
                    files)             src="$PM_DATA/files_${pr}.json" ;;
                    statusCheckRollup) src="$PM_DATA/rollup_${pr}.json" ;;
                    *)                 src="" ;;
                esac
                if [ -z "$src" ] || [ ! -f "$src" ]; then
                    case "$fields" in
                        files)             src="$PM_DATA/_empty_files.json"; echo '{"files":[]}' > "$src" ;;
                        statusCheckRollup) src="$PM_DATA/_empty_rollup.json"; echo '{"statusCheckRollup":[]}' > "$src" ;;
                        *)                 echo "{}" ; exit 0 ;;
                    esac
                fi
                if [ -n "$jqf" ]; then jq -r "$jqf" "$src"; else cat "$src"; fi
                exit 0 ;;
        esac ;;
    api)
        path="$2"; [ "$path" = "--paginate" ] && path="$3"
        case "$path" in
            # Workflow-run creation time (post-merge-only red-check probe):
            # run_<id>.txt holds created_at; a missing file fails like a 404.
            */actions/runs/*)
                id="${path##*/actions/runs/}"
                printf '%s\n' "$id" >> "$PM_DATA/run_lookups.log"
                if [ -f "$PM_DATA/run_${id}.txt" ]; then
                    case "$*" in
                        *run_attempt*) echo "$(cat "$PM_DATA/run_${id}.txt") $(cat "$PM_DATA/run_${id}_attempt.txt" 2>/dev/null || echo 1)" ;;
                        *) cat "$PM_DATA/run_${id}.txt" ;;
                    esac
                    exit 0
                fi
                echo '{"message":"Not Found"}'
                exit 1 ;;
            # cr-context-not-green exemption probes (REST). Defaults model an
            # ordinary human code PR; prfiles_<n>.txt / prmeta_<n>.txt override
            # with the already-jq-filtered output ("<login> <head-ref>").
            */pulls/*/files*)
                pr="${path#*/pulls/}"; pr="${pr%%/*}"
                if [ -f "$PM_DATA/prfiles_${pr}.txt" ]; then cat "$PM_DATA/prfiles_${pr}.txt"; else echo "Source/Core/src/Feature.cpp"; fi
                exit 0 ;;
            # CR findings status history (cr_ruling_at_merge). The head sha of PR
            # <n> is head<n>; statuses_<n>.json overrides the history, which by
            # default is the StatusContexts of the PR's own rollup fixture.
            # STUB_STATUSES_FAIL makes the history unreadable.
            */commits/head*/statuses*)
                [ -n "${STUB_STATUSES_FAIL:-}" ] && { echo "HTTP 502" >&2; exit 1; }
                pr="${path#*/commits/head}"; pr="${pr%%/*}"
                jqf=""; prev=""
                for a in "$@"; do [ "$prev" = "--jq" ] && jqf="$a"; prev="$a"; done
                if [ -f "$PM_DATA/statuses_${pr}.json" ]; then
                    jq -r "$jqf" "$PM_DATA/statuses_${pr}.json"
                else
                    jq --argjson n "$pr" '[.[] | select(.number == $n) | .statusCheckRollup[]?
                        | select(.__typename == "StatusContext")
                        | {context, state: (.state | ascii_downcase),
                           created_at: (.createdAt // .startedAt // null), description: "fixture"}]
                        | reverse' "$PM_PRLIST_FIXTURE" | jq -r "$jqf"
                fi
                exit 0 ;;
            */pulls/*)
                pr="${path##*/pulls/}"
                case "$*" in *".head.sha"*) echo "head$pr"; exit 0 ;; esac
                if [ -f "$PM_DATA/prmeta_${pr}.txt" ]; then cat "$PM_DATA/prmeta_${pr}.txt"; else echo "someone feature/branch"; fi
                exit 0 ;;
        esac
        sha="${path#*/commits/}"; sha="${sha%/pulls}"
        cntfile="$PM_DATA/pulls_${sha}.txt"
        if [ -f "$cntfile" ]; then cat "$cntfile"; else echo 1; fi
        exit 0 ;;
esac
echo "stub-gh: unhandled args: $*" >&2
exit 99
STUB
    chmod +x "$STUB_BIN_DIR/gh"

    # --- stub git (intercept `git log` + the origin/develop ledger `show`;
    #     pass everything else through) ---
    cat > "$STUB_BIN_DIR/git" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "log" ]; then
    case " $* " in
        *--grep*)      cat "$PM_DATA/gitlog_revert.txt" 2>/dev/null || true; exit 0 ;;
        *--no-merges*) cat "$PM_DATA/gitlog_directpush.txt" 2>/dev/null || true; exit 0 ;;
    esac
    exit 0
fi
if [ "${1:-}" = "show" ]; then
    case "${2:-}" in
        origin/develop:*)
            if [ -f "$PM_DATA/develop_ledger.md" ]; then cat "$PM_DATA/develop_ledger.md"; exit 0; fi
            exit 128 ;;
    esac
fi
exec "$REAL_GIT" "$@"
STUB
    chmod +x "$STUB_BIN_DIR/git"

    PATH="$STUB_BIN_DIR:$PATH"
    export PATH
}

teardown() {
    [ -n "${PM_DATA:-}" ] && rm -rf "$PM_DATA"
    [ -z "${STUB_BIN_DIR:-}" ] || rm -rf "$STUB_BIN_DIR"
}

# Write the gh-pr-list fixture from stdin (a JSON array).
prlist() { cat > "$PM_PRLIST_FIXTURE"; }

run_detector() { run bash "$SCRIPT" --list; }

# ============================================================================
# Trigger 1 — curated rollup (item 1)
# ============================================================================

@test "clean merge (all SUCCESS) owes nothing" {
    prlist <<'JSON'
[{"number":2001,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"a1"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"no gate escapes owed"* ]]
    [[ "$output" != *"PR #2001"* ]]
}

@test "CANCELLED concurrency twin beside a later SUCCESS owes nothing" {
    prlist <<'JSON'
[{"number":2002,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"a2"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"CANCELLED","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:10Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #2002"* ]]
}

@test "latest-run CANCELLED (no SUCCESS twin) on a required context owes a postmortem" {
    prlist <<'JSON'
[{"number":2003,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"a3"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"CANCELLED","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"postmortem owed: PR #2003 — red-check: Windows + MSVC"* ]]
}

@test "latest-run CANCELLED on an allow-list non-required check owes a postmortem (#1566 shape)" {
    prlist <<'JSON'
[{"number":2013,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"a13"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Fuzz smoke (windows-2022)","status":"COMPLETED","conclusion":"CANCELLED","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"postmortem owed: PR #2013 — red-check: Fuzz smoke (windows-2022)"* ]]
}

@test "advisory non-allowlist red owes nothing" {
    prlist <<'JSON'
[{"number":2004,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"a4"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Mobile — Android NDK arm64-v8a (advisory)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #2004"* ]]
}

@test "IN_PROGRESS (non-terminal) required check owes nothing" {
    prlist <<'JSON'
[{"number":2005,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"a5"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"IN_PROGRESS","conclusion":null,"startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #2005"* ]]
}

@test "required-context terminal FAILURE owes a postmortem" {
    prlist <<'JSON'
[{"number":2006,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"a6"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"postmortem owed: PR #2006 — red-check: Windows + MSVC"* ]]
}

@test "allow-list non-required (Coverage) terminal FAILURE owes a postmortem" {
    prlist <<'JSON'
[{"number":2007,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"a7"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Coverage (windows-2022 + OpenCppCoverage)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"PR #2007 — red-check: Coverage"* ]]
}

@test "ledger entry suppresses an otherwise-owed escape (dedup)" {
    echo "## RCA for PR #2006 — Windows + MSVC red" > "$POSTMORTEM_LEDGER"
    prlist <<'JSON'
[{"number":2006,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"a6"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"PR #2006"* ]]
}

@test "slash-joined combined-PR ledger heading dedups a trailing PR (#784)" {
    # One RCA covering several PRs written `PR #906/#907/#908` — the middle/trailing
    # PRs are preceded by `/`, not a comma/space. has_entry must dedup them; they
    # used to re-flag every SessionStart (the `/`-less separator class, #784).
    echo "## RCA for PR #906/#907/#908 — Windows + MSVC red" > "$POSTMORTEM_LEDGER"
    prlist <<'JSON'
[{"number":907,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"b9"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"PR #907"* ]]
}

# --- sourced-scope proof (de-dup of the blocking-scope constant) -------------
# The blocking-scope regex is SOURCED from merge-gates.sh's
# MERGE_GATES_BLOCK_ALLOWLIST_RE rather than hand-copied (#1258 drift guard).
# Under block-on-any-red the sourced scope covers every non-advisory-named
# check, so a merged-red Bucket-E now OWES; an advisory-NAMED red does not.

@test "merged-red non-required (Bucket-E UI tests) OWES a postmortem (block-on-any-red)" {
    # Was the #1258 "owes nothing" guard while Bucket-* sat off the curated
    # list. The sourced scope now blocks every non-advisory-named check, so a
    # PR merged past a red Bucket-E is a genuine gate-escape → owed. The
    # sourced-constant lock-step (the actual #1258 lesson) is still proven:
    # this expectation flipped BECAUSE the sourced constant flipped, with no
    # hand-synced copy to drift.
    prlist <<'JSON'
[{"number":2008,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"a8"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Bucket-E UI tests (Mesa headless GL)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #2008"* ]]
}

@test "merged-red advisory-NAMED check owes nothing (the block-on-any-red escape)" {
    # The one non-gating shape left: a check whose NAME carries the "advisory"
    # token. A red on it is not a gate-escape (it never gated).
    prlist <<'JSON'
[{"number":2009,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"a9"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Duplication scanner (advisory)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #2009"* ]]
}

# The All-checks-green aggregate re-derives the other checks' verdict; it is not
# an independent gate. A red aggregate on a merged head (its run raced the merge,
# or timed out) beside an otherwise-green rollup is no escape.
@test "a red All-checks-green aggregate alone owes nothing (it is not an independent gate)" {
    prlist <<'JSON'
[{"number":2014,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"a14"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"All checks green (block-on-any-red)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #2014"* ]]
    [[ "$output" == *"no gate escapes owed"* ]]
}

@test "a real red beside a red aggregate is still owed, named without the aggregate" {
    prlist <<'JSON'
[{"number":2015,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"a15"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"All checks green (block-on-any-red)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"postmortem owed: PR #2015 — red-check: Windows + MSVC"* ]]
    [[ "$output" != *"All checks green"* ]]
}

@test "a REQUIRED All-checks-green aggregate still running at merge is not never-terminal" {
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    export POSTMORTEM_REQUIRED_CONTEXTS="Windows + MSVC,All checks green (block-on-any-red)"
    prlist <<'JSON'
[{"number":2016,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"a16"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"All checks green (block-on-any-red)","status":"IN_PROGRESS","conclusion":null,"startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"PR #2016"* ]]
    [[ "$output" != *"required-never-terminal"* ]]
}

@test "allow-list is sourced from merge-gates.sh, not hand-duplicated (drift guard)" {
    # Guards the exact duplication that drifted and caused #1258: there must be a
    # `source merge-gates.sh`, and the ONLY ALLOW_LIST_RE assignment must read the
    # sourced constant (never re-hardcode the regex literal).
    run grep -cE 'source .*merge-gates\.sh' "$SCRIPT"
    [ "$status" -eq 0 ]
    run grep -nE 'ALLOW_LIST_RE=' "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *'ALLOW_LIST_RE="$MERGE_GATES_BLOCK_ALLOWLIST_RE"'* ]]
    [[ "$output" != *"Coverage"* ]]
}

# ============================================================================
# Trigger 2 — moot vs load-bearing override (item 2)
# ============================================================================

@test "moot tests-out-of-band (Test-delta gate SUCCESS + test delta) owes nothing" {
    prlist <<'JSON'
[{"number":3001,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"b1"},"labels":[{"name":"tests-out-of-band"}],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}' > "$PM_DATA/rollup_3001.json"
    echo '{"files":[{"path":"tests/Core/Foo.test.cpp"}]}' > "$PM_DATA/files_3001.json"
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #3001"* ]]
}

@test "load-bearing tests-out-of-band (Test-delta gate FAILURE) owes a postmortem" {
    prlist <<'JSON'
[{"number":3002,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"b2"},"labels":[{"name":"tests-out-of-band"}],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}' > "$PM_DATA/rollup_3002.json"
    echo '{"files":[{"path":"Source/Core/src/Tracker/X.cpp"}]}' > "$PM_DATA/files_3002.json"
    run_detector
    [[ "$output" == *"PR #3002"* ]]
    [[ "$output" == *"override: tests-out-of-band"* || "$output" == *"red-check: Test-delta gate"* ]]
}

@test "tests-out-of-band with Test-delta SUCCESS but NO test delta is load-bearing (owes)" {
    prlist <<'JSON'
[{"number":3003,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"b3"},"labels":[{"name":"tests-out-of-band"}],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}' > "$PM_DATA/rollup_3003.json"
    echo '{"files":[{"path":"Source/Core/src/Tracker/X.cpp"}]}' > "$PM_DATA/files_3003.json"
    run_detector
    [[ "$output" == *"PR #3003 — override: tests-out-of-band"* ]]
}

@test "moot perf-out-of-band (Perf PR-fast SUCCESS) owes nothing" {
    prlist <<'JSON'
[{"number":3004,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"b4"},"labels":[{"name":"perf-out-of-band"}],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}' > "$PM_DATA/rollup_3004.json"
    run_detector
    [[ "$output" != *"PR #3004"* ]]
}

@test "moot intent-out-of-band (Intent section SUCCESS) owes nothing" {
    prlist <<'JSON'
[{"number":3010,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"bi1"},"labels":[{"name":"intent-out-of-band"}],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Intent section","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"Intent section","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}' > "$PM_DATA/rollup_3010.json"
    run_detector
    [[ "$output" != *"PR #3010"* ]]
}

@test "load-bearing intent-out-of-band (Intent section FAILURE) owes a postmortem" {
    prlist <<'JSON'
[{"number":3011,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"bi2"},"labels":[{"name":"intent-out-of-band"}],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Intent section","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"Intent section","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}' > "$PM_DATA/rollup_3011.json"
    run_detector
    [[ "$output" == *"PR #3011"* ]]
    [[ "$output" == *"override: intent-out-of-band"* || "$output" == *"red-check: Intent section"* ]]
}

@test "moot cr-out-of-band (CR findings SUCCESS on its own) owes nothing" {
    # The label dismissed nothing: the required CR findings StatusContext ruled
    # green by itself. Docs-only diff — but the drop is now justified by the gate
    # verdict, not by diff scope.
    prlist <<'JSON'
[{"number":3020,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"cr1"},"labels":[{"name":"cr-out-of-band"}],
  "statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}' > "$PM_DATA/rollup_3020.json"
    echo '{"files":[{"path":"docs/notes.md"}]}' > "$PM_DATA/files_3020.json"
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #3020"* ]]
}

@test "load-bearing cr-out-of-band (CR findings wedged PENDING) owes a postmortem despite a non-Core diff (#1948 shape)" {
    # The wedge class the scope heuristic used to hide: the required CR findings
    # gate never ruled (stuck PENDING on a body-less on-head review); the label was
    # the only exit from mergeStateStatus=BLOCKED. The diff touches no Core cpp —
    # which is exactly why the old Core-scope drop swallowed it. Must owe.
    prlist <<'JSON'
[{"number":3021,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"cr2"},"labels":[{"name":"cr-out-of-band"}],
  "statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","startedAt":"2026-06-10T09:00:00Z"}]}' > "$PM_DATA/rollup_3021.json"
    echo '{"files":[{"path":"CMakeLists.txt"},{"path":"cmake/SmatchetFontAssets.cmake"}]}' > "$PM_DATA/files_3021.json"
    run_detector
    [[ "$output" == *"PR #3021 — override: cr-out-of-band"* ]]
}

# ============================================================================
# Trigger 4 — PR-less direct push (item 3)
# ============================================================================

@test "direct push (no PR backing) owes a postmortem" {
    printf 'deadbee\tfeat: sneaky direct push\n' > "$PM_DATA/gitlog_directpush.txt"
    echo 0 > "$PM_DATA/pulls_deadbee.txt"
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"commit deadbee — direct push (no PR/CI/CR)"* ]]
}

@test "commit with (#N) suffix is a squash merge, not a direct push" {
    printf 'cafe123\tfeat: normal squash merge (#1234)\n' > "$PM_DATA/gitlog_directpush.txt"
    echo 0 > "$PM_DATA/pulls_cafe123.txt"
    run_detector
    [[ "$output" != *"cafe123"* ]]
}

@test "no-(#N) commit that IS PR-backed (pulls>0) owes nothing" {
    printf 'feedfac\tdocs: archive plan\n' > "$PM_DATA/gitlog_directpush.txt"
    echo 1 > "$PM_DATA/pulls_feedfac.txt"
    run_detector
    [[ "$output" != *"feedfac"* ]]
}

@test "no-(#N) commit whose sha is a known mergeCommit skips the gh call (PR-backed)" {
    # Production shape: gh pr list gives a FULL 40-char oid; git log gives a SHORT
    # %h prefix. The shortcut must match by prefix.
    prlist <<'JSON'
[{"number":4001,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"beaded1f0123456789abcdef0123456789abcdef0"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    printf 'beaded1f\tchore: squash with non-standard subject\n' > "$PM_DATA/gitlog_directpush.txt"
    echo 0 > "$PM_DATA/pulls_beaded1f.txt"   # would flag if the merged-commit prefix shortcut failed
    run_detector
    [[ "$output" != *"beaded1f"* ]]
}

@test "direct push already in the ledger is deduped" {
    echo "## RCA for commit deadbee — direct push" > "$POSTMORTEM_LEDGER"
    printf 'deadbee\tfeat: sneaky direct push\n' > "$PM_DATA/gitlog_directpush.txt"
    echo 0 > "$PM_DATA/pulls_deadbee.txt"
    run_detector
    [[ "$output" != *"deadbee"* ]]
}

@test "direct push deduped by free-form sha mention (backtick / 'direct push <sha>')" {
    # Real ledger phrasing never says "commit <sha>" — it backticks the sha or
    # writes "PR-less direct push <sha>". has_sha_entry must still dedup it.
    printf '## 2026-06-07 · PR-less direct push 93c63d0f · model change\nCommit `93c63d0f` landed on develop.\n' > "$POSTMORTEM_LEDGER"
    printf '93c63d0f\tchore: code-review model change\n' > "$PM_DATA/gitlog_directpush.txt"
    echo 0 > "$PM_DATA/pulls_93c63d0f.txt"
    run_detector
    [[ "$output" != *"93c63d0f"* ]]
}

# ============================================================================
# Snapshot-ledger path (PRIMARY) still authoritative with the new filters
# ============================================================================

@test "snapshot ledger redChecks drives the trigger when present" {
    prlist <<'JSON'
[{"number":5001,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"c1"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"pr":5001,"mergeCommit":"c1","redChecks":["Windows + MSVC"],"overrideLabels":[]}' > "$SNAPSHOT_LEDGER"
    run_detector
    [[ "$output" == *"PR #5001"* ]]
    [[ "$output" == *"red-check: Windows + MSVC"* ]]
}

@test "snapshot GATES_SKIPPED row with empty redChecks/overrideLabels is flagged gates-skipped" {
    # A skip-gates merge records GATES_SKIPPED: no gate evaluated the head, so
    # its empty redChecks is "nothing was checked", never "ledger says clean".
    prlist <<'JSON'
[{"number":5011,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"c11"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"pr":5011,"mergeCommit":"c11","gates":"GATES_SKIPPED","redChecks":[],"overrideLabels":[]}' > "$SNAPSHOT_LEDGER"
    run_detector
    [[ "$output" == *"PR #5011"* ]]
    [[ "$output" == *"gates-skipped: merge-gate poll bypassed (SKIP_MERGE_GATES)"* ]]
}

@test "snapshot GATES_PASSED or an unknown verdict with empty arrays stays clean (never an error)" {
    prlist <<'JSON'
[{"number":5012,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"c12"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]},
 {"number":5013,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"c13"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    {
        echo '{"pr":5012,"mergeCommit":"c12","gates":"GATES_PASSED","redChecks":[],"overrideLabels":[]}'
        echo '{"pr":5013,"mergeCommit":"c13","gates":"GATES_FROM_THE_FUTURE","redChecks":[],"overrideLabels":[]}'
    } > "$SNAPSHOT_LEDGER"
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #5012"* ]]
    [[ "$output" != *"PR #5013"* ]]
    [[ "$output" != *"gates-skipped"* ]]
}

@test "snapshot override is NOT moot-filtered even when live rollup is green (HIGH fix)" {
    # The watcher writes redChecks=[] for override merges, so a load-bearing
    # override that healed green post-merge must NOT be re-judged moot against the
    # lossy live rollup. Snapshot override-only line + green live rollup → FLAG.
    prlist <<'JSON'
[{"number":5002,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"c2"},"labels":[{"name":"perf-out-of-band"}],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"pr":5002,"mergeCommit":"c2","redChecks":[],"overrideLabels":["perf-out-of-band"]}' > "$SNAPSHOT_LEDGER"
    # Live rollup says Perf is SUCCESS (healed) — would WRONGLY suppress if the
    # snapshot path moot-filtered.
    echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}' > "$PM_DATA/rollup_5002.json"
    run_detector
    [[ "$output" == *"PR #5002"* ]]
    [[ "$output" == *"override: perf-out-of-band"* ]]
}

@test "snapshot cr-out-of-band with the gate wedged (PENDING) is KEPT on a non-Core diff" {
    # Snapshot path, redChecks=[] (a wedged-PENDING gate is not red, so the
    # snapshot's red-check part cannot self-distinguish this class). The old
    # Core-scope de-noise dropped this outright; the drop must now require the CR
    # findings gate to have RULED green, which it did not.
    prlist <<'JSON'
[{"number":5003,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"c3"},"labels":[{"name":"cr-out-of-band"}],
  "statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"pr":5003,"mergeCommit":"c3","redChecks":[],"overrideLabels":["cr-out-of-band"]}' > "$SNAPSHOT_LEDGER"
    echo '{"statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","startedAt":"2026-06-10T09:00:00Z"}]}' > "$PM_DATA/rollup_5003.json"
    echo '{"files":[{"path":"docs/notes.md"}]}' > "$PM_DATA/files_5003.json"
    run_detector
    [[ "$output" == *"PR #5003"* ]]
    [[ "$output" == *"override: cr-out-of-band"* ]]
}

@test "snapshot cr-out-of-band with the gate SUCCESS on a non-Core diff still drops (evidence-justified)" {
    # Today's drop behaviour survives when the evidence supports it: the gate ruled
    # green on its own, so the recorded label dismissed nothing.
    prlist <<'JSON'
[{"number":5004,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"c4"},"labels":[{"name":"cr-out-of-band"}],
  "statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"pr":5004,"mergeCommit":"c4","redChecks":[],"overrideLabels":["cr-out-of-band"]}' > "$SNAPSHOT_LEDGER"
    echo '{"statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}' > "$PM_DATA/rollup_5004.json"
    echo '{"files":[{"path":"docs/notes.md"}]}' > "$PM_DATA/files_5004.json"
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #5004"* ]]
}

# ============================================================================
# PR-3 — bucket-lane-status-broken-sentinel-auditable (broken-lane → WARN)
# ============================================================================

@test "broken-lane: a block-scope red whose name is in POSTMORTEM_BROKEN_LANES is an auditable WARN, not an owed escape" {
    # Coverage is allow-listed (would normally OWE on a terminal FAILURE — see the
    # 'Coverage terminal FAILURE owes' case above). Register it as a known broken
    # lane → its RED downgrades to a WARN (stderr) and owes NO postmortem.
    export POSTMORTEM_BROKEN_LANES="Coverage (windows-2022 + OpenCppCoverage)"
    prlist <<'JSON'
[{"number":6001,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"d1"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Coverage (windows-2022 + OpenCppCoverage)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    # Auditable WARN present (never silently dropped); NOT an owed escape.
    [[ "$output" == *"WARN — PR #6001 — broken-lane"* ]]
    [[ "$output" != *"postmortem owed: PR #6001"* ]]
}

@test "broken-lane: matching survives a grep that aborts on -iF (Git for Windows, C locale)" {
    # GNU grep 3.0 as shipped with Git for Windows aborts (rc 134) on -i with -F
    # when the locale is unset, so every lane read as a non-match and still owed.
    # The stub reproduces the abort on every platform.
    REAL_GREP="$(command -v grep)"
    export REAL_GREP
    cat > "$STUB_BIN_DIR/grep" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in -*i*F*|-*F*i*) exit 134 ;; esac
exec "$REAL_GREP" "$@"
STUB
    chmod +x "$STUB_BIN_DIR/grep"
    export POSTMORTEM_BROKEN_LANES="coverage (WINDOWS-2022"   # any case, substring
    prlist <<'JSON'
[{"number":6006,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"d6"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Coverage (windows-2022 + OpenCppCoverage)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"WARN — PR #6006 — broken-lane"* ]]
    [[ "$output" != *"postmortem owed: PR #6006"* ]]
}

@test "broken-lane downgrade does NOT apply to a GATES_SKIPPED row whose reds are all broken lanes" {
    # A skipped poll is a bypass in itself: a paste-line or hand-written row that
    # records only broken-lane reds must still owe, never become a lane WARN.
    export POSTMORTEM_BROKEN_LANES="Coverage (windows-2022 + OpenCppCoverage)"
    prlist <<'JSON'
[{"number":6005,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"d5"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Coverage (windows-2022 + OpenCppCoverage)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"pr":6005,"mergeCommit":"d5","gates":"GATES_SKIPPED","redChecks":["Coverage (windows-2022 + OpenCppCoverage)"],"overrideLabels":[]}' > "$SNAPSHOT_LEDGER"
    run_detector
    [[ "$output" == *"postmortem owed: PR #6005"* ]]
    [[ "$output" == *"gates-skipped"* ]]
    [[ "$output" != *"WARN — PR #6005 — broken-lane"* ]]
}

@test "broken-lane downgrade does NOT apply when a real red rides alongside the broken lane" {
    # Coverage (broken) + Windows + MSVC (genuine required red) → the real red
    # still owes; the broken lane must not launder it.
    export POSTMORTEM_BROKEN_LANES="Coverage (windows-2022 + OpenCppCoverage)"
    prlist <<'JSON'
[{"number":6002,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"d2"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Coverage (windows-2022 + OpenCppCoverage)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"postmortem owed: PR #6002"* ]]
    [[ "$output" == *"Windows + MSVC"* ]]
}

@test "broken-lane registry empty (production default): a broken lane's red still owes (no silent laundering)" {
    # No POSTMORTEM_BROKEN_LANES set → is_broken_lane never downgrades; Coverage red owes.
    prlist <<'JSON'
[{"number":6003,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"d3"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Coverage (windows-2022 + OpenCppCoverage)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"postmortem owed: PR #6003"* ]]
}

# ============================================================================
# PR-3 — merge-gate-absence-blind-nonrequired-allowlist (present-assertion)
# ============================================================================

@test "absence-present: an expected-present allow-listed check ABSENT from the rollup owes a postmortem (fail-closed)" {
    # Coverage is expected-present; the PR's rollup carries only a green Windows +
    # MSVC (Coverage absent — the PR self-disabled the gate). Flag it.
    export POSTMORTEM_EXPECTED_PRESENT="Coverage (windows-2022 + OpenCppCoverage)"
    prlist <<'JSON'
[{"number":7001,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"e1"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"PR #7001"* ]]
    [[ "$output" == *"absent-allowlisted: Coverage"* ]]
}

@test "absence-present: an expected-present check that IS in the rollup owes nothing" {
    export POSTMORTEM_EXPECTED_PRESENT="Coverage (windows-2022 + OpenCppCoverage)"
    prlist <<'JSON'
[{"number":7002,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"e2"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Coverage (windows-2022 + OpenCppCoverage)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"PR #7002"* ]]
}

@test "absence-present: empty expected-present set (production default) is inert" {
    # POSTMORTEM_EXPECTED_PRESENT unset → no absence flagging even with a sparse rollup.
    prlist <<'JSON'
[{"number":7003,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"e3"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"PR #7003"* ]]
    [[ "$output" == *"no gate escapes owed"* ]]
}

# ============================================================================
# Ledger pinned to origin/develop (tooling 2026-06-19 — phantom owes /
# false suppression). POSTMORTEM_LEDGER unset → has_entry reads the ref the
# merge scans trust, not the cwd working-tree file.
# ============================================================================

@test "entry on origin/develop dedupes even when the working tree lacks it (no phantom owe)" {
    unset POSTMORTEM_LEDGER
    # origin/develop ledger (git-show stub) HAS the postmortem for #8001.
    echo "## 2026-06-19 · PR #8001 — gate escape RCA" > "$PM_DATA/develop_ledger.md"
    prlist <<'JSON'
[{"number":8001,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"f1"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #8001"* ]]
}

@test "entry only in the working tree does NOT suppress an owed postmortem (false-negative guard)" {
    unset POSTMORTEM_LEDGER
    # Fixture repo whose WORKING-TREE ledger carries the entry while the
    # origin/develop ledger (git-show stub) is empty — the pre-fix code read
    # the working file and silently suppressed the owe.
    : > "$PM_DATA/develop_ledger.md"
    FIX_REPO="$PM_DATA/repo"
    mkdir -p "$FIX_REPO/agents/scripts/core" "$FIX_REPO/docs/self-improvement"
    cp "$REPO_ROOT/agents/scripts/core/postmortem-owed.sh" \
       "$REPO_ROOT/agents/scripts/core/merge-gates.sh" "$FIX_REPO/agents/scripts/core/"
    # merge-gates.sh fail-closed-sources its merge-gates.d/ modules (the allow-list
    # constant now lives in 00-common.sh) — the fixture must carry them or the
    # source aborts and postmortem-owed.sh refuses fail-closed (false negative).
    cp -r "$REPO_ROOT/agents/scripts/core/merge-gates.d" "$FIX_REPO/agents/scripts/core/"
    # postmortem-owed.sh now sources lib/resolve-repo.sh (core-scripts-bash-07);
    # the fixture must carry it or the `. lib/resolve-repo.sh` aborts under set -e.
    cp -r "$REPO_ROOT/agents/scripts/core/lib" "$FIX_REPO/agents/scripts/core/"
    if [ -f "$REPO_ROOT/agents/scripts/core/merge-gates-prompt.sh" ]; then
        cp "$REPO_ROOT/agents/scripts/core/merge-gates-prompt.sh" "$FIX_REPO/agents/scripts/core/"
    fi
    echo "## 2026-06-19 · PR #8002 — local-only RCA draft" \
        > "$FIX_REPO/docs/self-improvement/postmortems.md"
    prlist <<'JSON'
[{"number":8002,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"f2"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run bash "$FIX_REPO/agents/scripts/core/postmortem-owed.sh" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"postmortem owed: PR #8002"* ]]
}

# ============================================================================
# --blocking mode (opt-in enforcement; default modes stay advisory exit 0)
# ============================================================================

@test "blocking mode: clean merge exits 0 (nothing owed)" {
    prlist <<'JSON'
[{"number":9101,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"b1"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run bash "$SCRIPT" --blocking
    [ "$status" -eq 0 ]
    [[ "$output" == *"no gate escapes owed"* ]]
}

@test "blocking mode: an owed escape exits 1 (default grace 0)" {
    prlist <<'JSON'
[{"number":9102,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"b2"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run bash "$SCRIPT" --blocking
    [ "$status" -eq 1 ]
    [[ "$output" == *"postmortem owed: PR #9102 — red-check: Windows + MSVC"* ]]
}

@test "blocking mode: same owed escape is advisory (exit 0) under --list" {
    prlist <<'JSON'
[{"number":9103,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"b3"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run bash "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"postmortem owed: PR #9103"* ]]
}

@test "blocking mode: grace absorbs the owed count (exit 0 when count not over grace)" {
    export POSTMORTEM_BLOCKING_GRACE=1
    prlist <<'JSON'
[{"number":9104,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"b4"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run bash "$SCRIPT" --blocking
    [ "$status" -eq 0 ]
    [[ "$output" == *"postmortem owed: PR #9104"* ]]
}

# ============================================================================
# Repo-slug resolution (core-scripts-bash-07) — no hardcoded fallback
# ============================================================================

@test "REPO unset + gh cannot resolve slug -> advisory skip, exit 0 (no hardcoded fallback)" {
    # Drop the $REPO seam and leave STUB_REPO_SLUG unset so the stub gh's
    # `repo view` exits non-zero: resolve_repo returns unresolvable and the
    # advisory detector must skip cleanly (exit 0), never fall back to a
    # hardcoded owner/name.
    unset REPO
    run bash "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"cannot resolve repo"* ]]
    [[ "$output" != *"alexandrosk0"* ]]
}

@test "REPO unset + gh resolves slug -> detector runs against the derived repo" {
    # With STUB_REPO_SLUG set, resolve_repo derives the slug via gh and the
    # detector proceeds normally (clean fixture -> owes nothing).
    unset REPO
    export STUB_REPO_SLUG="derived/repo"
    prlist <<'JSON'
[{"number":2002,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"c1"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run bash "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"no gate escapes owed"* ]]
}

# ============================================================================
# required-check-that-never-reports-is-invisible (infra P1) +
# admin-merge-past-absent-checks-undetected (process P1) — the required-ABSENT
# cross-check. A required context missing from a merged PR's rollup never ran;
# that escape emits no red check, no override label and no revert, so before
# this it was invisible to every trigger in this script. These tests opt back
# into the detector (setup() parks it behind an absurd grace — see there).
# ============================================================================

@test "required-absent: a required context missing from the rollup owes a postmortem" {
    # PR #8000 establishes that "Perf PR-fast" WAS reporting before #8001 merged.
    # That evidence is load-bearing since the effective-date gate landed: absence
    # only means "escape" once the context is known to have existed, and the only
    # available evidence for that is having observed it in the window.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8000,"mergedAt":"2026-06-09T10:00:00Z","mergeCommit":{"oid":"f0"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"}]},
 {"number":8001,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"f1"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"PR #8001"* ]]
    [[ "$output" == *"required-absent: Perf PR-fast (windows-2022)"* ]]
    # The corroborating PR itself is clean.
    [[ "$output" != *"PR #8000"* ]]
}

@test "required-absent: a rollup carrying every required context owes nothing" {
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8002,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"f2"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"PR #8002"* ]]
    [[ "$output" == *"no gate escapes owed"* ]]
}

@test "required-absent: PRESENT-but-queued is NOT absent (it is the never-terminal signal instead)" {
    # The absent signal distinguishes "never reported" from "reported and failed" AND
    # from "still running". A required context sitting in QUEUED has produced a rollup
    # row, so it is present — not an ABSENCE escape. It is still an escape, just a
    # differently-named one: see § required-never-terminal below. Asserting both here
    # is the point — the two signals must partition this case, not overlap on it.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8003,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"f3"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"QUEUED","conclusion":null,"startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"required-absent"* ]]
    [[ "$output" == *"required-never-terminal: Perf PR-fast (windows-2022)"* ]]
}

# ============================================================================
# required-never-terminal — #1964's actual shape (infra P1). A required context
# can be PRESENT and still never have reported: #1964 merged with ten contexts
# non-green, six still `queued`. Invisible to every other signal — the absence
# check sees it as present, and the red-check curation requires a TERMINAL
# verdict, so QUEUED/IN_PROGRESS is neither red nor absent.
# ============================================================================

@test "never-terminal: the #1964 shape (merged with required contexts still queued) owes" {
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8101,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g1"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"QUEUED","conclusion":null,"startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"IN_PROGRESS","conclusion":null,"startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"PR #8101"* ]]
    [[ "$output" == *"required-never-terminal: Test-delta gate, Windows + MSVC"* ]]
    # The one that DID finish must not be named.
    [[ "$output" != *"required-never-terminal: Test-delta gate, Windows + MSVC, Perf"* ]]
}

@test "never-terminal: an all-terminal rollup owes nothing (negative canary)" {
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8102,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g2"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SKIPPED","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"NEUTRAL","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"required-never-terminal"* ]]
    [[ "$output" == *"no gate escapes owed"* ]]
}

@test "never-terminal: a NON-required context left queued is not an escape" {
    # Only branch-protection-required contexts can block a merge, so only they owe
    # a postmortem for never finishing. An advisory lane left queued is normal.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8103,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g3"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Some advisory lane","status":"QUEUED","conclusion":null,"startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"required-never-terminal"* ]]
}

@test "never-terminal: a PENDING StatusContext (not a CheckRun) counts" {
    # The rollup mixes CheckRun and StatusContext nodes; a required context supplied
    # as a status (CodeRabbit's `CR findings` shape) stuck at PENDING never reported
    # either, and must not slip through on node type.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    export POSTMORTEM_REQUIRED_CONTEXTS="Test-delta gate,CR findings (0 actionable)"
    prlist <<'JSON'
[{"number":8104,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g4"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","createdAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"required-never-terminal: CR findings (0 actionable)"* ]]
}

@test "never-terminal: a merge inside the grace window is NOT judged (mid-flight != stuck)" {
    # A check that was merely running at merge reaches a terminal state within
    # minutes. Judging inside the lag window would flag every healthy fast merge.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=3600
    printf '[{"number":8105,"mergedAt":"%s","mergeCommit":{"oid":"g5"},"labels":[],"statusCheckRollup":[{"__typename":"CheckRun","name":"Test-delta gate","status":"QUEUED","conclusion":null,"startedAt":"2026-06-10T09:00:00Z"},{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},{"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$PM_PRLIST_FIXTURE"
    run_detector
    [[ "$output" != *"PR #8105"* ]]
}

@test "never-terminal: latest-run dedupe - a QUEUED rerun beside an earlier SUCCESS still counts" {
    # Same dedupe rule the red-check curation uses: the LATEST run per context wins.
    # A re-run sitting queued means the context's current state never reported, even
    # though an older run of it did.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8106,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g6"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T08:00:00Z"},
    {"__typename":"CheckRun","name":"Test-delta gate","status":"QUEUED","conclusion":null,"startedAt":"2026-06-10T09:30:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"required-never-terminal: Test-delta gate"* ]]
}

@test "never-terminal: a POST-merge rerun is not evidence about the merge" {
    # The distinction the test above does not cover. There the QUEUED rerun starts
    # at 09:30 against a 10:00 merge — pre-merge, so at merge time the latest run
    # genuinely had not reported, and flagging it is correct.
    #
    # Here the rerun starts AFTER the merge. A green required run satisfied the
    # merge; someone re-ran it afterwards and that rerun is still queued inside the
    # grace window. Taking the latest run unconditionally read that as
    # `required-never-terminal` — a phantom escape on a PR that merged correctly,
    # and re-runs are routine rather than exotic.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8107,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g7"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Test-delta gate","status":"QUEUED","conclusion":null,"startedAt":"2026-06-10T10:30:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"required-never-terminal"* ]]
}

@test "never-terminal: a run with NO timestamp is still judged (unknown is not 'after')" {
    # Dropping untimestamped runs would be the over-eager version of the fix above
    # and would blind the detector to the #1964 shape it exists for.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8108,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g8"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"QUEUED","conclusion":null},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"required-never-terminal: Test-delta gate"* ]]
}

# ============================================================================
# Trigger 1 — a check that only exists after the merge is no gate escape. The
# rollup keeps only the latest attempt of a job, so a start time past mergedAt
# is not enough: the workflow run's creation time (stable across re-runs) says
# whether the check existed at the merge.
# ============================================================================

@test "post-merge-only: a red job from a run created after the merge owes nothing" {
    echo "2026-06-10T10:00:04Z" > "$PM_DATA/run_501.txt"
    prlist <<'JSON'
[{"number":8201,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8201"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/500/job/1"},
    {"__typename":"CheckRun","name":"Release refs/locks/<slug> on PR close","status":"COMPLETED","conclusion":"CANCELLED","startedAt":"2026-06-10T10:00:15Z","detailsUrl":"https://github.com/test/repo/actions/runs/501/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"no gate escapes owed"* ]]
    [[ "$output" != *"PR #8201"* ]]
}

@test "post-merge-only: the job beside a real red is dropped from the trigger" {
    echo "2026-06-10T10:00:04Z" > "$PM_DATA/run_501.txt"
    prlist <<'JSON'
[{"number":8202,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8202"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Release refs/locks/<slug> on PR close","status":"COMPLETED","conclusion":"CANCELLED","startedAt":"2026-06-10T10:00:15Z","detailsUrl":"https://github.com/test/repo/actions/runs/501/job/1"},
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/500/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8202 — red-check: Coverage (windows-2022)"* ]]
    [[ "$output" != *"refs/locks"* ]]
}

@test "post-merge-only: a red re-run of a run created before the merge still owes" {
    # Red at the merge, re-run afterwards, red again: the rollup shows only the
    # post-merge attempt, but the check existed at the merge.
    echo "2026-06-10T09:00:00Z" > "$PM_DATA/run_502.txt"
    prlist <<'JSON'
[{"number":8203,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8203"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T10:30:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/502/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8203 — red-check: Coverage (windows-2022)"* ]]
}

@test "post-merge-only: a check red at merge and re-run green keeps owing nothing" {
    # Unchanged behaviour: the latest run per context decides.
    echo "2026-06-10T08:59:00Z" > "$PM_DATA/run_503.txt"
    prlist <<'JSON'
[{"number":8204,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8204"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/503/job/1"},
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T10:30:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/503/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #8204"* ]]
}

@test "post-merge-only: a same-named run that existed at the merge keeps the red" {
    echo "2026-06-10T08:59:00Z" > "$PM_DATA/run_504.txt"
    echo "2026-06-10T10:00:04Z" > "$PM_DATA/run_505.txt"
    prlist <<'JSON'
[{"number":8205,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8205"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/504/job/1"},
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T10:30:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/505/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8205 — red-check: Coverage (windows-2022)"* ]]
}

@test "post-merge-only: a failed run-time lookup keeps the red (fail closed)" {
    prlist <<'JSON'
[{"number":8206,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8206"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T10:30:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/506/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8206 — red-check: Coverage (windows-2022)"* ]]
}

@test "post-merge-only: a late red with no Actions run URL is kept" {
    prlist <<'JSON'
[{"number":8207,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8207"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T10:30:00Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8207 — red-check: Coverage (windows-2022)"* ]]
}

@test "post-merge-only: a red that started before the merge costs no lookup" {
    prlist <<'JSON'
[{"number":8208,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8208"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/507/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8208 — red-check: Coverage (windows-2022)"* ]]
    [ ! -f "$PM_DATA/run_lookups.log" ]
}

@test "post-merge-only: a late red run beside a same-named green one from before the merge owes nothing" {
    echo "2026-06-10T08:59:00Z" > "$PM_DATA/run_510.txt"
    echo "2026-06-10T10:00:04Z" > "$PM_DATA/run_511.txt"
    prlist <<'JSON'
[{"number":8209,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8209"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/510/job/1"},
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"CANCELLED","startedAt":"2026-06-10T10:00:15Z","detailsUrl":"https://github.com/test/repo/actions/runs/511/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #8209"* ]]
}

@test "post-merge-only: a required check green at merge is not reddened by a later run" {
    echo "2026-06-10T08:59:00Z" > "$PM_DATA/run_510.txt"
    echo "2026-06-10T10:00:04Z" > "$PM_DATA/run_511.txt"
    prlist <<'JSON'
[{"number":8210,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8210"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/510/job/1"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T10:00:15Z","detailsUrl":"https://github.com/test/repo/actions/runs/511/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #8210"* ]]
}

@test "post-merge-only: a required check that first ran after the merge and is red still owes" {
    # The red column keeps it even where required-absent stays silent (grace,
    # or a context the window cannot date).
    echo "2026-06-10T10:00:04Z" > "$PM_DATA/run_511.txt"
    prlist <<'JSON'
[{"number":8211,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8211"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T10:20:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/511/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8211 — red-check: Windows + MSVC"* ]]
}

@test "post-merge-only: behind a late run, a red re-run of a pre-merge run still owes" {
    echo "2026-06-10T08:59:00Z" > "$PM_DATA/run_512.txt"
    echo "2026-06-10T10:00:04Z" > "$PM_DATA/run_511.txt"
    prlist <<'JSON'
[{"number":8212,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8212"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T10:30:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/512/job/1"},
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T10:40:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/511/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8212 — red-check: Coverage (windows-2022)"* ]]
}

@test "post-merge-only: behind a late run, a green re-run of a pre-merge run owes nothing" {
    echo "2026-06-10T08:59:00Z" > "$PM_DATA/run_512.txt"
    echo 2 > "$PM_DATA/run_512_attempt.txt"
    echo "2026-06-10T10:00:04Z" > "$PM_DATA/run_511.txt"
    prlist <<'JSON'
[{"number":8213,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8213"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T10:30:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/512/job/1"},
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T10:40:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/511/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #8213"* ]]
}

@test "post-merge-only: a failed lookup behind a post-merge run keeps the red" {
    echo "2026-06-10T10:00:04Z" > "$PM_DATA/run_511.txt"
    prlist <<'JSON'
[{"number":8214,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8214"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T10:30:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/513/job/1"},
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T10:40:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/511/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8214 — red-check: Coverage (windows-2022)"* ]]
}

@test "post-merge-only: an unfinished run from before the merge does not clear a later red" {
    echo "2026-06-10T10:00:04Z" > "$PM_DATA/run_511.txt"
    prlist <<'JSON'
[{"number":8215,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8215"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"IN_PROGRESS","conclusion":null,"startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T10:00:15Z","detailsUrl":"https://github.com/test/repo/actions/runs/511/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8215 — red-check: Coverage (windows-2022)"* ]]
}

@test "post-merge-only: merged before any run existed keeps a non-required red" {
    # The runs were created late. required-absent stays silent inside the grace
    # window and for a context it cannot date, so keep the red itself.
    echo "2026-06-10T10:27:00Z" > "$PM_DATA/run_520.txt"
    prlist <<'JSON'
[{"number":8216,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8216"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T10:27:10Z","detailsUrl":"https://github.com/test/repo/actions/runs/521/job/1"},
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T10:27:10Z","detailsUrl":"https://github.com/test/repo/actions/runs/520/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8216 — red-check: Coverage (windows-2022)"* ]]
}

# <number> <pre-merge run's completedAt> <its conclusion>
_prior_run_case() {
    echo "2026-06-10T10:00:04Z" > "$PM_DATA/run_511.txt"
    prlist <<JSON
[{"number":$1,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p$1"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"$3","startedAt":"2026-06-10T09:05:00Z","completedAt":"$2"},
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T10:30:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/511/job/1"}]}]
JSON
    run_detector
}

@test "post-merge-only: a run that finished green only after the merge does not clear a later red" {
    _prior_run_case 8217 2026-06-10T10:20:00Z SUCCESS
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8217 — red-check: Coverage (windows-2022)"* ]]
}

@test "post-merge-only: a run that finished green before the merge clears a later red" {
    _prior_run_case 8218 2026-06-10T09:50:00Z SUCCESS
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #8218"* ]]
}

@test "post-merge-only: a STALE run is not a green one" {
    _prior_run_case 8219 2026-06-10T09:50:00Z STALE
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8219 — red-check: Coverage (windows-2022)"* ]]
}

# <number> <rollup size>: green checks from before the merge plus one late red.
_rollup_size_case() {
    local i rows=""
    echo "2026-06-10T10:00:04Z" > "$PM_DATA/run_511.txt"
    for ((i = 1; i < $2; i++)); do
        rows+='{"__typename":"CheckRun","name":"filler '"$i"'","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/500/job/1"},'
    done
    prlist <<JSON
[{"number":$1,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p$1"},"labels":[],
  "statusCheckRollup":[$rows
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T10:30:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/511/job/1"}]}]
JSON
    run_detector
}

@test "post-merge-only: a rollup at the 100-entry page limit keeps the red" {
    # The pre-merge run of this context may be on the page that was not fetched.
    _rollup_size_case 8220 100
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8220 — red-check: Coverage (windows-2022)"* ]]
}

@test "post-merge-only: a rollup below the page limit still drops the late red" {
    _rollup_size_case 8221 99
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #8221"* ]]
}

@test "post-merge-only: a job still queued at the merge does not clear a later red" {
    # One attempt, so its start after the merge is its first: unfinished then.
    echo "2026-06-10T09:00:00Z" > "$PM_DATA/run_520.txt"
    echo "2026-06-10T10:00:04Z" > "$PM_DATA/run_511.txt"
    prlist <<'JSON'
[{"number":8222,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p8222"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T10:03:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/520/job/1"},
    {"__typename":"CheckRun","name":"Coverage (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T10:40:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/511/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8222 — red-check: Coverage (windows-2022)"* ]]
}

# ============================================================================
# required-absent counts only checks that existed AT THE MERGE
# ============================================================================

# late_required <pr> <run-id> — window: #<pr-1> reported all three required
# contexts (which dates them), #<pr> has a green "Perf PR-fast" that started 20
# minutes after its merge.
late_required() {
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<JSON
[{"number":$(($1 - 1)),"mergedAt":"2026-06-09T10:00:00Z","mergeCommit":{"oid":"m0"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"}]},
 {"number":$1,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"m1"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T10:20:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/$2/job/1"}]}]
JSON
}

@test "required-absent: a required check from a run created after the merge owes" {
    echo "2026-06-10T10:00:04Z" > "$PM_DATA/run_601.txt"
    late_required 8301 601
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8301 — required-absent: Perf PR-fast (windows-2022)"* ]]
    [[ "$output" != *"PR #8300"* ]]
}

@test "required-absent: a job that first started after the merge owes, even in an older run" {
    # Run created before the merge, one attempt: the start time IS the first
    # start, so the check had not reported when the PR merged.
    echo "2026-06-10T09:00:00Z" > "$PM_DATA/run_602.txt"
    late_required 8303 602
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8303 — required-absent: Perf PR-fast (windows-2022)"* ]]
}

@test "required-absent: a post-merge re-run of a pre-merge run is still present" {
    echo "2026-06-10T09:00:00Z" > "$PM_DATA/run_603.txt"
    echo 2 > "$PM_DATA/run_603_attempt.txt"
    late_required 8305 603
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"no gate escapes owed"* ]]
}

@test "required-absent: a failed run lookup does not count the late check as present" {
    late_required 8307 604
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8307 — required-absent: Perf PR-fast (windows-2022)"* ]]
}

@test "required-absent: a same-named run from before the merge costs no lookup" {
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8309,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"m9"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/605/job/1"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T10:20:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/606/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"no gate escapes owed"* ]]
    [ ! -f "$PM_DATA/run_lookups.log" ]
}

@test "required-absent: a post-merge run does not date a context for older merges" {
    # #8310 predates Perf PR-fast; a later run on it must not make #8311, merged
    # before the context first reported at any merge, look like an escape.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    echo "2026-06-12T10:00:00Z" > "$PM_DATA/run_607.txt"
    prlist <<'JSON'
[{"number":8310,"mergedAt":"2026-06-08T10:00:00Z","mergeCommit":{"oid":"n0"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-08T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-08T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-12T10:05:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/607/job/1"}]},
 {"number":8311,"mergedAt":"2026-06-09T10:00:00Z","mergeCommit":{"oid":"n1"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"}]},
 {"number":8312,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"n2"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"no gate escapes owed"* ]]
}

@test "required-absent: a rollup holding only post-merge runs counts as empty" {
    # #8313 merged with no workflow run at all; a later `pull_request: closed`
    # job must not hide that behind the dating gate.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    echo "2026-06-09T10:00:04Z" > "$PM_DATA/run_608.txt"
    prlist <<'JSON'
[{"number":8313,"mergedAt":"2026-06-09T10:00:00Z","mergeCommit":{"oid":"o0"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Release refs/locks/<slug> on PR close","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T10:00:15Z","detailsUrl":"https://github.com/test/repo/actions/runs/608/job/1"}]},
 {"number":8314,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"o1"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8313 — required-absent: Test-delta gate, Windows + MSVC, Perf PR-fast (windows-2022)"* ]]
}

@test "required-absent: the merge-time set also ignores a check created after the merge" {
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    echo "2026-06-10T10:00:04Z" > "$PM_DATA/run_609.txt"
    prlist <<'JSON'
[{"number":8315,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"q0"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Retired gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T10:20:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/609/job/1"}]}]
JSON
    echo '{"pr":8315,"mergeCommit":"q0","redChecks":[],"overrideLabels":[],"requiredContexts":["Test-delta gate","Retired gate"],"schema":2}' > "$SNAPSHOT_LEDGER"
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8315 — required-absent: Retired gate [merge-time set]"* ]]
}

@test "required-absent: a late required check with no Actions run URL is not present" {
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    export POSTMORTEM_REQUIRED_CONTEXTS="Windows + MSVC"
    prlist <<'JSON'
[{"number":8316,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"r0"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T10:20:00Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #8316 — required-absent: Windows + MSVC"* ]]
    [ ! -f "$PM_DATA/run_lookups.log" ]
}

@test "required-absent: a re-run of a non-required job keeps a rollup from counting as empty" {
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    echo "2026-06-09T09:00:00Z" > "$PM_DATA/run_610.txt"
    echo 2 > "$PM_DATA/run_610_attempt.txt"
    prlist <<'JSON'
[{"number":8317,"mergedAt":"2026-06-09T10:00:00Z","mergeCommit":{"oid":"s0"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Docs lane","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T10:30:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/610/job/1"}]},
 {"number":8318,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"s1"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"no gate escapes owed"* ]]
}

@test "absence-present: a post-merge re-run of an expected-present check owes nothing" {
    export POSTMORTEM_EXPECTED_PRESENT="Coverage (windows-2022 + OpenCppCoverage)"
    echo "2026-06-10T09:00:00Z" > "$PM_DATA/run_611.txt"
    echo 2 > "$PM_DATA/run_611_attempt.txt"
    prlist <<'JSON'
[{"number":7004,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"e4"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Coverage (windows-2022 + OpenCppCoverage)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T10:20:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/611/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"no gate escapes owed"* ]]
}

@test "absence-present: an expected-present check that ran only after the merge owes" {
    # With no required set too: the expected-present names are judged on their own.
    export POSTMORTEM_REQUIRED_CONTEXTS=""
    export POSTMORTEM_EXPECTED_PRESENT="Coverage (windows-2022 + OpenCppCoverage)"
    echo "2026-06-10T10:00:04Z" > "$PM_DATA/run_612.txt"
    prlist <<'JSON'
[{"number":7005,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"e5"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Coverage (windows-2022 + OpenCppCoverage)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T10:20:00Z","detailsUrl":"https://github.com/test/repo/actions/runs/612/job/1"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #7005 — absent-allowlisted: Coverage (windows-2022 + OpenCppCoverage)"* ]]
}

@test "required-absent: the #1941 --admin merge (zero rollup, no red, no label) owes" {
    # The reported escape: PR #1941 squash-merged via `gh pr merge --squash --admin`
    # with all 22 required contexts absent and its head never built at all
    # (actions/runs?head_sha= -> total_count 0). No red check, no override label,
    # no revert -> the four legacy triggers all read "clean". This is the
    # regression test for "postmortem-owed.sh --list reported no gate escapes owed".
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8004,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"f4"},"labels":[],
  "statusCheckRollup":[]}]
JSON
    run_detector
    [[ "$output" == *"PR #8004"* ]]
    [[ "$output" == *"required-absent: Test-delta gate, Windows + MSVC, Perf PR-fast (windows-2022)"* ]]
}

@test "required-absent: a merge inside the run-creation grace window is NOT judged" {
    # Check-suite creation LAGS the push (measured ~27 min on #1976), and no API
    # field distinguishes "not created yet" from "never created". A merge younger
    # than the grace is deferred to the next sweep rather than false-flagged.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=3600
    printf '[{"number":8005,"mergedAt":"%s","mergeCommit":{"oid":"f5"},"labels":[],"statusCheckRollup":[]}]\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$PM_PRLIST_FIXTURE"
    run_detector
    [[ "$output" != *"PR #8005"* ]]
    [[ "$output" == *"no gate escapes owed"* ]]
}

@test "required-absent: a non-numeric grace falls back to the 3600s default" {
    export POSTMORTEM_ABSENT_GRACE_SECONDS="not-a-number"
    printf '[{"number":8006,"mergedAt":"%s","mergeCommit":{"oid":"f6"},"labels":[],"statusCheckRollup":[]}]\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$PM_PRLIST_FIXTURE"
    run_detector
    # Fresh merge + default 3600s grace -> deferred, not flagged (proves the
    # fallback parsed as a number rather than degrading to 0 / an empty compare).
    [[ "$output" != *"PR #8006"* ]]
}

@test "required-absent: flagged on the snapshot path too (snapshots record red, not membership)" {
    # A merge-instant snapshot records redChecks/overrideLabels — it does NOT record
    # which contexts were PRESENT in the rollup, so absence is only ever observable
    # from the live rollup. The cross-check must therefore run on both paths, or an
    # instrumented merge would be exempt from the one signal snapshots cannot carry.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8000,"mergedAt":"2026-06-09T10:00:00Z","mergeCommit":{"oid":"f0"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"}]},
 {"number":8007,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"f7"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"pr":8007,"mergeCommit":"f7","redChecks":[],"overrideLabels":[]}' > "$SNAPSHOT_LEDGER"
    run_detector
    [[ "$output" == *"PR #8007"* ]]
    [[ "$output" == *"required-absent: Perf PR-fast (windows-2022)"* ]]
}

@test "required-absent: empty required set (jq absent / unset) is inert" {
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    export POSTMORTEM_REQUIRED_CONTEXTS=""
    prlist <<'JSON'
[{"number":8008,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"f8"},"labels":[],
  "statusCheckRollup":[]}]
JSON
    run_detector
    [[ "$output" != *"PR #8008"* ]]
    [[ "$output" == *"no gate escapes owed"* ]]
}

# ── required-absent effective dates (required-absent-judges-history-by-todays-
# required-set, tooling P2) ──────────────────────────────────────────────────
# $REQ_CTX_JSON is TODAY's required set applied to every PR in the window, so a
# context promoted after a PR merged is absent from that PR BY DESIGN. The old
# behaviour flagged all of them at once, and with POSTMORTEM_BLOCKING_GRACE=0
# that hard-fails `--blocking` at SessionStart — a routine branch-protection
# change could wedge every new session with phantom flags.

@test "required-absent: a PR that merged BEFORE a context first reported is not flagged" {
    # #8010 merged on the 9th without "Perf PR-fast"; the context is first observed
    # on #8011 the next day. #8010 predates it -> not an escape.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8010,"mergedAt":"2026-06-09T10:00:00Z","mergeCommit":{"oid":"g0"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"}]},
 {"number":8011,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g1"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"PR #8010"* ]]
    [[ "$output" == *"no gate escapes owed"* ]]
}

@test "required-absent: a PR merged AFTER the context first reported is still flagged" {
    # The other side of the same boundary — the fix must not blind the detector to
    # a real escape that happens to sit later in the window.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8012,"mergedAt":"2026-06-09T10:00:00Z","mergeCommit":{"oid":"g2"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"}]},
 {"number":8013,"mergedAt":"2026-06-11T10:00:00Z","mergeCommit":{"oid":"g3"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-11T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-11T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"PR #8013"* ]]
    [[ "$output" == *"required-absent: Perf PR-fast (windows-2022)"* ]]
    [[ "$output" != *"PR #8012"* ]]
}

@test "required-absent: promoting a context does not flag the whole window" {
    # THE WEDGE, directly. Three historical PRs, none carrying the newly-required
    # context. Previously: three phantom required-absent flags, enough to hard-fail
    # --blocking at SessionStart. Now: nothing owed, one diagnostic.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8020,"mergedAt":"2026-06-08T10:00:00Z","mergeCommit":{"oid":"h0"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-08T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-08T09:00:00Z"}]},
 {"number":8021,"mergedAt":"2026-06-09T10:00:00Z","mergeCommit":{"oid":"h1"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"}]},
 {"number":8022,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"h2"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"required-absent"* ]]
    [[ "$output" == *"no gate escapes owed"* ]]
}

@test "required-absent: an undatable context is reported once, not per PR" {
    # Signal preserved, wedge removed: the never-observed context is still named
    # loudly — it may be the #1941 shape rather than a fresh promotion — but as a
    # single diagnostic rather than one flag per PR.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8030,"mergedAt":"2026-06-09T10:00:00Z","mergeCommit":{"oid":"i0"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-09T09:00:00Z"}]},
 {"number":8031,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"i1"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"Perf PR-fast (windows-2022)"* ]]
    [[ "$output" == *"present on NO merged PR"* ]]
    # Exactly one mention, not one per PR.
    [ "$(printf '%s\n' "$output" | grep -c 'present on NO merged PR')" -eq 1 ]
}

@test "required-absent: an EMPTY rollup is flagged regardless of dating" {
    # The #1941 / #1972-#1974 shape survives the effective-date gate untouched.
    # "Nothing reported at all" cannot be explained by a late promotion — had the
    # context merely been added since, the OTHER required contexts would still be
    # in the rollup. This is the case the gate must never suppress.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8040,"mergedAt":"2026-06-09T10:00:00Z","mergeCommit":{"oid":"j0"},"labels":[],
  "statusCheckRollup":[]},
 {"number":8041,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"j1"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    # #8040 merged with an empty rollup and predates every observation — still owed.
    [[ "$output" == *"PR #8040"* ]]
    [[ "$output" == *"required-absent"* ]]
}

# ── has_entry dedups on ENTRY HEADINGS, never on free prose ──────────────────
# (postmortem-owed-prose-mention-false-dedup, tooling P1)
# Citing a PR is how these entries are normally written — "shipped in PR #1953",
# "concurrently by PR #1078". While probe 1 was unscoped, any such citation
# PERMANENTLY and SILENTLY exempted that PR from ever being nudged, in the one
# detector whose job is turning escapes into gates. The reported instance was
# #1962: a real override escape reported as a clean window.

@test "dedup: a PROSE mention of a PR does NOT suppress its own owed escape" {
    # The exact shape observed in the ledger: an unrelated entry citing the PR
    # in its body. #2006 has no entry of its own, so it is still owed.
    cat > "$POSTMORTEM_LEDGER" <<'MD'
## 2026-06-09 · PR #1937 · something else entirely

This entry rests on the determinism fix shipped in PR #2006, which is cited
here purely as prose and is not itself postmortemed.
MD
    prlist <<'JSON'
[{"number":2006,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"c1"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"PR #2006"* ]]
}

@test "dedup: a heading in the documented shape still suppresses" {
    # The other side of the same boundary — scoping must not re-nudge a PR that
    # genuinely has an entry.
    cat > "$POSTMORTEM_LEDGER" <<'MD'
## 2026-06-10 · PR #2006 · Windows + MSVC red at merge
MD
    prlist <<'JSON'
[{"number":2006,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"c2"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"PR #2006"* ]]
}

@test "dedup: a prose mention does not suppress a COMBINED-heading sibling either" {
    # Probe 2 was already heading-scoped; this pins that prose cannot satisfy it
    # by supplying the `PR #<other>` half from a body line.
    cat > "$POSTMORTEM_LEDGER" <<'MD'
Body prose naming PR #900 and separately mentioning #907 in the same sentence.
MD
    prlist <<'JSON'
[{"number":907,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"c3"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"PR #907"* ]]
}

@test "dedup: a substring PR number does not cross-suppress" {
    # #200 must not be deduped by an entry for #2006 (and vice versa) — the
    # trailing-boundary class is what prevents it.
    cat > "$POSTMORTEM_LEDGER" <<'MD'
## 2026-06-10 · PR #2006 · Windows + MSVC red at merge
MD
    prlist <<'JSON'
[{"number":200,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"c4"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"PR #200"* ]]
}

@test "dedup: a #N in the heading's TRIGGER text does not suppress PR N" {
    # The heading is `## <date> · PR #A[, #B] · <trigger>`, so `·` delimits the
    # fields. Before the field anchor, the combined probe's `.*` spanned the whole
    # heading, so any `#N` in the trigger prose deduped PR N — the same permanent
    # silent suppression as the body-prose case, one field further in.
    cat > "$POSTMORTEM_LEDGER" <<'MD'
## 2026-06-10 · PR #1948 · override used to unwedge a required gate, see /#907
MD
    prlist <<'JSON'
[{"number":907,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"d1"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"PR #907"* ]]
}

_combined_heading_case() {  # <heading-line>
    # Shared body: every PR in the list must dedup, INCLUDING the last one, whose
    # match depends on the end-of-line half of the `([^0-9]|$)` boundary rather
    # than a following separator.
    printf '%s\n' "$1" > "$POSTMORTEM_LEDGER"
    prlist <<'JSON'
[{"number":907,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"d2"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]},
 {"number":906,"mergedAt":"2026-06-10T11:00:00Z","mergeCommit":{"oid":"d3"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]},
 {"number":908,"mergedAt":"2026-06-10T12:00:00Z","mergeCommit":{"oid":"d6"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"PR #906"* ]]
    [[ "$output" != *"PR #907"* ]]
    [[ "$output" != *"PR #908"* ]]
}

@test "dedup: a SLASH-joined combined-PR heading suppresses every listed PR" {
    _combined_heading_case '## 2026-06-10 · PR #906/#907/#908 · Windows + MSVC red at merge'
}

@test "dedup: a COMMA-separated combined-PR heading suppresses every listed PR" {
    # The separator class carries both forms; only the slash form was covered, so
    # a regression narrowing it to `/` would have gone unnoticed.
    _combined_heading_case '## 2026-06-10 · PR #906, #907, #908 · Windows + MSVC red at merge'
}

@test "dedup: an escape/collateral heading suppresses the collateral-field PRs" {
    # The live ledger's other combined shape (postmortems.md, 2026-06-27 entry)
    # puts escape and collateral PRs in SEPARATE ·-fields:
    #   `## <date> · PR #A (escape) · PR #B, #C, #D (collateral) · <trigger>`.
    # The first-two-fields bound alone cannot reach the third field, so #B/#C
    # silently lost dedup — re-nudged forever, the exact hole the bound was meant
    # to close, one field further out. The later-field probes admit a field only
    # when it STARTS with `PR #` (a PR-list field); trigger prose never does, so
    # the #907-style trigger-text leak stays closed.
    _combined_heading_case '## 2026-06-27 · PR #950 (escape) · PR #906, #907, #908 (collateral) · CANCELLED check merged via head-swap'
}

@test "dedup: PR #N mid-prose in a LATER field still nudges (conservative)" {
    # `PR #907` buried inside third-field trigger prose does NOT dedup: a late
    # field only counts when its PR list carries the `(escape)`/`(collateral)`
    # annotation. Deliberately conservative — a false nudge is noise once, a
    # false dedup is a permanent silent exemption (the P1 this fix family
    # exists for). Pinned so a future widening has to flip this test consciously.
    printf '%s\n' '## 2026-06-10 · PR #950 · reverting PR #907 broke the packaging lane' > "$POSTMORTEM_LEDGER"
    prlist <<'JSON'
[{"number":907,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"d7"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"PR #907"* ]]
}

@test "dedup: trigger prose LEADING with PR #N still nudges (needs the annotation)" {
    # The harder variant (CodeRabbit round six): a trigger field that STARTS
    # with a PR reference — `· PR #907 was reverted …` — satisfied the earlier
    # "field starts with PR #" rule and silently deduped #907 forever. A late
    # field must carry the escape·collateral shape's own `(collateral)` /
    # `(escape)` annotation to count; leading prose position is not evidence.
    printf '%s\n' '## 2026-06-10 · PR #950 · PR #907 was reverted by the packaging fix' > "$POSTMORTEM_LEDGER"
    prlist <<'JSON'
[{"number":907,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"d8"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"PR #907"* ]]
}

@test "dedup: a combined-PR heading ending at the PR list suppresses the last PR" {
    # Exercises the `$` half of the `([^0-9]|$)` boundary. In the two cases above
    # the trailing PR is followed by ` · <trigger>`, so end-of-line is never
    # reached — dropping `|$` from the pattern leaves both of them GREEN. A
    # heading with no trigger field is the only shape that reaches it.
    _combined_heading_case '## 2026-06-10 · PR #906, #907, #908'
}

@test "dedup: a PR named in the heading's trigger AND listed is still suppressed" {
    # Guards against over-correcting: the field anchor must not break a PR that
    # legitimately appears in the list even when the trigger also mentions it.
    cat > "$POSTMORTEM_LEDGER" <<'MD'
## 2026-06-10 · PR #907 · red at merge, follow-up to /#907
MD
    prlist <<'JSON'
[{"number":907,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"d4"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"PR #907"* ]]
}

@test "dedup: an unrelated #N before the PR reference does not break dedup" {
    # A real ledger heading carries `#834` before `PR #941`. Anchoring on the
    # first `#` on the line (rather than the `·` field) dropped this entry and
    # would have re-nudged #941 forever — the over-correction direction.
    cat > "$POSTMORTEM_LEDGER" <<'MD'
## 2026-06-07 · coverage.yml (since #834 graduation), fixed by PR #941 · prose-promise gate
MD
    prlist <<'JSON'
[{"number":941,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"d5"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"PR #941"* ]]
}

# ============================================================================
# Merge-time required set (undatable-required-context-never-fails-blocking,
# tooling P2) — schema-2 snapshots carry requiredContexts, so "was this context
# required when THIS PR merged?" is a lookup: the effective-date heuristic and
# its WARN-only undatable carve-out apply only to pre-schema-2 history.
# ============================================================================

@test "merge-time set: an undatable never-reporting context flags per-PR again [P2]" {
    # The entry's headline case. "Never Reports" is required per the merge-time
    # snapshot but appears in NO rollup in the window — undatable by the
    # heuristic (WARN-only), but the snapshot removes the ambiguity: it was
    # required at THIS merge and did not report -> owed.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8040,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"j0"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"pr":8040,"mergeCommit":"j0","redChecks":[],"overrideLabels":[],"requiredContexts":["Test-delta gate","Windows + MSVC","Never Reports"],"schema":2}' > "$SNAPSHOT_LEDGER"
    run_detector
    [[ "$output" == *"PR #8040"* ]]
    [[ "$output" == *"required-absent: Never Reports [merge-time set]"* ]]
}

@test "merge-time set: a context required TODAY but not at merge time is not judged [P2]" {
    # The promotion wedge at zero risk: today's set (POSTMORTEM_REQUIRED_CONTEXTS)
    # includes Perf PR-fast, the merge-time set does not — the PR merged before
    # the promotion and must not flag, with no dating heuristic involved.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8041,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"j1"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"pr":8041,"mergeCommit":"j1","redChecks":[],"overrideLabels":[],"requiredContexts":["Test-delta gate","Windows + MSVC"],"schema":2}' > "$SNAPSHOT_LEDGER"
    run_detector
    [[ "$output" != *"PR #8041"* ]]
    [[ "$output" == *"no gate escapes owed"* ]]
}

@test "merge-time set: a schema-1 row (no requiredContexts) falls back to the heuristic [P2]" {
    # Pre-schema-2 history keeps its current judgement: the undatable context
    # stays a once-per-window WARN, never a per-PR owe.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    export POSTMORTEM_REQUIRED_CONTEXTS="Test-delta gate,Windows + MSVC,Never Reports"
    prlist <<'JSON'
[{"number":8042,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"j2"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"pr":8042,"mergeCommit":"j2","redChecks":[],"overrideLabels":[]}' > "$SNAPSHOT_LEDGER"
    run_detector
    [[ "$output" != *"PR #8042"* ]]
    [[ "$output" == *"present on NO merged PR"* ]]
    [[ "$output" == *"Never Reports"* ]]
}

@test "merge-time set: a recorded-[] set (capture-time config miss) falls back too [P2]" {
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    export POSTMORTEM_REQUIRED_CONTEXTS="Test-delta gate,Windows + MSVC,Never Reports"
    prlist <<'JSON'
[{"number":8043,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"j3"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"pr":8043,"mergeCommit":"j3","redChecks":[],"overrideLabels":[],"requiredContexts":[],"schema":2}' > "$SNAPSHOT_LEDGER"
    run_detector
    [[ "$output" != *"PR #8043"* ]]
    [[ "$output" == *"present on NO merged PR"* ]]
}

@test "merge-time set: the creation-lag grace still defers a fresh snapshotted merge [P2]" {
    # Lag is about run creation, not about which set to judge against — a merge
    # inside the grace window is deferred even with a schema-2 snapshot.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=99999999999
    prlist <<'JSON'
[{"number":8044,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"j4"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"pr":8044,"mergeCommit":"j4","redChecks":[],"overrideLabels":[],"requiredContexts":["Test-delta gate","Never Reports"],"schema":2}' > "$SNAPSHOT_LEDGER"
    run_detector
    [[ "$output" != *"PR #8044"* ]]
}

@test "merge-time set: --blocking exits 1 on the snapshotted never-reporting context [P2]" {
    # The cost the entry recorded, bought back: before this fix the same shape
    # was a WARN and --blocking exited 0.
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8045,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"j5"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"pr":8045,"mergeCommit":"j5","redChecks":[],"overrideLabels":[],"requiredContexts":["Test-delta gate","Windows + MSVC","Never Reports"],"schema":2}' > "$SNAPSHOT_LEDGER"
    run bash "$SCRIPT" --blocking
    [ "$status" -eq 1 ]
    [[ "$output" == *"required-absent: Never Reports [merge-time set]"* ]]
}

@test "merge-time set: set-but-EMPTY POSTMORTEM_REQUIRED_CONTEXTS disables the snapshot path too [P2]" {
    # The documented opt-out (header § Test seams: set-but-EMPTY is honoured,
    # inert required-by-name scope) must gate the snapshot lookup as well — a
    # schema-2 row otherwise silently re-enables the detector the operator
    # explicitly turned off.
    export POSTMORTEM_REQUIRED_CONTEXTS=""
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    prlist <<'JSON'
[{"number":8046,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"j6"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Test-delta gate","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"pr":8046,"mergeCommit":"j6","redChecks":[],"overrideLabels":[],"requiredContexts":["Test-delta gate","Never Reports"],"schema":2}' > "$SNAPSHOT_LEDGER"
    run_detector
    [[ "$output" != *"required-absent"* ]]
    [[ "$output" != *"PR #8046"* ]]
}

# ============================================================================
# postmortem-owed-graphql-504-reads-as-clean (tooling P1) — a failed or empty
# merged-PR fetch must read "window NOT scanned", never "merges clean"; a
# 5xx / timeout retries at a halved --limit before giving up.
# ============================================================================

@test "fetch: a 504 on every attempt reads NOT scanned, never merges clean (--list exit 0)" {
    export STUB_PRLIST_FAIL="HTTP 504: 504 Gateway Timeout (https://api.github.com/graphql)"
    run bash "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"postmortem-owed: merged-PR fetch failed (HTTP 504: 504 Gateway Timeout (https://api.github.com/graphql)) — window NOT scanned"* ]]
    [[ "$output" != *"merges clean"* ]]
    [[ "$output" != *"no gate escapes owed"* ]]
    # 60 → 30 → 15, then give up (two halvings by default).
    [ "$(paste -sd, "$PM_DATA/prlist_limits.log")" = "60,30,15" ]
}

@test "fetch: --blocking exits non-zero when the window was NOT scanned" {
    export STUB_PRLIST_FAIL="HTTP 504: 504 Gateway Timeout (https://api.github.com/graphql)"
    run bash "$SCRIPT" --blocking
    [ "$status" -eq 3 ]
    [[ "$output" == *"window NOT scanned"* ]]
    [[ "$output" != *"merges clean"* ]]
}

@test "fetch: --nudge stays advisory but says NOT scanned (no clean silence)" {
    export STUB_PRLIST_FAIL="HTTP 504: 504 Gateway Timeout (https://api.github.com/graphql)"
    run bash "$SCRIPT" --nudge
    [ "$status" -eq 0 ]
    [[ "$output" == *"window NOT scanned"* ]]
}

@test "fetch: a retry that succeeds at a smaller --limit scans normally" {
    export STUB_PRLIST_FAIL_ABOVE=30
    prlist <<'JSON'
[{"number":9201,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"r1"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run bash "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"retrying with --limit 30"* ]]
    [[ "$output" == *"postmortem owed: PR #9201 — red-check: Windows + MSVC"* ]]
    [[ "$output" != *"NOT scanned"* ]]
    [ "$(paste -sd, "$PM_DATA/prlist_limits.log")" = "60,30" ]
}

@test "fetch: a retried clean window still prints the clean line (rows were read)" {
    export STUB_PRLIST_FAIL_ABOVE=30
    prlist <<'JSON'
[{"number":9202,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"r2"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run bash "$SCRIPT" --blocking
    [ "$status" -eq 0 ]
    [[ "$output" == *"no gate escapes owed a postmortem (last 1 merges clean)"* ]]
}

@test "fetch: a non-transient failure is not retried" {
    export STUB_PRLIST_FAIL="HTTP 401: Bad credentials (https://api.github.com/graphql)"
    run bash "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"merged-PR fetch failed (HTTP 401: Bad credentials"*"window NOT scanned"* ]]
    [ "$(wc -l < "$PM_DATA/prlist_limits.log")" -eq 1 ]
}

@test "fetch: zero rows is NOT a clean window either" {
    # setup()'s default fixture is an empty merged-PR list.
    run bash "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"merged-PR fetch failed (0 merged PRs returned) — window NOT scanned"* ]]
    [[ "$output" != *"merges clean"* ]]
    run bash "$SCRIPT" --blocking
    [ "$status" -eq 3 ]
}

@test "fetch: an owed escape from another trigger still lists when the window was NOT scanned" {
    export STUB_PRLIST_FAIL="HTTP 502: Bad Gateway"
    printf 'deadbee\tfeat: sneaky direct push\n' > "$PM_DATA/gitlog_directpush.txt"
    echo 0 > "$PM_DATA/pulls_deadbee.txt"
    run bash "$SCRIPT" --blocking
    [ "$status" -eq 1 ]
    [[ "$output" == *"commit deadbee — direct push"* ]]
    [[ "$output" == *"window NOT scanned"* ]]
}

# ============================================================================
# Trigger 5 — cr-context-not-green (cr-gate-greens-with-no-cr-status-on-head,
# item 4): merged while the CR findings StatusContext was never green, with no
# cr-out-of-band and no policy exemption.
# ============================================================================

@test "cr-context-not-green: merged with CR findings PENDING and no cr-out-of-band owes" {
    prlist <<'JSON'
[{"number":9301,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g1"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"},
    {"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","createdAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"postmortem owed: PR #9301 — cr-context-not-green: PENDING"* ]]
    run bash "$SCRIPT" --blocking
    [ "$status" -eq 1 ]
}

@test "cr-context-not-green: the LATEST CR findings status decides (a later SUCCESS clears an earlier PENDING)" {
    prlist <<'JSON'
[{"number":9302,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g2"},"labels":[],
  "statusCheckRollup":[
    {"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","createdAt":"2026-06-10T08:00:00Z"},
    {"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"SUCCESS","createdAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"PR #9302"* ]]
    [[ "$output" == *"no gate escapes owed"* ]]
}

@test "cr-context-not-green: a live cr-out-of-band label hands the PR to the override trigger instead" {
    prlist <<'JSON'
[{"number":9303,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g3"},"labels":[{"name":"cr-out-of-band"}],
  "statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","createdAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","startedAt":"2026-06-10T09:00:00Z"}]}' > "$PM_DATA/rollup_9303.json"
    run_detector
    [[ "$output" == *"PR #9303 — override: cr-out-of-band"* ]]
    [[ "$output" != *"cr-context-not-green"* ]]
}

@test "cr-context-not-green: cr-out-of-band recorded only in the snapshot (label stripped post-merge) still exempts" {
    prlist <<'JSON'
[{"number":9304,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g4"},"labels":[],
  "statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","createdAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"pr":9304,"mergeCommit":"g4","redChecks":["CodeRabbit"],"overrideLabels":["cr-out-of-band"]}' > "$SNAPSHOT_LEDGER"
    run_detector
    [[ "$output" != *"cr-context-not-green"* ]]
    [[ "$output" == *"PR #9304 — red-check: CodeRabbit; override: cr-out-of-band"* ]]
}

@test "cr-context-not-green: a self-improvement-only diff is CR-exempt by policy" {
    prlist <<'JSON'
[{"number":9305,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g5"},"labels":[],
  "statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","createdAt":"2026-06-10T09:00:00Z"}]}]
JSON
    printf 'docs/self-improvement/categories/tooling/x.md\ndocs/self-improvement/postmortems.md\n' > "$PM_DATA/prfiles_9305.txt"
    run_detector
    [[ "$output" != *"PR #9305"* ]]
}

@test "cr-context-not-green: one code file outside docs/self-improvement/ removes the exemption" {
    prlist <<'JSON'
[{"number":9306,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g6"},"labels":[],
  "statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","createdAt":"2026-06-10T09:00:00Z"}]}]
JSON
    printf 'docs/self-improvement/postmortems.md\nagents/scripts/core/x.sh\n' > "$PM_DATA/prfiles_9306.txt"
    run_detector
    [[ "$output" == *"PR #9306 — cr-context-not-green: PENDING"* ]]
}

@test "cr-context-not-green: a Dependabot github-actions bump is CR-exempt by policy" {
    prlist <<'JSON'
[{"number":9307,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g7"},"labels":[],
  "statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","createdAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo 'dependabot[bot] dependabot/github_actions/actions/checkout-7.0.2' > "$PM_DATA/prmeta_9307.txt"
    run_detector
    [[ "$output" != *"PR #9307"* ]]
}

@test "cr-context-not-green: a FAILURE already named by trigger 1 is not repeated" {
    prlist <<'JSON'
[{"number":9308,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g8"},"labels":[],
  "statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"FAILURE","createdAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"PR #9308 — red-check: CR findings (0 actionable)"* ]]
    [[ "$output" != *"cr-context-not-green"* ]]
}

@test "cr-context-not-green: snapshot path (poller passed) is still judged on the live CR context" {
    # Class A/B: the poller's grace expiry greened a silent CR, so the snapshot
    # is clean (redChecks=[]) while the CR findings context never went green.
    prlist <<'JSON'
[{"number":9309,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"g9"},"labels":[],
  "statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","createdAt":"2026-06-10T09:00:00Z"}]}]
JSON
    echo '{"pr":9309,"mergeCommit":"g9","redChecks":[],"overrideLabels":[]}' > "$SNAPSHOT_LEDGER"
    run_detector
    [[ "$output" == *"PR #9309 — cr-context-not-green: PENDING"* ]]
}

@test "cr-context-not-green: ABSENT on a code PR owes once the gate is live in the window and past grace" {
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    export POSTMORTEM_REQUIRED_CONTEXTS=""
    prlist <<'JSON'
[{"number":9310,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"h0"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]},
 {"number":9311,"mergedAt":"2026-06-09T10:00:00Z","mergeCommit":{"oid":"h1"},"labels":[],
  "statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"SUCCESS","createdAt":"2026-06-09T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" == *"PR #9310 — cr-context-not-green: absent"* ]]
    [[ "$output" != *"PR #9311"* ]]
}

@test "cr-context-not-green: ABSENT is inert when no PR in the window carries the context (gate not live)" {
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    export POSTMORTEM_REQUIRED_CONTEXTS=""
    prlist <<'JSON'
[{"number":9312,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"h2"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-10T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"cr-context-not-green"* ]]
    [[ "$output" == *"no gate escapes owed"* ]]
}

@test "cr-context-not-green: ABSENT on a PR merged before the gate was first seen live is not judged" {
    export POSTMORTEM_ABSENT_GRACE_SECONDS=0
    export POSTMORTEM_REQUIRED_CONTEXTS=""
    prlist <<'JSON'
[{"number":9313,"mergedAt":"2026-06-08T10:00:00Z","mergeCommit":{"oid":"h3"},"labels":[],
  "statusCheckRollup":[{"__typename":"CheckRun","name":"Windows + MSVC","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-08T09:00:00Z"}]},
 {"number":9314,"mergedAt":"2026-06-09T10:00:00Z","mergeCommit":{"oid":"h4"},"labels":[],
  "statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"SUCCESS","createdAt":"2026-06-09T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"PR #9313"* ]]
}

@test "cr-context-not-green: ABSENT inside the run-creation grace window is not judged" {
    # setup() keeps every fixture inside an absurd grace (absent_judgeable=0).
    export POSTMORTEM_REQUIRED_CONTEXTS=""
    prlist <<'JSON'
[{"number":9315,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"h5"},"labels":[],
  "statusCheckRollup":[]},
 {"number":9316,"mergedAt":"2026-06-09T10:00:00Z","mergeCommit":{"oid":"h6"},"labels":[],
  "statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"SUCCESS","createdAt":"2026-06-09T09:00:00Z"}]}]
JSON
    run_detector
    [[ "$output" != *"PR #9315"* ]]
}

# ============================================================================
# CR findings evidence is read AT THE MERGE, and a waiver's own green is not one
# ============================================================================

# cr_pr <number> <labels-json> <live-state> — one merged PR (merged 10:00) whose
# rollup carries one CR findings context.
cr_pr() {
    printf '[{"number":%s,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"m%s"},"labels":%s,
      "statusCheckRollup":[{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"%s","startedAt":"2026-06-10T10:05:00Z"}]}]\n' \
        "$1" "$1" "$2" "$3" > "$PM_PRLIST_FIXTURE"
    # The same head as gh pr view serves it, so a reader of the live rollup sees it too.
    jq '{statusCheckRollup: .[0].statusCheckRollup}' "$PM_PRLIST_FIXTURE" > "$PM_DATA/rollup_$1.json"
}

# cr_status <state> <HH:MM> <description> — one REST status object.
cr_status() {
    printf '{"context":"CR findings (0 actionable)","state":"%s","created_at":"2026-06-10T%s:00Z","description":"%s"}' "$1" "$2" "$3"
}

WAIVED_DESC="cr-out-of-band + cr-disposition set — gate overridden"

@test "cr at merge: a PENDING posted after the merge does not flag a head that was green at the merge" {
    cr_pr 9401 '[]' PENDING
    printf '[%s,%s]' "$(cr_status pending 10:05 awaiting)" "$(cr_status success 09:50 'CodeRabbit clean review')" > "$PM_DATA/statuses_9401.json"
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #9401"* ]]
}

@test "cr at merge: PENDING before the merge is still flagged, whatever came after" {
    cr_pr 9402 '[]' PENDING
    printf '[%s,%s]' "$(cr_status pending 10:05 awaiting)" "$(cr_status pending 09:50 awaiting)" > "$PM_DATA/statuses_9402.json"
    run_detector
    [[ "$output" == *"PR #9402 — cr-context-not-green: PENDING"* ]]
}

@test "cr at merge: a waiver whose label was stripped after the merge owes as the override (#2370 shape)" {
    cr_pr 9403 '[]' PENDING
    printf '[%s,%s]' "$(cr_status pending 10:05 awaiting)" "$(cr_status success 09:50 "$WAIVED_DESC")" > "$PM_DATA/statuses_9403.json"
    run_detector
    [[ "$output" == *"PR #9403 — override: cr-out-of-band (label removed after the merge)"* ]]
    [[ "$output" != *"cr-context-not-green"* ]]
}

@test "cr at merge: a FAILURE posted after the merge is no red check of a head that was green (#2791 shape)" {
    cr_pr 9405 '[]' FAILURE
    printf '[%s,%s]' "$(cr_status failure 10:05 'no review')" "$(cr_status success 09:50 'CodeRabbit clean review')" > "$PM_DATA/statuses_9405.json"
    run_detector
    [[ "$output" != *"PR #9405"* ]]
}

@test "cr at merge: a post-merge FAILURE over a waived green owes as the override, not as a red check" {
    local n
    for n in 9406 9407; do   # label stripped, label kept
        if [ "$n" = 9406 ]; then cr_pr "$n" '[]' FAILURE; else cr_pr "$n" '[{"name":"cr-out-of-band"}]' FAILURE; fi
        printf '[%s,%s]' "$(cr_status failure 10:05 'no review')" "$(cr_status success 09:50 "$WAIVED_DESC")" > "$PM_DATA/statuses_$n.json"
        run_detector
        [[ "$output" == *"PR #$n — override: cr-out-of-band"* ]] || { echo "$n: $output"; false; }
        [[ "$output" != *"red-check"* && "$output" != *"cr-context-not-green"* ]]
        [ "$(grep -o 'override:' <<< "$output" | wc -l)" -eq 1 ]
    done
}

@test "cr at merge: a post-merge FAILURE over a pending gate names the pending gate, not a red check" {
    cr_pr 9410 '[]' FAILURE
    printf '[%s,%s]' "$(cr_status failure 10:05 'no review')" "$(cr_status pending 09:50 awaiting)" > "$PM_DATA/statuses_9410.json"
    run_detector
    [[ "$output" == *"PR #9410 — cr-context-not-green: PENDING"* ]]
    [[ "$output" != *"red-check"* ]]
}

@test "cr at merge: FAILURE at the merge stays a red check, and other red checks survive the split" {
    cr_pr 9408 '[]' FAILURE
    printf '[%s]' "$(cr_status failure 09:50 '2 findings')" > "$PM_DATA/statuses_9408.json"
    run_detector
    [[ "$output" == *"PR #9408 — red-check: CR findings (0 actionable)"* ]]
    cr_pr 9409 '[]' FAILURE
    jq '.[0].statusCheckRollup += [{__typename: "CheckRun", name: "Windows + MSVC", status: "COMPLETED", conclusion: "FAILURE", startedAt: "2026-06-10T09:00:00Z"}]' \
        "$PM_PRLIST_FIXTURE" > "$PM_PRLIST_FIXTURE.new" && mv "$PM_PRLIST_FIXTURE.new" "$PM_PRLIST_FIXTURE"
    printf '[%s,%s]' "$(cr_status failure 10:05 'no review')" "$(cr_status success 09:50 'CodeRabbit clean review')" > "$PM_DATA/statuses_9409.json"
    run_detector
    [[ "$output" == *"PR #9409 — red-check: Windows + MSVC"* ]]
    [[ "$output" != *"CR findings"* ]]
}

@test "cr at merge: an unreadable status history keeps the rollup verdict" {
    cr_pr 9404 '[]' PENDING
    export STUB_STATUSES_FAIL=1
    run_detector
    [[ "$output" == *"PR #9404 — cr-context-not-green: PENDING"* ]]
}

@test "cr waiver: a green the label posted owes on the live path, with and without Core source" {
    local n
    for n in 9411 9412; do
        cr_pr "$n" '[{"name":"cr-out-of-band"}]' SUCCESS
        printf '[%s]' "$(cr_status success 09:50 "$WAIVED_DESC")" > "$PM_DATA/statuses_$n.json"
        [ "$n" = 9411 ] && echo '{"files":[{"path":"docs/plans/active/x.md"}]}' > "$PM_DATA/files_$n.json"
        [ "$n" = 9412 ] && echo '{"files":[{"path":"Source/Core/src/X.cpp"}]}' > "$PM_DATA/files_$n.json"
        run_detector
        [[ "$output" == *"PR #$n — override: cr-out-of-band"* ]] || { echo "$n: $output"; false; }
    done
}

@test "cr waiver: a green the label posted owes on the snapshot path, with and without Core source" {
    local n
    for n in 9413 9414; do
        cr_pr "$n" '[]' SUCCESS
        echo "{\"pr\":$n,\"mergeCommit\":\"m$n\",\"gates\":\"GATES_PASSED\",\"redChecks\":[],\"overrideLabels\":[\"cr-out-of-band\"]}" > "$SNAPSHOT_LEDGER"
        printf '[%s]' "$(cr_status success 09:50 "$WAIVED_DESC")" > "$PM_DATA/statuses_$n.json"
        [ "$n" = 9413 ] && echo '{"files":[{"path":"docs/plans/active/x.md"}]}' > "$PM_DATA/files_$n.json"
        [ "$n" = 9414 ] && echo '{"files":[{"path":"Source/Core/src/X.cpp"}]}' > "$PM_DATA/files_$n.json"
        run_detector
        [[ "$output" == *"PR #$n — override: cr-out-of-band"* ]] || { echo "$n: $output"; false; }
    done
}

@test "cr waiver: a real clean review under the label owes nothing on the live path" {
    cr_pr 9415 '[{"name":"cr-out-of-band"}]' SUCCESS
    printf '[%s]' "$(cr_status success 09:50 'CodeRabbit clean review')" > "$PM_DATA/statuses_9415.json"
    echo '{"files":[{"path":"Source/Core/src/X.cpp"}]}' > "$PM_DATA/files_9415.json"
    run_detector
    [[ "$output" != *"PR #9415"* ]]
}

@test "cr waiver: a label-posted green on a policy-exempt diff dismissed nothing" {
    cr_pr 9416 '[{"name":"cr-out-of-band"}]' SUCCESS
    printf '[%s]' "$(cr_status success 09:50 "$WAIVED_DESC")" > "$PM_DATA/statuses_9416.json"
    echo 'docs/self-improvement/postmortems.md' > "$PM_DATA/prfiles_9416.txt"
    run_detector
    [[ "$output" != *"PR #9416"* ]]
}

@test "cr waiver: an unreadable status history keeps the override trigger" {
    cr_pr 9417 '[{"name":"cr-out-of-band"}]' SUCCESS
    echo '{"files":[{"path":"docs/notes.md"}]}' > "$PM_DATA/files_9417.json"
    export STUB_STATUSES_FAIL=1
    run_detector
    [[ "$output" == *"PR #9417 — override: cr-out-of-band"* ]]
}

# ============================================================================
# plan-lock-out-of-band on a snapshot row is judged against its redChecks
# ============================================================================

# planlock_live <pr> <conclusion> — the Plan-lock gate run on the PR's live head.
planlock_live() {
    printf '{"statusCheckRollup":[{"__typename":"CheckRun","name":"Plan-lock gate","status":"COMPLETED","conclusion":"%s","startedAt":"2026-06-10T09:00:00Z"}]}' "$2" > "$PM_DATA/rollup_$1.json"
}

@test "plan-lock waiver: an empty redChecks does not hide a gate that was red, or not reported (hand-run append)" {
    prlist <<'JSON'
[{"number":9424,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p4"},"labels":[],"statusCheckRollup":[]},
 {"number":9425,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p5"},"labels":[],"statusCheckRollup":[]}]
JSON
    {
        echo '{"pr":9424,"mergeCommit":"p4","gates":"GATES_PASSED","redChecks":[],"overrideLabels":["plan-lock-out-of-band"]}'
        echo '{"pr":9425,"mergeCommit":"p5","gates":"GATES_PASSED","redChecks":[],"overrideLabels":["plan-lock-out-of-band"]}'
    } > "$SNAPSHOT_LEDGER"
    planlock_live 9424 FAILURE
    run_detector
    [[ "$output" == *"PR #9424 — override: plan-lock-out-of-band"* ]]
    [[ "$output" == *"PR #9425 — override: plan-lock-out-of-band"* ]]
}

@test "plan-lock waiver: a GATES_PASSED row without Plan-lock gate red owes nothing for the label" {
    planlock_live 9420 SUCCESS
    prlist <<'JSON'
[{"number":9420,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p0"},"labels":[],"statusCheckRollup":[]}]
JSON
    echo '{"pr":9420,"mergeCommit":"p0","gates":"GATES_PASSED","redChecks":[],"overrideLabels":["plan-lock-out-of-band"]}' > "$SNAPSHOT_LEDGER"
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" != *"PR #9420"* ]]
}

@test "plan-lock waiver: Plan-lock gate red, or a BACKFILLED row, still owes" {
    planlock_live 9421 SUCCESS; planlock_live 9422 SUCCESS   # re-run green since
    prlist <<'JSON'
[{"number":9421,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p1"},"labels":[],"statusCheckRollup":[]},
 {"number":9422,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p2"},"labels":[],"statusCheckRollup":[]}]
JSON
    {
        echo '{"pr":9421,"mergeCommit":"p1","gates":"GATES_PASSED","redChecks":["Plan-lock gate"],"overrideLabels":["plan-lock-out-of-band"]}'
        echo '{"pr":9422,"mergeCommit":"p2","gates":"BACKFILLED","redChecks":[],"overrideLabels":["plan-lock-out-of-band"]}'
    } > "$SNAPSHOT_LEDGER"
    run_detector
    [[ "$output" == *"PR #9421 — red-check: Plan-lock gate; override: plan-lock-out-of-band"* ]]
    [[ "$output" == *"PR #9422 — override: plan-lock-out-of-band"* ]]
}

@test "plan-lock waiver: dropping it keeps the other labels of the row" {
    planlock_live 9423 SUCCESS
    prlist <<'JSON'
[{"number":9423,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"p3"},"labels":[],"statusCheckRollup":[]}]
JSON
    echo '{"pr":9423,"mergeCommit":"p3","gates":"GATES_PASSED","redChecks":[],"overrideLabels":["plan-lock-out-of-band","perf-out-of-band"]}' > "$SNAPSHOT_LEDGER"
    run_detector
    [[ "$output" == *"PR #9423 — override: perf-out-of-band"* ]]
    [[ "$output" != *"plan-lock-out-of-band"* ]]
}

@test "fetch: a window shrunk by a GitHub 504 says it is reduced" {
    prlist <<'JSON'
[{"number":9430,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"w0"},"labels":[],"statusCheckRollup":[]}]
JSON
    export STUB_PRLIST_FAIL_ABOVE=30
    run_detector
    [ "$status" -eq 0 ]
    [[ "$output" == *"REDUCED window (newest 30 PRs instead of 60"* ]]
}

@test "fetch: --nudge says it on stdout, the only stream a SessionStart hook passes on" {
    prlist <<'JSON'
[{"number":9431,"mergedAt":"2026-06-10T10:00:00Z","mergeCommit":{"oid":"w1"},"labels":[],"statusCheckRollup":[]}]
JSON
    export STUB_PRLIST_FAIL_ABOVE=30
    run bash -c 'bash "$1" --nudge 2>/dev/null' _ "$SCRIPT"
    [[ "$output" == *"REDUCED window"* ]]
}
