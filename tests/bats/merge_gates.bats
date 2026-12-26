#!/usr/bin/env bats
# tests/bats/merge_gates.bats
# ----------------------------------------------------------------------------
# Bats tests for agents/scripts/core/merge-gates.sh — poll_merge_gates + helpers.
#
# Stubs `gh` on PATH; reads fixtures from tests/fixtures/merge_gates_*.json;
# mutates fixtures in-flight via jq (`fixture_override` helper) — same
# dependency as the poller-under-test.
#
# Requires: bash, jq (on PATH), bats.
# ----------------------------------------------------------------------------

# Empty until set: teardown deletes it, also when setup skips or fails.
STUB_BIN_DIR=""

setup() {
    # The host config's plan_locks.generated_paths must not leak in: no lock can hold a
    # path listed there, so a test's locked file would stop colliding.
    export LTC_GENERATED_OVERRIDE=""
    # Autonomous mode must not leak in either direction: a host whose config
    # turns it on would stamp merges and append grant rows to the REAL ledger.
    # Every <prefix>_AUTONOMY override, whatever the enclosing project's prefix.
    while read -r _v; do unset "$_v"; done < <(compgen -e | grep '_AUTONOMY$' || true)
    export SMATCHET_AUTONOMY=off
    AUTONOMY_GRANTS_LEDGER="${BATS_TEST_TMPDIR:-$(mktemp -d)}/autonomy-grants.jsonl"
    export AUTONOMY_GRANTS_LEDGER
    REPO_ROOT="$(git rev-parse --show-toplevel)"
    export REPO_ROOT
    export FIXTURES_DIR="$REPO_ROOT/tests/fixtures"
    export SCRIPTS_DIR="$REPO_ROOT/agents/scripts/core"

    # Standard test env
    export ORCH_USER="alexkonstantonis"
    export MERGE_GATES_POLL_INTERVAL=0
    export MERGE_GATES_MAX_POLLS=1
    export MERGE_GATES_TIMEOUT_SECONDS=3600

    # Required-context cross-check default: EMPTY (detector inert). The existing
    # fixtures use synthetic context names (build / ci/standalone / …) that do
    # NOT match the live project.config.json required_contexts, so without this
    # override every legacy pass test would newly block on `required-missing`.
    # Setting the override to "" (set-but-empty) bypasses the config read and
    # keeps the required-absent detector inert for legacy tests. The new
    # required-absent tests opt into a fixture-matching set explicitly.
    export MERGE_GATES_REQUIRED_CONTEXTS=""

    # Freshness guard OFF for the suite. The production default is "block"
    # (a caller about to merge does not reliably read a warning), but the guard's data layer is a real
    # `git fetch origin develop` + blob compare against the CHECKOUT UNDER TEST. Left
    # at the default, every one of the ~170 tests below would attempt a network fetch
    # and then legitimately BLOCK because the working tree differs from origin/develop —
    # which is true of any branch mid-development, including the one adding these
    # tests. That is unrelated I/O and unrelated output in every unrelated test.
    # The dedicated freshness tests drive the guard explicitly via
    # MERGE_GATES_FRESHNESS + the MERGE_GATES_FRESH_*_BLOB injection seams.
    export MERGE_GATES_FRESHNESS=off

    # Stub gh on PATH
    STUB_BIN_DIR="$(mktemp -d)"
    export STUB_BIN_DIR
    cat > "$STUB_BIN_DIR/gh" <<'STUB'
#!/usr/bin/env bash
# Stub gh — bats-controlled via env vars.
#   MERGE_GATES_STUB_GH_FAIL       — when set, exit 1 with the value to stderr
#   MERGE_GATES_TEST_FIXTURE       — path to fixture for `gh api graphql`
#   MERGE_GATES_STUB_READY_STDERR  — stderr for `gh pr ready`
#   MERGE_GATES_STUB_READY_EXIT    — exit code for `gh pr ready` (default 0)
#   MERGE_GATES_STUB_VIEW_ISDRAFT  — value returned for `gh pr view --json isDraft`
#                                   (default: false; "true" / "false" / "" )
#   MERGE_GATES_STUB_VIEW_EXIT     — exit code for `gh pr view` (default 0)
#   MERGE_GATES_STUB_ARGV_FILE     — append every `gh api graphql` argv element
#                                   here, one per line (argv-shape assertions)
#   MERGE_GATES_STUB_JQ            — jq binary the `--jq` emulation runs
#                                   (default: jq on PATH; a no-jq PATH test
#                                   passes an absolute path)
case "$1" in
    api)
        if [ "$2" = "graphql" ]; then
            if [ -n "${MERGE_GATES_STUB_ARGV_FILE:-}" ]; then
                printf '%s\n' "$@" >> "$MERGE_GATES_STUB_ARGV_FILE"
            fi
            if [ -n "${MERGE_GATES_STUB_GH_FAIL:-}" ]; then
                echo "$MERGE_GATES_STUB_GH_FAIL" >&2
                exit 1
            fi
            fixture="${MERGE_GATES_TEST_FIXTURE:?stub gh: fixture not set}"
            # Emulate `gh api graphql --jq <filter>`: real gh applies the filter
            # with its bundled jq. The test harness has standalone jq on PATH, so
            # use it to reproduce gh's --jq behaviour (raw output, comma-stream =
            # one line per result). Falls back to raw cat when no --jq passed.
            _filter=""; _prev=""
            for _a in "$@"; do
                if [ "$_prev" = "--jq" ]; then _filter="$_a"; break; fi
                _prev="$_a"
            done
            if [ -n "$_filter" ]; then
                "${MERGE_GATES_STUB_JQ:-jq}" -r "$_filter" "$fixture"; exit $?
            fi
            cat "$fixture"
            exit 0
        fi
        # `gh api repos/.../contents/<path>` — used by poll_merge_gates' H12
        # cr_installed probe. Default: simulate 404 (no .coderabbit.yaml/.yml
        # in the test repo). Override via env for the specific H12 + grace
        # tests:
        #   MERGE_GATES_STUB_CR_CONFIG=200       → file present
        #   MERGE_GATES_STUB_CR_CONFIG=404       → confirmed absent (default)
        #   MERGE_GATES_STUB_CR_CONFIG=401       → auth failure (other error)
        #   MERGE_GATES_STUB_CR_CONFIG=transient → network-style error
        #   MERGE_GATES_STUB_COMPARE_FILES — newline list the compare API returns
        #                                    (unset → the call fails)
        case "$2" in
            */compare/*...*)
                [ -n "${MERGE_GATES_STUB_COMPARE_FILES+x}" ] || exit 1
                printf '%s' "$MERGE_GATES_STUB_COMPARE_FILES"
                [ -z "$MERGE_GATES_STUB_COMPARE_FILES" ] || echo
                exit 0 ;;
            */contents/.coderabbit.yaml|*/contents/.coderabbit.yml)
                case "${MERGE_GATES_STUB_CR_CONFIG:-404}" in
                    200) exit 0 ;;
                    404) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
                    401) echo "gh: HTTP 401: Bad credentials" >&2; exit 1 ;;
                    *)   echo "gh: stub transient error (no HTTP code)" >&2; exit 1 ;;
                esac
                ;;
            */commits/*/check-suites)
                # Phantom-blocker listing. The caller's real --jq filter runs over
                # MERGE_GATES_STUB_HEAD_SUITES, a JSON array of REST check suites
                # (unset -> []; "fail" -> list error).
                [ "${MERGE_GATES_STUB_HEAD_SUITES:-}" = fail ] && { echo "gh: stub check-suites error" >&2; exit 1; }
                _filter=""; _prev=""
                for _a in "$@"; do
                    if [ "$_prev" = "--jq" ]; then _filter="$_a"; break; fi
                    _prev="$_a"
                done
                printf '{"check_suites": %s}' "${MERGE_GATES_STUB_HEAD_SUITES:-[]}" \
                    | "${MERGE_GATES_STUB_JQ:-jq}" -r "$_filter"; exit $?
                ;;
            */actions/runs)
                # Two probes share this path; the cancelled-pending probe is
                # the one that passes a head_sha=<sha> field.
                _has_head_sha=""
                for _a in "$@"; do
                    case "$_a" in head_sha=*) _has_head_sha=1 ;; esac
                done
                if [ -n "$_has_head_sha" ]; then
                    # Cancelled-pending probe: gh api .../actions/runs -X GET
                    #   -f head_sha=<sha> -f per_page=100 --jq '... @tsv'
                    #   MERGE_GATES_STUB_HEAD_RUNS — final TSV output, one run
                    #     per line: id<TAB>status<TAB>conclusion<TAB>name[<TAB>suite id]
                    #     (unset/empty → no runs on head); "fail" → probe error
                    case "${MERGE_GATES_STUB_HEAD_RUNS:-}" in
                        fail) echo "gh: stub head-runs error" >&2; exit 1 ;;
                        "")   exit 0 ;;
                        *)    printf '%s\n' "$MERGE_GATES_STUB_HEAD_RUNS"; exit 0 ;;
                    esac
                fi
                # Outage probe: gh api repos/<o>/<r>/actions/runs -X GET
                #   -f "created=>=<iso>" -f per_page=1 --jq '.total_count'
                #   MERGE_GATES_STUB_RUNS_CREATED — total_count to report
                #                                   (default 1 = Actions alive)
                #                                   "fail" → probe error
                case "${MERGE_GATES_STUB_RUNS_CREATED:-1}" in
                    fail) echo "gh: stub actions/runs error" >&2; exit 1 ;;
                    *)    echo "${MERGE_GATES_STUB_RUNS_CREATED:-1}"; exit 0 ;;
                esac
                ;;
            */pulls/*/files*)
                # Plan CI-proof gate, step 1: the PR's file list. The caller's real
                # --jq filter runs over a pulls/<n>/files-shaped JSON array, so an
                # entry with no `patch` key is modelled the way the API sends it.
                #   MERGE_GATES_STUB_PR_FILES_JSON — that array; unset → [] (the PR
                #   changes nothing this gate reads); "fail" → list error
                _filter=""; _prev=""
                for _a in "$@"; do
                    if [ "$_prev" = "--jq" ]; then _filter="$_a"; break; fi
                    _prev="$_a"
                done
                case "$_filter" in
                    *@tsv*) ;;   # the plan CI-proof gate's list (below)
                    *.filename*@base64*)
                        # The stale-red Plan-lock re-check's changed-file list:
                        # MERGE_GATES_STUB_PR_DIFF, one true name per line
                        # (unset/empty -> []; "fail" -> error), plus
                        # MERGE_GATES_STUB_PR_RENAMES, one "old<TAB>new[<TAB>status]"
                        # per line, served as {filename: new, previous_filename:
                        # old, status: status (default "renamed")}.
                        [ "${MERGE_GATES_STUB_PR_DIFF:-}" = fail ] && { echo "gh: stub pr files error" >&2; exit 1; }
                        {
                            [ -z "${MERGE_GATES_STUB_PR_DIFF:-}" ] \
                                || printf '%s\n' "$MERGE_GATES_STUB_PR_DIFF" | jq -R '{filename: .}'
                            [ -z "${MERGE_GATES_STUB_PR_RENAMES:-}" ] \
                                || printf '%s\n' "$MERGE_GATES_STUB_PR_RENAMES" \
                                    | jq -R 'split("\t") | {status: (.[2] // "renamed"), previous_filename: .[0], filename: .[1]}'
                        } | jq -s . | "${MERGE_GATES_STUB_JQ:-jq}" -r "$_filter"; exit $? ;;
                esac
                [ "${MERGE_GATES_STUB_PR_FILES_JSON:-}" = fail ] && { echo "gh: stub pr files error" >&2; exit 1; }
                printf '%s' "${MERGE_GATES_STUB_PR_FILES_JSON:-[]}" | "${MERGE_GATES_STUB_JQ:-jq}" -r "$_filter"; exit $?
                ;;
            */contents/docs/plans/*)
                # Step 2: a plan's head copy, base64 (the --jq .content output).
                #   MERGE_GATES_STUB_PLAN_FILE — local file served for every plan
                #   path; unset → read error
                #   MERGE_GATES_STUB_PLAN_UNREADABLE — a path substring that errors
                case "$2" in
                    *"${MERGE_GATES_STUB_PLAN_UNREADABLE:-//none//}"*) echo "gh: stub contents error" >&2; exit 1 ;;
                esac
                if [ -n "${MERGE_GATES_STUB_PLAN_FILE:-}" ]; then
                    base64 < "$MERGE_GATES_STUB_PLAN_FILE"; exit 0
                fi
                echo "gh: stub contents error" >&2; exit 1
                ;;
            */commits/*/statuses*)
                # Step 3b: the head's commit-status contexts, one per line.
                #   MERGE_GATES_STUB_STATUS_CONTEXTS (default: none; "fail" → read error)
                [ "${MERGE_GATES_STUB_STATUS_CONTEXTS:-}" = fail ] && { echo "gh: stub statuses error" >&2; exit 1; }
                [ -n "${MERGE_GATES_STUB_STATUS_CONTEXTS:-}" ] && printf '%s\n' "$MERGE_GATES_STUB_STATUS_CONTEXTS"
                exit 0
                ;;
            */issues/*/labels*)
                # Plan CI-proof waiver read: the PR's label names, one per line.
                #   MERGE_GATES_STUB_LABELS (default: none)
                [ -n "${MERGE_GATES_STUB_LABELS:-}" ] && printf '%s\n' "$MERGE_GATES_STUB_LABELS"
                exit 0
                ;;
            */pulls/*)
                # Silent-BLOCKED live probe step 1: gh api repos/<o>/<r>/pulls/<n>
                #   --jq .base.ref (the PR's ACTUAL base for the protection read).
                #   MERGE_GATES_STUB_BASE_REF — base ref to emit; unset → error
                #   (forces the config fallback, so only opted-in tests take
                #   the live path).
                if [ -n "${MERGE_GATES_STUB_BASE_REF:-}" ]; then
                    echo "$MERGE_GATES_STUB_BASE_REF"; exit 0
                fi
                echo "gh: stub pulls error" >&2; exit 1
                ;;
            */commits/*/check-runs*)
                # Plan CI-proof gate, step 3, when the call passes -f check_name=<n>:
                # the caller's real --jq filter runs over {"check_runs": <runs>}.
                #   MERGE_GATES_STUB_PROOF_RUNS_JSON — object: check name → array of
                #   check-run objects; a name not in it → []; "fail" → lookup error
                _proof_name=""
                for _a in "$@"; do
                    case "$_a" in check_name=*) _proof_name="${_a#check_name=}" ;; esac
                done
                if [ -n "$_proof_name" ]; then
                    [ "${MERGE_GATES_STUB_PROOF_RUNS_JSON:-}" = fail ] && { echo "gh: stub check-runs error" >&2; exit 1; }
                    _filter=""; _prev=""
                    for _a in "$@"; do
                        if [ "$_prev" = "--jq" ]; then _filter="$_a"; break; fi
                        _prev="$_a"
                    done
                    printf '%s' "${MERGE_GATES_STUB_PROOF_RUNS_JSON:-{\}}" \
                        | "${MERGE_GATES_STUB_JQ:-jq}" --arg n "$_proof_name" '{check_runs: (.[$n] // [])}' \
                        | "${MERGE_GATES_STUB_JQ:-jq}" -r "$_filter"; exit $?
                fi
                # The stale-GREEN Plan-lock note: the caller's real --jq filter runs
                # over a {"check_runs": [...]} page.
                #   MERGE_GATES_STUB_PLANLOCK_RUNS_JSON — that page (default: no
                #   such check on the head); "fail" → read error
                case "$*" in *fromdateiso8601*)
                    [ "${MERGE_GATES_STUB_PLANLOCK_RUNS_JSON:-}" = fail ] && { echo "gh: stub check-runs error" >&2; exit 1; }
                    _filter=""; _prev=""
                    for _a in "$@"; do
                        if [ "$_prev" = "--jq" ]; then _filter="$_a"; break; fi
                        _prev="$_a"
                    done
                    [ -n "${MERGE_GATES_STUB_PLANLOCK_RUNS_JSON:-}" ] || MERGE_GATES_STUB_PLANLOCK_RUNS_JSON='{"check_runs":[]}'
                    printf '%s' "$MERGE_GATES_STUB_PLANLOCK_RUNS_JSON" | "${MERGE_GATES_STUB_JQ:-jq}" -r "$_filter"; exit $? ;;
                esac
                # Stale-red Plan-lock re-check, step 1: the head's latest
                # "Plan-lock gate" run id (the --jq output).
                #   MERGE_GATES_STUB_PLANLOCK_RUN_ID — id to emit (default 4242)
                echo "${MERGE_GATES_STUB_PLANLOCK_RUN_ID:-4242}"; exit 0
                ;;
            */check-runs/*/annotations*)
                # Step 2: that run's annotation messages, one per line.
                #   MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS — the messages; unset
                #   → error (the red's cause is unreadable)
                #   MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS_JSON — a raw API page
                #   instead, run through the caller's real --jq filter
                #   MERGE_GATES_STUB_ANN_URL_FILE — record the requested path
                #   MERGE_GATES_STUB_ANN_FAIL_FIRST — fail this many reads first
                #   (counted in $MERGE_GATES_STUB_ANN_FAIL_FIRST_FILE)
                if [ -n "${MERGE_GATES_STUB_ANN_URL_FILE:-}" ]; then
                    printf '%s\n' "$2" >> "$MERGE_GATES_STUB_ANN_URL_FILE"
                fi
                if [ -n "${MERGE_GATES_STUB_ANN_FAIL_FIRST:-}" ]; then
                    _n=$(( $(cat "$MERGE_GATES_STUB_ANN_FAIL_FIRST_FILE" 2>/dev/null || echo 0) + 1 ))
                    printf '%s' "$_n" > "$MERGE_GATES_STUB_ANN_FAIL_FIRST_FILE"
                    if [ "$_n" -le "$MERGE_GATES_STUB_ANN_FAIL_FIRST" ]; then
                        echo "gh: stub annotations transient error" >&2; exit 1
                    fi
                fi
                if [ -n "${MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS_JSON:-}" ]; then
                    _filter=""; _prev=""
                    for _a in "$@"; do
                        if [ "$_prev" = "--jq" ]; then _filter="$_a"; break; fi
                        _prev="$_a"
                    done
                    printf '%s' "$MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS_JSON" \
                        | "${MERGE_GATES_STUB_JQ:-jq}" -r "${_filter:-.}"; exit $?
                fi
                if [ -n "${MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS+x}" ]; then
                    printf '%s\n' "$MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS"; exit 0
                fi
                echo "gh: stub annotations error" >&2; exit 1
                ;;
            */branches/*/protection)
                # Step 2: protection read for the base from step 1. Appends the
                # requested path to a file so a test can assert WHICH branch
                # was queried (stdout/stderr are captured by the SUT).
                #   MERGE_GATES_STUB_PROTECTION — "true" / "false"; unset → error
                #   MERGE_GATES_STUB_PROTECTION_PATH_FILE — record "$2" here
                if [ -n "${MERGE_GATES_STUB_PROTECTION_PATH_FILE:-}" ]; then
                    echo "$2" >> "$MERGE_GATES_STUB_PROTECTION_PATH_FILE"
                fi
                if [ -n "${MERGE_GATES_STUB_PROTECTION:-}" ]; then
                    echo "$MERGE_GATES_STUB_PROTECTION"; exit 0
                fi
                echo "gh: stub protection error" >&2; exit 1
                ;;
        esac
        ;;
    pr)
        if [ "$2" = "ready" ]; then
            if [ -n "${MERGE_GATES_STUB_READY_MARKER:-}" ]; then
                # Marker file — caller's subshell may swallow our stderr, but
                # the file persists so a test can assert invocation.
                : > "$MERGE_GATES_STUB_READY_MARKER"
            fi
            if [ -n "${MERGE_GATES_STUB_READY_STDERR:-}" ]; then
                echo "$MERGE_GATES_STUB_READY_STDERR" >&2
            fi
            exit "${MERGE_GATES_STUB_READY_EXIT:-0}"
        fi
        if [ "$2" = "view" ]; then
            # gh pr view <pr> --json isDraft --jq .isDraft
            # Stub only emits the `--jq .isDraft` path — emit the raw value.
            if [ "${MERGE_GATES_STUB_VIEW_EXIT:-0}" -ne 0 ]; then
                echo "stub-gh: pr view failure" >&2
                exit "${MERGE_GATES_STUB_VIEW_EXIT}"
            fi
            echo "${MERGE_GATES_STUB_VIEW_ISDRAFT:-false}"
            exit 0
        fi
        if [ "$2" = "diff" ]; then
            # gh pr diff <pr> --repo <o/r> --name-only — no longer the stale-red
            # Plan-lock re-check's source (it reads pulls/<n>/files, served from
            # the same variable below); modelled faithfully so a regression back
            # to it fails the ' b/' and non-ASCII re-check cases.
            #   MERGE_GATES_STUB_PR_DIFF — newline-separated paths (unset/empty →
            #                              no output); "fail" → error exit
            if [ "${MERGE_GATES_STUB_PR_DIFF:-}" = "fail" ]; then
                echo "stub-gh: pr diff failure" >&2
                exit 1
            fi
            # Like gh: each name goes through `diff --git a/<n> b/<n>` and gh
            # keeps what follows the LAST " b/", so a name holding " b/" is cut.
            if [ -n "${MERGE_GATES_STUB_PR_DIFF:-}" ]; then
                while IFS= read -r _n; do _h="a/$_n b/$_n"; printf '%s\n' "${_h##* b/}"; done <<< "$MERGE_GATES_STUB_PR_DIFF"
            fi
            exit 0
        fi
        if [ "$2" = "comment" ]; then
            # gh pr comment <pr> --body "@coderabbitai review" — the auto-nudge.
            # Append one line per invocation to a counter file so a test can
            # assert the exact call count (the poller redirects our stdout/stderr
            # to /dev/null, so a file is the only observable side-effect).
            if [ -n "${MERGE_GATES_STUB_COMMENT_COUNTER:-}" ]; then
                echo "$*" >> "$MERGE_GATES_STUB_COMMENT_COUNTER"
            fi
            exit "${MERGE_GATES_STUB_COMMENT_EXIT:-0}"
        fi
        ;;
    user)
        # `gh api user --jq .login` mock (only invoked if ORCH_USER missing).
        echo '{"login":"alexkonstantonis"}'
        exit 0
        ;;
esac
echo "stub-gh: unhandled args: $*" >&2
exit 99
STUB
    chmod +x "$STUB_BIN_DIR/gh"
    export PATH="$STUB_BIN_DIR:$PATH"

    # Source SUT
    # shellcheck source=../../agents/scripts/core/merge-gates.sh
    source "$SCRIPTS_DIR/merge-gates.sh"
}

teardown() {
    rm -rf "$STUB_BIN_DIR"
    unset MERGE_GATES_TEST_FIXTURE MERGE_GATES_STUB_GH_FAIL MERGE_GATES_STUB_READY_STDERR MERGE_GATES_STUB_READY_EXIT
    unset MERGE_GATES_STUB_VIEW_ISDRAFT MERGE_GATES_STUB_VIEW_EXIT
    unset MERGE_GATES_TEST_ANSWER MERGE_GATES_STUB_CR_CONFIG MERGE_GATES_STUB_READY_MARKER
    unset MERGE_GATES_STUB_COMMENT_COUNTER MERGE_GATES_STUB_COMMENT_EXIT
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS MERGE_GATES_STALE_REREVIEW_POLLS
    unset MERGE_GATES_NONE_NUDGE_POLLS MERGE_GATES_PRIOR_NONE_STREAK MERGE_GATES_PRIOR_NONE_HEAD
    unset MERGE_GATES_REQUIRED_CONTEXTS MERGE_GATES_CONFIG_FILE MERGE_GATES_IGNORE_MERGESTATE
    unset MERGE_GATES_FRESHNESS MERGE_GATES_FRESH_RUN_BLOB MERGE_GATES_FRESH_DEV_BLOB MERGE_GATES_FRESH_PIN_BLOB
    unset MERGE_GATES_OUTAGE_POLLS MERGE_GATES_STUB_RUNS_CREATED MERGE_GATES_STUB_HEAD_RUNS MERGE_GATES_STUB_HEAD_SUITES
    unset MERGE_GATES_PRIOR_OUTAGE_HEAD MERGE_GATES_PRIOR_OUTAGE_STREAK MERGE_GATES_PRIOR_OUTAGE_SINCE
    unset MERGE_GATES_STUB_ARGV_FILE MERGE_GATES_STUB_JQ MERGE_GATES_STUB_PR_DIFF LTC_ROWS_OVERRIDE
    unset MERGE_GATES_STUB_PLANLOCK_RUN_ID MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS MERGE_GATES_STUB_PLANLOCK_RUNS_JSON
}

# ---------- helpers ----------

fixture_override() {
    # Usage: fixture_override <fixture> <dot-path> <json-value>
    # Returns path to temp fixture with the override applied.
    # Numeric path segments are converted to array indices.
    local base="$1" path="$2" value="$3"
    local out
    out="$(mktemp)"
    jq --argjson v "$value" --arg p "$path" '
        setpath(($p | split(".") | map(if test("^[0-9]+$") then tonumber else . end)); $v)
    ' "$base" > "$out"
    echo "$out"
}

set_fixture() {
    export MERGE_GATES_TEST_FIXTURE="$1"
}

# ---------- Pass / block by gate ----------

@test "all gates pass -> return 0 + GATES_PASSED" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    # Clean (no-override) pass: GATE_SNAPSHOT carries nothing to bypass, so the
    # merge actor writes redChecks=[] and postmortem-owed never double-flags a
    # clean merge (mandatory-merge-snapshot-on-override-merge).
    [[ "$output" == *"GATE_SNAPSHOT cr_override=0 downgraded="* ]]
    # No CI check name and no cr_override=1 leaked into the line.
    [[ "$output" != *"GATE_SNAPSHOT cr_override=1"* ]]
}

@test "PASS path names the head it gated (GATE_HEAD <headRefOid>) for merge binding" {
    # safe-merge.sh arms --match-head-commit with this SHA and refuses a head
    # that moved after the poll.
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    grep -qx 'GATE_HEAD abc123' <<<"$output"
}

@test "CI conclusion FAILURE -> return 1" {
    set_fixture "$FIXTURES_DIR/merge_gates_ci_fail.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
}

# ---------- Gate-logic self-freshness guard (#1428) ----------
# The watcher runs merge-gates.sh from its host checkout; if that tree is parked
# behind origin/develop it enforces STALE gate logic. MERGE_GATES_FRESHNESS=block
# refuses GATES_PASSED when this script's blob != origin/develop's blob. The
# MERGE_GATES_FRESH_RUN_BLOB / _DEV_BLOB test overrides bypass git so the guard is
# exercised deterministically (no git/network dependency in the bats sandbox).

@test "freshness BLOCK by default -> divergent blobs refuse GATES_PASSED" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    # Unset the suite-wide off (setup()) to exercise the PRODUCTION default. It was
    # "warn" until four merges in one session were judged by a stale checkout whose
    # warning the caller dropped (#2490, #2494, #2496, #2515).
    unset MERGE_GATES_FRESHNESS
    export MERGE_GATES_FRESH_RUN_BLOB="aaaaaaaaaaaa1111"
    export MERGE_GATES_FRESH_DEV_BLOB="bbbbbbbbbbbb2222"
    run poll_merge_gates org repo 1
    [ "$status" -ne 0 ]
    [[ "$output" != *"GATES_PASSED"$'\n'* && "$output" != *$'\n'"GATES_PASSED" ]]
    [[ "$output" == *"differs from origin/develop"* ]]
    [[ "$output" == *"Refusing GATES_PASSED"* ]]
    [[ "$output" == *"MERGE_GATES_FRESHNESS=warn"* ]]
}

@test "freshness BLOCK ends the poll after one round: waiting cannot make a stale checkout current" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    unset MERGE_GATES_FRESHNESS
    export MERGE_GATES_FRESH_RUN_BLOB="aaaaaaaaaaaa1111" MERGE_GATES_FRESH_DEV_BLOB="bbbbbbbbbbbb2222"
    export MERGE_GATES_MAX_POLLS=4 MERGE_GATES_POLL_INTERVAL=0
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [ "$(grep -c '^Poll ' <<<"$output")" -eq 1 ]
    [[ "$output" == *"BLOCK: not polling again"* ]]
    # The single-poll caller's carry line still comes out.
    [[ "$output" == *"GATE_CARRY "* ]]
}

@test "freshness: behind the layer's develop but equal to the host's pin -> current, passes" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    unset MERGE_GATES_FRESHNESS
    export MERGE_GATES_FRESH_RUN_BLOB="aaaaaaaaaaaa1111"
    export MERGE_GATES_FRESH_DEV_BLOB="bbbbbbbbbbbb2222"
    export MERGE_GATES_FRESH_PIN_BLOB="aaaaaaaaaaaa1111"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"matches the version the host's origin/develop pins"* ]]
    [[ "$output" != *"differs from origin/develop"* ]]
}

@test "freshness: behind both the layer's develop and the host's pin -> refuses GATES_PASSED" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    unset MERGE_GATES_FRESHNESS
    export MERGE_GATES_FRESH_RUN_BLOB="aaaaaaaaaaaa1111"
    export MERGE_GATES_FRESH_DEV_BLOB="bbbbbbbbbbbb2222"
    export MERGE_GATES_FRESH_PIN_BLOB="cccccccccccc3333"
    run poll_merge_gates org repo 1
    [ "$status" -ne 0 ]
    [[ "$output" == *"Refusing GATES_PASSED"* ]]
}

@test "freshness: a pin match never rescues an unverifiable comparison" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    unset MERGE_GATES_FRESHNESS
    export MERGE_GATES_FRESH_RUN_BLOB="aaaaaaaaaaaa1111"
    export MERGE_GATES_FRESH_DEV_BLOB=""
    export MERGE_GATES_FRESH_PIN_BLOB="aaaaaaaaaaaa1111"
    run poll_merge_gates org repo 1
    [ "$status" -ne 0 ]
    [[ "$output" == *"freshness unverifiable"* ]]
}

@test "freshness explicit OFF -> divergent blobs are fully inert (no warn, no block)" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    export MERGE_GATES_FRESHNESS=off
    export MERGE_GATES_FRESH_RUN_BLOB="aaaaaaaaaaaa1111"
    export MERGE_GATES_FRESH_DEV_BLOB="bbbbbbbbbbbb2222"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" != *"differs from origin/develop"* ]]
}

@test "freshness BLOCK + stale (run != develop) -> refuses GATES_PASSED (#1428)" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    export MERGE_GATES_FRESHNESS=block
    export MERGE_GATES_FRESH_RUN_BLOB="aaaaaaaaaaaa1111"
    export MERGE_GATES_FRESH_DEV_BLOB="bbbbbbbbbbbb2222"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    # Bare `echo GATES_PASSED` emit must be ABSENT — whole-line match so the BLOCK
    # message's own "Refusing GATES_PASSED" text doesn't false-trip this.
    [ "$(grep -cx 'GATES_PASSED' <<<"$output")" -eq 0 ]
    [[ "$output" == *"differs from origin/develop"* ]]
    [[ "$output" == *"Refusing GATES_PASSED"* ]]
}

@test "freshness BLOCK + fresh (run == develop) -> passes" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    export MERGE_GATES_FRESHNESS=block
    export MERGE_GATES_FRESH_RUN_BLOB="cccccccccccc3333"
    export MERGE_GATES_FRESH_DEV_BLOB="cccccccccccc3333"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" != *"differs from origin/develop"* ]]
}

@test "freshness WARN + divergent blobs -> warns but still passes" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    export MERGE_GATES_FRESHNESS=warn
    export MERGE_GATES_FRESH_RUN_BLOB="aaaaaaaaaaaa1111"
    export MERGE_GATES_FRESH_DEV_BLOB="bbbbbbbbbbbb2222"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"WARN: merge-gates.sh or a merge-gates.d/ gate module differs from origin/develop"* ]]
}

@test "freshness guard fingerprints EVERY merge-gates.d/ module (no silent escape) (#1428 split)" {
    # Regression guard for the merge-gates.d/ split: the block allow-list and the
    # GATE_FILTER moved into modules, so a stale/tampered module must invalidate
    # the freshness check too. Every *.sh under merge-gates.d/ must appear in BOTH
    # the shell guard's _fresh_relpaths AND merge-watcher.py's _GATE_LOGIC_RELPATHS,
    # or a future module would enforce out-of-date gate logic undetected.
    local core="$REPO_ROOT/agents/scripts/core"
    local mod rel missing=0
    for mod in "$core"/merge-gates.d/*.sh; do
        rel="agents/scripts/core/merge-gates.d/$(basename "$mod")"
        grep -qF "$rel" "$core/merge-gates.sh" || { echo "MISSING in merge-gates.sh _fresh_relpaths: $rel"; missing=1; }
        grep -qF "$rel" "$core/merge-watcher.py" || { echo "MISSING in merge-watcher.py _GATE_LOGIC_RELPATHS: $rel"; missing=1; }
    done
    [ "$missing" -eq 0 ]
}

@test "freshness BLOCK + unverifiable (no develop blob) -> fail-closed block" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    export MERGE_GATES_FRESHNESS=block
    export MERGE_GATES_FRESH_RUN_BLOB="aaaaaaaaaaaa1111"
    export MERGE_GATES_FRESH_DEV_BLOB=""
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    # Whole-line match — the BLOCK message contains "refusing GATES_PASSED".
    [ "$(grep -cx 'GATES_PASSED' <<<"$output")" -eq 0 ]
    [[ "$output" == *"freshness unverifiable"* ]]
}

@test "freshness INVALID value -> return 3, never passes (reject typo) (#1428 CR)" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    # A typo'd mode previously fell through the "!= off" gate into warn-only,
    # silently weakening enforcement; it must now fail loud instead.
    export MERGE_GATES_FRESHNESS=blcok
    run poll_merge_gates org repo 1
    [ "$status" -eq 3 ]
    [ "$(grep -cx 'GATES_PASSED' <<<"$output")" -eq 0 ]
    [[ "$output" == *"must be one of off|warn|block"* ]]
}

@test "CI StatusContext state ERROR -> return 1" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_ci_fail.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"StatusContext","context":"ci/lint","state":"ERROR","isRequired":true}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    rm -f "$f"
}

@test "non-required allow-listed Coverage FAILURE blocks (gate-escape #923 fix)" {
    # A non-required check whose name matches the meant-to-block allow-list
    # (Coverage / Sanitizer / Bucket-*) must BLOCK even though it is not in
    # branch_protection.required_contexts. (The "all gates pass" test above keeps
    # the converse contract: a non-required check NOT on the allow-list still
    # passes.) Required check kept green so coverage is the sole failure.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"Coverage (windows-2022 + OpenCppCoverage)","status":"COMPLETED","conclusion":"FAILURE","isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    rm -f "$f"
}

@test "non-required Perf PR-fast FAILURE blocks (perf-gate-revival step 6a)" {
    # "Perf PR-fast" joined the meant-to-block allow-list once the
    # ci-windows-latest baselines landed (perf-gate-revival step 6a). A red
    # perf check must block the poller even though it is not a
    # branch-protection-required context. The perf-out-of-band downgrade
    # (covered by its own test below) remains the override hatch.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"FAILURE","isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    rm -f "$f"
}

@test "non-required Android security gate FAILURE blocks (mobile WS1 #1067/#1068)" {
    # "Android security gate" joined the meant-to-block allow-list (mobile-mvp-
    # completion WS1). The advisory mobile jobs do NOT catch the manifest-
    # allowBackup or OpenSSL-fail-fast regressions, so this gate is routed onto
    # the blocking path: a red "Android security gate" must block even though it
    # is not a branch-protection-required context. Required check kept green so
    # the security gate is the sole failure.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"Android security gate (manifest + TLS fail-fast)","status":"COMPLETED","conclusion":"FAILURE","isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    rm -f "$f"
}

@test "non-required Fuzz smoke FAILURE blocks (#1301 compile-break promotion 2026-06-16)" {
    # "Fuzz smoke" joined the meant-to-block allow-list 2026-06-16: #1301 merged
    # past a RED fuzz-smoke whose libFuzzer driver FAILED TO COMPILE (a real
    # broken develop build) because the check is non-required. A red "Fuzz smoke
    # (Linux libFuzzer)" must now block. Safe to promote because the workflow's
    # stochastic time-boxed fuzz STEP is continue-on-error on PRs, so only the
    # deterministic build/ctest reds the check. Required check kept green so the
    # fuzz check is the sole failure.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"Fuzz smoke (Linux libFuzzer)","status":"COMPLETED","conclusion":"FAILURE","isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    rm -f "$f"
}

@test "non-required Fuzz smoke IN_PROGRESS blocks as pending (allow-list pending parity)" {
    # Same $blocking-pending contract as the Sanitizer #1237 fix: an in-flight
    # allow-listed "Fuzz smoke" must count as pending so the poller WAITS for it
    # to go terminal instead of waving the merge through. Required check kept
    # green so the in-progress fuzz check is the sole non-terminal context.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"Fuzz smoke (Linux libFuzzer)","status":"IN_PROGRESS","conclusion":null,"isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 pending"* ]]
    rm -f "$f"
}

@test "non-required Bucket-E FAILURE blocks (block-on-any-red flip)" {
    # HISTORY: `Bucket-` was dropped from the curated allow-list 2026-06-15
    # (Mesa lanes could not boot the CI exe — stochastic-flake jam) and this test
    # pinned "a red bucket-C/E must NOT block". The all-gates-blocking flip
    # inverts that contract: the lanes are genuinely green (Mesa boot fixed;
    # #1370 fixed the --spawn teardown exit-code), the blocking regex now
    # matches every name, and a red Bucket-E is a real UI-test regression that
    # must BLOCK like any other check. The only non-blocking reds left are
    # checks whose NAME carries the "advisory" token (see the advisory-name
    # escape tests). Required check kept green so the bucket failure is the
    # sole non-required red.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"Bucket-E UI tests (Mesa headless GL)","status":"COMPLETED","conclusion":"FAILURE","isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    rm -f "$f"
}

@test "non-required Bucket launch-smoke (Mesa GL) FAILURE blocks (dead-harness graduation 2026-06-18)" {
    # The dedicated, hard-fail `Bucket launch-smoke (Mesa GL)` job graduated onto
    # the meant-to-block allow-list 2026-06-18 (infra.md `bucket-mesa-exe-boot` P1):
    # it boots the provisioned exe once under Mesa software-GL and is now reliably
    # green after #1370 fixed the `--spawn` teardown exit-code. A red launch-smoke
    # means the provisioned exe cannot boot (dead harness) and must BLOCK even
    # though it is not a branch-protection-required context. Mirrors the
    # Coverage/Sanitizer block tests above. This is the BLOCKING counterpart to the
    # Bucket-E-does-NOT-block test above: the flaky bucket lanes stay advisory; only
    # the dedicated boot check blocks. Required check kept green so the launch-smoke
    # is the sole failure.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"Bucket launch-smoke (Mesa GL)","status":"COMPLETED","conclusion":"FAILURE","isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    rm -f "$f"
}

@test "CI pending IN_PROGRESS -> return 1" {
    set_fixture "$FIXTURES_DIR/merge_gates_ci_pending.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 pending"* ]]
}

@test "CI StatusContext state EXPECTED -> return 1 (pending)" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_ci_pending.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"StatusContext","context":"ci/lint","state":"EXPECTED","isRequired":true}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 pending"* ]]
    rm -f "$f"
}

@test "non-required allow-listed Sanitizer IN_PROGRESS blocks as pending (gate-escape #1237 fix)" {
    # The #923 fix made a TERMINAL non-required allow-listed FAILURE block, but
    # the pending count only ever looked at $req — so a non-required allow-listed
    # check still IN_PROGRESS (not yet terminal) was invisible: not failing (not
    # terminal) and not pending (not required) → GATES_PASSED fired and the merge
    # beat ASAN/Coverage/Bucket to the line (#1237/#1232/#1227/#1220/#1198). The
    # gate must now WAIT on an in-flight allow-listed check. Required check kept
    # green so the in-progress Sanitizer is the sole non-terminal context.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"Sanitizer (ASAN via MSVC)","status":"IN_PROGRESS","conclusion":null,"isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 pending"* ]]
    rm -f "$f"
}

@test "arbitrary non-required check IN_PROGRESS blocks as pending (block-on-any-red)" {
    # The flip's core pending semantic: a non-required check whose name was NEVER
    # on the curated-era allow-list (CodeQL here) must hold GATES_PASSED while
    # in flight — every gate is a gate. Twin of the #1237 Sanitizer test above,
    # generalised from the curated names to any non-advisory name.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json"         "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes"         '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"CodeQL analyze (c-cpp)","status":"IN_PROGRESS","conclusion":null,"isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 pending"* ]]
    rm -f "$f"
}

@test "advisory-NAMED check IN_PROGRESS does NOT block (the one block-on-any-red escape)" {
    # Under block-on-any-red every non-required check blocks (pending or red) —
    # EXCEPT a check whose name literally contains "advisory": the sanctioned,
    # name-visible convention for a deliberately non-gating lane. No production
    # lane carries the token today (all-gates-blocking rename sweep); this pins
    # the escape so a future deliberately-advisory lane has a working contract.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"Duplication scanner (advisory)","status":"IN_PROGRESS","conclusion":null,"isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"0 pending"* ]]
    rm -f "$f"
}

@test "CodeRabbit CHANGES_REQUESTED on current head -> return 1" {
    set_fixture "$FIXTURES_DIR/merge_gates_cr_changes.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"CodeRabbit: CHANGES_REQUESTED"* ]]
}

@test "user conversation comment -> return 1" {
    set_fixture "$FIXTURES_DIR/merge_gates_user_comment.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"User: 2"* ]]
}

# ---------- CodeRabbit identity ----------

@test "coderabbitai login (no [bot] suffix) matches" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_changes.json" \
        "data.repository.pullRequest.reviews.nodes" \
        '[{"author":{"login":"coderabbitai","__typename":"Bot"},"state":"CHANGES_REQUESTED","submittedAt":"2026-05-19T11:00:00Z","commit":{"oid":"abc123"}}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"CodeRabbit: CHANGES_REQUESTED"* ]]
    rm -f "$f"
}

@test "coderabbitai[bot] login matches" {
    set_fixture "$FIXTURES_DIR/merge_gates_cr_changes.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"CodeRabbit: CHANGES_REQUESTED"* ]]
}

@test "stale CodeRabbit APPROVED on old SHA -> return 1 (STALE)" {
    # Legacy fixture has no body — falls into STALE_UNKNOWN (safe-default block per
    # P1 fix in docs/self-improvement/categories/process.md).
    set_fixture "$FIXTURES_DIR/merge_gates_cr_stale.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"STALE_UNKNOWN"* ]]
}

# ---------- CR three-bucket actionable parsing (P1 from 2026-05-21) ----------

@test "CR review on current head with 'Actionable comments posted: N>0' -> block (P1: don't merge unaddressed findings)" {
    set_fixture "$FIXTURES_DIR/merge_gates_cr_findings.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"COMMENTED (3 actionable"* ]]
    [[ "$output" == *"block"* ]]
}

@test "CR review on current head with 'Actionable comments posted: 0' -> pass" {
    set_fixture "$FIXTURES_DIR/merge_gates_cr_current_clean.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"COMMENTED (0 actionable)"* ]]
    [[ "$output" == *"GATES_PASSED"* ]]
}

@test "STALE CR review with 'Actionable comments posted: N>0' -> block (P1: surface findings, don't force-merge)" {
    set_fixture "$FIXTURES_DIR/merge_gates_cr_stale_findings.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"STALE_WITH_FINDINGS (5 actionable"* ]]
}

@test "STALE CR review with 'Actionable comments posted: 0' -> pass (prior review was clean)" {
    set_fixture "$FIXTURES_DIR/merge_gates_cr_stale_clean.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"STALE_CLEAN (0 actionable"* ]]
    [[ "$output" == *"GATES_PASSED"* ]]
}

@test "STALE_CLEAN names the unreviewed code delta; an unreadable one is 'size unknown' and still passes" {
    set_fixture "$FIXTURES_DIR/merge_gates_cr_stale_clean.json"
    export MERGE_GATES_STUB_COMPARE_FILES=$'Source/Core/src/Foo.cpp\nagents/scripts/core/x.sh\nREADME.md'
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"STALE_CLEAN (0 actionable"*"unreviewed since "*": 3 file(s), 2 code"* ]]
    unset MERGE_GATES_STUB_COMPARE_FILES
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"STALE_CLEAN (0 actionable"*": size unknown"* ]]
    [[ "$output" == *"GATES_PASSED"* ]]
}

@test "H16: STALE CR with N>0 findings + all threads resolved + StatusContext SUCCESS -> pass (CR-driven thread resolution)" {
    # CR's "resolved threads + cleared StatusContext without re-posting a clean
    # review body" path. The old review reported N>0 actionable; CR re-evaluated
    # the current head, resolved each finding's thread (its accept signal), and
    # the per-head StatusContext fired SUCCESS. merge-gates used to wedge here
    # forever (STALE_WITH_FINDINGS). H16 treats this as STALE_RESOLVED → pass.
    set_fixture "$FIXTURES_DIR/merge_gates_cr_stale_resolved.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"STALE_RESOLVED (4 actionable on prior commit, all threads resolved + status SUCCESS"* ]]
    [[ "$output" == *"GATES_PASSED"* ]]
}

@test "H16: STALE CR with N>0 findings + all threads resolved but StatusContext NOT SUCCESS -> still block (need both signals)" {
    # CR's StatusContext must be SUCCESS — open=0 alone could mean the user
    # manually resolved threads without CR judgement. Without the SUCCESS
    # signal we conservatively block.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_stale_resolved.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes.1.state" \
        '"PENDING"')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"STALE_WITH_FINDINGS (4 actionable"* ]]
    rm -f "$f"
}

@test "H16: STALE CR with N>0 findings + StatusContext SUCCESS but an open thread -> still block (need both signals)" {
    # Status=SUCCESS alone could be a stale placeholder. With even one open
    # CR thread, we conservatively block to surface the finding.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_stale_resolved.json" \
        "data.repository.pullRequest.reviewThreads.nodes.0.isResolved" \
        'false')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"STALE_WITH_FINDINGS (4 actionable"* ]]
    rm -f "$f"
}

@test "STALE CR with no Actionable header in body -> STALE_UNKNOWN block (safe default)" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_stale_clean.json" \
        "data.repository.pullRequest.reviews.nodes.0.body" \
        '"some completely unrelated body without the Actionable header"')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"STALE_UNKNOWN"* ]]
    rm -f "$f"
}

@test "CR blank-bodied COMMENTED on current head is a thread reply, not a review -> no pass" {
    # Replying to a review thread creates a blank-bodied review on the head the
    # reply was posted at. It used to read as "COMMENTED (no Actionable header)"
    # and pass a head CR never reviewed (this repository's PR #5 at 97ac481:
    # CR's only node on the head was its reply to a fixed thread).
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_current_clean.json" \
        "data.repository.pullRequest.reviews.nodes.0.body" \
        '"  \n"')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"CodeRabbit: NONE+pending"* ]]
    [[ "$output" != *"COMMENTED (no Actionable header)"* ]]
    rm -f "$f"
}

@test "CR thread reply on the head after findings on a prior head -> STALE_WITH_FINDINGS block" {
    # The common shape: CR found 5 issues on the old head, the fix was pushed, and
    # CR answered a reply on its thread. The answer is not a review of the fix.
    local f
    f="$(mktemp)"
    jq '.data.repository.pullRequest.reviews.nodes += [{
            "author": {"login": "coderabbitai[bot]", "__typename": "Bot"},
            "state": "COMMENTED", "submittedAt": "2026-05-21T11:00:00Z",
            "commit": {"oid": "headSHAnew"}, "body": ""}]' \
        "$FIXTURES_DIR/merge_gates_cr_stale_findings.json" > "$f"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"STALE_WITH_FINDINGS (5 actionable"* ]]
    rm -f "$f"
}

@test "CR thread reply after a findings review on the same head keeps the Actionable count -> block" {
    # The later blank reply used to displace the review body, hiding the count.
    local f
    f="$(mktemp)"
    jq '.data.repository.pullRequest.reviews.nodes += [{
            "author": {"login": "coderabbitai[bot]", "__typename": "Bot"},
            "state": "COMMENTED", "submittedAt": "2026-05-21T11:00:00Z",
            "commit": {"oid": "headSHA999"}, "body": ""}]' \
        "$FIXTURES_DIR/merge_gates_cr_findings.json" > "$f"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"COMMENTED (3 actionable"* ]]
    rm -f "$f"
}

@test "CR APPROVED on current head with a blank body is still a review -> pass" {
    # The blank-body filter is for COMMENTED replies only; an approval is a verdict.
    local f
    f="$(mktemp)"
    jq '.data.repository.pullRequest.reviews.nodes[0] += {"state": "APPROVED", "body": ""}' \
        "$FIXTURES_DIR/merge_gates_cr_current_clean.json" > "$f"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"CodeRabbit: APPROVED"* ]]
    rm -f "$f"
}

# CodeRabbit's own shape for findings it cannot post inline (layer PR #5, head
# 6a2fb92): no Actionable header, no review thread, only this block.
_outside_body() { # $1 = count
    printf '\n\n> [!CAUTION]\n> Some comments are outside the diff and can’t be posted inline due to GitHub limitations.\n> \n> **⚠️ Outside diff range comments (%s)**\n> \n> <details>\n> <summary>🟠 Major</summary>\n' "$1" | jq -Rs .
}
_set_cr_body() { # $1 = fixture, $2 = JSON string
    F_OUT="$(fixture_override "$FIXTURES_DIR/$1" "data.repository.pullRequest.reviews.nodes.0.body" "$2")"
    set_fixture "$F_OUT"
}

@test "CR review whose findings are all outside the diff -> block; the same body without the block passes" {
    _set_cr_body merge_gates_cr_current_clean.json "$(_outside_body 4)"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"COMMENTED (4 actionable, 4 outside the diff — block)"* ]]
    rm -f "$F_OUT"
    _set_cr_body merge_gates_cr_current_clean.json "$(_outside_body 4 | sed 's/> \*\*[^*]*\*\*//')"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"COMMENTED (no Actionable header)"* ]]
    rm -f "$F_OUT"
}

@test "CR review with an Actionable header AND an outside-diff block counts both, a zero header included" {
    _set_cr_body merge_gates_cr_current_clean.json '"**Actionable comments posted: 1**\n\n<details>\n<summary>⚠️ Outside diff range comments (2)</summary><blockquote>"'
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"COMMENTED (3 actionable, 2 outside the diff — block)"* ]]
    rm -f "$F_OUT"
    _set_cr_body merge_gates_cr_current_clean.json '"**Actionable comments posted: 0**\n\n> **⚠️ Outside diff range comments (1)**"'
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"COMMENTED (1 actionable, 1 outside the diff — block)"* ]]
    rm -f "$F_OUT"
}

@test "CR outside-diff heading quoted in finding text, or with a zero count, is not a finding" {
    _set_cr_body merge_gates_cr_current_clean.json '"**Actionable comments posted: 0**\n\n- the parser misses `Outside diff range comments (3)` here\n+    b=\"Outside diff range comments (2)\"\n> **⚠️ Outside diff range comments (0)**"'
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"COMMENTED (0 actionable)"* ]]
    rm -f "$F_OUT"
}

@test "CR outside-diff findings of an earlier review survive a later clean review of the same head" {
    local f
    f="$(mktemp)"
    jq --argjson b "$(_outside_body 2)" '.data.repository.pullRequest.reviews.nodes |= ([.[0] | .body = $b | .submittedAt = "2020-01-01T00:00:00Z"] + .)' \
        "$FIXTURES_DIR/merge_gates_cr_current_clean.json" > "$f"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"2 outside the diff — block"* ]]
    rm -f "$f"
}

@test "H16: STALE_RESOLVED does not clear outside-diff findings (they have no thread to resolve)" {
    local f
    f="$(mktemp)"
    jq '.data.repository.pullRequest.reviews.nodes[0].body += "\n\n> **⚠️ Outside diff range comments (2)**"' \
        "$FIXTURES_DIR/merge_gates_cr_stale_resolved.json" > "$f"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"STALE_WITH_FINDINGS (6 actionable, 2 outside the diff on prior commit"* ]]
    rm -f "$f"
}

@test "STALE CR review with a zero header but outside-diff findings -> block" {
    local f
    f="$(mktemp)"
    jq '.data.repository.pullRequest.reviews.nodes[0] |= (.commit.oid = "prior111" | .body = "**Actionable comments posted: 0**\n\n> **⚠️ Outside diff range comments (1)**")' \
        "$FIXTURES_DIR/merge_gates_cr_current_clean.json" > "$f"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"STALE_WITH_FINDINGS (1 actionable, 1 outside the diff on prior commit"* ]]
    rm -f "$f"
}

@test "CR body has 'Actionable comments posted: N' on line 7+ but not line 1 -> cr_actionable=-1 (per #360 first-line-only parse)" {
    # Per CodeRabbit on PR #360 — restrict parsing to first line. Body with the
    # header on a non-first line is a pathological case (e.g. nested finding
    # quoting CR's own header format). Should NOT be treated as actionable=N.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_current_clean.json" \
        "data.repository.pullRequest.reviews.nodes.0.body" \
        '"some unrelated first line\n\nLater on we mention Actionable comments posted: 99 inside a nested example"')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"COMMENTED (no Actionable header)"* ]]
    rm -f "$f"
}

@test "CR APPROVED on current head with N>0 findings in body -> pass (approval trumps body)" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_findings.json" \
        "data.repository.pullRequest.reviews.nodes.0.state" \
        '"APPROVED"')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"CodeRabbit: APPROVED"* ]]
    rm -f "$f"
}

@test "no CodeRabbit review ever -> cr_state=NONE -> contributes to pass" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"CodeRabbit: NONE"* ]]
}

@test "CR installed + NONE + no SUCCESS status -> block until grace expires" {
    # CR installed (no auto-probe required — env override). Default MAX_POLLS=1 +
    # GRACE_POLLS=10 means poll 0 < 10 → cr_state_print="NONE+pending"; gates block.
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+pending"* ]]
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR installed + NONE + grace expired (GRACE_POLLS=0) -> terminal BLOCK naming the trigger + the label escape" {
    # tooling 2026-08-16 cr-gate-greens-with-no-cr-status-on-head item 2: the
    # grace window used to fall through to PASS on a head CR never touched (no
    # review, no status, no comment) — 27 PRs merged green that way. Expiry is
    # now terminal: block, and say how to get out (trigger a review, or attest
    # the silent head with cr-out-of-band + cr-disposition).
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_CR_GRACE_POLLS=0
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"NONE+grace-expired"* ]]
    [[ "$output" == *"BLOCK: CodeRabbit grace window"* ]]
    [[ "$output" == *"scripts/dev/trigger-coderabbit-review.sh 1"* ]]
    [[ "$output" == *"cr-out-of-band"* ]]
    [[ "$output" == *"cr-disposition"* ]]
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "CR grace-expired block + cr-out-of-band + cr-disposition -> downgraded like size-skip/rate-limit (cr_override=1)" {
    # The silent-head block is waivable the way the size-skip and rate-limit
    # blocks are, even though CR never ran: past the grace window the attested
    # label pair is the sanctioned escape (and the override is recorded).
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.labels" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"name":"cr-out-of-band"},{"name":"cr-disposition:cr-never-reported"}]}')"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_CR_GRACE_POLLS=0
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"cr-out-of-band + cr-disposition — CodeRabbit silent past the grace window"* ]]
    [[ "$output" == *"GATE_SNAPSHOT cr_override=1"* ]]
    [[ "$output" != *"never ran on head"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "CR grace-expired block + cr-out-of-band ALONE -> still BLOCKS (disposition required)" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.labels" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"name":"cr-out-of-band"}]}')"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_CR_GRACE_POLLS=0
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"cr-out-of-band present but NOT honoured"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "CR grace expired on a Dependabot github-actions bump -> still passes (bot PRs are never CR-reviewed)" {
    # dependabot-auto-merge.yml routes these through safe-merge.sh and relies on
    # the grace-then-pass; CR never reviews bot PRs. Scope matches the
    # cr-finding-gate action: GitHub-authenticated author AND the
    # dependabot/github_actions/* head ref.
    local f1 f
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.author" '{"login":"dependabot"}')"
    f="$(fixture_override "$f1" \
        "data.repository.pullRequest.headRefName" '"dependabot/github_actions/actions/checkout-7.0.2"')"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_CR_GRACE_POLLS=0
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"NONE+grace-expired (Dependabot github-actions bump — pass)"* ]]
    rm -f "$f1" "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "CR grace expired on a dependabot/github_actions/* branch NOT authored by Dependabot -> BLOCK (branch name alone is forgeable)" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.headRefName" '"dependabot/github_actions/totally-a-bump"')"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_CR_GRACE_POLLS=0
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+grace-expired (CR silent on head — block)"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "CR grace expired on a self-improvement-only diff -> still passes (deliberate exemption unchanged)" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"docs/self-improvement/categories/tooling/2026-10-04-x.md"}]}')"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_CR_GRACE_POLLS=0
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"self-improvement doc PR — CR gate auto-skipped"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "C4 prong 2: CR installed + NONE + StatusContext=SUCCESS + CR inline comment on head -> pass" {
    # C4 prong 2 happy path. Status fires SUCCESS AND CR has posted at least
    # one review-thread comment whose commit.oid matches headRefOid (= CR has
    # actively reviewed THIS commit, not just emitted a placeholder).
    # Thread is resolved so cr_open doesn't independently block.
    local f
    f="$(mktemp)"
    jq '.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes
            += [{"__typename":"StatusContext","context":"CodeRabbit","state":"SUCCESS","isRequired":false}]
        | .data.repository.pullRequest.reviewThreads.nodes
            += [{"isResolved": true, "isOutdated": false,
                 "comments": {"pageInfo": {"hasNextPage": false},
                              "nodes": [{"author": {"login":"coderabbitai[bot]", "__typename":"Bot"},
                                         "commit": {"oid":"abc123"}}]}}]' \
        "$FIXTURES_DIR/merge_gates_pass.json" > "$f"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"NONE+status-SUCCESS+inline-evidence"* ]]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED
}

@test "C4 prong 2: a CR reply in a thread a human opened is not inline evidence -> block during grace" {
    # Only a thread CR opened on the head shows CR reviewed it. A CR answer to a
    # human question on the head says nothing about the rest of the diff.
    local f
    f="$(mktemp)"
    jq '.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes
            += [{"__typename":"StatusContext","context":"CodeRabbit","state":"SUCCESS","isRequired":false}]
        | .data.repository.pullRequest.reviewThreads.nodes
            += [{"isResolved": true, "isOutdated": false,
                 "comments": {"pageInfo": {"hasNextPage": false},
                              "nodes": [{"author": {"login":"someuser", "__typename":"User"},
                                         "commit": {"oid":"abc123"}},
                                        {"author": {"login":"coderabbitai[bot]", "__typename":"Bot"},
                                         "commit": {"oid":"abc123"}}]}}]' \
        "$FIXTURES_DIR/merge_gates_pass.json" > "$f"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+status-SUCCESS-waiting-for-inline"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED
}

@test "C4 prong 2: CR installed + NONE + StatusContext=SUCCESS + NO inline CR comment -> block during grace" {
    # C4 prong 2 wait path. Status fires SUCCESS but no CR review-thread
    # comment on head — the C4 draft-PR bypass shape, or a status-only CR
    # config. Within grace window, hold.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","isRequired":true},{"__typename":"StatusContext","context":"CodeRabbit","state":"SUCCESS","isRequired":false}]')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+status-SUCCESS-waiting-for-inline"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR installed + NONE + StatusContext=SUCCESS + description 'Review skipped' (generic) -> terminal pass within grace" {
    # PR #976 regression: CR processed a docs-only PR and deliberately skipped
    # the incremental review — its "CodeRabbit" StatusContext is SUCCESS with
    # description "Review skipped" (NOT the too-many-files size-skip). That is
    # TERMINAL: no inline review will ever land. The gate must fast-pass instead
    # of sitting in the status-SUCCESS-waiting-for-inline grace (which burned
    # ~10 cycles before the passive grace-then-pass fired). Same shape as the
    # waiting-for-inline test above, only the description differs — proving the
    # description is the discriminator.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","isRequired":true},{"__typename":"StatusContext","context":"CodeRabbit","state":"SUCCESS","description":"Review skipped","isRequired":false}]')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"NONE+review-skipped"* ]]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR size-skip (Too many files) still BLOCKS even though description says Review skipped" {
    # Guard: the too-many-files size-skip arm must win over the new generic
    # terminal-skip pass. Here CR posts BOTH a real size-skip conversation
    # comment (structural "## Review skipped" callout + "Too many files!") AND a
    # StatusContext SUCCESS whose description contains "Review skipped". The
    # size-skip arm is ordered first, so this must still BLOCK — the terminal-skip
    # pass must never wave a 600-file reorg through.
    local f
    f="$(mktemp)"
    jq '.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes
            += [{"__typename":"StatusContext","context":"CodeRabbit","state":"SUCCESS","description":"Review skipped — Too many files","isRequired":false}]
        | .data.repository.pullRequest.comments.nodes
            += [{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},
                 "body":"> [!IMPORTANT]\n> ## Review skipped\n>\n> Too many files!\n>\n> This PR contains 300 files."}]' \
        "$FIXTURES_DIR/merge_gates_pass.json" > "$f"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+size-skip"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR path-filter skip comment (marker + '## Review skipped', no 'too many files') -> terminal pass, NOT size-skip" {
    # tooling 2026-08-06 cr-path-filter-skip-false-block regression: CR stamps
    # the HTML marker `skip review by coderabbit.ai` on EVERY skip comment,
    # whatever the reason. The old $crskip fired on the marker alone, routing a
    # PATH-FILTER skip into the size-skip hard-block arm — "split the PR" advice
    # on a 3-file diff. Real shape from PR #2016: the skip comment says "Review
    # was skipped due to path filters" while the CodeRabbit StatusContext
    # description reads "Review completed", so the status-description-keyed
    # fallback cannot carry the fact — the COMMENT surface must classify. Must
    # take the terminal review-skipped PASS, not the size-skip BLOCK, and not
    # burn the NONE grace. The diff is pure-docs (the comment-based arm is
    # $pureDocs-gated — see the code-diff counterpart test below).
    local f1 f
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.comments.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"body":"<!-- This is an auto-generated comment: skip review by coderabbit.ai -->\n\n> [!IMPORTANT]\n> ## Review skipped\n>\n> Review was skipped due to path filters\n>\n> Files ignored due to path filters (3)"}]')"
    f="$(fixture_override "$f1" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"docs/notes/example.md"},{"path":"docs/self-improvement/merge-snapshots.jsonl"}]}')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"NONE+review-skipped"* ]]
    [[ "$output" != *"size-skip"* ]]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f1" "$f"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR path-filter skip comment + CODE diff -> NOT a terminal pass (stale-comment fast-pass guarded by pureDocs)" {
    # The comment-based review-skipped arm is $pureDocs-gated: comments — unlike
    # the head-scoped StatusContext — persist across pushes, so a stale skip
    # comment from a docs-only head must not fast-pass a FRESH CODE push before
    # CR re-runs. A code diff with a genuine path-filter skip falls back to the
    # ordinary NONE grace (slower, never wedged) instead.
    local f1 f
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.comments.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"body":"<!-- This is an auto-generated comment: skip review by coderabbit.ai -->\n\n> [!IMPORTANT]\n> ## Review skipped\n>\n> Review was skipped due to path filters"}]')"
    f="$(fixture_override "$f1" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"src/core/Tracker.cpp"}]}')"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_CR_GRACE_POLLS=2
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+pending"* ]]
    [[ "$output" != *"size-skip"* ]]
    [[ "$output" != *"review-skipped"* ]]
    rm -f "$f1" "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "CR status description 'Review skipped: manual review required' -> NOT a terminal pass (manual trigger still possible)" {
    # CR round 2 on PR #2017: the manual-trigger state hides INSIDE a
    # "Review skipped: ..." STATUS description — observed live on PR #2014:
    # SUCCESS + "Review skipped: manual review required for this OSS
    # repository". A review CAN still be triggered, so the status arm must not
    # terminal-pass on the "Review skipped" prefix alone; the PR stays in the
    # ordinary status-SUCCESS-waiting-for-inline grace where a manual
    # `@coderabbitai review` resolves it.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","isRequired":true},{"__typename":"StatusContext","context":"CodeRabbit","state":"SUCCESS","description":"Review skipped: manual review required for this OSS repository","isRequired":false}]')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+status-SUCCESS-waiting-for-inline"* ]]
    [[ "$output" != *"NONE+review-skipped"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED
}

# The OSS manual-trigger status is CR saying it did NOT review; once the grace
# window is out it must block like a silent head (grace-expired), never take
# the status-only "assume status-only" pass.
manual_status_fixture() {
    # Usage: manual_status_fixture <CodeRabbit StatusContext description> [<labels JSON>]
    local f1 out
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        "[{\"__typename\":\"CheckRun\",\"name\":\"build\",\"conclusion\":\"SUCCESS\",\"status\":\"COMPLETED\",\"isRequired\":true},{\"__typename\":\"StatusContext\",\"context\":\"CodeRabbit\",\"state\":\"SUCCESS\",\"description\":\"$1\",\"isRequired\":false}]")"
    out="$(fixture_override "$f1" "data.repository.pullRequest.labels.nodes" "${2:-[]}")"
    rm -f "$f1"
    echo "$out"
}

@test "CR status 'manual review required' + grace expired -> BLOCK (never the status-only pass)" {
    local f
    f="$(manual_status_fixture "Review skipped: manual review required for this OSS repository")"
    export MERGE_GATES_CR_INSTALLED=true MERGE_GATES_CR_GRACE_POLLS=0
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"NONE+manual-review-required"* ]]
    [[ "$output" != *"assume status-only"* ]]
    [[ "$output" == *"trigger-coderabbit-review.sh"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "CR status 'Review available on request' + grace expired -> BLOCK too" {
    local f
    f="$(manual_status_fixture "Review available on request")"
    export MERGE_GATES_CR_INSTALLED=true MERGE_GATES_CR_GRACE_POLLS=0
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+manual-review-required"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "CR manual-review-required block + cr-out-of-band + cr-disposition -> waived (cr_override=1)" {
    local f
    f="$(manual_status_fixture "Review skipped: manual review required for this OSS repository" \
        '[{"name":"cr-out-of-band"},{"name":"cr-disposition:cr-auto-review-disabled"}]')"
    export MERGE_GATES_CR_INSTALLED=true MERGE_GATES_CR_GRACE_POLLS=0
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"GATE_SNAPSHOT cr_override=1"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "CR status description 'Review skipped: rate limited' -> NOT a terminal pass (rate-limit machinery binds instead)" {
    # Same shape, rate-limit flavor: a "Review skipped: rate limited" STATUS
    # description is TEMPORARY — CR re-reviews when quota recovers. It must not
    # take the terminal review-skipped pass; the dedicated rate-limit
    # classifier picks it up (code PR, no current-head verdict -> pause/block).
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","isRequired":true},{"__typename":"StatusContext","context":"CodeRabbit","state":"SUCCESS","description":"Review skipped: rate limited","isRequired":false}]')"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_CR_GRACE_POLLS=1
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"NONE+review-skipped"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "CR 'Review available on request' comment (marker, no '## Review skipped' heading) -> NONE grace keeps working" {
    # Manual-trigger repos (<10 stars): CR posts a "## Review available on
    # request" comment carrying the same generic skip marker. A review CAN
    # still be triggered on request, so this must be NEITHER a size-skip block
    # NOR a terminal review-skipped pass — the PR stays in the ordinary NONE
    # grace where the auto-nudge / a manual `@coderabbitai review` can still
    # resolve it.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.comments.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"body":"<!-- This is an auto-generated comment: skip review by coderabbit.ai -->\n\n> [!IMPORTANT]\n> ## Review available on request\n>\n> Reviews should be triggered manually for repositories with fewer than 10 stars."}]')"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_CR_GRACE_POLLS=2
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+pending"* ]]
    [[ "$output" != *"size-skip"* ]]
    [[ "$output" != *"review-skipped"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "C4 prong 2: NONE + StatusContext=SUCCESS + no inline + grace expired -> pass with no-inline-evidence WARN" {
    # Grace-expired path. Probably a status-only CR config — pass so the loop
    # never wedges. WARN names the suspicious shape so the operator can spot
    # the case where it's actually the C4 bypass + force-investigate.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","isRequired":true},{"__typename":"StatusContext","context":"CodeRabbit","state":"SUCCESS","isRequired":false}]')"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_CR_GRACE_POLLS=0
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"NONE+status-SUCCESS+no-inline-evidence"* ]]
    [[ "$output" == *"possible status-only config OR C4 bypass"* ]]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "CR completion via a CheckRun (not StatusContext) is recognized as status-SUCCESS" {
    # Regression: CodeRabbit can signal completion as a CheckRun ("CodeRabbit" /
    # "CR findings (0 actionable)") rather than a StatusContext. Field 13 must
    # normalize that CheckRun's SUCCESS conclusion to crStatusState=SUCCESS so a
    # clean PR (reviewDecision NONE) fast-passes the NONE branch instead of burning
    # the whole CR_GRACE_POLLS window. Mirrors the StatusContext grace-expired test
    # above but with the CheckRun shape (observed on PR #803).
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","isRequired":true},{"__typename":"CheckRun","name":"CodeRabbit","conclusion":"SUCCESS","status":"COMPLETED","isRequired":false}]')"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_CR_GRACE_POLLS=0
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"NONE+status-SUCCESS"* ]]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

# ---------- PR state early-exit ----------

@test "PR state=CLOSED -> return 4" {
    set_fixture "$FIXTURES_DIR/merge_gates_state.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 4 ]
    [[ "$output" == *"PR_CLOSED"* ]]
}

@test "PR state=MERGED -> return 4" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_state.json" \
        "data.repository.pullRequest.state" '"MERGED"')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 4 ]
    [[ "$output" == *"PR_MERGED"* ]]
    rm -f "$f"
}

# ---------- reviewDecision ----------

@test "reviewDecision=REVIEW_REQUIRED -> return 1" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.reviewDecision" '"REVIEW_REQUIRED"')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"reviewDecision: REVIEW_REQUIRED"* ]]
    rm -f "$f"
}

@test "reviewDecision=CHANGES_REQUESTED -> return 1" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.reviewDecision" '"CHANGES_REQUESTED"')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"reviewDecision: CHANGES_REQUESTED"* ]]
    rm -f "$f"
}

@test "reviewDecision=APPROVED -> contributes to pass" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"reviewDecision: APPROVED"* ]]
}

# ---------- Pagination overflow (returns 5) ----------

@test "contexts.pageInfo.hasNextPage=true -> return 5" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pagination.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.pageInfo.hasNextPage" 'true')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 5 ]
    [[ "$output" == *"PAGINATION_OVERFLOW"* ]]
    rm -f "$f"
}

@test "reviews.pageInfo.hasNextPage=true -> return 5" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pagination.json" \
        "data.repository.pullRequest.reviews.pageInfo.hasNextPage" 'true')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 5 ]
    rm -f "$f"
}

@test "reviewThreads.pageInfo.hasNextPage=true -> return 5" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pagination.json" \
        "data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage" 'true')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 5 ]
    rm -f "$f"
}

@test "comments.pageInfo.hasNextPage=true -> return 5" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pagination.json" \
        "data.repository.pullRequest.comments.pageInfo.hasNextPage" 'true')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 5 ]
    rm -f "$f"
}

@test "per-thread comments.pageInfo.hasNextPage=true -> return 5" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pagination.json" \
        "data.repository.pullRequest.reviewThreads.nodes" \
        '[{"isResolved":false,"isOutdated":false,"comments":{"pageInfo":{"hasNextPage":true},"nodes":[]}}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 5 ]
    rm -f "$f"
}

# ---------- Filter edge cases (in pass fixture) ----------

@test "Bot-typename conversation comment does not block" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
}

@test "outdated review thread does not block" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
}

@test "self comment with case-variant login does not block" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"User: 0"* ]]
}

@test "skipped / neutral / STALE conclusions do not block" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"0 fail, 0 pending"* ]]
}

# ---------- Latest-per-name dedup (rerun jobs) ----------

@test "rerun: same check name with stale FAILURE + fresh SUCCESS -> pass via latest-per-name dedup" {
    set_fixture "$FIXTURES_DIR/merge_gates_dedup_rerun_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"0 fail"* ]]
}

@test "dedup key separates CheckRun vs StatusContext with identical names (CR #398)" {
    # A CheckRun named "build" must NOT collide with a StatusContext whose
    # context is also "build" — both are required, both must be counted.
    # Composite [__typename, name] dedup key. With name-only dedup, one would
    # be silently dropped.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_dedup_rerun_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-05-22T11:00:00Z","isRequired":true},
          {"__typename":"StatusContext","context":"build","state":"FAILURE","isRequired":true}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    [[ "$output" == *"2/2"* || "$output" == *"1/2"* ]]  # both required, not deduped to 1
    rm -f "$f"
}

@test "rerun: dedup picks latest by startedAt regardless of array order" {
    # Reverse order: SUCCESS first (older), FAILURE second (newer) — newer must win → still block.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_dedup_rerun_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-05-22T11:00:00Z","isRequired":true},
          {"__typename":"CheckRun","name":"build","conclusion":"FAILURE","status":"COMPLETED","startedAt":"2026-05-22T12:00:00Z","isRequired":true}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    rm -f "$f"
}

@test "dedup: a rerun (same check suite) still resolves by startedAt" {
    # The rerun case the dedup exists for, stated explicitly now that suite age is
    # the first sort key: a rerun stays in ONE check suite, so both nodes tie on
    # createdAt and startedAt decides — old FAILURE must not mask the new SUCCESS.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_dedup_rerun_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"FAILURE","status":"COMPLETED","startedAt":"2026-05-22T11:00:00Z","checkSuite":{"createdAt":"2026-05-22T10:00:00Z"},"isRequired":true},
          {"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-05-22T12:00:00Z","checkSuite":{"createdAt":"2026-05-22T10:00:00Z"},"isRequired":true}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f"
}

@test "dedup: a newer suite's CANCELLED beats an older suite's later-starting job (PR #2071)" {
    # Two DIFFERENT runs published one check name: the newer run was cancelled by
    # its concurrency group at 00:29:03, the older run went on to finish SKIPPED
    # at 00:43:19 — LATER in wall-clock, but from the OLDER check suite.
    # Ordering by startedAt alone picked the SKIPPED node and reported green;
    # GitHub read the newer run and answered `405 Required status check
    # "Perf PR-fast (windows-2022)" is cancelled`. Run id must win, so the gate
    # blocks in step with the merge API instead of reporting an unmergeable pass.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_dedup_rerun_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"CANCELLED","status":"COMPLETED","startedAt":"2026-08-17T00:29:03Z","checkSuite":{"createdAt":"2026-08-17T00:17:48Z"},"isRequired":true},
          {"__typename":"CheckRun","name":"build","conclusion":"SKIPPED","status":"COMPLETED","startedAt":"2026-08-17T00:43:19Z","checkSuite":{"createdAt":"2026-08-17T00:17:43Z"},"isRequired":true}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    rm -f "$f"
}

@test "dedup: the newest suite's SUCCESS beats cancelled elders (PR #2091)" {
    # The inverse, and why 'any CANCELLED twin blocks' would have been wrong:
    # two elder runs were cancelled by concurrency and the newest run succeeded.
    # GitHub merged this on the first attempt, so the gate must pass too — an
    # over-broad fix would wedge every PR whose body was edited mid-run.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_dedup_rerun_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"CANCELLED","status":"COMPLETED","startedAt":"2026-08-17T01:33:16Z","checkSuite":{"createdAt":"2026-08-17T01:33:10Z"},"isRequired":true},
          {"__typename":"CheckRun","name":"build","conclusion":"CANCELLED","status":"COMPLETED","startedAt":"2026-08-17T01:33:25Z","checkSuite":{"createdAt":"2026-08-17T01:33:20Z"},"isRequired":true},
          {"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-08-17T01:36:47Z","checkSuite":{"createdAt":"2026-08-17T01:36:40Z"},"isRequired":true}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f"
}

@test "dedup WARN: names a blocking twin discarded from an older suite (PR #2071 shape)" {
    # The collapse keeps the newest suite, which is what GitHub evaluates, so this
    # PASSES. But the discarded CANCELLED twin is precisely what made #2071 answer
    # `405 ... is cancelled` with nothing red on the board. The gate must name it.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_dedup_rerun_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"CANCELLED","status":"COMPLETED","startedAt":"2026-08-17T00:29:03Z","checkSuite":{"createdAt":"2026-08-17T00:17:48Z"},"isRequired":true},
          {"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-08-17T00:43:19Z","checkSuite":{"createdAt":"2026-08-17T00:17:53Z"},"isRequired":true}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"blocking context from an older workflow run"* ]]
    [[ "$output" == *"build"* ]]
    rm -f "$f"
}

@test "dedup WARN: silent on a same-suite rerun-to-green (must not fire every rerun)" {
    # The normal healthy path. Warning here would fire on every PR ever fixed by a
    # rerun, which is why the check is cross-suite only.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_dedup_rerun_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"FAILURE","status":"COMPLETED","startedAt":"2026-05-22T11:00:00Z","checkSuite":{"createdAt":"2026-05-22T10:00:00Z"},"isRequired":true},
          {"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-05-22T12:00:00Z","checkSuite":{"createdAt":"2026-05-22T10:00:00Z"},"isRequired":true}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" != *"blocking context from an older workflow run"* ]]
    rm -f "$f"
}

@test "dedup WARN: silent on an advisory-named check (cannot block, cannot 405)" {
    # Same cross-suite shape as the #2071 test, but the diverging name is advisory
    # and non-required. An advisory check never fails the gate and never appears in
    # a 405, so naming it would be a warning about something that cannot bite. The
    # WARN reuses the $failing predicate (required OR name-matched-and-not-advisory).
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_dedup_rerun_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-05-22T12:00:00Z","checkSuite":{"createdAt":"2026-05-22T11:00:00Z"},"isRequired":true},
          {"__typename":"CheckRun","name":"Mobile texture-guard smoke (advisory)","conclusion":"CANCELLED","status":"COMPLETED","startedAt":"2026-05-22T11:05:00Z","checkSuite":{"createdAt":"2026-05-22T10:00:00Z"},"isRequired":false},
          {"__typename":"CheckRun","name":"Mobile texture-guard smoke (advisory)","conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-05-22T12:05:00Z","checkSuite":{"createdAt":"2026-05-22T11:00:00Z"},"isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" != *"blocking context from an older workflow run"* ]]
    rm -f "$f"
}

@test "dedup WARN: fires for a NON-required check whose name is not advisory" {
    # The other half of the predicate. Under block-on-any-red every non-advisory
    # name blocks whether or not GitHub marks it required, so a discarded twin
    # under such a name is exactly the 405 shape and must still be named. Pins that
    # the advisory exclusion above is name-sensitive, not just isRequired==false.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_dedup_rerun_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-05-22T12:00:00Z","checkSuite":{"createdAt":"2026-05-22T11:00:00Z"},"isRequired":true},
          {"__typename":"CheckRun","name":"Bucket-E UI tests","conclusion":"CANCELLED","status":"COMPLETED","startedAt":"2026-05-22T11:05:00Z","checkSuite":{"createdAt":"2026-05-22T10:00:00Z"},"isRequired":false},
          {"__typename":"CheckRun","name":"Bucket-E UI tests","conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-05-22T12:05:00Z","checkSuite":{"createdAt":"2026-05-22T11:00:00Z"},"isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"blocking context from an older workflow run"* ]]
    [[ "$output" == *"Bucket-E UI tests"* ]]
    rm -f "$f"
}

@test "dedup: a check run with no checkSuite (legacy fixture) still orders by startedAt" {
    # Every pre-existing fixture omits checkSuite entirely, so they all tie at ""
    # on the first key. Their ordering must be exactly what it was
    # before run id was introduced — newest startedAt wins.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_dedup_rerun_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"FAILURE","status":"COMPLETED","startedAt":"2026-05-22T11:00:00Z","isRequired":true},
          {"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-05-22T12:00:00Z","isRequired":true}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f"
}

# ---------- Per-PR label overrides ----------

@test "tests-out-of-band label downgrades Test-delta FAILURE -> WARN, gates pass" {
    set_fixture "$FIXTURES_DIR/merge_gates_label_tests_oob.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"1 warn-downgraded"* ]]
    [[ "$output" == *"tests-out-of-band"* || "$output" == *"WARN: out-of-band"* ]]
    # GATE_SNAPSHOT names the bypassed CI check so the merge actor records it in
    # the snapshot ledger (mandatory-merge-snapshot-on-override-merge).
    [[ "$output" == *"GATE_SNAPSHOT cr_override=0 downgraded=Test-delta gate"* ]]
}

@test "perf-out-of-band label downgrades Perf PR-fast FAILURE -> WARN, gates pass" {
    set_fixture "$FIXTURES_DIR/merge_gates_label_perf_oob.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"1 warn-downgraded"* ]]
    # GATE_SNAPSHOT names the bypassed Perf check (cr_override=0, no CR waiver).
    [[ "$output" == *"GATE_SNAPSHOT cr_override=0 downgraded=Perf PR-fast"* ]]
}

@test "stale-override guard: label applied AFTER the failing run completed -> downgrade refused, gate blocks (merge-pipeline-01)" {
    # The race window: Test-delta ran (and failed) at 11:55; the operator applied
    # tests-out-of-band at 12:10. That run was evaluated under a different
    # label-world (coverage-gate.yml reads labels live and self-dismisses), so the
    # gate must NOT downgrade it — the labeled-triggered re-run supersedes it.
    local f g
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_label_tests_oob.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes.0.completedAt" \
        '"2026-05-22T11:55:00Z"')"
    g="$(fixture_override "$f" \
        "data.repository.pullRequest.timelineItems" \
        '{"nodes":[{"createdAt":"2026-05-22T12:10:00Z","label":{"name":"tests-out-of-band"}}]}')"
    set_fixture "$g"
    run poll_merge_gates org repo 1
    [ "$status" -ne 0 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"stale-override guard"* ]]
    [[ "$output" == *"Test-delta gate"* ]]
    rm -f "$f" "$g"
}

@test "stale-override guard: timeline present but active label's application event truncated away -> fail closed, gate blocks" {
    # Models the `last:100` window losing the tests-out-of-band LabeledEvent
    # under >100 newer label events: the timeline is PRESENT (so this is not
    # the legacy no-timeline case) but carries no application event for the
    # ACTIVE override label. An un-timestampable active override must not
    # waive a red run (CR #2033 finding).
    local f g
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_label_tests_oob.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes.0.completedAt" \
        '"2026-05-22T11:55:00Z"')"
    g="$(fixture_override "$f" \
        "data.repository.pullRequest.timelineItems" \
        '{"nodes":[{"createdAt":"2026-05-22T12:10:00Z","label":{"name":"some-unrelated-label"}}]}')"
    set_fixture "$g"
    run poll_merge_gates org repo 1
    [ "$status" -ne 0 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"stale-override guard"* ]]
    rm -f "$f" "$g"
}

@test "stale-override guard: run completed AFTER the label was applied -> downgrade honoured, gates pass" {
    # Freshness satisfied: the label landed at 12:10, the (still-failing) run
    # completed at 12:15 — a post-label evaluation, so the classic downgrade
    # applies unchanged.
    local f g
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_label_tests_oob.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes.0.completedAt" \
        '"2026-05-22T12:15:00Z"')"
    g="$(fixture_override "$f" \
        "data.repository.pullRequest.timelineItems" \
        '{"nodes":[{"createdAt":"2026-05-22T12:10:00Z","label":{"name":"tests-out-of-band"}}]}')"
    set_fixture "$g"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"GATE_SNAPSHOT cr_override=0 downgraded=Test-delta gate"* ]]
    rm -f "$f" "$g"
}

@test "non-required Intent section FAILURE blocks (pr-intent-capture-hardening #5)" {
    # "Intent section" joined the meant-to-block allow-list (ADR-0022): the
    # doc-validation Intent gate now exits non-zero on a missing/empty `## Intent`,
    # so a red "Intent section" must block the poller even though it is not a
    # branch-protection-required context. Required check kept green so Intent is the
    # sole failure.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"Intent section","status":"COMPLETED","conclusion":"FAILURE","isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    rm -f "$f"
}

@test "intent-out-of-band label downgrades Intent section FAILURE -> WARN, gates pass" {
    set_fixture "$FIXTURES_DIR/merge_gates_label_intent_oob.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"1 warn-downgraded"* ]]
    # GATE_SNAPSHOT names the bypassed Intent check (cr_override=0, no CR waiver).
    [[ "$output" == *"GATE_SNAPSHOT cr_override=0 downgraded=Intent section"* ]]
}

@test "non-required Plan-lock gate FAILURE blocks (plan-lock Layer C, items 5-7)" {
    # "Plan-lock gate" joined the meant-to-block allow-list: the server-side
    # cross-branch plan-lock collision net must block even though it is not a
    # branch-protection-required context. Required check kept green so the
    # Plan-lock gate is the sole failure.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"Plan-lock gate","status":"COMPLETED","conclusion":"FAILURE","isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    rm -f "$f"
}

@test "non-required 'TSan Linux subset (Clang)' FAILURE blocks (name-vs-intent: not advisory unless the NAME says so)" {
    # infra 2026-08-16 tsan-lane-advisory-label-drift, option (b): the TSan lane
    # is not a required context, but it is not advisory either — only an
    # `advisory` token in the check NAME exempts a lane. Prose calling a lane
    # advisory changes nothing; this pins the mechanism the docs now describe.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"TSan Linux subset (Clang)","status":"COMPLETED","conclusion":"FAILURE","isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"1 fail"* ]]
    rm -f "$f"
}

@test "the All-checks-green aggregate never blocks the poller (red or pending)" {
    # The aggregate re-derives block-on-any-red for GitHub's native auto-merge and
    # never re-runs itself: a red aggregate left behind after the real red was
    # re-run green would wedge every poll, and a pending one makes the poller wait
    # on a job that is itself waiting on the poller's own inputs. The poller
    # computes the verdict directly, so it skips the aggregate by name.
    # It is a commit status; heads from before that carry a check run of the same name.
    local f node n='"All checks green (block-on-any-red)"'
    for node in '"__typename":"CheckRun","name":'"$n"',"status":"COMPLETED","conclusion":"FAILURE"' \
                '"__typename":"CheckRun","name":'"$n"',"status":"IN_PROGRESS","conclusion":null' \
                '"__typename":"StatusContext","context":'"$n"',"state":"FAILURE"' \
                '"__typename":"StatusContext","context":'"$n"',"state":"PENDING"'; do
        f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
            "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
            '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{'"$node"',"isRequired":true}]')"
        set_fixture "$f"
        run poll_merge_gates org repo 1
        [ "$status" -eq 0 ]
        [[ "$output" == *"GATES_PASSED"* ]]
        rm -f "$f"
    done
}

plan_lock_red_fixture() {
    # Usage: plan_lock_red_fixture <labels.nodes JSON> [<PR body>]
    # Pass fixture whose sole failure is a red non-required "Plan-lock gate".
    local f1 f2 out
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"Plan-lock gate","status":"COMPLETED","conclusion":"FAILURE","isRequired":false}]')"
    f2="$(fixture_override "$f1" "data.repository.pullRequest.labels.nodes" "$1")"
    out="$(fixture_override "$f2" "data.repository.pullRequest.body" "$(jq -n --arg b "${2:-}" '$b')")"
    rm -f "$f1" "$f2"
    echo "$out"
}

@test "plan-lock-out-of-band ALONE does NOT downgrade a red Plan-lock gate (disposition required)" {
    # process 2026-09-12 plan-lock-out-of-band-waives-the-whole-gate-with-no-
    # disposition-trail: the #2160 shape — a bare label waived the gate with no
    # record of which lock was crossed or why. Mirrors cr-out-of-band, which has
    # required a cr-disposition since PR-3.
    local f
    f="$(plan_lock_red_fixture '[{"name":"plan-lock-out-of-band"}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"1 fail"* ]]
    [[ "$output" == *"0 warn-downgraded"* ]]
    [[ "$output" == *"plan-lock-out-of-band present but NOT honoured"* ]]
    [[ "$output" == *"plan-lock-disposition:<slug>"* ]]
    rm -f "$f"
}

@test "plan-lock-out-of-band + plan-lock-disposition label naming the colliding slug downgrades Plan-lock gate FAILURE -> WARN, gates pass" {
    local f rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'claude/other-branch\t%s\tdocs-index\tdocs/plans/INDEX.md\n' "$(date -u +%s)" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF="docs/plans/INDEX.md"
    f="$(plan_lock_red_fixture '[{"name":"plan-lock-out-of-band"},{"name":"plan-lock-disposition:docs-index:coordinated"}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"1 warn-downgraded"* ]]
    [[ "$output" == *"downgraded=Plan-lock gate"* ]]
    [[ "$output" != *"NOT honoured"* ]]
    rm -f "$f"
}

@test "plan-lock-out-of-band + plan-lock-disposition PR-body marker downgrades too (same shape as cr-disposition)" {
    local f rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'claude/other-branch\t%s\tgate-selftest-msys-execbit\tdocs/plans/INDEX.md\n' "$(date -u +%s)" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF="docs/plans/INDEX.md"
    f="$(plan_lock_red_fixture '[{"name":"plan-lock-out-of-band"}]' \
        $'## Intent\nx\n\nplan-lock-disposition: crossed gate-selftest-msys-execbit (lock orphaned by its merged PR)\n')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"downgraded=Plan-lock gate"* ]]
    rm -f "$f"
}

# The disposition reader (_MG_JQ_DISPOSITION_DEF) accepts only a filled-in
# marker LINE outside an HTML comment: the gate's own error text, a template
# placeholder or a comment-hidden marker attests nothing.
@test "plan-lock disposition: the gate's own '<reason>' error text pasted in the body does NOT count" {
    local f
    f="$(plan_lock_red_fixture '[{"name":"plan-lock-out-of-band"}]' \
        $'## Intent\nx\n\nWARN: requires a \'plan-lock-disposition:<reason>\' label or PR-body marker\nplan-lock-disposition:<reason>\n')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"plan-lock-out-of-band present but NOT honoured"* ]]
    [[ "$output" == *"0 warn-downgraded"* ]]
    rm -f "$f"
}

@test "plan-lock disposition: a marker inside an HTML comment does NOT count" {
    local f
    f="$(plan_lock_red_fixture '[{"name":"plan-lock-out-of-band"}]' \
        $'## Intent\nx\n\n<!--\nplan-lock-disposition: crossed the docs index lock\n-->\n')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"plan-lock-out-of-band present but NOT honoured"* ]]
    rm -f "$f"
}

@test "cr disposition: a marker mid-line or in a quote block does NOT count; a bulleted line does" {
    local f1 f2 f3
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_size_skip.json" \
        "data.repository.pullRequest.labels" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"name":"cr-out-of-band"}]}')"
    f2="$(fixture_override "$f1" "data.repository.pullRequest.body" \
        '"See the gate text: add a cr-disposition: over-limit-acked marker.\n> cr-disposition: quoted-reply"')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f2"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"cr-out-of-band present but NOT honoured"* ]]
    f3="$(fixture_override "$f1" "data.repository.pullRequest.body" \
        '"Reorg.\n  - cr-disposition: over-CR-file-limit-acked"')"
    set_fixture "$f3"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f1" "$f2" "$f3"
    unset MERGE_GATES_CR_INSTALLED
}

@test "disposition reader: a bold key, a numbered item or a marker after an unterminated comment is not read" {
    # Pins the marker shape merge-gates.md documents for both trails.
    # shellcheck source=/dev/null
    . "$SCRIPTS_DIR/merge-gates.d/10-gate-filter.sh"
    reads() { jq -n --arg b "$1" "$_MG_JQ_DISPOSITION_DEF"' disposition([]; $b; "cr-disposition")'; }
    [ "$(reads '- cr-disposition: acked')" = true ]
    [ "$(reads $'<!-- closed -->\ncr-disposition: acked')" = true ]
    [ "$(reads '**cr-disposition**: acked')" = false ]
    [ "$(reads '1. cr-disposition: acked')" = false ]
    [ "$(reads '> cr-disposition: acked')" = false ]
    [ "$(reads $'<!-- never closed\ncr-disposition: acked')" = false ]
}

# Stale-red re-check (tooling 2026-10-04 stale-plan-lock-red-overridden-instead-
# of-rerun, item 1): before honouring plan-lock-out-of-band + disposition, the
# poller re-runs plan_lock_gate_decide against the CURRENT lock table. The gh
# stub serves the PR diff; LTC_ROWS_OVERRIDE injects the lock table
# (branch<TAB>epoch<TAB>slug<TAB>path) so no refs/locks fetch happens. Only a
# COLLISION red can be stale: the gh stub serves the red run's annotations
# (PLANLOCK_COLLISION_ANN is the gate's collision ::error line).

PLANLOCK_COLLISION_ANN="plan-lock-gate: 'docs/plans/INDEX.md' overlaps the write set of plan-lock 'gate-selftest-msys-execbit', held by a different branch."

# planlock_waived_fixture [<disposition label suffix>] [<PR body>] — the red
# Plan-lock fixture with plan-lock-out-of-band plus a plan-lock-disposition
# label (default suffix "coordinated", which names no lock slug).
planlock_waived_fixture() {
    plan_lock_red_fixture \
        "$(jq -cn --arg d "plan-lock-disposition:${1:-coordinated}" '[{name:"plan-lock-out-of-band"},{name:$d}]')" \
        "${2:-}"
}

@test "stale Plan-lock red (colliding lock now past the 14-day cutoff) -> override REFUSED, 'stale red -  re-run'" {
    # The #2213 replay: the lock that reddened the gate has aged out, so the
    # gate would pass on a re-run — the override must not be what clears it.
    local f rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'claude/other-branch\t%s\tgate-selftest-msys-execbit\tdocs/plans/INDEX.md\n' \
        "$(( $(date -u +%s) - 20 * 24 * 3600 ))" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF="docs/plans/INDEX.md"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="$PLANLOCK_COLLISION_ANN"
    f="$(planlock_waived_fixture)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"stale red — re-run"* ]]
    [[ "$output" == *"gh run rerun"* ]]
    [[ "$output" == *"1 fail"* ]]
    [[ "$output" == *"0 warn-downgraded"* ]]
    rm -f "$f"
}

@test "live Plan-lock collision on re-check -> override + disposition naming its slug still honoured" {
    local f rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'claude/other-branch\t%s\tsanitizer-nightly-run-tests\tdocs/plans/INDEX.md\n' \
        "$(date -u +%s)" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF="docs/plans/INDEX.md"
    f="$(planlock_waived_fixture sanitizer-nightly-run-tests)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"downgraded=Plan-lock gate"* ]]
    [[ "$output" != *"stale red"* ]]
    rm -f "$f"
}

@test "Plan-lock re-check: a lock held by THIS PR's own branch does not count as a live collision" {
    # The gate never blocks a branch on its own lock, so a red whose only
    # overlap is the PR's own lock is stale too.
    local f rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'feature/pass\t%s\tmy-own-lock\tdocs/plans/INDEX.md\n' "$(date -u +%s)" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF="docs/plans/INDEX.md"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="$PLANLOCK_COLLISION_ANN"
    f="$(planlock_waived_fixture)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"stale red — re-run"* ]]
    rm -f "$f"
}

@test "Plan-lock re-check inputs unavailable (PR diff fails) -> WARN, slugs from the run's annotations, named override stands" {
    # The stale-red rule never refuses on unverified evidence; the slug rule
    # falls back to the red run's annotations for the colliding slugs.
    local f
    export MERGE_GATES_STUB_PR_DIFF="fail"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="$PLANLOCK_COLLISION_ANN"
    f="$(planlock_waived_fixture gate-selftest-msys-execbit)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"could not re-evaluate the Plan-lock gate red"* ]]
    [[ "$output" == *"downgraded=Plan-lock gate"* ]]
    rm -f "$f"
}

@test "Plan-lock re-check: a clean table under an INFRA red keeps the override (a re-run would red again)" {
    # The gate also reds when it cannot read the lock table or resolve the
    # base ref, and names the override as the escape; a clean re-check says
    # nothing about such a red, so it must not be refused as stale.
    local f rows="$BATS_TEST_TMPDIR/lock-rows"
    : > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF="docs/plans/INDEX.md"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="plan-lock-gate: lock table unavailable/undetermined (rc=2) while evaluating 'docs/plans/INDEX.md'; the fail-closed gate refuses to pass on an unverifiable lock state."
    f="$(planlock_waived_fixture)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"infrastructure failure, not a collision"* ]]
    [[ "$output" != *"stale red"* ]]
    rm -f "$f"
}

@test "Plan-lock re-check: a collision whose path / slug holds an infra word is still a collision (override refused)" {
    # The red's cause is read from the gate's own lines: "failed" / "missing"
    # inside a path or slug of a collision line is not an infrastructure red.
    local f rows="$BATS_TEST_TMPDIR/lock-rows"
    : > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF="docs/failed-merges.md"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="plan-lock-gate: 'docs/failed-merges.md' overlaps the write set of plan-lock 'missing-tests', held by a different branch."
    f="$(planlock_waived_fixture)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"stale red — re-run"* ]]
    [[ "$output" != *"infrastructure failure"* ]]
    rm -f "$f"
}

@test "Plan-lock re-check: a non-gate annotation (runner / checkout warning) never makes a collision infra" {
    local f rows="$BATS_TEST_TMPDIR/lock-rows"
    : > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF="docs/plans/INDEX.md"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="$(printf '%s\n%s' \
        "Fetching the submodules failed once and was retried; the checkout is missing nothing." \
        "$PLANLOCK_COLLISION_ANN")"
    f="$(planlock_waived_fixture)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"stale red — re-run"* ]]
    rm -f "$f"
}

@test "Plan-lock re-check: an unreadable red cause keeps the override (WARN, never refuse unverified)" {
    local f rows="$BATS_TEST_TMPDIR/lock-rows"
    : > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF="docs/plans/INDEX.md"
    f="$(planlock_waived_fixture)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"cause could not be read"* ]]
    rm -f "$f"
}

# planlock_fork_sandbox — a host clone whose `origin` is a FORK (no locks) and
# whose `upstream` is the base repository org/Smatchet, holding a LIVE lock on
# docs/plans/INDEX.md claimed by another branch (the real lock-claim.sh).
# Prints the clone path, for PC_PROJECT_ROOT.
planlock_fork_sandbox() {
    local t="$BATS_TEST_TMPDIR/pl"
    mkdir -p "$t/org" "$t/someone"
    git init -q --bare "$t/org/Smatchet.git"
    git init -q --bare "$t/someone/Smatchet.git"
    git init -q "$t/clone"
    # The clone's own identity: lock-claim.sh's commit-tree needs one, and a CI
    # runner has no global user.email to fall back on.
    git -C "$t/clone" config user.email t@t
    git -C "$t/clone" config user.name t
    git -C "$t/clone" commit -q --allow-empty -m seed
    git -C "$t/clone" remote add origin "$t/someone/Smatchet.git"
    git -C "$t/clone" remote add upstream "$t/org/Smatchet.git"
    printf 'docs/plans/INDEX.md\n' > "$t/ws"
    (cd "$t/clone" && unset SMATCHET_LOCK_BACKEND SMATCHET_AGENT_VCS \
        && LOCK_REMOTE=upstream LOCK_BRANCH=claude/other-branch AGENT_ID=bats \
           SMATCHET_LOCK_BYPASS_REPO_CHECK=1 bash "$SCRIPTS_DIR/lock-claim.sh" live-lock "$t/ws") >/dev/null 2>&1
    # Fail here, by name: a lock that never landed would otherwise surface later
    # as an unrelated "stale red" refusal.
    [ -n "$(git -C "$t/org/Smatchet.git" for-each-ref refs/locks/live-lock)" ] || {
        echo "planlock_fork_sandbox: lock-claim.sh landed no refs/locks/live-lock on the base repo" >&2
        return 1
    }
    printf '%s' "$t/clone"
}

@test "Plan-lock re-check reads the BASE repo's locks, not a fork origin's (live collision -> override stands)" {
    # From a fork clone `origin` holds no locks; reading it called every red
    # stale and refused a legitimate override. The base repo (org/Smatchet,
    # the poll's owner/repo) still holds a live overlapping lock.
    local f clone
    clone="$(planlock_fork_sandbox)"
    export MERGE_GATES_STUB_PR_DIFF="docs/plans/INDEX.md"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="$PLANLOCK_COLLISION_ANN"
    f="$(planlock_waived_fixture live-lock)"
    set_fixture "$f"
    PC_PROJECT_ROOT="$clone" run poll_merge_gates org Smatchet 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"downgraded=Plan-lock gate"* ]]
    [[ "$output" != *"stale red"* ]]
    # It stood because the re-check SAW the live lock — not by falling back.
    [[ "$output" != *"could not re-evaluate"* ]]
    [[ "$output" != *"shows no collision"* ]]
    rm -f "$f"
}

@test "Plan-lock re-check with no remote for the base repo -> WARN, annotation-named override stands (lock state undetermined)" {
    local f clone
    clone="$(planlock_fork_sandbox)"
    export MERGE_GATES_STUB_PR_DIFF="docs/plans/INDEX.md"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="$PLANLOCK_COLLISION_ANN"
    f="$(planlock_waived_fixture gate-selftest-msys-execbit)"
    set_fixture "$f"
    PC_PROJECT_ROOT="$clone" run poll_merge_gates elsewhere Smatchet 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"no git remote of this checkout points at elsewhere/Smatchet"* ]]
    rm -f "$f"
}

# Stale-green note (same backlog entry, item 2): a green Plan-lock gate judged
# the lock table of its own run. A lock claimed or updated later on a file this
# PR changes was never judged, so the pass names it. It warns and never blocks.

# planlock_green <seconds ago the gate ran> [<conclusion>] — the head's gate run.
planlock_green() {
    export MERGE_GATES_STUB_PLANLOCK_RUNS_JSON
    MERGE_GATES_STUB_PLANLOCK_RUNS_JSON="$(jq -cn --argjson ago "$1" --arg c "${2:-success}" \
        '{check_runs: [{id: 1, conclusion: $c, started_at: ((now | floor) - $ago | todateiso8601)}]}')"
}

# planlock_rows <seconds ago> <slug> <branch> <path> … — the lock table.
planlock_rows() {
    export LTC_ROWS_OVERRIDE="$BATS_TEST_TMPDIR/lock-rows"
    : > "$LTC_ROWS_OVERRIDE"
    while [ "$#" -ge 4 ]; do
        printf '%s\t%s\t%s\t%s\n' "$3" "$(( $(date -u +%s) - $1 ))" "$2" "$4" >> "$LTC_ROWS_OVERRIDE"
        shift 4
    done
}

@test "stale Plan-lock green: a newer lock on a changed file is named, and the gates still pass" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    planlock_green 7200
    planlock_rows 600 newer-lock claude/other src/a.cpp \
                  9000 older-lock claude/third src/a.cpp \
                  600 elsewhere claude/other docs/x.md
    export MERGE_GATES_STUB_PR_DIFF="src/a.cpp"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"WARN: Plan-lock gate: its green is older than plan-lock(s) newer-lock "* ]]
    [[ "$output" != *"older-lock"* ]]
    [[ "$output" != *"elsewhere"* ]]
    # A note, not a waiver: nothing was downgraded.
    grep -qx 'GATE_SNAPSHOT cr_override=0 downgraded=' <<<"$output"
}

@test "stale Plan-lock green: every newer lock is named, a directory lock and a renamed-away path included" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    planlock_green 7200
    planlock_rows 600 dir-lock claude/other src/ \
                  600 old-name claude/third docs/was.md
    export MERGE_GATES_STUB_PR_DIFF="src/a.cpp"
    export MERGE_GATES_STUB_PR_RENAMES="$(printf 'docs/was.md\tdocs/is.md')"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"older than plan-lock(s) dir-lock old-name "* ]]
}

@test "stale Plan-lock green: silent when every lock is older, or is this PR's own" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    planlock_green 7200
    planlock_rows 9000 older-lock claude/other src/a.cpp \
                  600 own-lock feature/pass src/a.cpp
    export MERGE_GATES_STUB_PR_DIFF="src/a.cpp"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" != *"Plan-lock gate"* ]]
}

@test "stale Plan-lock green: silent where the check does not exist or did not pass" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    planlock_rows 600 newer-lock claude/other src/a.cpp
    export MERGE_GATES_STUB_PR_DIFF="src/a.cpp"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" != *"Plan-lock gate"* ]]
    planlock_green 7200 skipped
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" != *"Plan-lock gate"* ]]
}

@test "stale Plan-lock green: the newest run decides, so a re-run clears the note" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    planlock_rows 600 newer-lock claude/other src/a.cpp
    export MERGE_GATES_STUB_PR_DIFF="src/a.cpp"
    export MERGE_GATES_STUB_PLANLOCK_RUNS_JSON
    MERGE_GATES_STUB_PLANLOCK_RUNS_JSON="$(jq -cn '(now | floor) as $n | {check_runs: [
        {id: 2, conclusion: "success", started_at: ($n - 60 | todateiso8601)},
        {id: 1, conclusion: "success", started_at: ($n - 7200 | todateiso8601)}]}')"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" != *"Plan-lock gate"* ]]
}

@test "stale Plan-lock green: a check that cannot be made says so and still passes" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    planlock_rows 600 newer-lock claude/other src/a.cpp
    export MERGE_GATES_STUB_PLANLOCK_RUNS_JSON=fail MERGE_GATES_STUB_PR_DIFF="src/a.cpp"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"WARN: Plan-lock gate: could not check"* ]]
    planlock_green 7200
    export MERGE_GATES_STUB_PR_DIFF=fail
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"WARN: Plan-lock gate: could not check"*"PR file list unavailable"* ]]
}

@test "stale Plan-lock green: a lock whose age is unreadable is named, not dropped" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    planlock_green 7200
    export LTC_ROWS_OVERRIDE="$BATS_TEST_TMPDIR/lock-rows" MERGE_GATES_STUB_PR_DIFF="src/a.cpp"
    printf 'claude/other\t\tageless-lock\tsrc/a.cpp\n' > "$LTC_ROWS_OVERRIDE"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"older than plan-lock(s) ageless-lock "* ]]
}

@test "stale Plan-lock green: a lock fetch that hangs is cut off, and the gates still pass" {
    local clone began
    clone="$(planlock_fork_sandbox)"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    planlock_green 7200
    export MERGE_GATES_STUB_PR_DIFF="docs/plans/INDEX.md" MERGE_GATES_PLANLOCK_NOTE_SECS=2
    cat > "$STUB_BIN_DIR/git" <<STUB
#!/usr/bin/env bash
case "\$*" in *fetch*refs/locks/*) sleep 60 ;; esac
exec "$(command -v git)" "\$@"
STUB
    chmod +x "$STUB_BIN_DIR/git"
    began=$SECONDS
    PC_PROJECT_ROOT="$clone" run poll_merge_gates org Smatchet 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"WARN: Plan-lock gate: could not check"*"2 s"* ]]
    [ $((SECONDS - began)) -lt 40 ]
}

@test "stale Plan-lock green: a look-up killed half-way leaves no temp files" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    planlock_green 7200
    planlock_rows 600 newer-lock claude/other src/a.cpp
    export MERGE_GATES_STUB_PR_DIFF="src/a.cpp" MERGE_GATES_PLANLOCK_NOTE_SECS=2
    export TMPDIR="$BATS_TEST_TMPDIR/note-tmp"
    mkdir "$TMPDIR"
    # Decoding the file names runs after the look-up created its files, and
    # this one ignores the first signal.
    printf '#!/usr/bin/env bash\nls -A "$TMPDIR" > "%s"\ntrap "" TERM\nsleep 60\n' "$BATS_TEST_TMPDIR/seen" > "$STUB_BIN_DIR/base64"
    chmod +x "$STUB_BIN_DIR/base64"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"could not check"* ]]
    [ -s "$BATS_TEST_TMPDIR/seen" ]
    [ -z "$(ls -A "$TMPDIR")" ]
}

@test "stale Plan-lock green: many files and many unrelated newer locks still name the one that matters" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    planlock_green 7200
    export LTC_ROWS_OVERRIDE="$BATS_TEST_TMPDIR/lock-rows"
    awk -v at="$(date -u +%s)" 'BEGIN {
        for (i = 0; i < 300; i++) printf "claude/other\t%s\tunrelated\tlib/f%d.cpp\n", at, i
        printf "claude/other\t%s\tdir-lock\t./src\\sub/\n", at }' > "$LTC_ROWS_OVERRIDE"
    MERGE_GATES_STUB_PR_DIFF="$(awk 'BEGIN { for (i = 0; i < 200; i++) print "app/f" i ".cpp"; print "src/sub/a.cpp" }')"
    export MERGE_GATES_STUB_PR_DIFF
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"older than plan-lock(s) dir-lock "* ]]
    [[ "$output" != *"unrelated"* ]]
}

@test "stale Plan-lock green: a blocked poll does not look" {
    set_fixture "$FIXTURES_DIR/merge_gates_ci_fail.json"
    planlock_green 7200
    planlock_rows 600 newer-lock claude/other src/a.cpp
    export MERGE_GATES_STUB_PR_DIFF="src/a.cpp"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"newer-lock"* ]]
}

# Per-slug disposition rule: a plan-lock-out-of-band waiver stands only when
# every lock slug the Plan-lock gate currently reports as colliding is named by
# its own plan-lock-disposition (label or PR-body line). The slug set comes
# from the re-check (plan_lock_gate_decide on the current lock table), with the
# red run's annotations as the fallback; an unlearnable set refuses (fail closed).

planlock_two_lock_rows() {
    local rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'claude/a\t%s\tdocs-index\tdocs/plans/INDEX.md\nclaude/b\t%s\tagents-core\tagents/core/\n' \
        "$(date -u +%s)" "$(date -u +%s)" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF=$'docs/plans/INDEX.md\nagents/core/architect.md'
}

@test "plan-lock slugs: two colliding locks, a disposition naming only one -> waiver REFUSED, the unnamed slug named" {
    local f
    planlock_two_lock_rows
    f="$(planlock_waived_fixture docs-index)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"no plan-lock-disposition names the colliding lock slug(s): agents-core."* ]]
    [[ "$output" == *"colliding now: agents-core docs-index"* ]]
    [[ "$output" == *"1 fail"* ]]
    [[ "$output" == *"0 warn-downgraded"* ]]
    rm -f "$f"
}

@test "plan-lock slugs: every colliding slug named (a label + a body line) -> waiver honoured" {
    local f
    planlock_two_lock_rows
    f="$(planlock_waived_fixture docs-index \
        $'## Intent\nx\n\n- plan-lock-disposition: agents-core (the lock covers a different file in that dir)\n')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"downgraded=Plan-lock gate"* ]]
    [[ "$output" != *"no plan-lock-disposition names"* ]]
    rm -f "$f"
}

@test "plan-lock slugs: ONE file under two locks, a disposition naming only one -> waiver REFUSED, the other named" {
    # A file two locks both cover must report both slugs; reporting only the
    # first let one disposition waive a crossing of the second.
    local f rows="$BATS_TEST_TMPDIR/lock-rows" t
    t="$(date -u +%s)"
    printf 'claude/a\t%s\tdocs-index\tdocs/plans/INDEX.md\nclaude/b\t%s\tplans-dir\tdocs/plans/\n' "$t" "$t" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF="docs/plans/INDEX.md"
    f="$(planlock_waived_fixture docs-index)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"no plan-lock-disposition names the colliding lock slug(s): plans-dir."* ]]
    [[ "$output" == *"colliding now: docs-index plans-dir"* ]]
    rm -f "$f"
    f="$(planlock_waived_fixture docs-index $'## Intent\nx\n\n- plan-lock-disposition: plans-dir — coordinated\n')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f"
}

@test "plan-lock slugs: a non-ASCII changed path still collides in the re-check (never refused as stale)" {
    # gh pr diff --name-only prints such a name git-quoted ("docs/\303\251.md"),
    # which matched no lock, so the re-check called a live collision stale.
    local f rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'claude/a\t%s\taccent-lock\tdocs/\303\251.md\n' "$(date -u +%s)" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF=$'docs/\303\251.md'
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="plan-lock-gate: 1 changed file(s) (docs/x.md) — each overlaps the write set of plan-lock 'accent-lock', held by a different branch."
    f="$(planlock_waived_fixture accent-lock)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [[ "$output" != *"stale red"* ]]
    [ "$status" -eq 0 ]
    [[ "$output" == *"downgraded=Plan-lock gate"* ]]
    rm -f "$f"
}

@test "plan-lock slugs: a changed path holding ' b/' still counts in the re-check (its lock needs a disposition)" {
    # gh pr diff --name-only cuts 'src/a b/x.cpp' to 'x.cpp', so a re-check fed
    # by it dropped src-lock and honoured a waiver naming only docs-lock.
    local f rows="$BATS_TEST_TMPDIR/lock-rows" t
    t="$(date -u +%s)"
    printf 'claude/a\t%s\tsrc-lock\tsrc/\nclaude/b\t%s\tdocs-lock\tdocs/y.md\n' "$t" "$t" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF=$'src/a b/x.cpp\ndocs/y.md'
    f="$(planlock_waived_fixture docs-lock)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"no plan-lock-disposition names the colliding lock slug(s): src-lock."* ]]
    rm -f "$f"
}

@test "plan-lock slugs: a rename OUT of a locked path still collides in the re-check (previous_filename counts)" {
    # The CI gate judges both sides of a rename; the re-check must too, or a
    # live collision on the old path reads as stale and the lock drops out of
    # the slug set.
    local f rows="$BATS_TEST_TMPDIR/lock-rows" t
    t="$(date -u +%s)"
    printf 'claude/a\t%s\told-lock\tsrc/locked/\nclaude/b\t%s\tdocs-lock\tdocs/y.md\n' "$t" "$t" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF="docs/y.md"
    export MERGE_GATES_STUB_PR_RENAMES=$'src/locked/a.cpp\tsrc/free/a.cpp'
    f="$(planlock_waived_fixture docs-lock)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"no plan-lock-disposition names the colliding lock slug(s): old-lock."* ]]
    rm -f "$f"
}

@test "plan-lock re-check: a COPY's source is not a changed file (only a rename's previous_filename counts)" {
    # git diff --no-renames lists a copy's new path only; the re-check must not
    # add the untouched source, or it asks for a disposition the gate never did.
    local rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'claude/a\t%s\tsrc-lock\tsrc/locked/\n' "$(date -u +%s)" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_RENAMES=$'src/locked/a.cpp\tsrc/free/a.cpp\tcopied'
    run _mg_planlock_recheck_detail org repo 1 my-feature abc123
    [ "$(sed -n 2p <<<"$output")" = "complete" ]
}

@test "plan-lock re-check: the 3000 cap counts file ENTRIES, so 2999 entries with renames (3998 names) stay complete" {
    local rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'claude/a\t%s\tsrc-lock\tsrc/\n' "$(date -u +%s)" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    MERGE_GATES_STUB_PR_DIFF="$(seq -f 'docs/f%g.md' 1 2000)"
    MERGE_GATES_STUB_PR_RENAMES="$(seq -f 'old/g%g.md' 1 999 | sed 's#.*#&\tnew/&#')"
    export MERGE_GATES_STUB_PR_DIFF MERGE_GATES_STUB_PR_RENAMES
    run _mg_planlock_recheck_detail org repo 1 my-feature abc123
    [[ "$(sed -n 1p <<<"$output")" != unknown* ]]
    MERGE_GATES_STUB_PR_RENAMES="$(seq -f 'old/g%g.md' 1 1000 | sed 's#.*#&\tnew/&#')"
    run _mg_planlock_recheck_detail org repo 1 my-feature abc123
    [[ "$(sed -n 1p <<<"$output")" == "unknown (PR file list has 3000 file entries"* ]]
}

@test "plan-lock re-check: a file list at the files API's 3000 cap may be truncated -> unknown, never a short complete set" {
    # pulls/<n>/files stops at 3000 names with no error, so a locked file past
    # it would vanish from the re-check's "complete" slug set.
    local rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'claude/a\t%s\tsrc-lock\tsrc/\n' "$(date -u +%s)" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    MERGE_GATES_STUB_PR_DIFF="$(seq -f 'docs/f%g.md' 1 3000)"
    export MERGE_GATES_STUB_PR_DIFF
    run _mg_planlock_recheck_detail org repo 1 my-feature abc123
    [ "$status" -eq 0 ]
    [[ "$(sed -n 1p <<<"$output")" == "unknown (PR file list has 3000 file entries, the files API's cap"* ]]
    [ "$(sed -n 2p <<<"$output")" = "unknown" ]
    MERGE_GATES_STUB_PR_DIFF="$(seq -f 'docs/f%g.md' 1 2999)"
    run _mg_planlock_recheck_detail org repo 1 my-feature abc123
    [[ "$(sed -n 1p <<<"$output")" != unknown* ]]
}

@test "plan-lock slugs: a slug is named only as a whole word (docs-index-v2 does not name docs-index)" {
    local f rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'claude/a\t%s\tdocs-index\tdocs/plans/INDEX.md\n' "$(date -u +%s)" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF="docs/plans/INDEX.md"
    f="$(planlock_waived_fixture docs-index-v2)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"names the colliding lock slug(s): docs-index."* ]]
    rm -f "$f"
}

@test "plan-lock slugs: no collision means no waiver is needed (green Plan-lock gate, no labels -> pass)" {
    local f rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'claude/a\t%s\tdocs-index\tdocs/plans/INDEX.md\n' "$(date -u +%s)" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF="README.md"
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"Plan-lock gate","status":"COMPLETED","conclusion":"SUCCESS","isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"0 warn-downgraded"* ]]
    [[ "$output" != *"plan-lock"* ]]
    rm -f "$f"
}

@test "plan-lock slugs: an unlearnable slug set (no re-check, unreadable annotations) refuses the waiver (fail closed)" {
    local f
    export MERGE_GATES_STUB_PR_DIFF="fail"
    f="$(planlock_waived_fixture gate-selftest-msys-execbit)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"could not be determined"* ]]
    [[ "$output" == *"annotations are unreadable"* ]]
    rm -f "$f"
}

@test "plan-lock slugs: annotations at GitHub's per-step cap may be truncated -> waiver refused" {
    local f i ann=""
    export MERGE_GATES_STUB_PR_DIFF="fail"
    for i in 0 1 2 3 4 5 6 7 8 9; do
        ann+="plan-lock-gate: 'docs/f$i.md' overlaps the write set of plan-lock 'gate-selftest-msys-execbit', held by a different branch."$'\n'
    done
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="${ann%$'\n'}"
    f="$(planlock_waived_fixture gate-selftest-msys-execbit)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"may be truncated"* ]]
    rm -f "$f"
}

@test "plan-lock slugs: annotations are read 100 per page, and a full page may be truncated -> waiver refused" {
    local f page
    export MERGE_GATES_STUB_PR_DIFF="fail"
    export MERGE_GATES_STUB_ANN_URL_FILE="$BATS_TEST_TMPDIR/ann-urls"
    # A full page of 100: one named collision line plus 99 runner warnings.
    page="$(jq -cn '[{annotation_level: "failure",
        message: "plan-lock-gate: '"'"'docs/a.md'"'"' overlaps the write set of plan-lock '"'"'gate-selftest-msys-execbit'"'"', held by a different branch."}]
        + [range(99) | {annotation_level: "warning", message: "runner warning"}]')"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS_JSON="$page"
    f="$(planlock_waived_fixture gate-selftest-msys-execbit)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"fill a whole page, so the list may be truncated"* ]]
    grep -q 'annotations?per_page=100$' "$MERGE_GATES_STUB_ANN_URL_FILE"
    # One item short of a full page is read in full: the named slug's waiver stands.
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS_JSON="$(jq -c '.[:99]' <<<"$page")"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f"
}

@test "plan-lock slugs: an unreadable annotation read is not cached; the next poll reads them again" {
    local f
    export MERGE_GATES_STUB_PR_DIFF="fail"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="$PLANLOCK_COLLISION_ANN"
    export MERGE_GATES_STUB_ANN_FAIL_FIRST_FILE="$BATS_TEST_TMPDIR/ann-reads"
    export MERGE_GATES_STUB_ANN_URL_FILE="$BATS_TEST_TMPDIR/ann-urls"
    f="$(planlock_waived_fixture gate-selftest-msys-execbit)"
    set_fixture "$f"
    # Count the annotation reads one poll makes, then fail exactly that many:
    # the first poll's reads all fail, the second poll's succeed.
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    export MERGE_GATES_STUB_ANN_FAIL_FIRST="$(grep -c . "$MERGE_GATES_STUB_ANN_URL_FILE")"
    export MERGE_GATES_MAX_POLLS=2
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"annotations are unreadable"* ]]
    [[ "$output" == *"GATES_PASSED"* ]]
    unset MERGE_GATES_MAX_POLLS
    rm -f "$f"
}

@test "plan-lock slugs: a path whose %0A became a newline in the annotation still yields its slug" {
    local f page
    export MERGE_GATES_STUB_PR_DIFF="fail"
    # The runner unescapes %0A in a workflow-command message, so the stored
    # annotation carries a real newline inside the quoted path.
    page="$(jq -cn '[{annotation_level: "failure",
        message: "plan-lock-gate: '"'"'Source/Sync/a\nb.cpp'"'"' overlaps the write set of plan-lock '"'"'sync-rework'"'"', held by a different branch."}]')"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS_JSON="$page"
    f="$(planlock_waived_fixture coordinated)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"no plan-lock-disposition names the colliding lock slug(s): sync-rework."* ]]
    rm -f "$f"
}

@test "plan-lock slugs: only a disposition's subject names a slug, never a word in its why-part" {
    local f
    export MERGE_GATES_STUB_PR_DIFF="fail"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="plan-lock-gate: 'a' overlaps the write set of plan-lock 'tracker-refactor', held by a different branch.
plan-lock-gate: 'b' overlaps the write set of plan-lock 'docs', held by a different branch."
    f="$(plan_lock_red_fixture '[{"name":"plan-lock-out-of-band"}]' \
        "plan-lock-disposition: tracker-refactor — only touches docs/plans/INDEX.md")"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"no plan-lock-disposition names the colliding lock slug(s): docs."* ]]
    rm -f "$f"
    f="$(plan_lock_red_fixture '[{"name":"plan-lock-out-of-band"}]' \
        "plan-lock-disposition: tracker-refactor, docs — only touches docs/plans/INDEX.md")"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f"
}

@test "planlock_disposition_subjects uses only engine-neutral regex classes (jq and gh's gojq must cut alike)" {
    # Oniguruma jq reads [[:space:]] and [[:cntrl:]] Unicode-wide; gh's RE2-based
    # gojq reads them ASCII-only. The poller can run on either engine, the
    # aggregate and the admin path on jq, so the def must spell its classes out.
    local def
    def="$(printf '%s\n' "$_MG_JQ_DISPOSITION_DEF" | sed -n '/^def planlock_disposition_subjects/,/;$/p')"
    [ -n "$def" ]
    [[ "$def" != *"[[:space:]]"* ]]
    [[ "$def" != *"[[:blank:]]"* ]]
    # [[:cntrl:]] appears only with the C1 range spelled out beside it.
    [[ "$def" != *'[[:cntrl:]]'* ]]
    [[ "$def" == *'[[:cntrl:]\u0080-\u009f]'* ]]
}

@test "planlock_disposition_subjects cuts alike under jq and gojq" {
    local gojq b j g
    gojq="${MERGE_GATES_TEST_GOJQ:-$(command -v gojq || true)}"
    [ -n "$gojq" ] || [ ! -x "$HOME/go/bin/gojq" ] || gojq="$HOME/go/bin/gojq"
    [ -n "$gojq" ] || skip "no gojq (gh's jq engine) on PATH; set MERGE_GATES_TEST_GOJQ to run it"
    for b in \
        "$(printf 'plan-lock-disposition: tracker-refactor\302\240\342\200\224 only touches docs/plans/INDEX.md')" \
        "$(printf 'plan-lock-disposition: tracker-refactor\302\205\342\200\224 only touches docs')" \
        "$(printf 'plan-lock-disposition: a, b \342\200\223 why docs')" \
        'plan-lock-disposition: p -- q docs' 'plan-lock-disposition: m (n docs)' 'plan-lock-disposition: k - l docs'; do
        j="$(jq -rn --arg b "$b" "$_MG_JQ_DISPOSITION_DEF"' planlock_disposition_subjects(["plan-lock-disposition:x:docs"]; $b)')"
        g="$("$gojq" -rn --arg b "$b" "$_MG_JQ_DISPOSITION_DEF"' planlock_disposition_subjects(["plan-lock-disposition:x:docs"]; $b)')"
        [ "$j" = "$g" ]
        [[ "$j" != *docs* ]]
    done
}

@test "planlock_disposition_subjects cuts each reason at its first spaced dash, colon or parenthesis" {
    local out
    out="$(jq -rn "$_MG_JQ_DISPOSITION_DEF"' planlock_disposition_subjects(
        ["plan-lock-disposition:docs-index:coordinated", "plan-lock-disposition:a-b"];
        "plan-lock-disposition: x-y — why docs\nplan-lock-disposition: p -- q\nplan-lock-disposition: m (n)\nplan-lock-disposition: k - l")')"
    [ "$out" = "docs-index a-b  x-y  p  m   k" ]
    # A no-break space before the dash (macOS Option-Space, rich-text paste)
    # is folded to ASCII first, so jq and gh's gojq cut the same way.
    out="$(jq -rn --arg b "$(printf 'plan-lock-disposition: tracker-refactor\302\240\342\200\224 only touches docs/plans/INDEX.md')" \
        "$_MG_JQ_DISPOSITION_DEF"' planlock_disposition_subjects([]; $b)')"
    [ "$out" = " tracker-refactor" ]
}

@test "plan-lock slugs: a path spelling out the collision phrase cannot substitute its own slug" {
    # The slug is read from the LAST phrase in the line: the gate template never
    # repeats it after the slug, so a crafted path's decoy slug is ignored.
    local f
    export MERGE_GATES_STUB_PR_DIFF="fail"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="plan-lock-gate: 'x' overlaps the write set of plan-lock 'decoy', held by a different branch.y' overlaps the write set of plan-lock 'real-lock', held by a different branch. File or extend a lock."
    f="$(planlock_waived_fixture decoy)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"names the colliding lock slug(s): real-lock."* ]]
    rm -f "$f"
}

@test "plan-lock slugs: an infrastructure-only red names no slug, so a disposition saying why stands" {
    # The documented escape for an infra red (lock table unreadable in CI):
    # with no collision line there is no slug to name.
    local f
    export MERGE_GATES_STUB_PR_DIFF="fail"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="plan-lock-gate: origin/develop does not resolve (shallow checkout or a missing 'git fetch origin develop')."
    f="$(planlock_waived_fixture refs-locks-fetch-broken-in-ci)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"downgraded=Plan-lock gate"* ]]
    rm -f "$f"
}

@test "plan-lock slugs: an ambiguous re-check is never resolved from infrastructure-only annotations (waiver refused)" {
    # The re-check RAN and found a live collision whose gate line names a lock
    # slug outside the grammar (a legacy lock). That is a finding about the
    # current table, not a missing input: the red run's infra-only annotations
    # (which name no slug) must not stand in for it, or any disposition passes.
    local f rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'claude/other-branch\t%s\tLegacy_Lock\tdocs/plans/INDEX.md\n' "$(date -u +%s)" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF="docs/plans/INDEX.md"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="plan-lock-gate: origin/develop does not resolve (shallow checkout or a missing 'git fetch origin develop')."
    f="$(planlock_waived_fixture legacy_lock-coordinated)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"could not be determined"* ]]
    [[ "$output" == *"ambiguous"* ]]
    [[ "$output" == *"0 warn-downgraded"* ]]
    rm -f "$f"
}

@test "plan-lock slugs: _mg_planlock_colliding_slugs passes an ambiguous re-check through as unknown, never reading annotations" {
    # A gh stub that would serve infra-only annotations is on PATH; the helper
    # must not consult it for an ambiguous re-check.
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="plan-lock-gate: origin/develop does not resolve."
    run _mg_planlock_colliding_slugs org repo abc123 "ambiguous (a bad line)"
    [ "$status" -eq 0 ]
    [[ "$output" == "unknown (the re-check judged a current Plan-lock gate line ambiguous (a bad line)"* ]]
    run _mg_planlock_colliding_slugs org repo abc123 "unknown"
    [ "$output" = "complete" ]
}

@test "plan-lock slug helpers: gate-line parsing and whole-word naming" {
    local out
    out="$(printf '%s\n' \
        "::error file=a::plan-lock-gate: 'a' overlaps the write set of plan-lock 'zeta', held by a different branch. Override ..." \
        "::error file=b::plan-lock-gate: 'b' overlaps the write set of plan-lock 'alpha', held by a different branch." \
        "::error file=c::plan-lock-gate: 'c' overlaps the write set of plan-lock 'alpha', held by a different branch." \
        | _mg_planlock_gate_slugs recheck)"
    [ "$out" = "complete alpha zeta" ]
    out="$(printf '%s\n' \
        "::error file=a::plan-lock-gate: 'a' overlaps the write set of plan-lock 'zeta', held by a different branch." \
        "::error file=b::plan-lock-gate: lock table unavailable/undetermined (rc=2) while evaluating 'b'; the fail-closed gate refuses to pass on an unverifiable lock state." \
        | _mg_planlock_gate_slugs recheck)"
    [ "$out" = "partial zeta" ]
    out="$(printf '%s\n' "plan-lock-gate: 'a' overlaps the write set of plan-lock 'Bad_Slug', held by a different branch." \
        | _mg_planlock_gate_slugs annotations)"
    [[ "$out" == "ambiguous "* ]]
    out="$(printf 'runner warning\n' | _mg_planlock_gate_slugs annotations)"
    [[ "$out" == "unknown "* ]]
    [ "$(_mg_planlock_unnamed_slugs 'Docs-Index: ok; (agents-core)' docs-index agents-core)" = "" ]
    [ "$(_mg_planlock_unnamed_slugs 'docs-index-v2 / xdocs-index' docs-index)" = "docs-index" ]
    [ "$(_mg_planlock_unnamed_slugs '' a-lock)" = "a-lock" ]
}

# ---- slug summary: the gate prints one line per lock, led by a summary ----
# planlock_gate_ann <rows> <changed files> — the REAL gate's ::error lines for
# that lock table, as the annotation API returns them (message only, so the
# `::error::` prefix is dropped) and cut to GitHub's 10-per-step cap.
planlock_gate_ann() {
    ( export LTC_ROWS_OVERRIDE="$1" LTC_PROJ="$REPO_ROOT" SMATCHET_REGISTRY_OS=posix
      . "$SCRIPTS_DIR/lock-table-cache.sh" >/dev/null 2>&1
      . "$SCRIPTS_DIR/plan-lock-gate.sh" >/dev/null 2>&1
      printf '%s\n' "$2" | plan_lock_gate_decide my-feature || true ) \
        | sed -n '1,10s/^::error::\(plan-lock-gate:\)/\1/p'
}

# planlock_n_lock_rows <first> <last> — locks lock-<i> over docs/l<i>/ for each
# i, held by other branches, into $BATS_TEST_TMPDIR/gate-rows; prints changed
# files touching each lock <per> times (default 1).
planlock_n_lock_rows() {
    local i j t; t="$(date -u +%s)"
    : > "$BATS_TEST_TMPDIR/gate-rows"
    for i in $(seq "$1" "$2"); do
        printf 'claude/o%s\t%s\tlock-%s\tdocs/l%s/\n' "$i" "$t" "$i" "$i" >> "$BATS_TEST_TMPDIR/gate-rows"
        for j in $(seq 1 "${3:-1}"); do printf 'docs/l%s/f%s.md\n' "$i" "$j"; done
    done
}

@test "plan-lock slugs: 1 slug over 15 files -> the gate's annotations still give the set; a naming waiver stands" {
    # The Smatchet #2719 shape: the re-check cannot run, so the annotations are
    # the source. The gate now prints 2 lines (summary + one per lock), not 15.
    local f files
    files="$(planlock_n_lock_rows 10 10 15)"
    export MERGE_GATES_STUB_PR_DIFF="fail"
    MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="$(planlock_gate_ann "$BATS_TEST_TMPDIR/gate-rows" "$files")"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS
    [ "$(grep -c '^plan-lock-gate:' <<<"$MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS")" -eq 2 ]
    f="$(planlock_waived_fixture lock-10)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"downgraded=Plan-lock gate"* ]]
    rm -f "$f"
}

@test "plan-lock slugs: 3 slugs over 12 files -> a waiver naming two is refused and names the third; naming all three stands" {
    local f files
    files="$(planlock_n_lock_rows 10 12 4)"
    export MERGE_GATES_STUB_PR_DIFF="fail"
    MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="$(planlock_gate_ann "$BATS_TEST_TMPDIR/gate-rows" "$files")"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS
    f="$(planlock_waived_fixture lock-10 $'## Intent\nx\n\n- plan-lock-disposition: lock-11 — coordinated\n')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"no plan-lock-disposition names the colliding lock slug(s): lock-12."* ]]
    rm -f "$f"
    f="$(planlock_waived_fixture lock-10 $'## Intent\nx\n\n- plan-lock-disposition: lock-11 — coordinated\n- plan-lock-disposition: lock-12 — coordinated\n')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f"
}

@test "plan-lock slugs: 12 slugs fill the annotation cap, the summary still lists all 12 (the cut lock is still required)" {
    local f files body="" i
    files="$(planlock_n_lock_rows 10 21)"
    export MERGE_GATES_STUB_PR_DIFF="fail"
    MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="$(planlock_gate_ann "$BATS_TEST_TMPDIR/gate-rows" "$files")"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS
    [ "$(grep -c '^plan-lock-gate:' <<<"$MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS")" -eq 10 ]
    # lock-21's own line was cut; only the summary names it.
    [[ "$(grep -c "plan-lock 'lock-21'" <<<"$MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS")" -eq 0 ]]
    for i in $(seq 11 20); do body+="- plan-lock-disposition: lock-$i — coordinated"$'\n'; done
    f="$(planlock_waived_fixture lock-10 $'## Intent\nx\n\n'"$body")"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"names the colliding lock slug(s): lock-21."* ]]
    rm -f "$f"
    f="$(planlock_waived_fixture lock-10 $'## Intent\nx\n\n'"$body"$'- plan-lock-disposition: lock-21 — coordinated\n')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f"
}

@test "plan-lock slugs: an infrastructure red (the gate's folded undetermined line) names no slug; its disposition stands" {
    local f
    export MERGE_GATES_STUB_PR_DIFF="fail"
    MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="$( ( . "$SCRIPTS_DIR/plan-lock-gate.sh" >/dev/null 2>&1
        ltc_covering_slugs() { return 2; }
        for i in $(seq 1 12); do printf 'docs/f%s.md\n' "$i"; done | plan_lock_gate_decide my-feature || true ) \
        | sed 's/^::error::\(plan-lock-gate:\)/\1/')"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS
    [ "$(grep -c '^plan-lock-gate:' <<<"$MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS")" -eq 1 ]
    f="$(planlock_waived_fixture refs-locks-fetch-broken-in-ci)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"downgraded=Plan-lock gate"* ]]
    rm -f "$f"
}

@test "plan-lock slugs: a stale red whose slug summary names an infra-word slug is still a collision (refused as stale)" {
    local f rows="$BATS_TEST_TMPDIR/lock-rows"
    : > "$rows"
    export LTC_ROWS_OVERRIDE="$rows"
    export MERGE_GATES_STUB_PR_DIFF="docs/x.md"
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="plan-lock-gate: plan-lock-slugs: 1 [missing-tests] — this PR's changed files overlap the write sets of these plan-locks, held by other branches."
    f="$(planlock_waived_fixture missing-tests)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"stale red — re-run"* ]]
    rm -f "$f"
}

@test "plan-lock slug helpers: a mixed collision + infra red gives the full slug set and classifies as infra" {
    local P="plan-lock-gate: plan-lock-slugs: " INF out
    INF="plan-lock-gate: lock table unavailable/undetermined (rc=2) while evaluating 1 changed file(s) (u.cpp); the fail-closed gate refuses to pass on an unverifiable lock state."
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="${P}2 [l-a,l-b] — this PR overlaps the write set of plan-lock(s) held by other branches, listed here.
${INF}
plan-lock-gate: 1 changed file(s) (a) — each overlaps the write set of plan-lock 'l-a', held by a different branch.
plan-lock-gate: 1 changed file(s) (b) — each overlaps the write set of plan-lock 'l-b', held by a different branch."
    out="$(printf '%s\n' "$MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS" | _mg_planlock_gate_slugs annotations)"
    [ "$out" = "complete l-a l-b" ]
    [ "$(_mg_planlock_red_cause org repo abc123)" = "infra" ]
    # Collision-only, summary first with an infra-word slug: still a collision.
    export MERGE_GATES_STUB_PLANLOCK_ANNOTATIONS="${P}1 [fix-missing-x] — x
plan-lock-gate: 1 changed file(s) (a) — each overlaps the write set of plan-lock 'fix-missing-x', held by a different branch."
    [ "$(_mg_planlock_red_cause org repo abc123)" = "collision" ]
}

@test "plan-lock slug helpers: the slug summary is trusted only when it checks out" {
    local P="plan-lock-gate: plan-lock-slugs: " L out
    L() { printf "plan-lock-gate: 1 changed file(s) (x) — each overlaps the write set of plan-lock '%s', held by a different branch. Override ..." "$1"; }
    # Legacy per-file lines at exactly the cap, no summary: unknown (old runs).
    out="$(for i in 0 1 2 3 4 5 6 7 8 9; do L a-lock; echo; done | _mg_planlock_gate_slugs annotations)"
    [[ "$out" == "unknown (10 Plan-lock gate annotations and no slug summary"* ]]
    # A summary over the cap is the set; per-lock lines may be cut.
    out="$( { echo "${P}12 [l-a,l-b,l-c,l-d,l-e,l-f,l-g,l-h,l-i,l-j,l-k,l-l] — x"
        for s in l-a l-b l-c l-d l-e l-f l-g l-h l-i; do L "$s"; echo; done; } | _mg_planlock_gate_slugs annotations)"
    [ "$out" = "complete l-a l-b l-c l-d l-e l-f l-g l-h l-i l-j l-k l-l" ]
    # Under the cap, the summary and the per-lock lines must agree exactly.
    out="$( { echo "${P}2 [l-a,l-b] — x"; L l-a; echo; } | _mg_planlock_gate_slugs annotations)"
    [[ "$out" == "ambiguous (the Plan-lock gate slug summary [l-a l-b] disagrees"* ]]
    # A per-lock slug the summary omits, at any count.
    out="$( { echo "${P}1 [l-a] — x"; L l-a; echo; L l-z; echo; } | _mg_planlock_gate_slugs annotations)"
    [[ "$out" == "ambiguous (lock l-z has a Plan-lock gate line but is not in the slug summary)" ]]
    # Malformed summaries: count mismatch, duplicate, bad slug, empty, no
    # bracket, trailing junk, leading zero count over 4 digits, two summaries.
    for bad in "2 [l-a] — x" "2 [l-a,l-a] — x" "1 [L_A] — x" "0 [] — x" "1 l-a — x" \
               "1 [l-a]x" "00001 [l-a]" "1 [l-a,] — x" "one [l-a]"; do
        out="$(printf '%s\n' "${P}${bad}" | _mg_planlock_gate_slugs annotations)"
        [[ "$out" == "ambiguous (the Plan-lock gate slug summary is malformed)" ]] || { echo "accepted: $bad -> $out"; return 1; }
    done
    out="$(printf '%s\n' "${P}1 [l-a]" "${P}1 [l-a]" | _mg_planlock_gate_slugs annotations)"
    [[ "$out" == "ambiguous (2 Plan-lock gate slug summaries"* ]]
    # The summary is recognised only at the start of the message: a path that
    # spells it out inside a per-lock line is not a summary.
    out="$(printf '%s\n' "plan-lock-gate: 1 changed file(s) (${P}1 [evil]) — each overlaps the write set of plan-lock 'real', held by a different branch." \
        | _mg_planlock_gate_slugs annotations)"
    [ "$out" = "complete real" ]
    # Re-check mode: the ::error:: prefix is dropped; an infra line makes it partial.
    out="$(printf '%s\n' "::error::${P}1 [l-a] — x" "::error::$(L l-a)" \
        "::error::plan-lock-gate: lock table unavailable/undetermined (rc=2) while evaluating 1 changed file(s) (b); the fail-closed gate refuses to pass on an unverifiable lock state." \
        | _mg_planlock_gate_slugs recheck)"
    [ "$out" = "partial l-a" ]
}

@test "a cr-disposition does NOT satisfy the plan-lock disposition trail (trails are per-override)" {
    local f
    f="$(plan_lock_red_fixture '[{"name":"plan-lock-out-of-band"},{"name":"cr-disposition:follow-up-pr"}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"plan-lock-out-of-band present but NOT honoured"* ]]
    rm -f "$f"
}

@test "Plan-lock gate as a StatusContext blocks but is NOT downgradable (locks in CheckRun)" {
    # The $downgraded clause hard-codes .__typename == "CheckRun": a Plan-lock
    # gate posted as a StatusContext would block yet the plan-lock-out-of-band
    # label could NEVER downgrade it (a dead, un-overridable gate). This is why
    # plan-lock-gate.yml emits a job-name CheckRun, not a StatusContext.
    local f1 f2
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"StatusContext","context":"Plan-lock gate","state":"FAILURE"}]')"
    f2="$(fixture_override "$f1" \
        "data.repository.pullRequest.labels.nodes" '[{"name":"plan-lock-out-of-band"},{"name":"plan-lock-disposition:acked"}]')"
    set_fixture "$f2"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    [[ "$output" == *"0 warn-downgraded"* ]]
    rm -f "$f1" "$f2"
}

@test "out-of-band label does NOT silence unrelated failing checks" {
    set_fixture "$FIXTURES_DIR/merge_gates_label_oob_other_fail_blocks.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    [[ "$output" == *"1 warn-downgraded"* ]]
}

@test "no out-of-band label -> Test-delta FAILURE still blocks" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_label_tests_oob.json" \
        "data.repository.pullRequest.labels.nodes" '[]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    [[ "$output" == *"0 warn-downgraded"* ]]
    rm -f "$f"
}

@test "labels.pageInfo.hasNextPage=true -> return 5" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pagination.json" \
        "data.repository.pullRequest.labels.pageInfo.hasNextPage" 'true')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 5 ]
    [[ "$output" == *"PAGINATION_OVERFLOW"* ]]
    rm -f "$f"
}

# ---------- cr-out-of-band label (downgrades a CR block → WARN, CR gate only) ----------

@test "cr-out-of-band label downgrades CR CHANGES_REQUESTED block -> pass with WARN" {
    # merge_gates_cr_changes.json: CR CHANGES_REQUESTED on head + 2 unresolved
    # CR threads (cr_open=2). The label must waive BOTH the state verdict and
    # the open-CR-thread block; CI passes + reviewDecision APPROVED so the gate
    # passes overall.
    # PR-3: cr-out-of-band now REQUIRES a paired cr-disposition attestation, so
    # the fixture carries BOTH labels (without the disposition this would block —
    # see the dedicated WITHOUT-disposition regression below).
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_changes.json" \
        "data.repository.pullRequest.labels" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"name":"cr-out-of-band"},{"name":"cr-disposition:follow-up-pr"}]}')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"cr-out-of-band + cr-disposition label downgraded CR block"* ]]
    [[ "$output" == *"CHANGES_REQUESTED"* ]]
    # GATE_SNAPSHOT marks the CR gate as load-bearingly bypassed (cr_override=1)
    # so the merge actor records "CodeRabbit" in the snapshot's redChecks
    # (mandatory-merge-snapshot-on-override-merge). No CI check downgraded here.
    [[ "$output" == *"GATE_SNAPSHOT cr_override=1 downgraded="* ]]
    rm -f "$f"
}

@test "cr-out-of-band label downgrades STALE_WITH_FINDINGS block -> pass with WARN" {
    # Covers the stale-family block path. Prior CR review had N>0 findings on an
    # old SHA (STALE_WITH_FINDINGS — normally a hard block that never passes on
    # timeout). cr-out-of-band downgrades it to WARN.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_stale_findings.json" \
        "data.repository.pullRequest.labels" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"name":"cr-out-of-band"},{"name":"cr-disposition:follow-up-pr"}]}')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"cr-out-of-band + cr-disposition label downgraded CR block"* ]]
    [[ "$output" == *"STALE_WITH_FINDINGS"* ]]
    rm -f "$f"
}

@test "cr-out-of-band + cr-disposition on a NONE-within-grace block where CR NEVER RAN still BLOCKS (merge-pipeline-04 residual)" {
    # CR installed, NONE, within grace, and — crucially — the fixture carries NO
    # CodeRabbit context on the head (no review, no StatusContext, no CheckRun): CR
    # has NOT run. Previously cr-out-of-band + cr-disposition downgraded this to a
    # pass — the merge-pipeline-04 hole (a disposition attestation could wave through
    # a PR CodeRabbit never touched). Now the downgrade additionally requires
    # evidence CR actually ran, so the CR block STANDS.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.labels" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"name":"cr-out-of-band"},{"name":"cr-disposition:acked"}]}')"
    export MERGE_GATES_CR_INSTALLED=true
    # Disable the auto-nudge so this test isolates the downgrade (no gh pr comment).
    export MERGE_GATES_STALE_REREVIEW_POLLS=0
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"NOT honoured"* ]]
    [[ "$output" == *"never ran"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_STALE_REREVIEW_POLLS
}

@test "cr-out-of-band + cr-disposition IS honoured once CR has run (SUCCESS StatusContext) on an otherwise-NONE block" {
    # Same NONE-within-grace shape, but now CodeRabbit HAS engaged the head: a
    # CodeRabbit StatusContext SUCCESS is present. cr_ran=true, so the disposition
    # downgrade is honoured and the gate passes — proving the residual guard gates
    # on CR-engagement evidence, not on cr_state alone.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.labels" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"name":"cr-out-of-band"},{"name":"cr-disposition:acked"}]}')"
    local f2
    f2="$(fixture_override "$f" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename": "CheckRun", "name": "build", "conclusion": "SUCCESS", "status": "COMPLETED", "isRequired": true},{"__typename": "StatusContext", "context": "ci/standalone", "state": "SUCCESS", "isRequired": true},{"__typename": "StatusContext", "context": "CodeRabbit", "state": "SUCCESS", "isRequired": false}]')"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_STALE_REREVIEW_POLLS=0
    set_fixture "$f2"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"cr-out-of-band + cr-disposition"* ]]
    rm -f "$f" "$f2"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_STALE_REREVIEW_POLLS
}

@test "cr-out-of-band + disposition discounts pending CR findings StatusContext (tooling 2026-08-18)" {
    # The waiver that clears gate 2 must also clear THIS gate's own pending
    # StatusContext from ci_pend — otherwise the documented OSS/rate-limit escape
    # reports as applied and still blocks (PRs #2070/#2124/#2131).
    local f f2
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.labels" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"name":"cr-out-of-band"},{"name":"cr-disposition:cr-auto-review-disabled"}]}')"
    f2="$(fixture_override "$f" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","isRequired":true},{"__typename":"StatusContext","context":"ci/standalone","state":"SUCCESS","isRequired":true},{"__typename":"StatusContext","context":"CodeRabbit","state":"SUCCESS","description":"Review skipped: manual review required for this OSS repository","isRequired":false},{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","isRequired":false}]')"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_STALE_REREVIEW_POLLS=0
    set_fixture "$f2"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"0 pending"* ]]
    rm -f "$f" "$f2"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_STALE_REREVIEW_POLLS
}

@test "cr-out-of-band does NOT bypass a failing CI check (CR gate only)" {
    # Add the label to a fixture whose Test-delta gate FAILS and which has NO
    # tests-out-of-band label. cr-out-of-band must NOT touch CI → still blocks.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_ci_fail.json" \
        "data.repository.pullRequest.labels" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"name":"cr-out-of-band"}]}')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    rm -f "$f"
}

@test "cr-out-of-band does NOT bypass a user conversation comment (CR gate only)" {
    # User comment present + cr-out-of-band label. The label waives only the CR
    # gate; the user-comment gate still blocks.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_user_comment.json" \
        "data.repository.pullRequest.labels" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"name":"cr-out-of-band"}]}')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"User: 2"* ]]
    rm -f "$f"
}

@test "regression: no cr-out-of-band label -> CR CHANGES_REQUESTED still blocks (no downgrade WARN)" {
    set_fixture "$FIXTURES_DIR/merge_gates_cr_changes.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"CodeRabbit: CHANGES_REQUESTED"* ]]
    [[ "$output" != *"cr-out-of-band label downgraded"* ]]
}

# ---------- PR-3 cr-out-of-band-disposition-trail (cr-disposition REQUIRED) ----------

@test "cr-out-of-band WITHOUT cr-disposition still BLOCKS (disposition required)" {
    # PR-3: a bare cr-out-of-band must NOT waive a CR block — the operator must
    # also attest a cr-disposition reason (label or PR-body marker). Here only
    # cr-out-of-band is present, so the CR CHANGES_REQUESTED block must stand.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_changes.json" \
        "data.repository.pullRequest.labels" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"name":"cr-out-of-band"}]}')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"NOT honoured"* ]]
    [[ "$output" == *"cr-disposition"* ]]
    [[ "$output" == *"cr-out-of-band-disposition-trail"* ]]
    rm -f "$f"
}

@test "cr-out-of-band WITH cr-disposition LABEL downgrades CR block -> pass" {
    # PR-3: cr-out-of-band paired with a cr-disposition:<reason> LABEL is honoured.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_changes.json" \
        "data.repository.pullRequest.labels" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"name":"cr-out-of-band"},{"name":"cr-disposition:follow-up-pr"}]}')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"cr-out-of-band + cr-disposition label downgraded CR block"* ]]
    # The CR gate is recorded as load-bearingly bypassed in the snapshot ledger.
    [[ "$output" == *"GATE_SNAPSHOT cr_override=1"* ]]
    rm -f "$f"
}

@test "cr-out-of-band WITH cr-disposition PR-BODY marker downgrades CR block -> pass" {
    # PR-3: the disposition may be a grep-able marker line in the PR BODY instead
    # of a label. cr-out-of-band label + body marker -> honoured.
    local f1 f2
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_changes.json" \
        "data.repository.pullRequest.labels" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"name":"cr-out-of-band"}]}')"
    f2="$(fixture_override "$f1" \
        "data.repository.pullRequest.body" \
        '"Merging past CR; follow-up PR queued.\ncr-disposition: addressed-in-followup"')"
    set_fixture "$f2"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"cr-out-of-band + cr-disposition label downgraded CR block"* ]]
    rm -f "$f1" "$f2"
}

# ---------- CR=NONE early auto-nudge (@coderabbitai review, once per HEAD) ----------

@test "CR installed + NONE within grace + NONE_NUDGE_POLLS=1 -> posts exactly one @coderabbitai review" {
    # NONE early-nudge is OFF by default (Slice 2); opt in with NONE_NUDGE_POLLS=1
    # so a single NONE poll (streak 1 ≥ 1) fires the nudge once. Counter file
    # records each gh pr comment call; assert exactly one line.
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_NONE_NUDGE_POLLS=1
    export MERGE_GATES_STUB_COMMENT_COUNTER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/cr-nudge-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+pending"* ]]
    [ -f "$MERGE_GATES_STUB_COMMENT_COUNTER" ]
    [ "$(wc -l < "$MERGE_GATES_STUB_COMMENT_COUNTER")" -eq 1 ]
    grep -q "@coderabbitai review" "$MERGE_GATES_STUB_COMMENT_COUNTER"
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR=NONE nudge is idempotent per HEAD - 3 polls on same head still post once" {
    # Across multiple polls on the same head SHA, the shared once-per-HEAD guard
    # must keep the post count at exactly one (NONE_NUDGE_POLLS=1 to opt in).
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_NONE_NUDGE_POLLS=1
    export MERGE_GATES_MAX_POLLS=3
    export MERGE_GATES_STUB_COMMENT_COUNTER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/cr-nudge-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [ "$(wc -l < "$MERGE_GATES_STUB_COMMENT_COUNTER")" -eq 1 ]
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_MAX_POLLS
}

@test "CR=NONE early-nudge OFF by default (NONE_NUDGE_POLLS=0) -> no post (Slice 2)" {
    # Default after Slice 2: the NONE early-nudge is disabled — .coderabbit.yaml
    # auto_review already reviews every push, so nudging was redundant. NONE still
    # blocks within grace, but no @coderabbitai review is posted.
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_STUB_COMMENT_COUNTER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/cr-nudge-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+pending"* ]]
    [ ! -f "$MERGE_GATES_STUB_COMMENT_COUNTER" ]
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR=NONE but a CodeRabbit context already present on head -> no redundant nudge" {
    # CR is mid-review (a CodeRabbit CheckRun exists, conclusion null) but hasn't
    # posted a review yet → state is NONE+pending. The early-nudge must NOT fire:
    # poking @coderabbitai review while CR is already reviewing is the "multiple
    # pokes" noise (e.g. a bot auto-commit moves the head, CR auto-reviews it, and
    # the poller used to re-poke on top). cr_context_present (field 21) gates it.
    # NONE_NUDGE_POLLS=1 so the default-off doesn't mask the context-present gate.
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_NONE_NUDGE_POLLS=1
    export MERGE_GATES_STUB_COMMENT_COUNTER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/cr-nudge-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","isRequired":true},{"__typename":"StatusContext","context":"ci/standalone","state":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"skipped-job","conclusion":"SKIPPED","status":"COMPLETED","isRequired":true},{"__typename":"CheckRun","name":"neutral-job","conclusion":"NEUTRAL","status":"COMPLETED","isRequired":true},{"__typename":"CheckRun","name":"stale-job","conclusion":"STALE","status":"COMPLETED","isRequired":true},{"__typename":"CheckRun","name":"CodeRabbit","conclusion":null,"status":"IN_PROGRESS","isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+pending"* ]]
    [ ! -f "$MERGE_GATES_STUB_COMMENT_COUNTER" ]
    rm -f "$f" "$MERGE_GATES_STUB_COMMENT_COUNTER"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR=NONE nudge: gh pr comment failure leaves guard unset -> retries each poll" {
    # When `gh pr comment` exits non-zero, nudge_coderabbit must NOT mark the
    # head as posted (guard stays unset), so a later poll on the same head
    # re-attempts. With a failing stub + 2 polls, the counter file records one
    # attempt per poll (2), the poller surfaces the retry WARN, and the run
    # still completes cleanly (exit 1, NONE+pending block).
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_NONE_NUDGE_POLLS=1
    export MERGE_GATES_MAX_POLLS=2
    export MERGE_GATES_STUB_COMMENT_EXIT=1
    export MERGE_GATES_STUB_COMMENT_COUNTER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/cr-nudge-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"gh pr comment failed posting @coderabbitai review; will retry next poll"* ]]
    # Failed post → guard never set → one attempt logged per poll (no dedup).
    [ "$(wc -l < "$MERGE_GATES_STUB_COMMENT_COUNTER")" -eq 2 ]
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_MAX_POLLS MERGE_GATES_STUB_COMMENT_EXIT
}

@test "CR not installed + NONE -> no nudge (NONE is steady state)" {
    # cr_installed=false (default 404 probe) → NONE passes, no nudge — even with
    # the early-nudge opted in, the cr_installed gate (not the default-off) wins.
    export MERGE_GATES_NONE_NUDGE_POLLS=1
    export MERGE_GATES_STUB_COMMENT_COUNTER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/cr-nudge-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"CodeRabbit: NONE"* ]]
    [ ! -f "$MERGE_GATES_STUB_COMMENT_COUNTER" ]
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
}

@test "NONE_NUDGE_POLLS=3 + single poll -> streak 1 < 3 -> no nudge yet (Slice 2 grace)" {
    # Opt-in but with a 3-poll grace: one NONE poll only reaches streak 1, below
    # the threshold, so auto_review still gets its window before any nudge.
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_NONE_NUDGE_POLLS=3
    export MERGE_GATES_STUB_COMMENT_COUNTER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/cr-nudge-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+pending"* ]]
    [ ! -f "$MERGE_GATES_STUB_COMMENT_COUNTER" ]
    [[ "$output" == *"none_streak=1"* ]]
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_NONE_NUDGE_POLLS
}

@test "NONE_NUDGE_POLLS=3 + PRIOR_NONE_STREAK=2 on same head -> streak 3 -> one nudge (carry round-trip)" {
    # The none_streak carries across MAX_POLLS=1 watcher cycles via
    # MERGE_GATES_PRIOR_NONE_STREAK/HEAD (mirror of the STALE carry). Seed a prior
    # streak of 2 on the fixture head (abc123); the third poll crosses the
    # threshold and fires exactly one nudge.
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_NONE_NUDGE_POLLS=3
    export MERGE_GATES_PRIOR_NONE_HEAD="abc123"
    export MERGE_GATES_PRIOR_NONE_STREAK=2
    export MERGE_GATES_STUB_COMMENT_COUNTER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/cr-nudge-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [ "$(wc -l < "$MERGE_GATES_STUB_COMMENT_COUNTER")" -eq 1 ]
    grep -q "@coderabbitai review" "$MERGE_GATES_STUB_COMMENT_COUNTER"
    [[ "$output" == *"none_streak=3"* ]]
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_NONE_NUDGE_POLLS MERGE_GATES_PRIOR_NONE_HEAD MERGE_GATES_PRIOR_NONE_STREAK
}

@test "GATE_CARRY line carries none_head + none_streak (Slice 2 round-trip fields)" {
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_NONE_NUDGE_POLLS=3
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"GATE_CARRY "* ]]
    [[ "$output" == *"none_head=abc123"* ]]
    [[ "$output" == *"none_streak=1"* ]]
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_NONE_NUDGE_POLLS
}

# ---------- cross-poll nudge/STALE persistence (MERGE_GATES_PRIOR_* <-> GATE_CARRY) ----------
# The watcher runs the poller with MERGE_GATES_MAX_POLLS=1 once per cycle, so the
# in-process once-per-HEAD guard + STALE streak reset every invocation. These
# assert the env round-trip (GATE_CARRY out, MERGE_GATES_PRIOR_* in) keeps the
# nudge to once-per-HEAD across cycles and lets the STALE streak accumulate.

@test "nudge guard survives MAX_POLLS=1 cycles via GATE_CARRY round-trip -> exactly one post" {
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_NONE_NUDGE_POLLS=1
    export MERGE_GATES_STUB_COMMENT_COUNTER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/cr-nudge-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"

    # Cycle 1: no prior → nudges once, emits GATE_CARRY carrying the head.
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [ "$(wc -l < "$MERGE_GATES_STUB_COMMENT_COUNTER")" -eq 1 ]
    local carry head
    carry="$(printf '%s\n' "$output" | grep '^GATE_CARRY ')"
    [ -n "$carry" ]
    head="$(printf '%s' "$carry" | sed -E 's/.*nudge_head=([^ ]*).*/\1/')"
    [ -n "$head" ]

    # Cycle 2: seed the prior nudge head → guard matches → still exactly one post.
    export MERGE_GATES_PRIOR_NUDGE_HEAD="$head"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [ "$(wc -l < "$MERGE_GATES_STUB_COMMENT_COUNTER")" -eq 1 ]

    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_PRIOR_NUDGE_HEAD
}

@test "nudge re-arms when MERGE_GATES_PRIOR_NUDGE_HEAD is a stale (different) head" {
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_NONE_NUDGE_POLLS=1
    export MERGE_GATES_PRIOR_NUDGE_HEAD="staleHEAD000"
    export MERGE_GATES_STUB_COMMENT_COUNTER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/cr-nudge-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    # Prior head != fixture head (abc123) → guard misses → one fresh nudge.
    [ "$(wc -l < "$MERGE_GATES_STUB_COMMENT_COUNTER")" -eq 1 ]
    [[ "$output" == *"GATE_CARRY nudge_head=abc123"* ]]
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_PRIOR_NUDGE_HEAD
}

@test "STALE streak persists via MERGE_GATES_PRIOR_STALE_STREAK -> STALE nudge fires at threshold" {
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_STALE_REREVIEW_POLLS=3
    local stale_head
    stale_head="$(jq -r '.data.repository.pullRequest.headRefOid' "$FIXTURES_DIR/merge_gates_cr_stale_findings.json")"
    export MERGE_GATES_PRIOR_STALE_HEAD="$stale_head"
    export MERGE_GATES_PRIOR_STALE_STREAK=2
    export MERGE_GATES_STUB_COMMENT_COUNTER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/cr-nudge-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    set_fixture "$FIXTURES_DIR/merge_gates_cr_stale_findings.json"
    # Seeded streak 2 + this single poll = 3 = threshold → STALE nudge fires once.
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [ "$(wc -l < "$MERGE_GATES_STUB_COMMENT_COUNTER")" -eq 1 ]
    [[ "$output" == *"GATE_CARRY"*"stale_streak=3"* ]]
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_STALE_REREVIEW_POLLS \
          MERGE_GATES_PRIOR_STALE_HEAD MERGE_GATES_PRIOR_STALE_STREAK
}

@test "GATE_CARRY is emitted on block without disturbing the Poll status line" {
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_STUB_COMMENT_COUNTER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/cr-nudge-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"GATE_CARRY nudge_head="* ]]
    [[ "$output" == *"Poll 1/1"* ]]
    [[ "$output" == *"CodeRabbit:"* ]]
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    unset MERGE_GATES_CR_INSTALLED
}

# ---------- CR size-skip (CR posts "Review skipped — too many files", NOT a review) ----------
# A PR over CodeRabbit's file limit gets an auto-generated PR *conversation*
# comment (not a review object). reviewDecision stays NONE + cr_state computes to
# NONE, so the passive NONE grace-then-pass backstop would otherwise wave a
# completely-unreviewed PR through. The poller detects the comment's HTML marker
# (`skip review by coderabbit.ai`) and hard-blocks unless `cr-out-of-band` is set.

@test "CR size-skip + no label -> BLOCK (not mergeable + actionable message)" {
    # CR installed, NONE, CR posted the size-skip comment. Must block regardless
    # of the NONE grace counter (GRACE_POLLS=0 forces the grace fall-through that
    # the size-skip guard must override).
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_CR_GRACE_POLLS=0
    set_fixture "$FIXTURES_DIR/merge_gates_cr_size_skip.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+size-skip"* ]]
    [[ "$output" == *"BLOCK: CodeRabbit skipped review — too many files"* ]]
    [[ "$output" == *"cr-out-of-band"* ]]
    # The grace fall-through pass WARN must NOT have fired (skip guard short-circuits it).
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" != *"grace-expired"* ]]
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "CR size-skip via structural heading (## Review skipped + Too many files, no HTML marker) -> BLOCK" {
    # Robustness: even if CR drops the HTML comment marker, the structural
    # fallback (a "## Review skipped" heading together with "too many files")
    # still detects the skip. NOTE: the match is anchored to the heading, NOT a
    # loose contains() of the two phrases anywhere in the body — see the
    # prose-only regression below.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_size_skip.json" \
        "data.repository.pullRequest.comments.nodes.1.body" \
        '"> [!IMPORTANT]\n> ## Review skipped\n>\n> Too many files!\n>\n> This PR contains 300 files, which is 150 over the limit of 150.\n"')"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_CR_GRACE_POLLS=0
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+size-skip"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "CR clean summary that merely mentions 'Review skipped' + 'Too many files' as prose -> NOT size-skip" {
    # PR #980 regression: a CLEAN PR whose own diff/walkthrough discusses CR's
    # size-skip behaviour makes CR echo the phrases 'Review skipped' and 'Too
    # many files' into its summary walkthrough as PROSE — no HTML skip marker,
    # no '## Review skipped' heading. The old loose contains-AND-contains check
    # false-positived this as a size-skip and hard-blocked a clean PR. The
    # tightened detection (HTML marker OR structural heading) must NOT fire here;
    # with CI/user/reviewDecision all green this is a clean CR pass. The head
    # carries the CodeRabbit SUCCESS status a real summary run posts alongside
    # the comment — the pass path is the status arm, since a head with NO CR
    # status now blocks at grace expiry (cr-gate-greens-with-no-cr-status-on-head).
    local f1 f
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.comments.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"body":"<!-- This is an auto-generated comment: summarize by coderabbit.ai -->\nNo actionable comments were generated. 🎉\n\nAdds crReviewSkipped when StatusContext is SUCCESS with \"Review skipped\" in description (excluding the \"Too many files\" size-skip variant)."}]')"
    f="$(fixture_override "$f1" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","isRequired":true},{"__typename":"StatusContext","context":"CodeRabbit","state":"SUCCESS","description":"Review completed","isRequired":false}]')"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_CR_GRACE_POLLS=0
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" != *"size-skip"* ]]
    rm -f "$f1" "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "CR size-skip + cr-out-of-band + cr-disposition PR-BODY marker -> PASS with tailored WARN" {
    # PR-3: the disposition attestation may be supplied via a PR-BODY marker
    # (`cr-disposition:<reason>`) instead of a label — exercises the body path.
    local f1 f2
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_size_skip.json" \
        "data.repository.pullRequest.labels" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"name":"cr-out-of-band"}]}')"
    f2="$(fixture_override "$f1" \
        "data.repository.pullRequest.body" \
        '"This reorg cannot be split.\ncr-disposition: over-CR-file-limit-acked"')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f2"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"cr-out-of-band + cr-disposition — CR skipped review (too many files) overridden"* ]]
    rm -f "$f1" "$f2"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR size-skip -> @coderabbitai review auto-nudge is NOT posted (futile re-trigger suppressed)" {
    # The CR=NONE early-nudge (#554) must be suppressed for a size-skip — nudging
    # a PR that exceeds CR's file limit just makes CR skip again + spams the
    # thread. Counter file must have ZERO lines (the stub appends one line per
    # gh pr comment invocation).
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_STUB_COMMENT_COUNTER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/cr-nudge-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    set_fixture "$FIXTURES_DIR/merge_gates_cr_size_skip.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+size-skip"* ]]
    [ ! -f "$MERGE_GATES_STUB_COMMENT_COUNTER" ]
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    unset MERGE_GATES_CR_INSTALLED
}

@test "regression: genuine NONE (no skip comment) still auto-nudges + graces (size-skip does not steal the path)" {
    # No coderabbitai skip comment → cr_size_skipped=false → the early-nudge
    # fires exactly once and the gate blocks NONE+pending within grace, exactly
    # as #554 intended. Proves the size-skip guard is inert on genuine NONE.
    # NONE early-nudge is OFF by default since Slice 2 (#859); opt in with
    # NONE_NUDGE_POLLS=1 so this regression actually exercises the nudge path.
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_NONE_NUDGE_POLLS=1
    export MERGE_GATES_STUB_COMMENT_COUNTER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/cr-nudge-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+pending"* ]]
    [[ "$output" != *"size-skip"* ]]
    [ -f "$MERGE_GATES_STUB_COMMENT_COUNTER" ]
    [ "$(wc -l < "$MERGE_GATES_STUB_COMMENT_COUNTER")" -eq 1 ]
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    unset MERGE_GATES_CR_INSTALLED
}

@test "regression: real CR review on head wins over a stale size-skip comment (most-recent CR signal)" {
    # PR was reduced/split after CR's skip comment; CR then posted a real
    # COMMENTED review with 0 actionable on the current head. The on-head review
    # (cr_state=COMMENTED) must take precedence — the case never enters the NONE
    # branch, so the stale skip comment is ignored and the gate passes.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_size_skip.json" \
        "data.repository.pullRequest.reviews.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"state":"COMMENTED","submittedAt":"2026-05-29T12:00:00Z","commit":{"oid":"abc123"},"body":"**Actionable comments posted: 0**\n\nLGTM after the split."}]')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"COMMENTED (0 actionable)"* ]]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" != *"size-skip"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR size-skip but CR not installed -> NONE steady-state pass (skip guard gated on cr_installed)" {
    # Defensive: a coderabbitai skip comment with cr_installed=false (404 probe)
    # — the not-installed NONE steady-state pass still applies (no CR gate to
    # enforce). The size-skip block is gated on cr_installed=true for symmetry.
    set_fixture "$FIXTURES_DIR/merge_gates_cr_size_skip.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"CodeRabbit: NONE"* ]]
    [[ "$output" != *"size-skip"* ]]
}

# ---------- Required-context ground-truth cross-check (P1: required-absent → block) ----------
# docs/self-improvement/categories/tooling.md:328 — a branch-protection-required
# check that NEVER RAN on the head is absent from the rollup, so the isRequired-
# based ci_fail/ci_pend logic sees 0 required checks and scores a vacuous
# `CI: 0/0 pass` → GATES_PASSED, even though GitHub reports mergeStateStatus=BLOCKED
# (the #856 near-miss). The fix cross-checks branch_protection.required_contexts
# against the head rollup: a required name absent entirely blocks like a pending
# check. MERGE_GATES_REQUIRED_CONTEXTS injects the expected set per-test.

@test "required context ABSENT from head rollup -> block (NOT 0/0 GATES_PASSED) [P1]" {
    # The pass fixture's rollup has names build / ci/standalone (+ skipped/neutral/
    # stale). Declare a required context "Doc anchors + agent contract" that is NOT
    # in the rollup → it never ran on the head → must block. Pre-fix: the poller
    # ignored config entirely and passed (0 required by isRequired? no — fixture
    # marks build/ci required, but the missing config name had no node to count).
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"required-missing: Doc anchors + agent contract"* ]]
    [[ "$output" == *"1 req-missing"* ]]
}

@test "required context PRESENT + passing (SKIPPED) -> still passes (skipped-present != absent) [P1]" {
    # A docs-only PR where a required Windows-build check is SKIPPED (path-filtered)
    # must still pass: SKIPPED is a passing terminal state AND the context is
    # PRESENT in the rollup (not absent). The fixture's "skipped-job" (SKIPPED,
    # required) stands in for the path-filtered required check. Declaring it as a
    # required context must NOT block — only TRULY-ABSENT names block.
    export MERGE_GATES_REQUIRED_CONTEXTS="skipped-job"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"0 req-missing"* ]]
    [[ "$output" != *"required-missing"* ]]
}

@test "all required-config contexts present + passing -> passes (multi-name set) [P1]" {
    # Both declared required names exist in the rollup in passing states
    # (build=SUCCESS CheckRun, ci/standalone=SUCCESS StatusContext) → no absent →
    # pass. Proves the cross-check is satisfied by present+passing contexts.
    export MERGE_GATES_REQUIRED_CONTEXTS="build,ci/standalone"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"0 req-missing"* ]]
}

@test "required-config name present-but-FAILING is caught by ci_fail, not double-counted as absent [P1]" {
    # ci_fail fixture: required CheckRun "build" is FAILURE (present, failing).
    # Declaring "build" as a required context must NOT inflate req-missing — the
    # context IS present, just failing, so ci_fail owns the block. req-missing=0.
    export MERGE_GATES_REQUIRED_CONTEXTS="build"
    set_fixture "$FIXTURES_DIR/merge_gates_ci_fail.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 fail"* ]]
    [[ "$output" == *"0 req-missing"* ]]
    [[ "$output" != *"required-missing"* ]]
}

@test "config name with UTF-8 em-dash present in rollup -> no false absent (UTF-8-safe match) [P1]" {
    # The real config name "Windows + MSVC (Smatchet light — AI/Whisper/MCP off)"
    # carries a UTF-8 em-dash. Add a matching SUCCESS context to the rollup and
    # declare it required — the em-dash must round-trip through the JSON-array
    # splice + jq match so it is NOT flagged absent. (Guards the cp1252 mojibake
    # trap the task called out.)
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"Windows + MSVC (Smatchet light — AI/Whisper/MCP off)","conclusion":"SUCCESS","status":"COMPLETED","isRequired":true}]')"
    export MERGE_GATES_REQUIRED_CONTEXTS="Windows + MSVC (Smatchet light — AI/Whisper/MCP off)"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"0 req-missing"* ]]
    rm -f "$f"
}

@test "MERGE_GATES_REQUIRED_CONTEXTS empty -> detector inert (legacy fixtures unaffected) [P1]" {
    # The setup() default ("") keeps the detector inert so the 98 legacy
    # synthetic-name fixtures don't newly block. Explicit re-assertion.
    export MERGE_GATES_REQUIRED_CONTEXTS=""
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"0 req-missing"* ]]
}

@test "required-context read falls back to project.config.json when override unset [P1]" {
    # Unset the override so the poller reads branch_protection.required_contexts
    # from a config file (MERGE_GATES_CONFIG_FILE points at a crafted minimal
    # config). Declare a required name NOT in the pass fixture's rollup → block.
    # Proves the file-read path (the production default) works UTF-8-safe via jq.
    local cfg
    cfg="$(mktemp)"
    cat > "$cfg" <<'CFG'
{
  "branch_protection": {
    "required_contexts": ["Doc anchors + agent contract", "Windows + MSVC (Smatchet light — AI/Whisper/MCP off)"]
  }
}
CFG
    unset MERGE_GATES_REQUIRED_CONTEXTS
    export MERGE_GATES_CONFIG_FILE="$cfg"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"required-missing: Doc anchors + agent contract"* ]]
    [[ "$output" == *"Windows + MSVC (Smatchet light — AI/Whisper/MCP off)"* ]]
    rm -f "$cfg"
}

@test "both config sites resolve to PC_CONFIG_FILE, outside the SCRIPT_DIR climb [P1]" {
    # Row 5g of the agent-surface-extraction plan. Asserting that the resolved
    # config equals "$PROJECT_ROOT/project.config.json" would be CIRCULAR
    # pre-flip: the unfixed `$SCRIPT_DIR/../../../project.config.json` climb
    # already lands exactly there, so such an assertion passes on the broken
    # script and proves nothing.
    #
    # So point PC_CONFIG_FILE at a fixture in a temp dir that no climb from
    # agents/scripts/core/ can reach. The fixed script resolves both sites to it;
    # the unfixed one keeps climbing to the repo-root config and reads neither of
    # the values below.
    local dir cfg
    dir="$(mktemp -d)"
    cfg="$dir/project.config.json"
    cat > "$cfg" <<'CFG'
{
  "branch_protection": {
    "branch": "fixture-base-branch",
    "required_contexts": ["Fixture-Only Required Context"]
  }
}
CFG
    # Re-source with the production default in play: PC_CONFIG_FILE is consumed
    # by project-config.sh at source time, and MERGE_GATES_CONFIG_FILE must be
    # unset so the default path — the one row 5g fixes — is what is exercised.
    unset MERGE_GATES_REQUIRED_CONTEXTS MERGE_GATES_CONFIG_FILE
    export PC_CONFIG_FILE="$cfg"
    # shellcheck source=../../agents/scripts/core/merge-gates.sh
    source "$SCRIPTS_DIR/merge-gates.sh"

    [ "$MERGE_GATES_CONFIG_FILE" = "$cfg" ]

    # Site 1 (~line 519), the required-context read: the fixture names a context
    # absent from the all-green pass fixture, so a correct read BLOCKS. Reading
    # the repo-root config instead would pass.
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"required-missing: Fixture-Only Required Context"* ]]

    unset PC_CONFIG_FILE
    rm -rf "$dir"
}

@test "a missing config keeps the required-absent detector's inert WARN reachable [P1]" {
    # The detector's degraded path must stay observable after the rewire: with
    # the config pointed at a file that does not exist, the read WARNs and goes
    # inert rather than erroring or silently blocking. This is the branch that a
    # post-flip mis-resolution would NEVER reach — the layer's own config exists,
    # so the wrong file is found and no warning is ever printed. Keeping the WARN
    # exercised is what makes that silence detectable.
    unset MERGE_GATES_REQUIRED_CONTEXTS
    export MERGE_GATES_CONFIG_FILE="/nonexistent/$$/project.config.json"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [[ "$output" == *"required-context config not found"* ]]
    [[ "$output" == *"required-absent detector inert this run"* ]]
}

# ---------- mergeStateStatus guard (P1 secondary: refuse GATES_PASSED on BLOCKED/BEHIND) ----------

@test "mergeStateStatus=BLOCKED -> block even when all gates green [P1]" {
    # All gates green (pass fixture) but GitHub reports BLOCKED → must NOT pass.
    # This is the direct backstop for the absent-required false-pass when the
    # config cross-check is inert (the setup() default leaves it inert here).
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.mergeStateStatus" '"BLOCKED"')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"mergeStateStatus=BLOCKED"* ]]
    rm -f "$f"
}

@test "mergeStateStatus=BLOCKED + MERGE_GATES_IGNORE_MERGESTATE=true -> passes (admin-merge escape) [P1]" {
    # The documented admin-merge escape for a positively-confirmed STALE-BLOCKED
    # PR that is actually all-green (AGENTS.md § Merge gates). Override flips the
    # mergeStateStatus guard off so the all-green gates pass.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.mergeStateStatus" '"BLOCKED"')"
    export MERGE_GATES_IGNORE_MERGESTATE=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f"
    unset MERGE_GATES_IGNORE_MERGESTATE
}

@test "mergeStateStatus=BEHIND -> block (strict branch protection, head behind base) [P1]" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.mergeStateStatus" '"BEHIND"')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"mergeStateStatus=BEHIND"* ]]
    rm -f "$f"
}

@test "mergeStateStatus=UNSTABLE -> STILL passes when all required green (we merge on UNSTABLE) [P1 regression]" {
    # CRITICAL regression guard: UNSTABLE (non-required checks pending/failing) is
    # NOT in {BLOCKED,BEHIND} and must NOT be caught. #874/#876 merged on UNSTABLE.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.mergeStateStatus" '"UNSTABLE"')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f"
}

@test "mergeStateStatus=CLEAN -> passes (the normal all-green case) [P1 regression]" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.mergeStateStatus" '"CLEAN"')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f"
}

@test "mergeStateStatus=BLOCKED caused solely by required-absent -> both signals block, named [P1]" {
    # Combined real-world #856 shape: a required context absent from the head AND
    # GitHub reports BLOCKED. Both detectors fire; the poller names the missing
    # required context and refuses to pass.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.mergeStateStatus" '"BLOCKED"')"
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"required-missing: Doc anchors + agent contract"* ]]
    rm -f "$f"
}

# ---------- required-missing cause attribution (process P1: DIRTY vs "never ran") ----------
# A CONFLICTED head produces the same all-contexts-absent shape as a CI miss —
# GitHub declines to build a DIRTY head at all — so the generic "never ran" hint
# sent one session through a full 90-poll timeout before the real cause (a
# conflict in docs/plans/INDEX.md) was found by hand. mergeStateStatus is already
# in the poller's GraphQL response, so the actionable cause is available on poll 1.

@test "required-missing on a DIRTY head names the CONFLICT, not the generic never-ran hint [P1]" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.mergeStateStatus" '"DIRTY"')"
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"required-missing: Doc anchors + agent contract"* ]]
    [[ "$output" == *"CONFLICTED"* ]]
    [[ "$output" == *"mergeStateStatus=DIRTY"* ]]
    # The misleading hint must NOT appear for this cause.
    [[ "$output" != *"GITHUB_TOKEN bot push"* ]]
    rm -f "$f"
}

@test "required-missing on a NON-dirty head keeps the never-ran hint + lag caveat [P1]" {
    # Negative canary for the branch above: BLOCKED (not DIRTY) is the ordinary
    # absent-required shape and must keep the original diagnosis, now carrying the
    # creation-lag caveat so an early-poll absence is not read as permanent.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.mergeStateStatus" '"BLOCKED"')"
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"required-missing: Doc anchors + agent contract"* ]]
    [[ "$output" == *"GITHUB_TOKEN bot push"* ]]
    [[ "$output" == *"LAGS"* ]]
    [[ "$output" != *"CONFLICTED"* ]]
    rm -f "$f"
}

@test "a DIRTY head with NO absent required context blocks on mergeStateStatus, no conflict hint [P1]" {
    # Two assertions in one shape. (a) The required-missing attribution rides on the
    # required-missing block, so it stays silent when nothing is absent — no spurious
    # required-missing/CONFLICTED line. (b) The head is STILL blocked, by the
    # mergeStateStatus guard: DIRTY joined BLOCKED|BEHIND (CR #1996) because a
    # conflicted head is unmergeable by construction, so an all-green DIRTY head
    # reaching GATES_PASSED was a false pass that only surfaced as a failed REST
    # merge later.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.mergeStateStatus" '"DIRTY"')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [ "$(grep -cx 'GATES_PASSED' <<<"$output")" -eq 0 ]
    [[ "$output" == *"mergeStateStatus=DIRTY"* ]]
    [[ "$output" != *"required-missing"* ]]
    [[ "$output" != *"CONFLICTED"* ]]
    rm -f "$f"
}

@test "mergeStateStatus=DIRTY + MERGE_GATES_IGNORE_MERGESTATE=true -> escape still works [P1]" {
    # The documented escape must still cover the newly-blocked DIRTY state, so a
    # positively-confirmed stale-DIRTY PR is not wedged with no way out.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.mergeStateStatus" '"DIRTY"')"
    export MERGE_GATES_IGNORE_MERGESTATE=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    unset MERGE_GATES_IGNORE_MERGESTATE
    rm -f "$f"
}

# ---------- Silent-BLOCKED cause naming (tooling P2: bot threads vs required_conversation_resolution) ----------
# The user-comment gate excludes bot threads, but branch protection's
# required_conversation_resolution counts EVERY unresolved thread — so the
# poller could read all-clear while GitHub held the merge on ten open CR
# threads (#1937, ~90 min burned + a manual GraphQL sweep). When BLOCKED is
# the only blocker and unfiltered threads are open, the poller now names them.
# MERGE_GATES_CONV_RES_REQUIRED is the test seam for the branch-protection read
# (mirrors pr-blocked-why.sh's PR_BLOCKED_WHY_CONV_RES_REQUIRED).

# blocked_with_bot_threads <n> — pass fixture, mergeStateStatus=BLOCKED, plus
# <n> unresolved non-outdated threads authored by a non-CR non-cursor bot (CR /
# cursor authorship would trip the cr_open / bb_open gates and mask the path
# under test). Echoes the fixture path.
blocked_with_bot_threads() {
    local n="$1" nodes="[]" i
    for ((i=0; i<n; i++)); do
        nodes=$(jq -c '. + [{"isResolved": false, "isOutdated": false,
            "comments": {"pageInfo": {"hasNextPage": false},
                         "nodes": [{"author": {"login": "github-actions[bot]", "__typename": "Bot"}}]}}]' <<<"$nodes")
    done
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.mergeStateStatus" '"BLOCKED"')"
    local f2
    f2="$(fixture_override "$f" "data.repository.pullRequest.reviewThreads.nodes" "$nodes")"
    rm -f "$f"
    echo "$f2"
}

@test "silent-BLOCKED: bot threads + conv-res required -> actionable cause named [P2]" {
    local f; f="$(blocked_with_bot_threads 2)"
    export MERGE_GATES_CONV_RES_REQUIRED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"2 unresolved review thread(s) (0 user, 2 bot)"* ]]
    [[ "$output" == *"waives the poller's CR gate only, never branch protection"* ]]
    unset MERGE_GATES_CONV_RES_REQUIRED
    rm -f "$f"
}

@test "silent-BLOCKED: conv-res disabled -> no thread-cause line (generic BLOCK only) [P2]" {
    local f; f="$(blocked_with_bot_threads 2)"
    export MERGE_GATES_CONV_RES_REQUIRED=false
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"mergeStateStatus=BLOCKED"* ]]
    [[ "$output" != *"unresolved review thread(s)"* ]]
    unset MERGE_GATES_CONV_RES_REQUIRED
    rm -f "$f"
}

@test "silent-BLOCKED: protection probe unknown -> hedged 'may require' still names the threads [P2]" {
    local f; f="$(blocked_with_bot_threads 1)"
    export MERGE_GATES_CONV_RES_REQUIRED=unknown
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 unresolved review thread(s) (0 user, 1 bot)"* ]]
    [[ "$output" == *"may require (protection probe failed)"* ]]
    unset MERGE_GATES_CONV_RES_REQUIRED
    rm -f "$f"
}

@test "silent-BLOCKED: zero open threads -> no thread-cause line (negative canary) [P2]" {
    # The pass fixture's only unresolved thread is OUTDATED, so the unfiltered
    # count is 0 — BLOCKED alone must not fabricate a thread cause.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.mergeStateStatus" '"BLOCKED"')"
    export MERGE_GATES_CONV_RES_REQUIRED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"mergeStateStatus=BLOCKED"* ]]
    [[ "$output" != *"unresolved review thread(s)"* ]]
    unset MERGE_GATES_CONV_RES_REQUIRED
    rm -f "$f"
}

@test "silent-BLOCKED: another gate red -> no thread-cause line (not the ONLY blocker) [P2]" {
    # A real user comment blocks the user gate; the thread-cause naming must
    # stay silent so it never distracts from an actual red gate.
    local f; f="$(blocked_with_bot_threads 2)"
    local f2
    f2="$(fixture_override "$f" "data.repository.pullRequest.comments.nodes" \
        '[{"author": {"login": "somehuman", "__typename": "User"}}]')"
    export MERGE_GATES_CONV_RES_REQUIRED=true
    set_fixture "$f2"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"all other gates green"* ]]
    unset MERGE_GATES_CONV_RES_REQUIRED
    rm -f "$f" "$f2"
}

# suite <id> <status> <conclusion|""> <check runs> <age seconds> [app] — one REST check suite.
suite() {
    jq -nc --argjson id "$1" --arg s "$2" --arg c "$3" --argjson n "$4" --argjson age "$5" --arg app "${6:-github-actions}" \
        '{id: $id, status: $s, conclusion: (if $c == "" then null else $c end), latest_check_runs_count: $n,
          created_at: ((now - $age) | todateiso8601), app: {slug: $app}}'
}

# blocked_all_green — a fixture whose only blocker is mergeStateStatus=BLOCKED.
blocked_all_green() {
    fixture_override "$FIXTURES_DIR/merge_gates_pass.json" "data.repository.pullRequest.mergeStateStatus" '"BLOCKED"'
}

@test "phantom BLOCKED: a cancelled suite behind a green check names its run and the rerun (#2483)" {
    local f; f="$(blocked_all_green)"; set_fixture "$f"
    export MERGE_GATES_STUB_HEAD_SUITES="[$(suite 122829554677 completed cancelled 3 90000),$(suite 122829554299 completed cancelled 1 90000),$(suite 5 completed success 4 90000)]"
    export MERGE_GATES_STUB_HEAD_RUNS="$(printf '45394384422\tcompleted\tcancelled\tPerf PR-fast\t122829554677\n45394384325\tcompleted\tcancelled\tAll checks green\t122829554299\n9\tcompleted\tsuccess\tMSVC\t5')"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"gh run rerun 45394384422   # Perf PR-fast (suite 122829554677, cancelled)"* ]]
    [[ "$output" == *"gh run rerun 45394384325   # All checks green (suite 122829554299, cancelled)"* ]]
    [[ "$output" != *"gh run rerun 9 "* ]]
    [[ "$output" != *"update-branch"* ]]
    rm -f "$f"
}

@test "phantom BLOCKED: a run cancelled before any job started is named as such (#2402)" {
    local f; f="$(blocked_all_green)"; set_fixture "$f"
    export MERGE_GATES_STUB_HEAD_SUITES="[$(suite 77 completed cancelled 0 90000)]"
    export MERGE_GATES_STUB_HEAD_RUNS="$(printf '42677019167\tcompleted\tcancelled\tPerf PR-fast\t77')"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"gh run rerun 42677019167   # Perf PR-fast (suite 77, cancelled before any job started)"* ]]
    rm -f "$f"
}

@test "phantom BLOCKED: an unmapped cancelled suite still prints, with the run lookup" {
    local f; f="$(blocked_all_green)"; set_fixture "$f"
    export MERGE_GATES_STUB_HEAD_SUITES="[$(suite 77 completed cancelled 0 90000)]"
    export MERGE_GATES_STUB_HEAD_RUNS=fail
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *'suite 77 (cancelled before any job started): find its run with gh api "repos/org/repo/actions/runs?check_suite_id=77"'* ]]
    rm -f "$f"
}

@test "phantom BLOCKED: a suite queued with no run for minutes needs a new head (#2408)" {
    local f; f="$(blocked_all_green)"; set_fixture "$f"
    # Young, started and other apps' suites are not stuck.
    export MERGE_GATES_STUB_HEAD_SUITES="[$(suite 81 queued "" 0 900),$(suite 82 queued "" 0 30),$(suite 83 queued "" 2 900),$(suite 84 queued "" 0 900 cursor),$(suite 85 queued "" 0 901)]"
    run poll_merge_gates org repo 7
    [ "$status" -eq 1 ]
    [[ "$output" == *": 81, 85. GitHub can neither"* ]]
    [[ "$output" == *"gh pr update-branch 7"* ]]
    [[ "$output" != *"gh run rerun"* ]]
    rm -f "$f"
}

@test "phantom BLOCKED: no cancelled or stuck suite -> no phantom line" {
    local f; f="$(blocked_all_green)"; set_fixture "$f"
    export MERGE_GATES_STUB_HEAD_SUITES="[$(suite 5 completed success 4 90000)]"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"mergeStateStatus=BLOCKED"* ]]
    [[ "$output" != *"check suite"* ]]
    rm -f "$f"
}

@test "phantom BLOCKED: a failed suite listing says so" {
    local f; f="$(blocked_all_green)"; set_fixture "$f"
    export MERGE_GATES_STUB_HEAD_SUITES=fail
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"WARN: could not list the head's check suites"* ]]
    rm -f "$f"
}

@test "phantom BLOCKED: the MERGE_GATES_IGNORE_MERGESTATE pass still names the suite" {
    local f; f="$(blocked_all_green)"; set_fixture "$f"
    export MERGE_GATES_IGNORE_MERGESTATE=true
    export MERGE_GATES_STUB_HEAD_SUITES="[$(suite 77 completed cancelled 0 90000)]"
    export MERGE_GATES_STUB_HEAD_RUNS="$(printf '42677019167\tcompleted\tcancelled\tPerf PR-fast\t77')"
    run poll_merge_gates org repo 1
    unset MERGE_GATES_IGNORE_MERGESTATE
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"gh run rerun 42677019167"* ]]
    rm -f "$f"
}

@test "silent-BLOCKED: live probe (no test seam) reads the PR's ACTUAL base branch protection [P2]" {
    # Every other silent-BLOCKED test drives the MERGE_GATES_CONV_RES_REQUIRED
    # seam, so the real read path — pulls/<n> .base.ref, then THAT branch's
    # protection — was unexercised. This is the code that fixes judging a PR
    # by the config-named branch's setting; assert the probe queries the base
    # the pulls read returned, not "develop".
    local f; f="$(blocked_with_bot_threads 2)"
    set_fixture "$f"
    export MERGE_GATES_STUB_BASE_REF="release-1.2"
    export MERGE_GATES_STUB_PROTECTION="true"
    export MERGE_GATES_STUB_PROTECTION_PATH_FILE="$BATS_TEST_TMPDIR/protection-path"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"2 unresolved review thread(s) (0 user, 2 bot)"* ]]
    [[ "$output" == *"requires conversation resolution"* ]]
    grep -q "branches/release-1.2/protection" "$MERGE_GATES_STUB_PROTECTION_PATH_FILE"
    unset MERGE_GATES_STUB_BASE_REF MERGE_GATES_STUB_PROTECTION MERGE_GATES_STUB_PROTECTION_PATH_FILE
    rm -f "$f"
}

@test "silent-BLOCKED: user-thread parse miss (-1) withholds the user/bot split, keeps the total [P2]" {
    # A field-32 miss surfaces as thr_user_cnt=-1; defaulting it to 0 would
    # claim every thread is bot-authored — an invented count. The cause line
    # must keep the total and drop the breakdown.
    local f; f="$(blocked_with_bot_threads 2)"
    export MERGE_GATES_CONV_RES_REQUIRED=true
    export MERGE_GATES_TEST_THR_USER_CNT="-1"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"2 unresolved review thread(s) and branch protection requires"* ]]
    [[ "$output" != *"user,"* ]]
    unset MERGE_GATES_CONV_RES_REQUIRED MERGE_GATES_TEST_THR_USER_CNT
    rm -f "$f"
}

@test "silent-BLOCKED: a USER-authored open thread blocks the user gate, so naming stays silent [P2]" {
    # A user thread is never the SILENT cause — it reds the user-comment gate
    # (field 15 counts user-authored threads), which already names itself. The
    # thread-cause line is reserved for the invisible case: bot-only threads.
    local f nodes
    nodes='[{"isResolved": false, "isOutdated": false, "comments": {"pageInfo": {"hasNextPage": false}, "nodes": [{"author": {"login": "somehuman", "__typename": "User"}}]}}]'
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.mergeStateStatus" '"BLOCKED"')"
    local f2
    f2="$(fixture_override "$f" "data.repository.pullRequest.reviewThreads.nodes" "$nodes")"
    set_fixture "$f2"
    export MERGE_GATES_CONV_RES_REQUIRED=true
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"all other gates green"* ]]
    unset MERGE_GATES_CONV_RES_REQUIRED
    rm -f "$f" "$f2"
}

# ---------- Actions-outage escalation (process P1 fix (3): CI unavailable gets a defined move) ----------
# The #1941 shape: Actions jammed repo-wide (75 runs stuck queued, zero runs
# created after 19:16Z, close/reopen produced nothing), so the head could never
# go green and the operator's options collapsed to "wait forever" or "--admin
# override". The poller now supplies the third option: after OUTAGE_POLLS
# consecutive unexplained required-absent polls it probes runs CREATED repo-wide
# since polling began; zero created → return 7 with the outage diagnosis instead
# of timing out at MAX_POLLS with a per-check message. The probe (not the
# threshold) separates outage from the ~27 min creation lag: backlogged-but-
# alive Actions still creates runs, so the count stays >0 and polling continues.

@test "outage: required-absent + zero runs created repo-wide -> return 7 + ESCALATE diagnosis [P1]" {
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_OUTAGE_POLLS=1
    export MERGE_GATES_STUB_RUNS_CREATED=0
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 7 ]
    [[ "$output" == *"ESCALATE: ACTIONS UNAVAILABLE"* ]]
    [[ "$output" == *"zero workflow runs created repo-wide"* ]]
    [[ "$output" == *"Do NOT --admin merge"* ]]
    [[ "$output" != *"GATES_PASSED"* ]]
}

@test "outage: Actions alive (runs being created) -> normal required-missing block, no escalation [P1]" {
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_OUTAGE_POLLS=1
    export MERGE_GATES_STUB_RUNS_CREATED=5
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"required-missing"* ]]
    [[ "$output" != *"ESCALATE"* ]]
}

@test "outage: probe failure -> keep polling with a WARN, never escalate on unverified evidence [P1]" {
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_OUTAGE_POLLS=1
    export MERGE_GATES_STUB_RUNS_CREATED=fail
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"outage probe failed"* ]]
    [[ "$output" != *"ESCALATE"* ]]
}

@test "outage: threshold not reached -> no probe verdict, normal block [P1]" {
    # Default OUTAGE_POLLS (15) with a single poll: the streak never reaches the
    # threshold, so even a zero-count stub cannot escalate.
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_STUB_RUNS_CREATED=0
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"ESCALATE"* ]]
}

@test "outage: streak accumulates across polls and escalates at the threshold [P1]" {
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_MAX_POLLS=3
    export MERGE_GATES_OUTAGE_POLLS=3
    export MERGE_GATES_STUB_RUNS_CREATED=0
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 7 ]
    [[ "$output" == *"3 consecutive polls"* ]]
}

@test "outage: a DIRTY head never escalates - the conflict fully explains the absence [P1]" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.mergeStateStatus" '"DIRTY"')"
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_OUTAGE_POLLS=1
    export MERGE_GATES_STUB_RUNS_CREATED=0
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"CONFLICTED"* ]]
    [[ "$output" != *"ESCALATE"* ]]
    rm -f "$f"
}

# A job behind `needs:` creates its check run only once the parent job ends, so
# its required context is absent while the parent runs. In a quiet repo nothing
# else creates a run meanwhile, and the repo-wide probe reads zero on a healthy
# head (three Mesa/sanitizer jobs waiting on a 45-minute Windows build). A run
# still queued or in progress on the head can create the absent contexts.

@test "outage: zero runs created but a run on the head is in progress -> no escalation (needs: parent still building) [P1]" {
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_MAX_POLLS=3
    export MERGE_GATES_OUTAGE_POLLS=1
    export MERGE_GATES_STUB_RUNS_CREATED=0
    export MERGE_GATES_STUB_HEAD_RUNS="$(printf '555\tin_progress\t\tBuild and Test')"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"required-missing"* ]]
    [[ "$output" == *"not escalating"* ]]
    [[ "$output" != *"ESCALATE"* ]]
    [[ "$output" != *"GATES_PASSED"* ]]
}

@test "outage: parent check pending in the rollup, dependent context absent -> no escalation [P1]" {
    # The incident's own rollup: with a check pending the cancelled-pending
    # probe never runs, so the outage branch must read the head's runs itself.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes.6" \
        '{"__typename":"CheckRun","name":"Windows + MSVC","conclusion":null,"status":"IN_PROGRESS","isRequired":true}')"
    export MERGE_GATES_REQUIRED_CONTEXTS="Sanitizer (ASAN via MSVC)"
    export MERGE_GATES_OUTAGE_POLLS=1
    export MERGE_GATES_STUB_RUNS_CREATED=0
    export MERGE_GATES_STUB_HEAD_RUNS="$(printf '888\tin_progress\t\tBuild and Test')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"required-missing: Sanitizer (ASAN via MSVC)"* ]]
    [[ "$output" == *"not escalating"* ]]
    [[ "$output" != *"ESCALATE"* ]]
    rm -f "$f"
}

@test "outage: zero runs created but a run on the head is queued -> no escalation, streak re-anchored [P1]" {
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_MAX_POLLS=1
    export MERGE_GATES_OUTAGE_POLLS=1
    export MERGE_GATES_STUB_RUNS_CREATED=0
    export MERGE_GATES_STUB_HEAD_RUNS="$(printf '666\tqueued\t\tBuild and Test')"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"ESCALATE"* ]]
    [[ "$output" == *"outage_streak=0"* ]]
    [[ "$output" != *"outage_since=2"* ]]
}

@test "outage: zero runs created and every run on the head is finished -> still escalates [P1]" {
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_OUTAGE_POLLS=1
    export MERGE_GATES_STUB_RUNS_CREATED=0
    export MERGE_GATES_STUB_HEAD_RUNS="$(printf '777\tcompleted\tsuccess\tBuild and Test')"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 7 ]
    [[ "$output" == *"ESCALATE: ACTIONS UNAVAILABLE"* ]]
    [[ "$output" == *"no workflow run on the head is queued or in progress"* ]]
}

@test "outage: head-runs probe failure -> keep polling with a WARN, never escalate [P1]" {
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_MAX_POLLS=1
    export MERGE_GATES_OUTAGE_POLLS=1
    export MERGE_GATES_STUB_RUNS_CREATED=0
    export MERGE_GATES_STUB_HEAD_RUNS=fail
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"head-runs probe unverified"* ]]
    [[ "$output" != *"ESCALATE"* ]]
    [[ "$output" == *"outage_streak=1"* ]]
}

@test "outage: a full page of finished head runs may hide an active one -> no escalation [P1]" {
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_OUTAGE_POLLS=1
    export MERGE_GATES_STUB_RUNS_CREATED=0
    local rows i
    rows="$(printf '1\tcompleted\tsuccess\tOther workflow')"
    for i in $(seq 2 100); do
        rows="$rows$(printf '\n%s\tcompleted\tsuccess\tOther workflow' "$i")"
    done
    export MERGE_GATES_STUB_HEAD_RUNS="$rows"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"head-runs probe unverified"* ]]
    [[ "$output" != *"ESCALATE"* ]]
}

# ── cancelled-while-pending: required-missing disambiguation ────────────────
# A run GitHub cancels while still PENDING (one-pending-per-concurrency-group
# collapse) creates NO check-run, so the required context is absent forever and
# nothing re-triggers it — #1937 burned all 90 polls on that head. Once every
# other check is terminal-green, a cancelled run on the head with zero
# queued/in-progress runs is positive "never, not late" evidence: the poller
# names the run id + `gh run rerun <id>` and exits 8 instead of polling out.
# (required-check-cancelled-while-pending-wedges-poller, tooling P2.)

@test "cancelled-pending: absent required + terminal-green CI + name-matched cancelled run, none active -> return 8 + rerun advice [P2]" {
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_STUB_HEAD_RUNS="$(printf '31795783743\tcompleted\tcancelled\tDoc anchors + agent contract')"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 8 ]
    [[ "$output" == *"required-missing-cancelled"* ]]
    [[ "$output" == *"gh run rerun 31795783743"* ]]
    [[ "$output" != *"GATES_PASSED"* ]]
}

@test "cancelled-pending: an unrelated cancelled run (workflow name does not match the absent context) WARNs and keeps polling [P2]" {
    # A superseded comment-trigger burst leaves cancelled runs of OTHER
    # workflows while the required context is merely creation-lagged: rerun
    # advice on those cannot create the missing context, so no early exit —
    # but the candidates are surfaced for the name-mismatch wedge case.
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_STUB_HEAD_RUNS="$(printf '111\tcompleted\tcancelled\tCR finding gate')"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"required-missing-cancelled"* ]]
    [[ "$output" == *"none name-match"* ]]
    [[ "$output" == *"gh run rerun 111"* ]]
}

@test "cancelled-pending: substring workflow name (MSVC vs 'Windows + MSVC') does NOT take the exit - exact membership only [P2]" {
    # index()-style matching would let a cancelled run named "MSVC" match the
    # absent context "Windows + MSVC" and stop polling with rerun advice for
    # the wrong workflow (CodeRabbit round on this slice).
    export MERGE_GATES_REQUIRED_CONTEXTS="Windows + MSVC"
    export MERGE_GATES_STUB_HEAD_RUNS="$(printf '444\tcompleted\tcancelled\tMSVC')"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"required-missing-cancelled"* ]]
    [[ "$output" == *"none name-match"* ]]
}

@test "cancelled-pending: a FULL first page (100 rows) is unverifiable evidence - keep polling [P2]" {
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    local rows i
    rows="$(printf '1\tcompleted\tcancelled\tDoc anchors + agent contract')"
    for i in $(seq 2 100); do
        rows="$rows$(printf '\n%s\tcompleted\tsuccess\tOther workflow' "$i")"
    done
    export MERGE_GATES_STUB_HEAD_RUNS="$rows"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"required-missing-cancelled"* ]]
}

@test "cancelled-pending: a queued run on the head suppresses the early exit (something may still arrive) [P2]" {
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_STUB_HEAD_RUNS="$(printf '111\tcompleted\tcancelled\tDoc anchors + agent contract\n222\tqueued\t\tDoc anchors + agent contract')"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"required-missing-cancelled"* ]]
}

@test "cancelled-pending: no runs on the head (pure creation-lag shape) keeps polling [P2]" {
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"required-missing-cancelled"* ]]
}

@test "cancelled-pending: a probe failure keeps polling (early exit never taken on unverified evidence) [P2]" {
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_STUB_HEAD_RUNS=fail
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"required-missing-cancelled"* ]]
}

@test "cancelled-pending: completed-success runs alone (no cancelled) keep polling [P2]" {
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_STUB_HEAD_RUNS="$(printf '333\tcompleted\tsuccess\tSome other workflow')"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"required-missing-cancelled"* ]]
}

@test "cancelled-pending: outage tests' shape (no head-runs stub) still reaches the outage escalation [P2]" {
    # Regression guard on ORDERING: the cancelled probe runs before the outage
    # streak; with no cancelled evidence it must fall through so exit 7 still
    # fires exactly as before this probe existed.
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_OUTAGE_POLLS=1
    export MERGE_GATES_STUB_RUNS_CREATED=0
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 7 ]
    [[ "$output" == *"ESCALATE: ACTIONS UNAVAILABLE"* ]]
}

@test "outage: MERGE_GATES_OUTAGE_POLLS=0 is REJECTED (return 3) - no silent disable of the no-skip exit [P1]" {
    # 0 used to disable the escalation entirely; that let an env var
    # downgrade the Actions-unavailable state to rc 1/2, where the halt
    # prompt offers "Skip gates and merge anyway" — defeating exit 7's
    # no-skip design. Same fail-closed posture as MERGE_GATES_FRESHNESS:
    # a weakening value never passes.
    export MERGE_GATES_OUTAGE_POLLS=0
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 3 ]
    [[ "$output" == *"MERGE_GATES_OUTAGE_POLLS must be a positive integer"* ]]
}

@test "outage: non-integer MERGE_GATES_OUTAGE_POLLS is rejected (return 3) [P1]" {
    export MERGE_GATES_OUTAGE_POLLS=soon
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 3 ]
    [[ "$output" == *"MERGE_GATES_OUTAGE_POLLS must be a positive integer"* ]]
}

@test "outage: GATE_CARRY emits the outage streak + window anchor for the watcher [P1]" {
    # The watcher runs MERGE_GATES_MAX_POLLS=1 — without these fields on
    # GATE_CARRY the streak restarts every cycle and exit 7 can never fire.
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_MAX_POLLS=1
    export MERGE_GATES_OUTAGE_POLLS=15
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"outage_head=abc123"* ]]
    [[ "$output" == *"outage_streak=1"* ]]
    [[ "$output" == *"outage_since=2"* ]]   # ISO year prefix — anchor was stamped
}

@test "outage: a PRIOR_-seeded streak reaches the threshold in a single-poll cycle [P1]" {
    # Watcher model: cycle N-1 carried streak=2; this cycle is the third
    # consecutive absent poll on the same head -> probe fires and escalates.
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_MAX_POLLS=1
    export MERGE_GATES_OUTAGE_POLLS=3
    export MERGE_GATES_PRIOR_OUTAGE_HEAD=abc123
    export MERGE_GATES_PRIOR_OUTAGE_STREAK=2
    export MERGE_GATES_PRIOR_OUTAGE_SINCE=2026-08-13T10:00:00Z
    export MERGE_GATES_STUB_RUNS_CREATED=0
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 7 ]
    [[ "$output" == *"3 consecutive polls"* ]]
    [[ "$output" == *"since 2026-08-13T10:00:00Z"* ]]
}

@test "outage: a carried streak from a DIFFERENT head restarts at 1 [P1]" {
    # A new push restarts CI's run-creation clock — a stale carried streak
    # must not count against the new head.
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_MAX_POLLS=1
    export MERGE_GATES_OUTAGE_POLLS=3
    export MERGE_GATES_PRIOR_OUTAGE_HEAD=deadbeef
    export MERGE_GATES_PRIOR_OUTAGE_STREAK=99
    export MERGE_GATES_STUB_RUNS_CREATED=0
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"ESCALATE"* ]]
    [[ "$output" == *"outage_head=abc123"* ]]
    [[ "$output" == *"outage_streak=1"* ]]
}

@test "outage: a confirmed-alive probe resets the streak and re-anchors the window [P1]" {
    # Without the reset the probe re-fires every remaining poll, and a single
    # early run permanently masks a jam that begins later (fixed-window bug).
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_MAX_POLLS=1
    export MERGE_GATES_OUTAGE_POLLS=1
    export MERGE_GATES_STUB_RUNS_CREATED=5
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"outage_streak=0"* ]]
    [[ "$output" != *"outage_since=2"* ]]   # anchor cleared (ISO year would follow otherwise)
}

@test "outage: a non-numeric probe response (jq null) is unverified, never alive [P1]" {
    # A 200 with an unexpected body yields the string "null" (gh exits 0):
    # neither the =0 escalate branch nor the -z WARN matched, so it silently
    # counted as evidence of life. It must route to the WARN branch.
    export MERGE_GATES_REQUIRED_CONTEXTS="Doc anchors + agent contract"
    export MERGE_GATES_MAX_POLLS=1
    export MERGE_GATES_OUTAGE_POLLS=1
    export MERGE_GATES_STUB_RUNS_CREATED=null
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"outage probe failed"* ]]
    [[ "$output" != *"ESCALATE"* ]]
    # and it does NOT reset the streak (unverified evidence carries forward)
    [[ "$output" == *"outage_streak=1"* ]]
}

# ---------- gh_pr_ready_idempotent ----------

@test "gh_pr_ready_idempotent: already-ready (not in draft state) returns 0" {
    export MERGE_GATES_STUB_READY_STDERR="error: Pull request #1 is not in draft state"
    export MERGE_GATES_STUB_READY_EXIT=1
    run gh_pr_ready_idempotent 1
    [ "$status" -eq 0 ]
}

@test "gh_pr_ready_idempotent: unknown error + PR still draft returns 6" {
    # Genuine failure: gh pr ready can't promote AND isDraft=true confirms
    # the PR is still draft. Positive-check fallback agrees with the failure.
    export MERGE_GATES_STUB_READY_STDERR="error: 403 forbidden"
    export MERGE_GATES_STUB_READY_EXIT=1
    export MERGE_GATES_STUB_VIEW_ISDRAFT=true
    run gh_pr_ready_idempotent 1
    [ "$status" -eq 6 ]
}

@test "H2: gh_pr_ready_idempotent: unknown error + PR observably non-draft returns 0 (positive-check fallback)" {
    # The PR is already ready (isDraft=false) even though `gh pr ready` failed
    # with an unrecognised English message. The positive-check fallback agrees
    # with the desired end-state (PR is non-draft) — return 0.
    # This is the case the English-string match misses on `gh` wording changes
    # or locale-overridden CLIs.
    export MERGE_GATES_STUB_READY_STDERR="erreur : le PR n'est plus en brouillon"
    export MERGE_GATES_STUB_READY_EXIT=1
    export MERGE_GATES_STUB_VIEW_ISDRAFT=false
    run gh_pr_ready_idempotent 1
    [ "$status" -eq 0 ]
}

@test "H2: gh_pr_ready_idempotent: gh pr ready unknown error + gh pr view also fails returns 6" {
    # Fallback API also fails (gh fully broken or PR truly inaccessible).
    # Surface as exit 6 — caller halts auto-merge.
    export MERGE_GATES_STUB_READY_STDERR="error: 500 internal server error"
    export MERGE_GATES_STUB_READY_EXIT=1
    export MERGE_GATES_STUB_VIEW_EXIT=1
    run gh_pr_ready_idempotent 1
    [ "$status" -eq 6 ]
}

@test "gh_pr_ready_idempotent: success returns 0" {
    export MERGE_GATES_STUB_READY_EXIT=0
    run gh_pr_ready_idempotent 1
    [ "$status" -eq 0 ]
}

# ---------- Infra: gh failure / timeout / MAX_POLLS ----------

@test "3 consecutive gh failures -> return 3" {
    export MERGE_GATES_MAX_POLLS=3
    export MERGE_GATES_STUB_GH_FAIL="network error"
    run poll_merge_gates org repo 1
    [ "$status" -eq 3 ]
    [[ "$output" == *"GH_API_DOWN"* ]]
}

@test "MAX_POLLS=1 with blocking fixture -> return 1" {
    set_fixture "$FIXTURES_DIR/merge_gates_ci_fail.json"
    export MERGE_GATES_MAX_POLLS=1
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
}

@test "ORCH_USER unset -> return 3" {
    unset ORCH_USER
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 3 ]
}

# ---------- C2 (fail-closed on jq error) ----------
# docs/evaluation/agentic-infrastructure-2026-05-23.md § C2: jq failures
# previously left integer counters empty; `[ "" -eq 0 ]` errored out and the
# iteration kept polling, but a more sinister shape (jq parsing fine, returning
# unexpected output) could silently feed 0 into the pass-check. Defensive
# defaults of -1 on every jq-derived integer fail the pass-check explicitly.

@test "C2 fail-closed: malformed contexts.nodes (string not array) -> ci_* default -1 -> block" {
    # Break contexts.nodes shape so the ctx jq's `map(...)` crashes. Without
    # the defensive `|| echo -1`, the integer assignments would become empty
    # and the `[ "$ci_fail" -eq 0 ]` check would error-out into "not pass",
    # which gets the right outcome by accident. With the defensive defaults,
    # the failure is explicit: ci_fail=-1, the pass-check is structurally
    # false, the gate blocks for the right reason.
    local fixture
    fixture=$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '"not-an-array"')
    set_fixture "$fixture"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
}

@test "C2 fail-closed: missing reviewThreads -> cr_open / user default -1 -> block" {
    # Replace reviewThreads with a non-object so the jq queries against it
    # crash. The overflow check fires first (reviewThreads.pageInfo.hasNextPage
    # jq fails → defensive "true" → PAGINATION_OVERFLOW → return 5) before
    # cr_open / user can contribute. Either way the gate blocks (non-zero exit);
    # assert [ status -ne 0 ] rather than a specific code.
    local fixture
    fixture=$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.reviewThreads" \
        '"not-an-object"')
    set_fixture "$fixture"
    run poll_merge_gates org repo 1
    [ "$status" -ne 0 ]
}

# ---------- H1 (APPROVED → pass unconditionally even with open cr_open) ----------
# docs/evaluation/agentic-infrastructure-2026-05-23.md § H1: AGENTS.md spec
# says "APPROVED → pass unconditionally (approval trumps body)" but the
# pass-check unconditionally required cr_open==0, so an APPROVED review on
# the current head + any unresolved non-outdated CR thread (even one CR
# itself left for context) wedged the gate. Fix decomposes into an explicit
# `cr_open_blocks` that's false when cr_state==APPROVED.

@test "H1: APPROVED on head + 1 unresolved CR thread -> pass (approval trumps cr_open)" {
    # Start from the pass fixture (which has cr_state=NONE) and graft on:
    #   - an APPROVED CR review on the current head SHA,
    #   - an unresolved non-outdated thread with a CR comment (would
    #     have set cr_open=1 under the prior logic).
    # Expected pre-fix: gate blocks because cr_open=1.
    # Expected post-fix: gate passes — APPROVED ignores cr_open.
    local f1 f2
    f1=$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.reviews.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"state":"APPROVED","submittedAt":"2026-05-23T18:00:00Z","commit":{"oid":"abc123"},"body":""}]')
    f2=$(fixture_override "$f1" \
        "data.repository.pullRequest.reviewThreads.nodes" \
        '[{"isResolved":false,"isOutdated":false,"comments":{"nodes":[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"}}],"pageInfo":{"hasNextPage":false}}}]')
    set_fixture "$f2"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"CodeRabbit: APPROVED"* ]]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$f1" "$f2"
}

@test "H1: COMMENTED on head + 1 unresolved CR thread still blocks (only APPROVED waives cr_open)" {
    # Anti-regression test: ensure the cr_open=0 requirement still binds for
    # non-APPROVED CR states. Use the existing CR-clean fixture (Actionable=0
    # → cr_pass=true under COMMENTED) and graft on an unresolved thread.
    local f
    f=$(fixture_override "$FIXTURES_DIR/merge_gates_cr_current_clean.json" \
        "data.repository.pullRequest.reviewThreads.nodes" \
        '[{"isResolved":false,"isOutdated":false,"comments":{"nodes":[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"}}],"pageInfo":{"hasNextPage":false}}}]')
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    rm -f "$f"
}

# ---------- H12 (cr_installed probe — distinguish 404 from other errors) ----------
# docs/evaluation/agentic-infrastructure-2026-05-23.md § H12: previously any
# non-zero `gh api .coderabbit.yaml` exit set cr_installed=false → the CR
# gate auto-passed on transient gh errors, auth failures, network blips.
# Fix-direction: confirmed 404 → cr_installed=false; anything else →
# cr_installed=true (fail safe; gate blocks on unknown state rather than
# silently passing).

@test "H12: cr_installed probe - confirmed 404 -> cr_installed=false -> NONE passes (preserved behavior)" {
    # Default stub behavior is 404. Existing test
    # "no CodeRabbit review ever → cr_state=NONE → contributes to pass"
    # already exercises this; re-asserting here for clarity grouped with H12.
    export MERGE_GATES_STUB_CR_CONFIG=404
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"CodeRabbit: NONE"* ]]
    unset MERGE_GATES_STUB_CR_CONFIG
}

@test "H12: cr_installed probe - 401 auth failure -> cr_installed=true (fail safe) -> NONE blocks until grace expires" {
    # With cr_installed=true (fail-safe assumed) and no CR review,
    # NONE+pending blocks on poll 1 (grace=10 by default, poll 0 < 10).
    # Pre-H12: any non-zero gh exit → cr_installed=false → NONE passes
    # silently. Post-H12: 401 not 404 → fail safe → block.
    export MERGE_GATES_STUB_CR_CONFIG=401
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+pending"* ]]
    [[ "$output" == *"non-404 error"* ]]
    unset MERGE_GATES_STUB_CR_CONFIG
}

@test "H12: cr_installed probe - transient (no HTTP code) -> cr_installed=true (fail safe) -> block" {
    # Same as 401 test but with a stub error that doesn't carry "HTTP 404"
    # — covers DNS / connect / read-timeout shape.
    export MERGE_GATES_STUB_CR_CONFIG=transient
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"NONE+pending"* ]]
    unset MERGE_GATES_STUB_CR_CONFIG
}

# ---------- ask_user_question shim ----------

@test "ask_user_question with MERGE_GATES_TEST_ANSWER returns canned answer" {
    export MERGE_GATES_TEST_ANSWER="Abandon"
    run ask_user_question "Pick:" "Skip" "Wait" "Abandon"
    [ "$status" -eq 0 ]
    [ "$output" = "Abandon" ]
}

@test "ask_user_question with no options returns 1" {
    run ask_user_question "Pick:"
    [ "$status" -eq 1 ]
}

@test "ask_user_question non-TTY without canned answer returns 1" {
    # bats runs scripts without a TTY by default — `read` would hang here
    # without the TTY guard. With the guard, this must return 1 fast.
    unset MERGE_GATES_TEST_ANSWER
    run ask_user_question "Pick:" "A" "B"
    [ "$status" -eq 1 ]
    [[ "$output" == *"stdin is not a TTY"* ]]
}

@test "MERGE_GATES_FLIP_READY=true calls gh pr ready before polling" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    export MERGE_GATES_FLIP_READY=true
    # Marker-file approach: gh_pr_ready_idempotent captures stub stderr in a
    # local subshell, so stderr can't leak to bats $output. The stub writes
    # to MERGE_GATES_STUB_READY_MARKER when invoked — file-existence proves
    # the call path was taken even though stderr is swallowed.
    export MERGE_GATES_STUB_READY_MARKER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/ready-called-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_READY_MARKER"
    export MERGE_GATES_STUB_READY_EXIT=0
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [ -f "$MERGE_GATES_STUB_READY_MARKER" ]
    [[ "$output" == *"GATES_PASSED"* ]]
    rm -f "$MERGE_GATES_STUB_READY_MARKER"
}

@test "MERGE_GATES_FLIP_READY unset does NOT flip to ready (default poll-only)" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    unset MERGE_GATES_FLIP_READY
    # If gh pr ready were invoked the stub would touch this marker file.
    # Absence proves the flip path was NOT taken.
    export MERGE_GATES_STUB_READY_MARKER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/ready-called-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_READY_MARKER"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [ ! -f "$MERGE_GATES_STUB_READY_MARKER" ]
    [[ "$output" != *"WARN: gh_pr_ready_idempotent"* ]]
}

@test "MERGE_GATES_FLIP_READY=true with non-zero gh pr ready logs WARN but continues" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    export MERGE_GATES_FLIP_READY=true
    export MERGE_GATES_STUB_READY_EXIT=1
    export MERGE_GATES_STUB_READY_STDERR="some gh pr ready failure"
    # gh pr view fallback says PR is still draft, so gh_pr_ready_idempotent returns 6.
    export MERGE_GATES_STUB_VIEW_ISDRAFT=true
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    # The WARN goes to stderr; bats `run` captures both into $output.
    [[ "$output" == *"WARN: gh_pr_ready_idempotent returned non-zero"* ]]
}

@test "gh-fail path enforces wall-clock timeout (returns 2 before 3 fails)" {
    # Intermittent fails that never hit 3-in-a-row would otherwise run forever.
    # Force TIMEOUT_SECONDS=0 so the very first failed poll triggers timeout.
    export MERGE_GATES_TIMEOUT_SECONDS=0
    export MERGE_GATES_MAX_POLLS=10
    export MERGE_GATES_STUB_GH_FAIL="transient error"
    run poll_merge_gates org repo 1
    [ "$status" -eq 2 ]
    [[ "$output" == *"GATES_TIMEOUT"* ]]
}

# ---------- Cursor Bugbot gate (#4) — docs/plans/.../bugbot-merge-gate.md ----------
# Bugbot (cursor[bot]) posts line-anchored inline findings (→ reviewThreads) +
# an always-COMMENTED summary review, and usage-cap status comments on the
# conversation tab. The gate guards on unresolved cursor[bot] inline findings
# (bb_open) only; three no-wedge hatches (TERMINAL short-circuit, the STALE
# BB_GRACE_POLLS wait, and the bugbot-out-of-band label) keep a usage-capped or
# silent Bugbot from ever wedging a merge. Decision ORDER is load-bearing: open
# findings BLOCK before the terminal-signal hatch is consulted.

@test "Bugbot (1) 2 open cursor[bot] threads on head -> BLOCK" {
    # bb_open=2 unresolved cursor[bot] threads + a COMMENTED Bugbot review on head.
    # CI green, CR not installed (NONE→pass), reviewDecision APPROVED, user=0, so
    # Bugbot is the SOLE blocker.
    set_fixture "$FIXTURES_DIR/merge_gates_bb_findings.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"Bugbot: COMMENTED (2 unresolved)"* ]]
    [[ "$output" == *"BLOCK: Cursor Bugbot has 2 unresolved finding(s) on the head"* ]]
    [[ "$output" != *"GATES_PASSED"* ]]
}

@test "Bugbot (2) 2 open threads + bugbot-out-of-band label -> WARN/pass" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_bb_findings.json" \
        "data.repository.pullRequest.labels" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"name":"bugbot-out-of-band"}]}')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"bugbot-out-of-band label downgraded Bugbot block (2 unresolved cursor[bot] finding(s)) to WARN"* ]]
    rm -f "$f"
}

@test "Bugbot (3) usage-limit conversation comment, no open threads -> PASS (terminal short-circuit, skips grace)" {
    # The spend-cap-no-wedge canary. Bugbot couldn't run → a status comment, no
    # review, no findings. Must PASS immediately even with the default grace
    # window in force (terminal short-circuit skips grace).
    set_fixture "$FIXTURES_DIR/merge_gates_bb_terminal.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"Bugbot: TERMINAL (Bugbot couldn't run / usage limit — no-wedge pass)"* ]]
}

@test "Bugbot (4) no cursor[bot] review on head + poll < BB_GRACE_POLLS -> PENDING (grace wait)" {
    # STALE: Bugbot reviewed a PRIOR commit only. Within the grace window the
    # gate waits (don't merge under a mid-re-review Bugbot).
    set_fixture "$FIXTURES_DIR/merge_gates_bb_stale.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"Bugbot: STALE-grace (no Bugbot review on head — poll 1/10)"* ]]
    [[ "$output" != *"GATES_PASSED"* ]]
}

@test "Bugbot (5) no cursor[bot] review on head + grace expired (BB_GRACE_POLLS=0) -> PASS (never wedge)" {
    export MERGE_GATES_BB_GRACE_POLLS=0
    set_fixture "$FIXTURES_DIR/merge_gates_bb_stale.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"Bugbot: STALE-grace-expired (pass)"* ]]
    unset MERGE_GATES_BB_GRACE_POLLS
}

@test "Bugbot (6) clean cursor[bot] review on head, bb_open=0 -> PASS" {
    set_fixture "$FIXTURES_DIR/merge_gates_bb_clean.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"Bugbot: COMMENTED (clean)"* ]]
}

@test "Bugbot (6b) a blank-bodied cursor[bot] reply on the head is not a review -> STALE grace wait" {
    # Bugbot reviewed a prior commit; its only node on the head is a thread reply.
    # Same rule as CodeRabbit: the reply does not make the head reviewed.
    local f
    f="$(mktemp)"
    jq '.data.repository.pullRequest as $pr
        | .data.repository.pullRequest.reviews.nodes += [{
            "author": {"login": "cursor[bot]", "__typename": "Bot"},
            "state": "COMMENTED", "submittedAt": "2099-01-01T00:00:00Z",
            "commit": {"oid": $pr.headRefOid}, "body": ""}]' \
        "$FIXTURES_DIR/merge_gates_bb_stale.json" > "$f"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"Bugbot: STALE-grace"* ]]
    rm -f "$f"
}

@test "Bugbot (7) bugbot-out-of-band label with no review on head yet -> PASS (waiver short-circuits grace)" {
    # STALE base would PENDING within grace; the label short-circuits it to PASS
    # even with the default grace window (the oob check precedes the grace check).
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_bb_stale.json" \
        "data.repository.pullRequest.labels" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"name":"bugbot-out-of-band"}]}')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"Bugbot: bugbot-out-of-band (pass)"* ]]
    rm -f "$f"
}

@test "Bugbot (8) no cursor[bot] artefacts at all -> unchanged pass (Bugbot-free PR)" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"Bugbot: ABSENT (no Bugbot activity)"* ]]
}

@test "Bugbot (9) field-count guard fires on a mis-sized tuple (fail-closed canary)" {
    # An embedded newline in a tuple field inflates the field count past 46; the
    # -ne 46 fail-closed assertion must catch it (the tuple-order regression guard
    # that the appended Bugbot + selfImpOnly + pureDocs/crRateLimited/crDisposition
    # + thread-count + stale-override + dup-masked fields rely on).
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.headRefOid" \
        '"abc\n123"')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -ne 0 ]
    [[ "$output" == *"expected 46"* ]]
    [[ "$output" != *"GATES_PASSED"* ]]
    rm -f "$f"
}

@test "Bugbot (10) existing CR-finding block still blocks with Bugbot ABSENT (no interference)" {
    # Regression canary: a CR-finding block on a Bugbot-free PR must still block —
    # the ABSENT Bugbot bucket computes a clean pass and never masks the CR gate.
    set_fixture "$FIXTURES_DIR/merge_gates_cr_findings.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"actionable"* ]]
    [[ "$output" == *"Bugbot: ABSENT"* ]]
    [[ "$output" != *"GATES_PASSED"* ]]
}

@test "Bugbot (11) open findings + usage-limit comment on head -> still BLOCK (terminal must NOT override findings)" {
    # Decision-order canary (plan Finding 1): the terminal short-circuit sits
    # BELOW the open-findings branch, so a usage-limit comment that coexists with
    # real unresolved cursor[bot] threads must still BLOCK — a spend cap does not
    # erase findings the user has not addressed.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_bb_findings.json" \
        "data.repository.pullRequest.comments.nodes" \
        '[{"author":{"login":"cursor[bot]","__typename":"Bot"},"body":"### Bugbot status - usage limit reached"}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"BLOCK: Cursor Bugbot has 2 unresolved finding(s) on the head"* ]]
    [[ "$output" != *"GATES_PASSED"* ]]
    rm -f "$f"
}

@test "Bugbot (12) open findings withhold the AGGREGATE GATES_PASSED (bb_block consume-point canary)" {
    # plan Finding 2: the bucket alone only emits a verdict; the bb_block conjunct
    # in the GATES_PASSED predicate is what actually withholds the aggregate pass.
    # Everything else is green (0 CI fail, reviewDecision APPROVED) yet the gate
    # must NOT emit GATES_PASSED while Bugbot has open findings.
    set_fixture "$FIXTURES_DIR/merge_gates_bb_findings.json"
    run poll_merge_gates org repo 1
    [[ "$output" == *"0 fail"* ]]
    [[ "$output" == *"reviewDecision: APPROVED"* ]]
    [[ "$output" != *"GATES_PASSED"* ]]
    [ "$status" -ne 0 ]
}

# ---------- Self-improvement doc PR auto-exemption (plan: self-improvement-pr-review-exemption) ----------
# A PR whose diff is ENTIRELY under docs/self-improvement/** auto-skips the CR + Bugbot
# gates (no label). $selfImpOnly (tuple field 27) is derived from the PR's files list;
# these cases inject a `files` node via fixture_override (legacy fixtures have none, so
# selfImpOnly defaults false there — the Bugbot 1-12 cases above are the not-exempt baseline).

@test "self-improvement (1) pure docs/self-improvement diff + open cursor[bot] finding -> PASS (Bugbot auto-skip)" {
    # bb_findings has 2 open cursor[bot] threads (Bugbot 1 → BLOCK). Tagging the diff
    # as pure self-improvement auto-downgrades that block to WARN → GATES_PASSED.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_bb_findings.json" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"docs/self-improvement/categories/tooling/2026-06-20-x.md"},{"path":"docs/self-improvement/postmortems.md"}]}')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"self-improvement doc PR"* ]]
    [[ "$output" == *"Bugbot gate auto-skipped"* ]]
    [[ "$output" == *"self-improvement doc PR → WARN"* ]]
    rm -f "$f"
}

@test "self-improvement (2) mixed diff (self-improvement + one Source/ file) + open finding -> BLOCK (scope canary)" {
    # A single non-self-improvement path flips selfImpOnly false → the Bugbot block
    # stands. Guards the 'no code rides along unreviewed' scope decision.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_bb_findings.json" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"docs/self-improvement/postmortems.md"},{"path":"Source/Core/src/Foo.cpp"}]}')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"BLOCK: Cursor Bugbot has 2 unresolved finding(s) on the head"* ]]
    [[ "$output" != *"GATES_PASSED"* ]]
    rm -f "$f"
}

@test "self-improvement (3) >100-file page (pageInfo.hasNextPage) -> NOT exempt -> BLOCK (fail-safe canary)" {
    # Files overflow means we can't see every path, so selfImpOnly fails safe to
    # false even though every visible path is self-improvement → full gates.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_bb_findings.json" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":true},"nodes":[{"path":"docs/self-improvement/x.md"}]}')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"BLOCK: Cursor Bugbot has 2 unresolved finding(s) on the head"* ]]
    [[ "$output" != *"GATES_PASSED"* ]]
    rm -f "$f"
}

@test "self-improvement (4) empty files list -> NOT exempt -> BLOCK (vacuous-all guard)" {
    # length 0 must NOT vacuously satisfy all() — an empty diff is not 'pure
    # self-improvement'. selfImpOnly false → the Bugbot block stands.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_bb_findings.json" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[]}')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"BLOCK: Cursor Bugbot has 2 unresolved finding(s) on the head"* ]]
    [[ "$output" != *"GATES_PASSED"* ]]
    rm -f "$f"
}

@test "self-improvement (5) STALE Bugbot (no review on head) + pure self-improvement -> PASS (short-circuits grace)" {
    # bb_stale would PENDING within the grace window (Bugbot 4). The self-improvement
    # branch precedes the STALE-grace check → PASS without waiting.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_bb_stale.json" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"docs/self-improvement/applied.md"}]}')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"self-improvement-doc-pr (Bugbot STALE grace auto-skipped)"* ]]
    rm -f "$f"
}

@test "self-improvement (6) CR CHANGES_REQUESTED + pure self-improvement -> PASS (CR belt-and-suspenders)" {
    # cr_changes blocks on a CHANGES_REQUESTED review (CR test → return 1). The
    # self-improvement CR auto-skip downgrades it (the path_filter normally makes CR
    # 'Review skipped', but this covers a residual/stale CR block).
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_changes.json" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"docs/self-improvement/categories/process/2026-06-20-y.md"}]}')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"self-improvement doc PR — CR gate auto-skipped"* ]]
    rm -f "$f"
}

@test "self-improvement (7) already-green pass fixture + self-improvement files -> PASS, exemption is moot (no spurious WARN)" {
    # When nothing is blocking, the exemption is load-bearing-only: it must NOT emit
    # an auto-skip WARN or set cr_override (the GATE_SNAPSHOT clean-merge contract).
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"docs/self-improvement/AGENT_SELF_IMPROVEMENT.md"}]}')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"GATE_SNAPSHOT cr_override=0 downgraded="* ]]
    [[ "$output" != *"auto-skipped"* ]]
    rm -f "$f"
}

# ---------- CR rate-limit handling (PR-2: cr-review-skipped-pure-docs-auto-downgrade
#            + cr-rate-limit-code-pr-auto-pause) ----------
# A CR rate-limit skip is TEMPORARY (CR re-reviews on quota recovery), distinct
# from the terminal "Review skipped" pass. On a PURE-DOCS PR it auto-downgrades to
# WARN with no label (markdown is never compiled). On a CODE PR it PAUSES the gate
# (block) until CR re-reviews; cr-out-of-band alone will NOT waive it — the operator
# must ALSO attest a `cr-disposition:` label. The rate-limit signal is read from CR
# conversation-comment bodies (and the CodeRabbit StatusContext description). These
# tests build on merge_gates_pass.json (all CI green, reviewDecision APPROVED) with
# CR installed so the CR=NONE path is the realistic scenario, then layer a rate-limit
# comment + a files list (pure-docs vs code) via chained fixture_override.

@test "CR rate-limit + pure-docs PR PASS (auto-downgrade, no label)" {
    # The notice names the head SHA (CR lists the commit range it was asked to
    # review), which is what ties a comment-borne rate-limit to THIS head.
    local f1 f2
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.comments.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"body":"> Review skipped\n\nCodeRabbit hit its rate limit. Please try again later.\n\nReviewing files that changed from the base of the PR and between 0f0f0f0 and abc123."}]')"
    f2="$(fixture_override "$f1" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"docs/agent-rules/merge-gates.md"},{"path":"AGENTS.md"}]}')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f2"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"rate-limited on a pure-docs PR"* ]]
    [[ "$output" == *"pure-docs-auto-downgrade"* ]]
    rm -f "$f1" "$f2"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR rate-limit + pure-docs: a notice naming no head SHA does NOT auto-downgrade" {
    # Comments persist across pushes, so a notice that names no commit is not
    # provably about this head; the NONE arm decides (pending within grace).
    local f1 f2
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.comments.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"body":"> Review skipped\n\nCodeRabbit hit its rate limit. Please try again later."}]')"
    f2="$(fixture_override "$f1" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"AGENTS.md"}]}')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f2"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" != *"pure-docs-auto-downgrade"* ]]
    [[ "$output" == *"not tied to head"* ]]
    rm -f "$f1" "$f2"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR rate-limit + pure-docs + prior-head findings + open CR thread + pending CR findings -> BLOCK (the H1 probe)" {
    # A docs-only PR (AGENTS.md) whose prior head drew 3 actionable CR findings,
    # one CR thread still open, the CR findings aggregator pending, and a
    # rate-limit notice from an earlier push. The rate-limit flag must neither
    # waive the STALE_WITH_FINDINGS verdict nor discount the pending context.
    local f1 f2 f3 f4 f5
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"AGENTS.md"}]}')"
    f2="$(fixture_override "$f1" "data.repository.pullRequest.reviews" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"state":"COMMENTED","submittedAt":"2026-10-01T10:00:00Z","commit":{"oid":"prior111"},"body":"**Actionable comments posted: 3**"}]}')"
    f3="$(fixture_override "$f2" "data.repository.pullRequest.reviewThreads.nodes" \
        '[{"isResolved":false,"isOutdated":false,"comments":{"pageInfo":{"hasNextPage":false},"nodes":[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"commit":{"oid":"prior111"}}]}}]')"
    f4="$(fixture_override "$f3" "data.repository.pullRequest.comments.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"body":"## Review limit reached\n\nCodeRabbit is rate limited. Next review available in: 38 minutes."}]')"
    f5="$(fixture_override "$f4" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","isRequired":true},{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","isRequired":false}]')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f5"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"STALE_WITH_FINDINGS"* ]]
    [[ "$output" == *"1 pending"* ]]
    [[ "$output" != *"pure-docs-auto-downgrade"* ]]
    rm -f "$f1" "$f2" "$f3" "$f4" "$f5"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR rate-limit + pure-docs + never reviewed + head-tied notice but an OPEN CR thread -> no auto-downgrade" {
    local f1 f2 f3
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"docs/x.md"}]}')"
    f2="$(fixture_override "$f1" "data.repository.pullRequest.comments.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"body":"CodeRabbit is rate limited. Reviewing changes between 0f0f0f0 and abc123."}]')"
    f3="$(fixture_override "$f2" "data.repository.pullRequest.reviewThreads.nodes" \
        '[{"isResolved":false,"isOutdated":false,"comments":{"pageInfo":{"hasNextPage":false},"nodes":[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"commit":{"oid":"abc123"}}]}}]')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f3"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"unresolved CodeRabbit thread(s) are open"* ]]
    rm -f "$f1" "$f2" "$f3"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR rate-limit + CODE PR + NO current-head CR verdict BLOCK (pause for re-review)" {
    # The rate-limit block on a CODE PR fires ONLY when cr_state == NONE (no CR
    # review object exists on the current head) — the rate-limit comment is then
    # the only CR signal, so pause for re-review. reviews.nodes empty => cr_state
    # NONE; set explicitly here so this case keeps exercising the block after the
    # finding fix gated the block on cr_state==NONE.
    local f1 f2 f3
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.comments.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"body":"> Review skipped\n\nCodeRabbit hit its rate limit. Please try again later."}]')"
    f2="$(fixture_override "$f1" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"Source/Core/src/Foo.cpp"}]}')"
    f3="$(fixture_override "$f2" \
        "data.repository.pullRequest.reviews" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[]}')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f3"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"rate-limited on a CODE PR"* ]]
    [[ "$output" == *"CODE-PR-pause"* ]]
    rm -f "$f1" "$f2" "$f3"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR rate-limit + gitlink-only bump PR + NO current-head CR verdict BLOCK (a bump is code to CR)" {
    # merge-gates.md § Bump-PR gate profile: the poller's pure-docs allow-list
    # deliberately omits the agent-layer gitlink and .gitmodules (a .gitmodules
    # change can repoint the mount's URL), so a rate-limited CR pauses a bump PR
    # exactly as it pauses a code PR, even though is-pure-docs-diff.sh calls the
    # same diff docs-tier for the local build cadence.
    local f1 f2 f3
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.comments.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"body":"> Review skipped\n\nCodeRabbit hit its rate limit. Please try again later."}]')"
    f2="$(fixture_override "$f1" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"agent-layer"},{"path":".gitmodules"}]}')"
    f3="$(fixture_override "$f2" \
        "data.repository.pullRequest.reviews" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[]}')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f3"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" != *"pure-docs-auto-downgrade"* ]]
    [[ "$output" == *"CODE-PR-pause"* ]]
    rm -f "$f1" "$f2" "$f3"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR rate-limit + CODE PR + current-head APPROVED verdict does NOT block (stale rate-limit ignored)" {
    # Regression for the PR-2 finding: a STALE rate-limit comment from a PRIOR
    # push must NOT override a legitimate current-head CR verdict. With an
    # APPROVED CR review on the head sha (abc123) the rate-limit block must NOT
    # fire — the current-head verdict wins and the gate passes, while the print
    # annotates the stale rate-limit as non-blocking.
    local f1 f2 f3
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.comments.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"body":"> Review skipped\n\nCodeRabbit hit its rate limit. Please try again later."}]')"
    f2="$(fixture_override "$f1" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"Source/Core/src/Foo.cpp"}]}')"
    f3="$(fixture_override "$f2" \
        "data.repository.pullRequest.reviews" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"author":{"login":"coderabbitai[bot]"},"state":"APPROVED","submittedAt":"2026-06-19T00:00:00Z","commit":{"oid":"abc123"},"body":"Approved."}]}')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f3"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" != *"CODE-PR-pause"* ]]
    [[ "$output" == *"rate-limit stale-on-prior-push"* ]]
    rm -f "$f1" "$f2" "$f3"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR rate-limit + prior-commit clean review + docs-only delta (the #2070 shape) -> GATES_PASSED as STALE_CLEAN" {
    # process 2026-08-18 cr-rate-limit-pause-classifies-whole-pr-not-unreviewed-
    # delta: CR reviewed an earlier commit in full (0 actionable); the head is
    # one later commit touching only a markdown file, and CR's quota ran out
    # before it could re-review. The whole-PR diff is CODE (config + gate shell +
    # bats), so a whole-PR pure-docs classifier must not be what decides this:
    # the prior review object makes cr_state STALE (not NONE), STALE_CLEAN
    # passes, and the rate-limit notice is annotated as non-blocking. #2070
    # needed a cr-out-of-band + cr-disposition waiver for exactly this head.
    local f1 f2 f3
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.reviews" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"state":"COMMENTED","submittedAt":"2026-08-18T13:01:47Z","commit":{"oid":"a31fc8cc"},"body":"**Actionable comments posted: 0**\n\nNo actionable comments were generated."}]}')"
    f2="$(fixture_override "$f1" \
        "data.repository.pullRequest.comments.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"body":"> [!WARNING]\n> ## Review limit reached\n>\n> CodeRabbit is rate limited. Next review available in: 38 minutes."}]')"
    f3="$(fixture_override "$f2" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"project.config.json"},{"path":"project.config.schema.json"},{"path":"agents/scripts/core/setup-branch-protection.sh"},{"path":"tests/bats/setup_branch_protection.bats"},{"path":"docs/agent-rules/merge-gates.md"}]}')"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_STUB_COMPARE_FILES="docs/agent-rules/merge-gates.md"
    set_fixture "$f3"
    run poll_merge_gates org repo 1
    unset MERGE_GATES_STUB_COMPARE_FILES
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"CodeRabbit: STALE_CLEAN"* ]]
    # The verdict line sizes what CR has not read, from the reviewed commit to the head.
    [[ "$output" == *"unreviewed since a31fc8cc: 1 file(s), docs only"* ]]
    [[ "$output" == *"rate-limit stale-on-prior-push"* ]]
    [[ "$output" != *"CODE-PR-pause"* ]]
    # No waiver was needed, so none is recorded as load-bearing.
    [[ "$output" == *"GATE_SNAPSHOT cr_override=0"* ]]
    rm -f "$f1" "$f2" "$f3"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR rate-limit + CODE PR + cr-out-of-band ALONE still BLOCKS (needs cr-disposition)" {
    local f1 f2 f3
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.comments.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"body":"Review skipped: CodeRabbit rate limit reached, try again later."}]')"
    f2="$(fixture_override "$f1" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"Source/Core/src/Foo.cpp"}]}')"
    f3="$(fixture_override "$f2" \
        "data.repository.pullRequest.labels.nodes" \
        '[{"name":"cr-out-of-band"}]')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f3"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"NOT honoured"* ]]
    [[ "$output" == *"cr-disposition"* ]]
    rm -f "$f1" "$f2" "$f3"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR rate-limit + CODE PR + cr-out-of-band + cr-disposition PASS (honoured)" {
    local f1 f2 f3
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.comments.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"body":"Review skipped: CodeRabbit rate limit reached, try again later."}]')"
    f2="$(fixture_override "$f1" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"Source/Core/src/Foo.cpp"}]}')"
    f3="$(fixture_override "$f2" \
        "data.repository.pullRequest.labels.nodes" \
        '[{"name":"cr-out-of-band"},{"name":"cr-disposition:rate-limit-acked"}]')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f3"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"cr-out-of-band + cr-disposition"* ]]
    [[ "$output" == *"GATE_SNAPSHOT cr_override=1"* ]]
    rm -f "$f1" "$f2" "$f3"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR rate-limit parser: 'rate-limited' phrasing detected (CR-state parser fixture)" {
    # Fixture around the CR-state parser: the crRateLimited derivation must match
    # the hyphenated 'rate-limited' variant (not just 'rate limit'). Pure-docs so
    # the match path is the auto-downgrade WARN (asserts the regex fired).
    local f1 f2
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.comments.nodes" \
        '[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"body":"CodeRabbit is currently rate-limited; review deferred (commits 0f0f0f0..abc123)."}]')"
    f2="$(fixture_override "$f1" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"README.md"}]}')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f2"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"pure-docs-auto-downgrade"* ]]
    rm -f "$f1" "$f2"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR no rate-limit comment: rate-limit path inert (negative canary)" {
    # No rate-limit signal anywhere → crRateLimited false → the rate-limit block is
    # never entered, even on a CODE PR. merge_gates_pass.json is all-green + CR NONE
    # (installed) so it passes the normal grace path; the rate-limit handling must
    # not spuriously fire.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.files" \
        '{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"Source/Core/src/Foo.cpp"}]}')"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [[ "$output" != *"rate-limit"* ]]
    [[ "$output" != *"CODE-PR-pause"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED
}

# ----------------------------------------------------------------------------
# tooling 2026-08-16 cr-gate-greens-on-rate-limited-review, items 2-4: the
# rate-limit verdict is decided INSIDE the CR NONE arm, ahead of the generic
# status-SUCCESS / grace-expired fail-open branches; agents/scripts/ is not
# pure-docs for the CR question; and the CodeRabbit StatusContext description
# vocabulary is pinned per string so a reworded CR status cannot silently move
# a head from block to pass.
# ----------------------------------------------------------------------------

cr_status_fixture() {
    # Usage: cr_status_fixture <CodeRabbit StatusContext description> <changed path>
    # Pass fixture + a SUCCESS "CodeRabbit" StatusContext carrying the given
    # description + a one-file diff. No CR review object -> cr_state NONE.
    local f1 out
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        "[{\"__typename\":\"CheckRun\",\"name\":\"build\",\"conclusion\":\"SUCCESS\",\"status\":\"COMPLETED\",\"isRequired\":true},{\"__typename\":\"StatusContext\",\"context\":\"CodeRabbit\",\"state\":\"SUCCESS\",\"description\":\"$1\",\"isRequired\":false}]")"
    out="$(fixture_override "$f1" \
        "data.repository.pullRequest.files" \
        "{\"pageInfo\":{\"hasNextPage\":false},\"nodes\":[{\"path\":\"$2\"}]}")"
    rm -f "$f1"
    echo "$out"
}

@test "CR 'Review rate limited' SUCCESS status + CODE PR + grace expired -> BLOCK in the NONE arm (never the status-only pass)" {
    # CR's own wording on its StatusContext: SUCCESS + "Review rate limited".
    # With the grace window already expired the status-only arm would pass this
    # head ("assume status-only"); the hoisted rate-limit arm must win first.
    local f
    f="$(cr_status_fixture "Review rate limited" "Source/Core/src/Foo.cpp")"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_CR_GRACE_POLLS=0
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"CodeRabbit: NONE+rate-limit CODE-PR-pause"* ]]
    [[ "$output" == *"rate-limited on a CODE PR"* ]]
    [[ "$output" != *"no-inline-evidence"* ]]
    [[ "$output" != *"grace-expired"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED MERGE_GATES_CR_GRACE_POLLS
}

@test "CR rate-limit + agents/scripts/ diff is NOT pure-docs -> BLOCK (no auto-downgrade for gate shell)" {
    # agents/scripts/ is executable gate shell that CodeRabbit reviews; the
    # pure-docs auto-downgrade must not wave a rate-limited gate change through.
    local f
    f="$(cr_status_fixture "Review rate limited" "agents/scripts/core/merge-gates.sh")"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"CODE-PR-pause"* ]]
    [[ "$output" != *"pure-docs-auto-downgrade"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED
}

cr_findings_pending_ratelimit_fixture() {
    # Usage: cr_findings_pending_ratelimit_fixture <changed path>
    # CodeRabbit says "Review rate limited" (SUCCESS status) and the
    # cr-finding-gate aggregator sits PENDING — the #2071/#2077/#2081 shape.
    local f1 out
    f1="$(fixture_override "$FIXTURES_DIR/merge_gates_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","isRequired":true},{"__typename":"StatusContext","context":"CodeRabbit","state":"SUCCESS","description":"Review rate limited","isRequired":false},{"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"PENDING","isRequired":false}]')"
    out="$(fixture_override "$f1" \
        "data.repository.pullRequest.files" \
        "{\"pageInfo\":{\"hasNextPage\":false},\"nodes\":[{\"path\":\"$1\"}]}")"
    rm -f "$f1"
    echo "$out"
}

@test "pending 'CR findings' context + pure-docs + rate-limited -> GATES_PASSED (auto-downgrade also clears the CI-bucket twin)" {
    # tooling 2026-08-16 cr-findings-pending-statuscontext-wedges-merge-gates:
    # the label-free pure-docs rate-limit auto-downgrade adjudicates gate 2 to
    # WARN, but the aggregator it reads stays PENDING forever (CR cannot produce
    # a review node) and block-on-any-red counted it in ci_pend — so every poll
    # read "1 pending" until someone merged outside the gate.
    local f
    f="$(cr_findings_pending_ratelimit_fixture "docs/agent-rules/merge-gates.md")"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"0 pending"* ]]
    [[ "$output" == *"pure-docs-auto-downgrade"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED
}

@test "pending 'CR findings' context + CODE PR + rate-limited -> still blocks (pending counted, no auto-downgrade)" {
    local f
    f="$(cr_findings_pending_ratelimit_fixture "Source/Core/src/Foo.cpp")"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"1 pending"* ]]
    [[ "$output" == *"CODE-PR-pause"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR status vocabulary: bare 'Review skipped' on a CODE PR -> terminal pass, rate-limit machinery inert" {
    local f
    f="$(cr_status_fixture "Review skipped" "Source/Core/src/Foo.cpp")"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"NONE+review-skipped"* ]]
    [[ "$output" != *"rate-limit"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED
}

@test "CR status vocabulary: an unknown description -> neither terminal pass nor rate-limit; status grace binds" {
    # A CR status string the gate has never seen must not be read as a review:
    # no terminal "Review skipped" pass, no rate-limit verdict — it waits in the
    # ordinary status-SUCCESS grace like any un-reviewed head.
    local f
    f="$(cr_status_fixture "Review deferred: queue saturated" "Source/Core/src/Foo.cpp")"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"NONE+status-SUCCESS-waiting-for-inline"* ]]
    [[ "$output" != *"review-skipped"* ]]
    [[ "$output" != *"rate-limit"* ]]
    rm -f "$f"
    unset MERGE_GATES_CR_INSTALLED
}

# ----------------------------------------------------------------------------
# argv budget — the Windows CreateProcess command-line cap (32,767 chars).
#
# The poll hands gh two large blobs. The GraphQL document rides `-F
# query=@file` (read by gh, never on argv). The spliced filter leaves argv too
# whenever standalone jq is on PATH: it is written to a temp file and the raw
# response is piped through `jq -r -f` (tooling 2026-08-19). Only the jq-less
# fallback still passes it as `--jq <filter>`, which has no file form. When
# filter + document were both on argv the total reached ~32.7 KB and Windows
# refused to exec gh at all — `Argument list too long`, three polls in a row,
# reported as GH_API_DOWN. Linux (ARG_MAX ~2 MB) never reproduced it, so it
# shipped green and broke every Windows merge on develop.
#
# These assertions are the preventing gate: they fail on the PR that grows the
# fallback filter past the budget, or that puts the filter back on argv when jq
# is present, on any platform, instead of on a Windows merge weeks later.
# ----------------------------------------------------------------------------

@test "argv budget: spliced gate filter stays well under the Windows argv cap" {
    # Substitute every placeholder the way poll_merge_gates does, using the
    # LIVE project.config.json required-context set — that set is what actually
    # grows with branch protection, and the synthetic test set would understate
    # it. Then assert the filter alone leaves room for the rest of the argv.
    local filter req_ctx_json
    # shellcheck source=/dev/null
    . "$SCRIPTS_DIR/merge-gates.d/10-gate-filter.sh"
    filter="$_MG_GATE_FILTER_TEMPLATE"
    req_ctx_json=$(jq -r '.branch_protection.required_contexts[]? // empty' \
        "$REPO_ROOT/project.config.json" | jq -R . | jq -sc 'map(select(length > 0))')
    filter="${filter//__ORCH_USER__/some-fairly-long-github-login}"
    filter="${filter//__REQUIRED_CONTEXTS__/$req_ctx_json}"
    filter="${filter//__BLOCK_ALLOWLIST_RE__/advisory}"
    # ...and ship it the way poll_merge_gates does: without the full-line
    # documentation comments (_mg_strip_jq_comment_lines).
    filter="$(_mg_strip_jq_comment_lines "$filter")"

    # 30,000 leaves ~2.7 KB of headroom under the 32,767 cap for the flags, the
    # gh path, and future required contexts. Blowing this budget means the
    # filter has to move off argv (a jq -f file + standalone jq), not that the
    # budget should be raised.
    echo "spliced filter length: ${#filter}"
    [ "${#filter}" -lt 30000 ]
}

@test "argv budget: the shipped gate filter carries no full-line comment, and still parses" {
    # The documentation comments stay in the source; poll_merge_gates strips
    # them before either engine runs the program.
    local filter
    # shellcheck source=/dev/null
    . "$SCRIPTS_DIR/merge-gates.d/10-gate-filter.sh"
    filter="$(_mg_strip_jq_comment_lines "$_MG_GATE_FILTER_TEMPLATE")"
    filter="${filter//__ORCH_USER__/x}"
    filter="${filter//__REQUIRED_CONTEXTS__/[]}"
    filter="${filter//__BLOCK_ALLOWLIST_RE__/.}"
    [ "$(grep -cE '^[[:space:]]*#' <<<"$filter")" -eq 0 ]
    [ "${#filter}" -lt "${#_MG_GATE_FILTER_TEMPLATE}" ]
    run jq -r "$filter" "$FIXTURES_DIR/merge_gates_pass.json"
    [ "$status" -eq 0 ]
}

@test "argv budget: GraphQL document is passed by file reference, not on argv" {
    # `-F` (typed field) expands a leading @ to file contents; `-f` (raw field)
    # does not. Regressing this flag silently puts ~7.8 KB back on argv and
    # re-arms the Windows E2BIG failure.
    grep -q -- '-F query=@"\$QUERY_FILE"' "$SCRIPTS_DIR/merge-gates.sh"
    ! grep -q -- '-f query="\$query_body"' "$SCRIPTS_DIR/merge-gates.sh"
}

@test "E2BIG is diagnosed as an argv overflow, not as a GitHub outage" {
    # A local exec failure must not be scored GH_API_DOWN — that names GitHub
    # for a bug in this repo's own filter, and burns three poll intervals
    # retrying something that cannot succeed.
    local stub="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$stub"
    cat > "$stub/gh" <<'STUB'
#!/usr/bin/env bash
echo "/c/Program Files/GitHub CLI/gh: Argument list too long" >&2
exit 126
STUB
    chmod +x "$stub/gh"
    PATH="$stub:$PATH" run poll_merge_gates org repo 1
    [ "$status" -eq 3 ]
    [[ "$output" == *"GH_ARGV_TOO_LONG"* ]]
    [[ "$output" != *"GH_API_DOWN"* ]]
}

@test "argv: with standalone jq on PATH the gate filter rides a temp file, never argv" {
    # tooling 2026-08-19 merge-gates-gh-jq-filter-exceeds-windows-arg-cap: the
    # ~25 KB filter must not cross the gh process boundary at all when jq can
    # read it from a file. The stub records every `gh api graphql` argv element;
    # neither the `--jq` flag nor any filter text may appear. TMPDIR is pinned
    # to a fresh dir so the temp-file cleanup is observable too.
    local argv_file="$BATS_TEST_TMPDIR/gh-argv" tmpd="$BATS_TEST_TMPDIR/tmpd"
    mkdir -p "$tmpd"
    export MERGE_GATES_STUB_ARGV_FILE="$argv_file"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    TMPDIR="$tmpd" run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [ -s "$argv_file" ]
    # Counted, not `! grep`: bats ignores a negated status anywhere but the
    # last line, which made these two assertions no-ops.
    [ "$(grep -cx -- '--jq' "$argv_file")" -eq 0 ]
    [ "$(grep -c 'selfImpOnly' "$argv_file")" -eq 0 ]
    grep -qx -- 'query=@.*' "$argv_file"
    # The subshell EXIT trap removed the staged filter (and gh stderr) files.
    [ -z "$(ls -A "$tmpd")" ]
}

@test "argv: a jq-less host falls back to gh --jq and still evaluates the gates" {
    # gh is the only hard dep (Windows hosts may lack jq), so the poll must keep
    # working through gh's bundled engine. Build a PATH with the stub gh plus the
    # few tools the poll and the stub use — and no jq. The stub's own --jq
    # emulation runs jq by absolute path, outside that PATH.
    local nojq="$BATS_TEST_TMPDIR/nojq" argv_file="$BATS_TEST_TMPDIR/gh-argv" b
    mkdir -p "$nojq"
    for b in bash cat date grep awk sed mktemp rm sleep tr head dirname; do
        ln -s "$(command -v "$b")" "$nojq/$b"
    done
    MERGE_GATES_STUB_JQ="$(command -v jq)"
    export MERGE_GATES_STUB_JQ
    export MERGE_GATES_STUB_ARGV_FILE="$argv_file"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    PATH="$STUB_BIN_DIR:$nojq" run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    grep -qx -- '--jq' "$argv_file"
}

@test "argv: a jq too old to run the filter (no IN/1) falls back to gh --jq instead of failing every poll" {
    # jq 1.5 is on PATH but lacks IN/1: picking it failed every poll and scored
    # the run GH_API_DOWN. The fake rejects any program that uses IN( — given
    # inline or through -f — the way jq 1.5 does, and runs everything else.
    local old="$BATS_TEST_TMPDIR/oldjq" argv_file="$BATS_TEST_TMPDIR/gh-argv" real_jq
    real_jq="$(command -v jq)"
    mkdir -p "$old"
    cat > "$old/jq" <<STUB
#!/usr/bin/env bash
prev=""
for a in "\$@"; do
    if [[ "\$a" == *"IN("* ]] || { [ "\$prev" = "-f" ] && grep -q 'IN(' "\$a" 2>/dev/null; }; then
        echo "jq: error: IN/1 is not defined at <top-level>, line 1:" >&2
        exit 3
    fi
    prev="\$a"
done
[ "\${1:-}" = "--version" ] && { echo "jq-1.5"; exit 0; }
exec "$real_jq" "\$@"
STUB
    chmod +x "$old/jq"
    export MERGE_GATES_STUB_JQ="$real_jq"
    export MERGE_GATES_STUB_ARGV_FILE="$argv_file"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    PATH="$old:$PATH" run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"cannot run the gate filter"* ]]
    [[ "$output" != *"gh failed"* ]]
    grep -qx -- '--jq' "$argv_file"
}

@test "argv: gh failure under the jq engine reports gh's own error, not a jq parse error" {
    # gh's stderr is kept off the pipe into jq, so a failed fetch surfaces the
    # gh message verbatim and keeps the gh-fail classification (retry, then
    # GH_API_DOWN) exactly as the `gh --jq` path did.
    export MERGE_GATES_STUB_GH_FAIL="stub network error"
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"gh failed (1/3): stub network error"* ]]
    [[ "$output" != *"parse error"* ]]
    [[ "$output" != *"GATES_PASSED"* ]]
}

@test "dedup WARN: silent on a cancelled older run of the All-checks-green aggregate" {
    # Every push / label / body edit cancels the aggregate's in-flight run
    # (cancel-in-progress), so a cross-suite CANCELLED twin of it sits on almost
    # every head. The gate skips the aggregate ($ctx), so the dedup WARN must
    # skip it too - otherwise it advises re-running a workflow the gate never reads.
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_dedup_rerun_pass.json" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","startedAt":"2026-05-22T12:00:00Z","checkSuite":{"createdAt":"2026-05-22T11:00:00Z"},"isRequired":true},
          {"__typename":"CheckRun","name":"All checks green (block-on-any-red)","conclusion":"CANCELLED","status":"COMPLETED","startedAt":"2026-05-22T11:05:00Z","checkSuite":{"createdAt":"2026-05-22T10:00:00Z"},"isRequired":false},
          {"__typename":"CheckRun","name":"All checks green (block-on-any-red)","conclusion":null,"status":"IN_PROGRESS","startedAt":"2026-05-22T12:05:00Z","checkSuite":{"createdAt":"2026-05-22T11:00:00Z"},"isRequired":false}]')"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" != *"blocking context from an older workflow run"* ]]
    rm -f "$f"
}

# ---------- CodeRabbit check run as the clean verdict (crRunClean, field 42) ----------

cr_run_fixture() {
    # Usage: cr_run_fixture <base fixture> <CodeRabbit CheckRun nodes JSON array>
    # Replaces the head rollup with a required green build plus the given
    # CodeRabbit check runs. The base fixture keeps its reviews and threads.
    local base="$1" runs="$2"
    fixture_override "$base" \
        "data.repository.pullRequest.commits.nodes.0.commit.statusCheckRollup.contexts.nodes" \
        "$(jq -cn --argjson r "$runs" '[{"__typename":"CheckRun","name":"build","conclusion":"SUCCESS","status":"COMPLETED","isRequired":true}] + $r')"
}

cr_run() {
    # Usage: cr_run <databaseId> <status> <conclusion|null> [app-slug] [completedAt]
    # completedAt defaults to long settled; pass "now" for a just-finished run.
    local done="${5:-2026-01-01T00:00:00Z}"
    [ "$done" = now ] && done="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    jq -cn --argjson id "$1" --arg s "$2" --argjson c "$3" --arg app "${4:-coderabbitai}" --arg d "$done" \
        '{"__typename":"CheckRun","name":"CodeRabbit","databaseId":$id,"status":$s,"conclusion":$c,"completedAt":$d,"isRequired":false,"checkSuite":{"createdAt":"2026-11-02T10:00:00Z","app":{"slug":$app}}}'
}

stale_no_header_fixture() {
    # A prior-commit CR review whose body has no Actionable header (CR's current
    # "Follow-up Comments" shape) -> STALE_UNKNOWN unless the head run is clean.
    fixture_override "$FIXTURES_DIR/merge_gates_cr_stale_clean.json" \
        "data.repository.pullRequest.reviews.nodes.0.body" '"## Follow-up Comments"'
}

@test "crRunClean: NONE + CodeRabbit check run SUCCESS on head -> pass now, no grace wait" {
    local f
    f="$(cr_run_fixture "$FIXTURES_DIR/merge_gates_pass.json" "[$(cr_run 125503922956 COMPLETED '"SUCCESS"')]")"
    export MERGE_GATES_CR_INSTALLED=true MERGE_GATES_CR_GRACE_POLLS=10
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"CodeRabbit: NONE+checkrun-clean"* ]]
    rm -f "$f"
}

@test "crRunClean: a SKIPPED, NEUTRAL, FAILURE, ACTION_REQUIRED or in-progress run is not clean" {
    local f run_json
    export MERGE_GATES_CR_INSTALLED=true MERGE_GATES_CR_GRACE_POLLS=10
    for run_json in "$(cr_run 9 COMPLETED '"SKIPPED"')" "$(cr_run 9 COMPLETED '"NEUTRAL"')" \
                    "$(cr_run 9 COMPLETED '"FAILURE"')" "$(cr_run 9 COMPLETED '"ACTION_REQUIRED"')" \
                    "$(cr_run 9 IN_PROGRESS null)"; do
        f="$(cr_run_fixture "$FIXTURES_DIR/merge_gates_pass.json" "[$run_json]")"
        set_fixture "$f"
        run poll_merge_gates org repo 1
        [[ "$output" != *"checkrun-clean"* ]]
        rm -f "$f"
    done
}

@test "crRunClean: a run that completed under 60 s ago has not settled -> no pass yet" {
    local f
    f="$(cr_run_fixture "$FIXTURES_DIR/merge_gates_pass.json" "[$(cr_run 9 COMPLETED '"SUCCESS"' coderabbitai now)]")"
    export MERGE_GATES_CR_INSTALLED=true MERGE_GATES_CR_GRACE_POLLS=10
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [[ "$output" != *"checkrun-clean"* ]]
    [[ "$output" != *"GATES_PASSED"* ]]
    rm -f "$f"
}

@test "crRunClean: a run with no completedAt is not clean" {
    local f r
    r="$(cr_run 9 COMPLETED '"SUCCESS"' | jq -c 'del(.completedAt)')"
    f="$(cr_run_fixture "$FIXTURES_DIR/merge_gates_pass.json" "[$r]")"
    export MERGE_GATES_CR_INSTALLED=true MERGE_GATES_CR_GRACE_POLLS=10
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [[ "$output" != *"checkrun-clean"* ]]
    rm -f "$f"
}

@test "crRunClean: a CodeRabbit-named run from another app is not clean" {
    local f
    f="$(cr_run_fixture "$FIXTURES_DIR/merge_gates_pass.json" "[$(cr_run 9 COMPLETED '"SUCCESS"' github-actions)]")"
    export MERGE_GATES_CR_INSTALLED=true MERGE_GATES_CR_GRACE_POLLS=10
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [[ "$output" != *"checkrun-clean"* ]]
    rm -f "$f"
}

@test "crRunClean: the newest run decides (an older SUCCESS under a newer FAILURE is not clean)" {
    local f
    f="$(cr_run_fixture "$FIXTURES_DIR/merge_gates_pass.json" \
        "[$(cr_run 125503922999 COMPLETED '"FAILURE"'),$(cr_run 125503922956 COMPLETED '"SUCCESS"')]")"
    export MERGE_GATES_CR_INSTALLED=true MERGE_GATES_CR_GRACE_POLLS=10
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [[ "$output" != *"checkrun-clean"* ]]
    rm -f "$f"
    f="$(cr_run_fixture "$FIXTURES_DIR/merge_gates_pass.json" \
        "[$(cr_run 125503922956 COMPLETED '"SKIPPED"'),$(cr_run 125503922999 COMPLETED '"SUCCESS"')]")"
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [[ "$output" == *"NONE+checkrun-clean"* ]]
    rm -f "$f"
}

@test "crRunClean: STALE review without an Actionable header + clean head run -> pass (the #2379 shape)" {
    local base f
    base="$(stale_no_header_fixture)"
    f="$(cr_run_fixture "$base" "[$(cr_run 9 COMPLETED '"SUCCESS"')]")"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"CodeRabbit: STALE+checkrun-clean"* ]]
    rm -f "$f" "$base"
}

@test "crRunClean: STALE + clean head run still blocks while a CR thread is open" {
    local base b2 f
    base="$(stale_no_header_fixture)"
    b2="$(fixture_override "$base" "data.repository.pullRequest.reviewThreads.nodes" \
        '[{"isResolved":false,"isOutdated":false,"comments":{"nodes":[{"author":{"login":"coderabbitai[bot]","__typename":"Bot"},"commit":{"oid":"headSHAOLD"}}]}}]')"
    f="$(cr_run_fixture "$b2" "[$(cr_run 9 COMPLETED '"SUCCESS"')]")"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -ne 0 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" != *"checkrun-clean"* ]]
    rm -f "$f" "$b2" "$base"
}

@test "crRunClean: STALE + a non-clean head run stays STALE_UNKNOWN (block)" {
    local base f
    base="$(stale_no_header_fixture)"
    f="$(cr_run_fixture "$base" "[$(cr_run 9 COMPLETED '"ACTION_REQUIRED"')]")"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"STALE_UNKNOWN"* ]]
    rm -f "$f" "$base"
}

@test "crRunClean: a head review with findings still blocks despite a clean run" {
    local f
    f="$(fixture_override "$FIXTURES_DIR/merge_gates_cr_stale_clean.json" "data.repository.pullRequest.reviews.nodes.0.commit.oid" '"headSHAcleanNew"')"
    local b2
    b2="$(fixture_override "$f" "data.repository.pullRequest.reviews.nodes.0.body" '"**Actionable comments posted: 2**"')"
    local f3
    f3="$(cr_run_fixture "$b2" "[$(cr_run 9 COMPLETED '"SUCCESS"')]")"
    export MERGE_GATES_CR_INSTALLED=true
    set_fixture "$f3"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"COMMENTED (2 actionable — block)"* ]]
    rm -f "$f" "$b2" "$f3"
}

@test "STALE auto-nudge is off by default (no @coderabbitai review post)" {
    grep -qF 'local STALE_REREVIEW_POLLS="${MERGE_GATES_STALE_REREVIEW_POLLS:-0}"' "$REPO_ROOT/agents/scripts/core/merge-gates.sh"
    local base
    base="$(stale_no_header_fixture)"
    export MERGE_GATES_CR_INSTALLED=true
    export MERGE_GATES_PRIOR_STALE_HEAD="$(jq -r '.data.repository.pullRequest.headRefOid' "$base")"
    export MERGE_GATES_PRIOR_STALE_STREAK=50
    export MERGE_GATES_STUB_COMMENT_COUNTER="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/cr-nudge-${BATS_TEST_NUMBER}"
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER"
    set_fixture "$base"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [ ! -s "$MERGE_GATES_STUB_COMMENT_COUNTER" ]
    rm -f "$MERGE_GATES_STUB_COMMENT_COUNTER" "$base"
    unset MERGE_GATES_PRIOR_STALE_HEAD MERGE_GATES_PRIOR_STALE_STREAK
}

# ---------- Plan CI-proof gate (merge-gates.d/30-plan-proof.sh) ----------
# A plan this PR adds `CI: "<check>" green on this PR` to names a proof; when
# that check SKIPPED (or never ran) on the head, the proof never ran and a
# skipped check reads as a pass everywhere else. The fixture's other gates are
# all green (merge_gates_pass.json), so each case isolates this gate. The file
# list and check-run stubs run the script's real --jq over API-shaped JSON.

# _pp_plan [extra line…] — write the plan the stub serves as the head copy:
#   line 3  ## Verification
#   line 5  - CI: "Sanitizer (UBSan via Clang)" green on this PR.
#   line 7  ## Verification (actual)
#   line 8  - CI: "Recorded check" green on this PR.
_pp_plan() {
    local f="$BATS_TEST_TMPDIR/plan.md"
    printf '%s\n' '# Plan' '' '## Verification' '' \
        '- CI: "Sanitizer (UBSan via Clang)" green on this PR.' '' \
        '## Verification (actual)' '- CI: "Recorded check" green on this PR.' > "$f"
    export MERGE_GATES_STUB_PLAN_FILE="$f"
}

# _pp_file <path> <changes> [<patch>] — a one-entry pulls/<n>/files response;
# no <patch> argument → the entry has no `patch` key at all (as the API sends a
# pure rename or an oversized diff).
_pp_file() {
    if [ "$#" -ge 3 ]; then
        MERGE_GATES_STUB_PR_FILES_JSON="$(jq -nc --arg f "$1" --argjson c "$2" --arg p "$3" \
            '[{filename: $f, status: "modified", changes: $c, patch: $p}]')"
    else
        MERGE_GATES_STUB_PR_FILES_JSON="$(jq -nc --arg f "$1" --argjson c "$2" \
            '[{filename: $f, status: (if $c == 0 then "renamed" else "modified" end), changes: $c}]')"
    fi
    export MERGE_GATES_STUB_PR_FILES_JSON
}

# _pp_runs <conclusion…> — the UBSan proof's runs on the head, one per argument.
_pp_runs() {
    MERGE_GATES_STUB_PROOF_RUNS_JSON="$(printf '%s\n' "$@" | jq -Rsc \
        '{"Sanitizer (UBSan via Clang)": (split("\n") | map(select(length > 0)) | map({conclusion: .}))}')"
    export MERGE_GATES_STUB_PROOF_RUNS_JSON
}

# The patch that adds line 5 (the UBSan proof line).
PP_ADD5=$'@@ -4,0 +5 @@\n+- CI: "Sanitizer (UBSan via Clang)" green on this PR.'
PP_PLAN="docs/plans/active/lane-change.md"

@test "plan-proof: added proof line whose check SKIPPED on the head -> BLOCK at once, no pass" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    export MERGE_GATES_MAX_POLLS=3
    _pp_plan; _pp_file "$PP_PLAN" 1 "$PP_ADD5"; _pp_runs skipped
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"BLOCK: plan CI-proof skipped"* ]]
    [[ "$output" == *"$PP_PLAN"': "Sanitizer (UBSan via Clang)" (skipped)'* ]]
    # Final for the head: one poll, not MAX_POLLS.
    [ "$(grep -c '^Poll ' <<<"$output")" -eq 1 ]
}

@test "plan-proof: the named check succeeded on the head -> GATES_PASSED" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    _pp_plan; _pp_file "$PP_PLAN" 1 "$PP_ADD5"; _pp_runs success
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
}

@test "plan-proof: several runs of the name pass when any one ran, block when all skipped" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    _pp_plan; _pp_file "$PP_PLAN" 1 "$PP_ADD5"
    _pp_runs skipped success
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    _pp_runs success skipped
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    _pp_runs skipped skipped
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
}

@test "plan-proof: no run of the named check on the head -> BLOCK (absent)" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    _pp_plan; _pp_file "$PP_PLAN" 1 "$PP_ADD5"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *'"Sanitizer (UBSan via Clang)" (absent)'* ]]
}

@test "plan-proof: a commit-status context of that name counts as having run" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    _pp_plan; _pp_file "$PP_PLAN" 1 "$PP_ADD5"
    export MERGE_GATES_STUB_STATUS_CONTEXTS=$'other/context\nSanitizer (UBSan via Clang)'
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
}

@test "plan-proof: plan-proof-out-of-band downgrades to WARN and lands in GATE_SNAPSHOT" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    _pp_plan; _pp_file "$PP_PLAN" 1 "$PP_ADD5"; _pp_runs skipped
    export MERGE_GATES_STUB_LABELS=$'cr-out-of-band\nplan-proof-out-of-band'
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"WARN: plan-proof-out-of-band waives the plan CI-proof gate"* ]]
    grep -q '^GATE_SNAPSHOT cr_override=0 downgraded=.*Plan CI-proof: Sanitizer (UBSan via Clang)' <<<"$output"
}

@test "plan-proof: several waived proofs are each prefixed in GATE_SNAPSHOT" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    local f="$BATS_TEST_TMPDIR/plan.md"
    printf '%s\n' '## Verification' '- CI: "A, one" green on this PR; CI: "B" green on this PR.' > "$f"
    export MERGE_GATES_STUB_PLAN_FILE="$f"
    _pp_file "$PP_PLAN" 1 $'@@ -0,0 +1,2 @@\n+## Verification\n+- CI: "A, one" green on this PR; CI: "B" green on this PR.'
    export MERGE_GATES_STUB_LABELS=plan-proof-out-of-band
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    grep -q '^GATE_SNAPSHOT .*downgraded=.*Plan CI-proof: A, one, Plan CI-proof: B' <<<"$output"
}

@test "plan-proof: every proof on one line is checked, not only the last" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    local f="$BATS_TEST_TMPDIR/plan.md"
    printf '%s\n' '## Verification' '- CI: "Sanitizer (UBSan via Clang)" green on this PR; CI: "Other" green on this PR.' > "$f"
    export MERGE_GATES_STUB_PLAN_FILE="$f"
    _pp_file "$PP_PLAN" 1 $'@@ -0,0 +1,2 @@\n+## Verification\n+- CI: "Sanitizer (UBSan via Clang)" green on this PR; CI: "Other" green on this PR.'
    MERGE_GATES_STUB_PROOF_RUNS_JSON='{"Sanitizer (UBSan via Clang)":[{"conclusion":"skipped"}],"Other":[{"conclusion":"success"}]}'
    export MERGE_GATES_STUB_PROOF_RUNS_JSON
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *'"Sanitizer (UBSan via Clang)" (skipped)'* ]]
}

@test "plan-proof: a fenced code block neither ends the section nor counts as a proof" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    local f="$BATS_TEST_TMPDIR/plan.md"
    printf '%s\n' '## Verification' '```' '## not a heading' '- CI: "Fenced example" green on this PR.' '```' \
        '- CI: "Sanitizer (UBSan via Clang)" green on this PR.' > "$f"
    export MERGE_GATES_STUB_PLAN_FILE="$f"
    _pp_file "$PP_PLAN" 9; _pp_runs skipped
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *'"Sanitizer (UBSan via Clang)" (skipped)'* ]]
    [[ "$output" != *"Fenced example"* ]]
}

@test "plan-proof: an unchanged proof line is not re-checked (the PR edits another line)" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    _pp_plan; _pp_file "$PP_PLAN" 2 $'@@ -1 +1 @@\n-# Old title\n+# Plan'; _pp_runs skipped
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
}

@test "plan-proof: a pure rename (no patch key, 0 changes) and a deletion-only patch prove nothing" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    _pp_plan; _pp_runs skipped
    _pp_file "docs/plans/shipped/lane-change.md" 0
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    _pp_file "docs/plans/shipped/lane-change.md" 1 $'@@ -9 +8,0 @@\n-- an old line'
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
}

@test "plan-proof: a plan the API sends no patch for but that changed is read whole" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    _pp_plan; _pp_file "$PP_PLAN" 4000; _pp_runs skipped
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"BLOCK: plan CI-proof skipped"* ]]
    # Only ## Verification counts, even when read whole: the (actual) line's
    # "Recorded check" is never looked up, so it is not reported absent.
    [[ "$output" != *"Recorded check"* ]]
}

@test "plan-proof: files outside docs/plans/{active,shipped}/*.md are not read" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    _pp_plan; _pp_runs skipped
    local p
    for p in docs/plans/active/sub/lane-change.md docs/notes/lane-change.md docs/plans/deferred/lane-change.md; do
        _pp_file "$p" 9
        run poll_merge_gates org repo 1
        [ "$status" -eq 0 ] || { echo "read $p" >&2; return 1; }
    done
}

@test "plan-proof: an unreadable file list holds the poll (no GATES_PASSED)" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    export MERGE_GATES_STUB_PR_FILES_JSON=fail
    run poll_merge_gates org repo 1
    [ "$status" -ne 0 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" == *"plan CI-proof gate could not decide (the PR's file list could not be read)"* ]]
}

@test "plan-proof: an unreadable plan copy or check lookup holds the poll" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    _pp_file "$PP_PLAN" 1 "$PP_ADD5"
    run poll_merge_gates org repo 1
    [ "$status" -ne 0 ]
    [[ "$output" == *"could not decide (the head copy of $PP_PLAN could not be read)"* ]]
    _pp_plan
    export MERGE_GATES_STUB_PROOF_RUNS_JSON=fail
    run poll_merge_gates org repo 1
    [ "$status" -ne 0 ]
    [[ "$output" == *'could not decide (the check runs for "Sanitizer (UBSan via Clang)" ('"$PP_PLAN"') could not be read)'* ]]
}

@test "plan-proof: plan-proof-out-of-band also waives an undecidable gate" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    export MERGE_GATES_STUB_PR_FILES_JSON=fail
    export MERGE_GATES_STUB_LABELS=plan-proof-out-of-band
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"GATES_PASSED"* ]]
    [[ "$output" == *"plan-proof-out-of-band waives the plan CI-proof gate"* ]]
    # The waived undecidable gate is on the ledger, not a moot override.
    grep -q "^GATE_SNAPSHOT .*downgraded=.*Plan CI-proof: undecided (the PR's file list could not be read)" <<<"$output"
}

@test "plan-proof: an unreadable plan does not hide a skipped proof in another plan" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    _pp_plan; _pp_runs skipped
    MERGE_GATES_STUB_PR_FILES_JSON="$(jq -nc --arg p "$PP_ADD5" '[
        {filename: "docs/plans/active/huge.md", status: "modified", changes: 9000},
        {filename: "docs/plans/active/lane-change.md", status: "modified", changes: 1, patch: $p}]')"
    export MERGE_GATES_STUB_PR_FILES_JSON
    export MERGE_GATES_STUB_PLAN_UNREADABLE=huge.md
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"BLOCK: plan CI-proof skipped"* ]]
    [[ "$output" == *"$PP_PLAN"': "Sanitizer (UBSan via Clang)" (skipped)'* ]]
    [[ "$output" == *"Also undecided: the head copy of docs/plans/active/huge.md could not be read"* ]]
    # Waived, both land in GATE_SNAPSHOT.
    export MERGE_GATES_STUB_LABELS=plan-proof-out-of-band
    run poll_merge_gates org repo 1
    [ "$status" -eq 0 ]
    grep -q '^GATE_SNAPSHOT .*downgraded=.*Plan CI-proof: Sanitizer (UBSan via Clang), Plan CI-proof: undecided (the head copy of docs/plans/active/huge.md could not be read)' <<<"$output"
}

@test "plan-proof: a fence that never closes is ignored, so it hides no proof" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    local f="$BATS_TEST_TMPDIR/plan.md"
    printf '%s\n' '## Verification' '  ```bash' '- CI: "Sanitizer (UBSan via Clang)" green on this PR.' > "$f"
    export MERGE_GATES_STUB_PLAN_FILE="$f"
    _pp_file "$PP_PLAN" 9; _pp_runs skipped
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
    [[ "$output" == *'"Sanitizer (UBSan via Clang)" (skipped)'* ]]
}

@test "plan-proof: a failed commit-status read holds the poll, it is not a final 'never ran' block" {
    # No check run of the name, and the statuses fallback errors: undecided (rc 2,
    # retried), never the rc-1 skip that ends the poll naming the wrong cause.
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    export MERGE_GATES_MAX_POLLS=2
    _pp_plan; _pp_file "$PP_PLAN" 1 "$PP_ADD5"
    export MERGE_GATES_STUB_STATUS_CONTEXTS=fail
    run poll_merge_gates org repo 1
    [ "$status" -ne 0 ]
    [[ "$output" != *"GATES_PASSED"* ]]
    [[ "$output" != *"BLOCK: plan CI-proof skipped"* ]]
    [[ "$output" == *'could not decide (the commit statuses for "Sanitizer (UBSan via Clang)" ('"$PP_PLAN"') could not be read)'* ]]
    # Held, so the poller polled again rather than stopping at once.
    [ "$(grep -c '^Poll ' <<<"$output")" -eq 2 ]
}

@test "plan-proof: the _*.md meta-files in docs/plans/ are not plans" {
    set_fixture "$FIXTURES_DIR/merge_gates_pass.json"
    _pp_plan; _pp_runs skipped
    local p
    for p in docs/plans/active/_plan-template.md docs/plans/active/_plan-locks.generated.md docs/plans/shipped/_index.md; do
        _pp_file "$p" 1 "$PP_ADD5"
        run poll_merge_gates org repo 1
        [ "$status" -eq 0 ] || { echo "read $p as a plan" >&2; return 1; }
        [[ "$output" == *"GATES_PASSED"* ]]
    done
    # Control: the same proof in a real plan still blocks.
    _pp_file "$PP_PLAN" 1 "$PP_ADD5"
    run poll_merge_gates org repo 1
    [ "$status" -eq 1 ]
}

@test "plan-proof helper: _mg_planproof_added_lines numbers only the added head-side lines" {
    run _mg_planproof_added_lines <<< $'@@ -1,3 +1,4 @@\n context\n-gone\n+new two\n+new three\n context\n\\ No newline at end of file\n@@ -10 +11,2 @@\n+eleven\n twelve'
    [ "$status" -eq 0 ]
    [ "$output" = " 2 3 11 " ]
}

@test "plan-proof helper: _mg_planproof_uri_path encodes everything outside the unreserved set and /" {
    run _mg_planproof_uri_path 'docs/plans/active/a b#?%é.md'
    [ "$output" = 'docs/plans/active/a%20b%23%3F%25%C3%A9.md' ]
}
