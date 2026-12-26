#!/usr/bin/env bats
# tests/bats/safe_admin_merge.bats
# ----------------------------------------------------------------------------
# Bats tests for agents/scripts/core/safe-admin-merge.sh — the admin-merge guard
# that makes the green assertion an EXIT CODE (preventing gate for the #1180
# escape, postmortems.md 2026-06-13).
#
# Stubs `gh` on PATH (records the merge invocation to a sentinel file) and feeds
# synthetic rollups via SAFE_ADMIN_MERGE_STUB_ROLLUP so no live PR is touched.
# Requires: bash, jq (on PATH), bats.
# ----------------------------------------------------------------------------

# Empty until set: teardown deletes it, also when setup skips or fails.
STUB_BIN_DIR=""

setup() {
    # The host config's plan_locks.generated_paths must not leak in: no lock can hold a
    # path listed there, so a test's locked file would stop colliding.
    export LTC_GENERATED_OVERRIDE=""
    REPO_ROOT="$(git rev-parse --show-toplevel)"
    export REPO_ROOT
    SCRIPT="$REPO_ROOT/agents/scripts/core/safe-admin-merge.sh"
    export SCRIPT

    # Fixed required-context set so tests are independent of project.config.json.
    export SAFE_ADMIN_MERGE_REQUIRED_CONTEXTS=$'Windows + MSVC\nTest-delta gate'

    # Isolate the CI-blocker cases from the CodeRabbit-completion gate: default it
    # OFF here so a green rollup with no CodeRabbit row still merges. The dedicated
    # CR tests below flip SAFE_ADMIN_MERGE_CR_INSTALLED=true to exercise the gate.
    export SAFE_ADMIN_MERGE_CR_INSTALLED=false

    # Pin the grace-backstop inputs too: an ambient SAFE_ADMIN_MERGE_CR_GRACE_EXPIRED=true
    # would silently flip BLOCK-path tests to PASS, and a stray _GRACE_MINUTES would
    # perturb the date math. Keep the host environment out of these tests.
    export SAFE_ADMIN_MERGE_CR_GRACE_EXPIRED=false
    unset SAFE_ADMIN_MERGE_CR_GRACE_MINUTES

    # Stub gh — records `gh pr merge ...` to $MERGE_SENTINEL so a test can assert
    # the merge fired (or did NOT). Any other gh call is a no-op success.
    STUB_BIN_DIR="$(mktemp -d)"
    export STUB_BIN_DIR
    # Never let a test append to the repo's real ledger — the merge-success
    # tests otherwise rely only on the gh stub failing `pr view` (indirect).
    export MERGE_SNAPSHOT_LEDGER="$STUB_BIN_DIR/ledger.jsonl"
    MERGE_SENTINEL="$STUB_BIN_DIR/merge-fired"
    export MERGE_SENTINEL
    cat > "$STUB_BIN_DIR/gh" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "pr" ] && [ "$2" = "merge" ]; then
    printf '%s\n' "$*" >> "${MERGE_SENTINEL:?}"
    exit 0
fi
# `gh pr diff <pr> --repo <o/r> --name-only`, modelled on gh's header parse.
# The stale-red Plan-lock re-check reads pulls/<n>/files instead, served below
# from the same $SAM_STUB_PR_DIFF (unset → no output / []).
if [ "$1" = "pr" ] && [ "$2" = "diff" ]; then
    if [ -n "${SAM_STUB_PR_DIFF:-}" ]; then   # gh keeps what follows the last " b/"
        while IFS= read -r _n; do _h="a/$_n b/$_n"; printf '%s\n' "${_h##* b/}"; done <<< "$SAM_STUB_PR_DIFF"
    fi
    exit 0
fi
# The re-check reads why the red Plan-lock run failed: its run id, then its
# annotation messages ($SAM_STUB_ANNOTATIONS; unset → unreadable).
if [ "$1" = "api" ]; then
    # The plan CI-proof gate (merge-gates.sh _mg_plan_proof_verdict). The file list
    # and the check-run lookup run the caller's real --jq over API-shaped JSON:
    #   SAM_STUB_PR_FILES_JSON   pulls/<n>/files array (unset → []; "fail" → error)
    #   SAM_STUB_PLAN_FILE       local file served as every plan's head copy
    #   SAM_STUB_PROOF_RUNS_JSON check name → check-run array ("fail" → error)
    _filter=""; _prev=""
    for _a in "$@"; do
        if [ "$_prev" = "--jq" ]; then _filter="$_a"; break; fi
        _prev="$_a"
    done
    _proof_name=""
    for _a in "$@"; do
        case "$_a" in check_name=*) _proof_name="${_a#check_name=}" ;; esac
    done
    case "$2" in
        */pulls/*/files*)
            case "$_filter" in
                *@tsv*) ;;   # the plan CI-proof gate's list (below)
                *.filename*@base64*)   # the re-check's list: $SAM_STUB_PR_DIFF, true names
                    if [ -n "${SAM_STUB_PR_DIFF:-}" ]; then
                        printf '%s\n' "$SAM_STUB_PR_DIFF" | jq -R . | jq -s 'map({filename: .})'
                    else
                        printf '[]'
                    fi | jq -r "$_filter"; exit $? ;;
            esac
            [ "${SAM_STUB_PR_FILES_JSON:-}" = fail ] && exit 1
            printf '%s' "${SAM_STUB_PR_FILES_JSON:-[]}" | jq -r "$_filter"; exit $? ;;
        */contents/docs/plans/*)
            [ -n "${SAM_STUB_PLAN_FILE:-}" ] || exit 1
            base64 < "$SAM_STUB_PLAN_FILE"; exit 0 ;;
        */commits/*/statuses*) exit 0 ;;
    esac
    if [ -n "$_proof_name" ]; then
        [ "${SAM_STUB_PROOF_RUNS_JSON:-}" = fail ] && exit 1
        printf '%s' "${SAM_STUB_PROOF_RUNS_JSON:-{\}}" \
            | jq --arg n "$_proof_name" '{check_runs: (.[$n] // [])}' | jq -r "$_filter"; exit $?
    fi
    case "$2" in
        */commits/*/check-runs*)
            # The stale-green note's read: $SAM_STUB_PLANLOCK_GREEN_SINCE is the
            # gate run's start (epoch; unset → no such run).
            case "$_filter" in *fromdateiso8601*) printf '%s\n' "${SAM_STUB_PLANLOCK_GREEN_SINCE:-}"; exit 0 ;; esac
            echo 4242; exit 0 ;;
        */check-runs/*/annotations*)
            [ -n "${SAM_STUB_ANNOTATIONS+x}" ] || exit 1
            printf '%s\n' "$SAM_STUB_ANNOTATIONS"; exit 0 ;;
    esac
fi
# `gh pr view` should never be reached when SAFE_ADMIN_MERGE_STUB_ROLLUP is set;
# fail loudly if it is, so a test that forgets the stub can't pass silently.
if [ "$1" = "pr" ] && [ "$2" = "view" ]; then
    echo "stub gh: unexpected 'gh pr view' (rollup stub not set)" >&2
    exit 1
fi
exit 0
STUB
    chmod +x "$STUB_BIN_DIR/gh"
    export PATH="$STUB_BIN_DIR:$PATH"
}

teardown() {
    rm -rf "$STUB_BIN_DIR"
    unset SAM_STUB_PR_DIFF LTC_ROWS_OVERRIDE SAM_STUB_ANNOTATIONS SAM_STUB_PLANLOCK_GREEN_SINCE \
        SAM_STUB_PR_FILES_JSON SAM_STUB_PLAN_FILE SAM_STUB_PROOF_RUNS_JSON
}

# A green rollup: every required + allow-listed check SUCCESS.
green_rollup() {
    cat <<'JSON'
{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[],"statusCheckRollup":[
  {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
  {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"},
  {"__typename":"CheckRun","name":"Bucket-C (ImGui Test Engine)","status":"COMPLETED","conclusion":"SUCCESS"},
  {"__typename":"CheckRun","name":"Coverage","status":"COMPLETED","conclusion":"SUCCESS"}]}
JSON
}

# ----------------------------------------------------------------------------

@test "--selftest passes (26/26) and dogfoods the gate" {
    run bash "$SCRIPT" --selftest
    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS — safe-admin-merge --selftest (26/26)"* ]]
}

@test "dedup-to-latest: older CANCELLED run with a newer SUCCESS run reads GREEN (exit 0, merge fires)" {
    # A check name can appear twice when a job is re-run: an older CANCELLED run
    # (e.g. doc-validation cancelled by a body-edit re-trigger) plus a newer
    # SUCCESS run. The guard must dedup to the latest run BEFORE judging red/green,
    # so the stale CANCELLED row does not falsely veto a check whose re-run is
    # green. Required + allow-listed checks all green on their LATEST run.
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[],"statusCheckRollup":[
      {"__typename":"CheckRun","name":"Coverage","status":"COMPLETED","conclusion":"CANCELLED","startedAt":"2026-06-20T10:00:00Z","completedAt":"2026-06-20T10:05:00Z"},
      {"__typename":"CheckRun","name":"Coverage","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-20T11:00:00Z","completedAt":"2026-06-20T11:05:00Z"},
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"}]}'
    run bash "$SCRIPT" 1180
    [ "$status" -eq 0 ]
    [ -f "$MERGE_SENTINEL" ]
}

@test "dedup-to-latest: older SUCCESS with a newer FAILURE still REFUSES (exit 1, no merge)" {
    # Dedup must keep the NEWEST run, not flip a real failure green by picking the
    # wrong one: an older SUCCESS plus a newer FAILURE on the same check blocks.
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[],"statusCheckRollup":[
      {"__typename":"CheckRun","name":"Coverage","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-20T10:00:00Z","completedAt":"2026-06-20T10:05:00Z"},
      {"__typename":"CheckRun","name":"Coverage","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-06-20T11:00:00Z","completedAt":"2026-06-20T11:05:00Z"},
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"}]}'
    run bash "$SCRIPT" 1180
    [ "$status" -eq 1 ]
    [[ "$output" == *"Coverage"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "a RED Bucket-C BLOCKS (block-on-any-red flip; was the 2026-06-15 advisory era)" {
    # HISTORY: `Bucket-` was dropped from the allow-list 2026-06-15 while the
    # Mesa-GL lanes could not boot the CI exe, and this test pinned "a RED
    # Bucket-C must NOT block". The all-gates-blocking flip re-arms it as the
    # REFUSES test the old comment promised: the lanes are genuinely green, the
    # blocking scope is every non-advisory-named check, so a red Bucket-C gates
    # the admin-merge like any other check. Required check kept green so
    # Bucket-C is the sole red.
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[],"statusCheckRollup":[
      {"__typename":"CheckRun","name":"Bucket-C (ImGui Test Engine)","status":"COMPLETED","conclusion":"FAILURE"},
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"}]}'
    run bash "$SCRIPT" 1180
    [ "$status" -eq 1 ]
    [[ "$output" == *"Bucket-C"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "REFUSES on a RED required StatusContext (exit 1, no merge)" {
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"FAILURE"}]}'
    run bash "$SCRIPT" 1180
    [ "$status" -eq 1 ]
    [[ "$output" == *"Windows + MSVC"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "REFUSES on a PENDING allow-listed check (exit 1, no merge)" {
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[],"statusCheckRollup":[
      {"__typename":"CheckRun","name":"Sanitizer","status":"IN_PROGRESS","conclusion":null},
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"}]}'
    run bash "$SCRIPT" 1180
    [ "$status" -eq 1 ]
    [[ "$output" == *"Sanitizer"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "ALLOWS a stale-BLOCKED-all-green PR and fires the admin-merge (exit 0)" {
    export SAFE_ADMIN_MERGE_STUB_ROLLUP="$(green_rollup)"
    run bash "$SCRIPT" 1180
    [ "$status" -eq 0 ]
    [[ "$output" == *"GREEN"* ]]
    [ -f "$MERGE_SENTINEL" ]
    run cat "$MERGE_SENTINEL"
    [[ "$output" == *"pr merge 1180 --squash --admin"* ]]
}

@test "an advisory RED check does NOT block (exit 0, merge fires)" {
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"},
      {"__typename":"CheckRun","name":"Duplication scanner (advisory)","status":"COMPLETED","conclusion":"FAILURE"}]}'
    run bash "$SCRIPT" 1180
    [ "$status" -eq 0 ]
    [ -f "$MERGE_SENTINEL" ]
}

@test "an arbitrary non-required RED check BLOCKS (block-on-any-red flip)" {
    # Was "does NOT block" under the curated allow-list era. Under
    # block-on-any-red every non-advisory-named red gates the admin-merge; the
    # advisory-NAME escape keeps its own does-NOT-block test above.
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"},
      {"__typename":"CheckRun","name":"some-random-non-required","status":"COMPLETED","conclusion":"FAILURE"}]}'
    run bash "$SCRIPT" 1180
    [ "$status" -eq 1 ]
    [[ "$output" == *"some-random-non-required"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "perf-out-of-band does NOT waive a RED Perf PR-fast (stale-override guard: exit 1, no merge)" {
    # merge-pipeline-01: tests-/perf-out-of-band are label-reactive (their
    # workflows re-run on `labeled` and self-report green); this guard has no
    # label-event timestamps, so waiving a red run here would re-open the
    # pre-label-run race. The red blocks until the re-run goes green.
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[{"name":"perf-out-of-band"}],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"},
      {"__typename":"CheckRun","name":"Perf PR-fast (windows-2022)","status":"COMPLETED","conclusion":"FAILURE"}]}'
    run bash "$SCRIPT" 1180
    [ "$status" -eq 1 ]
    [[ "$output" == *"Perf PR-fast"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "intent-out-of-band still downgrades a RED Intent section (label-blind workflow: exit 0, merge fires)" {
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[{"name":"intent-out-of-band"}],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"},
      {"__typename":"CheckRun","name":"Intent section","status":"COMPLETED","conclusion":"FAILURE"}]}'
    run bash "$SCRIPT" 1180
    [ "$status" -eq 0 ]
    [ -f "$MERGE_SENTINEL" ]
}

# plan-lock-out-of-band parity with the poller (merge-gates.sh): the label is
# honoured only with a plan-lock-disposition, and a red the poller's own
# re-check finds stale is refused. LTC_ROWS_OVERRIDE injects the lock table
# (branch<TAB>epoch<TAB>slug<TAB>path); the gh stub serves the PR diff.
planlock_rollup() {
    # Usage: planlock_rollup <labels JSON> [<body>]
    jq -nc --argjson labels "$1" --arg body "${2:-}" '{
        state: "OPEN", labels: $labels, body: $body,
        url: "https://github.com/o/r/pull/2300",
        headRefName: "feat/planlock", headRefOid: "abc123",
        statusCheckRollup: [
          {__typename: "StatusContext", context: "Windows + MSVC", state: "SUCCESS"},
          {__typename: "StatusContext", context: "Test-delta gate", state: "SUCCESS"},
          {__typename: "CheckRun", name: "Plan-lock gate", status: "COMPLETED", conclusion: "FAILURE"}]}'
}

@test "plan-lock-out-of-band ALONE does NOT downgrade a RED Plan-lock gate (disposition required: exit 1, no merge)" {
    SAFE_ADMIN_MERGE_STUB_ROLLUP="$(planlock_rollup '[{"name":"plan-lock-out-of-band"}]')"
    export SAFE_ADMIN_MERGE_STUB_ROLLUP
    run bash "$SCRIPT" 2300
    [ "$status" -eq 1 ]
    [[ "$output" == *"Plan-lock gate"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "plan-lock-out-of-band + a <reason> placeholder body line is not a disposition (exit 1, no merge)" {
    SAFE_ADMIN_MERGE_STUB_ROLLUP="$(planlock_rollup '[{"name":"plan-lock-out-of-band"}]' \
        "plan-lock-disposition:<reason>")"
    export SAFE_ADMIN_MERGE_STUB_ROLLUP
    run bash "$SCRIPT" 2300
    [ "$status" -eq 1 ]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "plan-lock-out-of-band + disposition naming the slug of a LIVE collision on re-check downgrades (exit 0, merge fires)" {
    local rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'claude/other-branch\t%s\tlive-lock\tdocs/plans/INDEX.md\n' "$(date -u +%s)" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows" SAM_STUB_PR_DIFF="docs/plans/INDEX.md"
    SAFE_ADMIN_MERGE_STUB_ROLLUP="$(planlock_rollup '[{"name":"plan-lock-out-of-band"},{"name":"plan-lock-disposition:live-lock:coordinated"}]')"
    export SAFE_ADMIN_MERGE_STUB_ROLLUP
    run bash "$SCRIPT" 2300
    [ "$status" -eq 0 ]
    [[ "$output" != *"stale red"* ]]
    [ -f "$MERGE_SENTINEL" ]
}

@test "a green Plan-lock gate older than a lock on this PR's files warns by slug and still merges" {
    local rows="$BATS_TEST_TMPDIR/lock-rows" now
    now="$(date -u +%s)"
    printf 'claude/other-branch\t%s\tnewer-lock\tdocs/plans/INDEX.md\n' "$now" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows" SAM_STUB_PR_DIFF="docs/plans/INDEX.md"
    export SAM_STUB_PLANLOCK_GREEN_SINCE="$((now - 3600))"
    SAFE_ADMIN_MERGE_STUB_ROLLUP="$(green_rollup | jq -c '.headRefName = "claude/mine"')"
    export SAFE_ADMIN_MERGE_STUB_ROLLUP
    run bash "$SCRIPT" 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARN: Plan-lock gate: its green is older than plan-lock(s) newer-lock "* ]]
    [ -f "$MERGE_SENTINEL" ]
}

@test "plan-lock-out-of-band + disposition over a STALE red (lock aged out) is REFUSED (exit 1, no merge)" {
    local rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'claude/other-branch\t%s\taged-out\tdocs/plans/INDEX.md\n' \
        "$(( $(date -u +%s) - 20 * 24 * 3600 ))" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows" SAM_STUB_PR_DIFF="docs/plans/INDEX.md"
    # The red the gate posted was a collision (its annotation) — the only kind
    # of red a clean re-check can call stale.
    export SAM_STUB_ANNOTATIONS="plan-lock-gate: 'docs/plans/INDEX.md' overlaps the write set of plan-lock 'aged-out', held by a different branch."
    SAFE_ADMIN_MERGE_STUB_ROLLUP="$(planlock_rollup '[{"name":"plan-lock-out-of-band"}]' \
        $'## Intent\nx\n\nplan-lock-disposition: crossed aged-out (orphaned lock)\n')"
    export SAFE_ADMIN_MERGE_STUB_ROLLUP
    run bash "$SCRIPT" 2300
    [ "$status" -eq 1 ]
    [[ "$output" == *"stale red — re-run"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "plan-lock-out-of-band + disposition with re-check inputs unavailable and an infra-only red -> WARN, downgrade stands (exit 0)" {
    # No PR diff: the re-check cannot run, so the red run's annotations supply
    # the slug set. An infrastructure-only red names no slug, so a disposition
    # saying why stands (the poller's documented escape for an infra red).
    export SAM_STUB_ANNOTATIONS="plan-lock-gate: origin/develop does not resolve (shallow checkout or a missing 'git fetch origin develop')."
    SAFE_ADMIN_MERGE_STUB_ROLLUP="$(planlock_rollup '[{"name":"plan-lock-out-of-band"},{"name":"plan-lock-disposition:refs-locks-fetch-broken-in-ci"}]')"
    export SAFE_ADMIN_MERGE_STUB_ROLLUP
    run bash "$SCRIPT" 2300
    [ "$status" -eq 0 ]
    [[ "$output" == *"could not re-evaluate the Plan-lock gate red"* ]]
    [ -f "$MERGE_SENTINEL" ]
}

# The poller's per-slug disposition rule on the admin path: every lock slug the
# gate reports as colliding must be named by a plan-lock-disposition.
planlock_two_lock_rows() {
    local rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'claude/a\t%s\tdocs-index\tdocs/plans/INDEX.md\nclaude/b\t%s\tagents-core\tagents/core/\n' \
        "$(date -u +%s)" "$(date -u +%s)" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows" SAM_STUB_PR_DIFF=$'docs/plans/INDEX.md\nagents/core/architect.md'
}

@test "plan-lock slugs (admin): two colliding locks, a disposition naming one -> REFUSED (exit 1, no merge)" {
    planlock_two_lock_rows
    SAFE_ADMIN_MERGE_STUB_ROLLUP="$(planlock_rollup '[{"name":"plan-lock-out-of-band"},{"name":"plan-lock-disposition:docs-index"}]')"
    export SAFE_ADMIN_MERGE_STUB_ROLLUP
    run bash "$SCRIPT" 2300
    [ "$status" -eq 1 ]
    [[ "$output" == *"no plan-lock-disposition names the colliding lock slug(s): agents-core."* ]]
    [[ "$output" == *"does not cover every colliding lock slug"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "plan-lock slugs (admin): both colliding slugs named (a label + a body line) -> merge fires (exit 0)" {
    planlock_two_lock_rows
    SAFE_ADMIN_MERGE_STUB_ROLLUP="$(planlock_rollup '[{"name":"plan-lock-out-of-band"},{"name":"plan-lock-disposition:docs-index"}]' \
        $'## Intent\nx\n\n- plan-lock-disposition: agents-core (the lock covers a different file in that dir)\n')"
    export SAFE_ADMIN_MERGE_STUB_ROLLUP
    run bash "$SCRIPT" 2300
    [ "$status" -eq 0 ]
    [[ "$output" != *"no plan-lock-disposition names"* ]]
    [ -f "$MERGE_SENTINEL" ]
}

@test "plan-lock slugs (admin): an unlearnable slug set (no re-check, unreadable annotations) -> REFUSED (fail closed)" {
    # SAM_STUB_ANNOTATIONS unset: the annotation read fails.
    SAFE_ADMIN_MERGE_STUB_ROLLUP="$(planlock_rollup '[{"name":"plan-lock-out-of-band"},{"name":"plan-lock-disposition:coordinated"}]')"
    export SAFE_ADMIN_MERGE_STUB_ROLLUP
    run bash "$SCRIPT" 2300
    [ "$status" -eq 1 ]
    [[ "$output" == *"could not be determined"* ]]
    [[ "$output" == *"annotations are unreadable"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "plan-lock slugs (admin): an ambiguous re-check is never resolved from infra-only annotations -> REFUSED" {
    local rows="$BATS_TEST_TMPDIR/lock-rows"
    printf 'claude/other-branch\t%s\tLegacy_Lock\tdocs/plans/INDEX.md\n' "$(date -u +%s)" > "$rows"
    export LTC_ROWS_OVERRIDE="$rows" SAM_STUB_PR_DIFF="docs/plans/INDEX.md"
    export SAM_STUB_ANNOTATIONS="plan-lock-gate: origin/develop does not resolve."
    SAFE_ADMIN_MERGE_STUB_ROLLUP="$(planlock_rollup '[{"name":"plan-lock-out-of-band"},{"name":"plan-lock-disposition:legacy_lock"}]')"
    export SAFE_ADMIN_MERGE_STUB_ROLLUP
    run bash "$SCRIPT" 2300
    [ "$status" -eq 1 ]
    [[ "$output" == *"ambiguous"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "REFUSES when a required context is ABSENT from the rollup (exit 1, no merge)" {
    # 'Test-delta gate' is required but no row reports it — a required check
    # missing from the rollup must block, never read as a silent green.
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"}]}'
    run bash "$SCRIPT" 1180
    [ "$status" -eq 1 ]
    [[ "$output" == *"Test-delta gate"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "FAILS CLOSED on a malformed rollup that breaks evaluation (exit 2, no merge)" {
    # state parses OPEN but statusCheckRollup is not an array -> evaluate_rollup's
    # jq errors; the call site must fail closed, never silently read zero-blockers.
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[],"statusCheckRollup":"broken"}'
    run bash "$SCRIPT" 1180
    [ "$status" -eq 2 ]
    [[ "$output" == *"fail-closed"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "DRY-RUN prints the merge command but does NOT fire it" {
    export SAFE_ADMIN_MERGE_STUB_ROLLUP="$(green_rollup)"
    export SAFE_ADMIN_MERGE_DRY_RUN=true
    run bash "$SCRIPT" 1180
    [ "$status" -eq 0 ]
    [[ "$output" == *"DRY-RUN: would run: gh pr merge 1180 --squash --admin"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "REFUSES a non-OPEN PR (exit 3, no merge)" {
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"MERGED","labels":[],"statusCheckRollup":[]}'
    run bash "$SCRIPT" 1180
    [ "$status" -eq 3 ]
    [[ "$output" == *"not OPEN"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "rejects a non-numeric PR arg (exit 2)" {
    run bash "$SCRIPT" not-a-number
    [ "$status" -eq 2 ]
    [[ "$output" == *"must be a PR number"* ]]
}

@test "no arg prints usage (exit 2)" {
    run bash "$SCRIPT"
    [ "$status" -eq 2 ]
}

# ----------------------------------------------------------------------------
# CodeRabbit-completion gate (added 2026-06-17 — the #1332 merge-beats-review race).
# These flip SAFE_ADMIN_MERGE_CR_INSTALLED=true (setup() defaults it OFF) so the
# gate is live. CI rollup is kept fully green in every case, so the ONLY variable
# under test is whether CodeRabbit has completed its review on the head.
# ----------------------------------------------------------------------------

@test "CR gate REFUSES when CodeRabbit has not reviewed the head (exit 1, no merge)" {
    # Green CI, CR installed, but no CodeRabbit row at all — the #1332 race: an
    # admin-merge here would beat the review. Must block.
    export SAFE_ADMIN_MERGE_CR_INSTALLED=true
    export SAFE_ADMIN_MERGE_STUB_ROLLUP="$(green_rollup)"
    run bash "$SCRIPT" 1332
    [ "$status" -eq 1 ]
    [[ "$output" == *"CodeRabbit"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "CR gate ALLOWS when CodeRabbit review is terminal-green on the head (exit 0, merge fires)" {
    export SAFE_ADMIN_MERGE_CR_INSTALLED=true
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"},
      {"__typename":"CheckRun","name":"CodeRabbit","status":"COMPLETED","conclusion":"SUCCESS"}]}'
    run bash "$SCRIPT" 1332
    [ "$status" -eq 0 ]
    [ -f "$MERGE_SENTINEL" ]
    run cat "$MERGE_SENTINEL"
    [[ "$output" == *"pr merge 1332 --squash --admin"* ]]
}

@test "CR gate REFUSES while the CodeRabbit review is still in progress (exit 1, no merge)" {
    # CodeRabbit row present but not terminal — review running. Must block, not
    # treat a pending CR CheckRun as a silent pass.
    export SAFE_ADMIN_MERGE_CR_INSTALLED=true
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"},
      {"__typename":"CheckRun","name":"CodeRabbit","status":"IN_PROGRESS","conclusion":null}]}'
    run bash "$SCRIPT" 1332
    [ "$status" -eq 1 ]
    [[ "$output" == *"CodeRabbit"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "CR gate: cr-out-of-band + cr-disposition waive the wait (exit 0, merge fires)" {
    # Explicit operator override — CodeRabbit posted, and the findings gate is red on the head,
    # and the labels say merge past it, with a recorded reason. CR is the only thing waived.
    export SAFE_ADMIN_MERGE_CR_INSTALLED=true
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[{"name":"cr-out-of-band"},{"name":"cr-disposition:rate-limit-acked"}],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"CodeRabbit","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"FAILURE"},
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"}]}'
    run bash "$SCRIPT" 1332
    [ "$status" -eq 0 ]
    [ -f "$MERGE_SENTINEL" ]
}

@test "CR gate: cr-out-of-band + cr-disposition do not waive a CodeRabbit that never ran (exit 1, no merge)" {
    export SAFE_ADMIN_MERGE_CR_INSTALLED=true
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[{"name":"cr-out-of-band"},{"name":"cr-disposition:rate-limit-acked"}],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"}]}'
    run bash "$SCRIPT" 1332
    [ "$status" -eq 1 ]
    [[ "$output" == *"never ran on this head"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "CR gate: the host findings-gate row alone is not proof that CodeRabbit ran (exit 1, no merge)" {
    export SAFE_ADMIN_MERGE_CR_INSTALLED=true
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[{"name":"cr-out-of-band"},{"name":"cr-disposition:rate-limit-acked"}],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"FAILURE"},
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"}]}'
    run bash "$SCRIPT" 1332
    [ "$status" -eq 1 ]
    [[ "$output" == *"never ran on this head"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
    # With both labels the host action posts the row green without a review.
    export SAFE_ADMIN_MERGE_STUB_ROLLUP="${SAFE_ADMIN_MERGE_STUB_ROLLUP/FAILURE/SUCCESS}"
    run bash "$SCRIPT" 1332
    [ "$status" -eq 1 ]
    [[ "$output" == *"never ran on this head"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
    # A head past the grace window still gets the backstop.
    SAFE_ADMIN_MERGE_CR_GRACE_EXPIRED=true run bash "$SCRIPT" 1332
    [ "$status" -eq 0 ]
    [ -f "$MERGE_SENTINEL" ]
}

@test "CR gate: a bare cr-out-of-band does not waive the wait (exit 1, no merge)" {
    # The waiver needs a recorded reason, as in the rollup checks; without one the gate
    # keeps waiting for CodeRabbit.
    export SAFE_ADMIN_MERGE_CR_INSTALLED=true
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"abc123","labels":[{"name":"cr-out-of-band"}],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"}]}'
    run bash "$SCRIPT" 1332
    [ "$status" -eq 1 ]
    [[ "$output" == *"CodeRabbit"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "CR gate: grace expired on a stale head degrades to a backstop pass (exit 0, merge fires)" {
    # CR installed, no review row, but the head is older than the grace window —
    # a CR outage must not wedge every session. Force the grace verdict (test-only).
    export SAFE_ADMIN_MERGE_CR_INSTALLED=true
    export SAFE_ADMIN_MERGE_CR_GRACE_EXPIRED=true
    export SAFE_ADMIN_MERGE_STUB_ROLLUP="$(green_rollup)"
    run bash "$SCRIPT" 1332
    [ "$status" -eq 0 ]
    [ -f "$MERGE_SENTINEL" ]
}

@test "the allow-list is single-sourced from merge-gates.sh (not duplicated)" {
    # The script must NOT carry its own copy of the allow-list regex literal.
    # Pattern narrowed to the live `Coverage|Sanitizer` prefix 2026-06-15 when
    # `Bucket-` was dropped from the canonical regex — the absence-check must
    # match a substring that still exists in the source-of-truth to stay honest.
    run grep -c 'Coverage|Sanitizer' "$SCRIPT"
    [ "$output" -eq 0 ]
    # And the merge-gates source-of-truth must export the shared constant the
    # script reads. It lives in merge-gates.d/00-common.sh (fail-closed-sourced by
    # merge-gates.sh), so search the whole merge-gates.d family, not just the top
    # dispatcher.
    run bash -c "grep -rl 'MERGE_GATES_BLOCK_ALLOWLIST_RE=' '$REPO_ROOT/agents/scripts/core/merge-gates.sh' '$REPO_ROOT/agents/scripts/core/merge-gates.d'"
    [ "$status" -eq 0 ]
    [ -n "$output" ]
}

# ---------- Merge-time snapshot ledger (ADR-0017 "remaining writer") ----------

@test "ledger: clean green admin-merge appends a snapshot row (actor safe-admin-merge, empty redChecks)" {
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"headsha1","labels":[],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"}]}'
    export SAFE_ADMIN_MERGE_STUB_MERGED_JSON='{"mergeCommit":{"oid":"mc1"},"mergedAt":"2026-08-16T12:00:00Z"}'
    export MERGE_SNAPSHOT_LEDGER="$STUB_BIN_DIR/ledger.jsonl"
    run bash "$SCRIPT" 1180
    [ "$status" -eq 0 ]
    [ -f "$MERGE_SENTINEL" ]
    [ -f "$MERGE_SNAPSHOT_LEDGER" ]
    run cat "$MERGE_SNAPSHOT_LEDGER"
    [[ "$output" == *'"pr":1180,'* ]]
    [[ "$output" == *'"mergeCommit":"mc1"'* ]]
    [[ "$output" == *'"headSha":"headsha1"'* ]]
    [[ "$output" == *'"mergedAt":"2026-08-16T12:00:00Z"'* ]]
    [[ "$output" == *'"gates":"GATES_PASSED"'* ]]
    [[ "$output" == *'"redChecks":[]'* ]]
    [[ "$output" == *'"mergeActor":"safe-admin-merge"'* ]]
}

@test "ledger: intent-out-of-band downgraded RED lands in redChecks + overrideLabels" {
    # intent-out-of-band is the gate-side-only downgrade the guard still
    # honours (tests/perf no longer merge past a red here — see the
    # stale-override tests above), so it is the arm that exercises the
    # load-bearing-override redChecks capture end-to-end.
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"headsha2","labels":[{"name":"intent-out-of-band"}],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"},
      {"__typename":"CheckRun","name":"Intent section","status":"COMPLETED","conclusion":"FAILURE"}]}'
    export SAFE_ADMIN_MERGE_STUB_MERGED_JSON='{"mergeCommit":{"oid":"mc2"},"mergedAt":"2026-08-16T12:05:00Z"}'
    export MERGE_SNAPSHOT_LEDGER="$STUB_BIN_DIR/ledger.jsonl"
    run bash "$SCRIPT" 1181
    [ "$status" -eq 0 ]
    [ -f "$MERGE_SENTINEL" ]
    run cat "$MERGE_SNAPSHOT_LEDGER"
    [[ "$output" == *'"redChecks":["Intent section"]'* ]]
    [[ "$output" == *'"overrideLabels":["intent-out-of-band"]'* ]]
}

@test "ledger: cr-out-of-band waiving a REAL CR block records the waived findings gate in redChecks" {
    # CodeRabbit posted but the host findings gate is red: without the labels that row
    # blocks at the CI stage, so redChecks must name it (ADR-0017). A red or pending
    # `CodeRabbit` row blocks there too, and no label waives it.
    export SAFE_ADMIN_MERGE_CR_INSTALLED=true
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"headsha3","labels":[{"name":"cr-out-of-band"},{"name":"cr-disposition:rate-limit-acked"}],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"CodeRabbit","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"CR findings (0 actionable)","state":"FAILURE"},
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"}]}'
    export SAFE_ADMIN_MERGE_STUB_MERGED_JSON='{"mergeCommit":{"oid":"mc3"},"mergedAt":"2026-08-16T12:10:00Z"}'
    export MERGE_SNAPSHOT_LEDGER="$STUB_BIN_DIR/ledger.jsonl"
    run bash "$SCRIPT" 1182
    [ "$status" -eq 0 ]
    [ -f "$MERGE_SENTINEL" ]
    run cat "$MERGE_SNAPSHOT_LEDGER"
    [[ "$output" == *'"redChecks":["CR findings (0 actionable)"]'* ]]
    [[ "$output" == *'"overrideLabels":["cr-out-of-band"]'* ]]
}

@test "ledger: a moot cr-out-of-band (CR green anyway) writes redChecks [] (no false flag)" {
    # The label is present but CR is green — the waiver bypassed nothing, so
    # postmortem-owed must be able to tell this moot label from a load-bearing one.
    export SAFE_ADMIN_MERGE_CR_INSTALLED=true
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"headsha4","labels":[{"name":"cr-out-of-band"}],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"CodeRabbit","state":"SUCCESS"}]}'
    export SAFE_ADMIN_MERGE_STUB_MERGED_JSON='{"mergeCommit":{"oid":"mc4"},"mergedAt":"2026-08-16T12:15:00Z"}'
    export MERGE_SNAPSHOT_LEDGER="$STUB_BIN_DIR/ledger.jsonl"
    run bash "$SCRIPT" 1183
    [ "$status" -eq 0 ]
    run cat "$MERGE_SNAPSHOT_LEDGER"
    [[ "$output" == *'"redChecks":[]'* ]]
    [[ "$output" == *'"overrideLabels":["cr-out-of-band"]'* ]]
}

@test "ledger: post-merge mergeCommit unavailable -> WARN, no row, merge still exit 0 (best-effort)" {
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","url":"https://github.com/o/r/pull/1","headRefOid":"headsha5","labels":[],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"}]}'
    export SAFE_ADMIN_MERGE_STUB_MERGED_JSON='{"mergeCommit":null,"mergedAt":""}'
    export MERGE_SNAPSHOT_LEDGER="$STUB_BIN_DIR/ledger.jsonl"
    run bash "$SCRIPT" 1184
    [ "$status" -eq 0 ]
    [ -f "$MERGE_SENTINEL" ]
    [ ! -f "$MERGE_SNAPSHOT_LEDGER" ]
    [[ "$output" == *"ledger snapshot NOT written"* ]]
}

# ---------- CodeRabbit-installed detection fails closed ----------
# Only a tree that is recognisably a host (project.config.json) may report "not
# installed"; an empty or foreign root counts as installed, so the CR gate waits
# instead of waving an unreviewed head through (the #1332 race).

_cr_installed() { # _cr_installed [env assignments...] — detect_cr_installed's answer
    env -u SAFE_ADMIN_MERGE_CR_INSTALLED "$@" bash -c '. "$SCRIPT" >/dev/null 2>&1; detect_cr_installed'
}

@test "cr-installed: a host tree with no CodeRabbit config reports not installed" {
    local host="$STUB_BIN_DIR/host"
    mkdir -p "$host"
    printf '{}\n' > "$host/project.config.json"
    run _cr_installed SMATCHET_PROJECT_ROOT_OVERRIDE=1 PROJECT_ROOT="$host"
    [ "$output" = "false" ]
}

@test "cr-installed: a root that is not a host fails closed (installed)" {
    local empty="$STUB_BIN_DIR/empty"
    mkdir -p "$empty"
    run _cr_installed SMATCHET_PROJECT_ROOT_OVERRIDE=1 PROJECT_ROOT="$empty"
    [ "$output" = "true" ]
}

@test "cr-installed: without the override a caller's PROJECT_ROOT is not taken" {
    # The host-shaped root with no CodeRabbit config answers "false" when it IS taken (two
    # tests up), so "true" here can only come from the real host answering instead. -u keeps
    # an override exported by test-all.sh for layer bats suites from leaking in.
    local host="$STUB_BIN_DIR/host"
    mkdir -p "$host"
    printf '{}\n' > "$host/project.config.json"
    run _cr_installed -u SMATCHET_PROJECT_ROOT_OVERRIDE PROJECT_ROOT="$host"
    [ "$output" = "true" ]
}

# _cr_waiver_blockers <labels-json-array> <body> — the blockers evaluate_rollup reports for a
# red CR finding gate under that waiver. Empty output means the waiver was honoured.
_cr_waiver_blockers() {
    local rollup
    rollup="$(jq -nc --argjson labels "$1" --arg body "$2" '{state: "OPEN", body: $body,
        labels: ($labels | map({name: .})),
        statusCheckRollup: [{__typename: "StatusContext", context: "CR findings (2 actionable)", state: "FAILURE"}]}')"
    bash -c '. "$SCRIPT" >/dev/null 2>&1; evaluate_rollup "$1" ""' _ "$rollup"
}

@test "a cr-disposition reason must not be blank or the playbook placeholder, as label or body" {
    # A real reason honours the waiver, whether it is a label or a PR-body marker.
    run _cr_waiver_blockers '["cr-out-of-band","cr-disposition:rate-limit-acked"]' ''
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    run _cr_waiver_blockers '["cr-out-of-band"]' $'Waiver.\ncr-disposition: rate-limit-acked\n'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    run _cr_waiver_blockers '["cr-out-of-band"]' $'Waiver.\r\n  - cr-disposition: rate-limit-acked\r\n'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    # The placeholder, a blank suffix or a bare prefix does not.
    local label
    for label in 'cr-disposition:<reason>' 'cr-disposition: ' 'cr-disposition:'; do
        run _cr_waiver_blockers "[\"cr-out-of-band\",\"$label\"]" ''
        [ "$status" -eq 0 ]
        [[ "$output" == *"CR findings"* ]] || { echo "label '$label' was honoured" >&2; return 1; }
    done
    run _cr_waiver_blockers '["cr-out-of-band"]' $'Use cr-disposition:<reason> to waive.\n'
    [ "$status" -eq 0 ]
    [[ "$output" == *"CR findings"* ]]
    # A blank body marker does not borrow the next line as its reason.
    run _cr_waiver_blockers '["cr-out-of-band"]' $'cr-disposition:\nUnrelated text\n'
    [ "$status" -eq 0 ]
    [[ "$output" == *"CR findings"* ]]
    # Prose that mentions the token mid-line is not a marker.
    run _cr_waiver_blockers '["cr-out-of-band"]' $'Rate limit hit; no cr-disposition: needed here.\n'
    [ "$status" -eq 0 ]
    [[ "$output" == *"CR findings"* ]]
}

@test "the poller takes the same cr-disposition predicate as safe-admin-merge" {
    # One attestation rule across the layer: the poller and all three safe-admin-merge CR checks
    # read cr-disposition through the poller's own disposition() reader, with no inline copy
    # left to drift, so the behavioural test above covers the poller too.
    local root
    root="$(git rev-parse --show-toplevel)"
    grep -qF 'disposition($labels; $pr.body; "cr-disposition")' "$root/agents/scripts/core/merge-gates.d/10-gate-filter.sh"
    grep -qF 'def sam_cr_disposition: disposition([.labels[]?.name]; .body; "cr-disposition");' \
        "$root/agents/scripts/core/safe-admin-merge.sh"
    [ "$(grep -cF 'sam_cr_disposition as $crDisp' "$root/agents/scripts/core/safe-admin-merge.sh")" -eq 3 ]
    run grep -nE 'test\("\^?cr-disposition|startswith\("cr-disposition' \
        "$root/agents/scripts/core/merge-gates.d/10-gate-filter.sh" "$root/agents/scripts/core/safe-admin-merge.sh"
    [ "$status" -eq 1 ]
    # The reader itself: a filled-in reason attests, a blank one or a `<` placeholder does not.
    # shellcheck source=/dev/null
    . "$root/agents/scripts/core/merge-gates.d/10-gate-filter.sh"
    reads() { jq -n --argjson l "$1" --arg b "$2" "$_MG_JQ_DISPOSITION_DEF"' disposition($l; $b; "cr-disposition")'; }
    [ "$(reads '["cr-disposition:follow-up"]' '')" = true ]
    [ "$(reads '["cr-disposition:"]' '')" = false ]
    [ "$(reads '["cr-disposition:<reason>"]' '')" = false ]
    [ "$(reads '["cr-disposition:<reason"]' '')" = false ]
    [ "$(reads '["cr-disposition: follow-up"]' '')" = false ]
    [ "$(reads '[]' 'cr-disposition: acked in #12')" = true ]
    [ "$(reads '[]' '* cr-disposition: acked in #12')" = true ]
    [ "$(reads '[]' 'cr-disposition: <reason>')" = false ]
    [ "$(reads '[]' $'cr-disposition:\nUnrelated text')" = false ]
    [ "$(reads '[]' '<!-- cr-disposition: in a comment -->')" = false ]
}

# ---------- Plan CI-proof gate (shared with the poller: _mg_plan_proof_decide) ----------
# A plan this PR adds `CI: "<check>" green on this PR` to names a proof; when that
# check SKIPPED (or never ran) on the head, the admin path refuses as the poller
# blocks. Every other gate in these rollups is green.

# _sam_pp_setup <conclusion…> — a PR that adds the UBSan proof line to a plan, and
# that check's runs on the head (none when no argument is given).
_sam_pp_setup() {
    local f="$BATS_TEST_TMPDIR/plan.md"
    printf '%s\n' '# Plan' '## Verification' '- CI: "Sanitizer (UBSan via Clang)" green on this PR.' > "$f"
    export SAM_STUB_PLAN_FILE="$f"
    SAM_STUB_PR_FILES_JSON="$(jq -nc --arg p $'@@ -1,0 +1,3 @@\n+# Plan\n+## Verification\n+- CI: "Sanitizer (UBSan via Clang)" green on this PR.' \
        '[{filename: "docs/plans/active/lane-change.md", status: "added", changes: 3, patch: $p}]')"
    export SAM_STUB_PR_FILES_JSON
    SAM_STUB_PROOF_RUNS_JSON="$(printf '%s\n' "$@" | jq -Rsc \
        '{"Sanitizer (UBSan via Clang)": (split("\n") | map(select(length > 0)) | map({conclusion: .}))}')"
    export SAM_STUB_PROOF_RUNS_JSON
}

# _sam_pp_rollup [<labels JSON>] — a green rollup with the url/head the gate needs.
_sam_pp_rollup() {
    jq -nc --argjson labels "${1:-[]}" '{state: "OPEN", url: "https://github.com/o/r/pull/7",
        headRefOid: "pphead1", labels: ($labels | map({name: .})), statusCheckRollup: [
          {__typename: "StatusContext", context: "Windows + MSVC", state: "SUCCESS"},
          {__typename: "StatusContext", context: "Test-delta gate", state: "SUCCESS"}]}'
}

@test "plan-proof: a proof that SKIPPED on the head is REFUSED (exit 1, no merge)" {
    _sam_pp_setup skipped
    export SAFE_ADMIN_MERGE_STUB_ROLLUP="$(_sam_pp_rollup)"
    run bash "$SCRIPT" 7
    [ "$status" -eq 1 ]
    [[ "$output" == *"BLOCK: plan CI-proof skipped"* ]]
    [[ "$output" == *"REFUSED — PR #7: the plan CI-proof gate does not pass"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "plan-proof: a proof with no run of that name is REFUSED (absent)" {
    _sam_pp_setup
    export SAFE_ADMIN_MERGE_STUB_ROLLUP="$(_sam_pp_rollup)"
    run bash "$SCRIPT" 7
    [ "$status" -eq 1 ]
    [[ "$output" == *'"Sanitizer (UBSan via Clang)" (absent)'* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

@test "plan-proof: a proof that ran lets the admin-merge fire (exit 0)" {
    _sam_pp_setup success
    export SAFE_ADMIN_MERGE_STUB_ROLLUP="$(_sam_pp_rollup)"
    run bash "$SCRIPT" 7
    [ "$status" -eq 0 ]
    grep -q 'pr merge 7 --squash --admin' "$MERGE_SENTINEL"
}

@test "plan-proof: plan-proof-out-of-band waives the skip and the ledger names it in redChecks" {
    _sam_pp_setup skipped
    export SAFE_ADMIN_MERGE_STUB_ROLLUP="$(_sam_pp_rollup '["plan-proof-out-of-band"]')"
    export SAFE_ADMIN_MERGE_STUB_MERGED_JSON='{"mergeCommit":{"oid":"mc7"},"mergedAt":"2026-11-25T00:00:00Z"}'
    run bash "$SCRIPT" 7
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARN: plan-proof-out-of-band waives the plan CI-proof gate"* ]]
    grep -q 'pr merge 7 --squash --admin' "$MERGE_SENTINEL"
    jq -e 'select(.pr == 7) | .redChecks | index("Plan CI-proof: Sanitizer (UBSan via Clang)")' "$MERGE_SNAPSHOT_LEDGER" >/dev/null
    jq -e 'select(.pr == 7) | .overrideLabels | index("plan-proof-out-of-band")' "$MERGE_SNAPSHOT_LEDGER" >/dev/null
}

@test "plan-proof: an undecidable gate is REFUSED; the label waives it and the ledger says so" {
    export SAM_STUB_PR_FILES_JSON=fail
    export SAFE_ADMIN_MERGE_STUB_ROLLUP="$(_sam_pp_rollup)"
    run bash "$SCRIPT" 7
    [ "$status" -eq 1 ]
    [[ "$output" == *"plan CI-proof gate could not decide (the PR's file list could not be read)"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
    export SAFE_ADMIN_MERGE_STUB_ROLLUP="$(_sam_pp_rollup '["plan-proof-out-of-band"]')"
    export SAFE_ADMIN_MERGE_STUB_MERGED_JSON='{"mergeCommit":{"oid":"mc7"},"mergedAt":"2026-11-25T00:00:00Z"}'
    run bash "$SCRIPT" 7
    [ "$status" -eq 0 ]
    jq -e "select(.pr == 7) | .redChecks | index(\"Plan CI-proof: undecided (the PR's file list could not be read)\")" "$MERGE_SNAPSHOT_LEDGER" >/dev/null
}

@test "plan-proof: no PR url or head sha refuses fail-closed (exit 2)" {
    export SAFE_ADMIN_MERGE_STUB_ROLLUP='{"state":"OPEN","labels":[],"statusCheckRollup":[
      {"__typename":"StatusContext","context":"Windows + MSVC","state":"SUCCESS"},
      {"__typename":"StatusContext","context":"Test-delta gate","state":"SUCCESS"}]}'
    run bash "$SCRIPT" 7
    [ "$status" -eq 2 ]
    [[ "$output" == *"cannot run the plan CI-proof gate"* ]]
    [ ! -f "$MERGE_SENTINEL" ]
}

# ---------- override_labels_csv: the ledger's label projection ----------

# known_labels <config> <label>... — the projection of a PR carrying <label>s.
known_labels() {
    local cfg="$1" view; shift
    view="$(printf '%s\n' "$@" | jq -R '{name: .}' | jq -sc '{labels: .}')"
    run env SAFE_ADMIN_MERGE_CONFIG_FILE="$cfg" bash -c '. "$SCRIPT"; override_labels_csv "$1"' _ "$view"
}

@test "override labels: bugbot-out-of-band survives an unreadable config and one that omits it" {
    known_labels "$BATS_TEST_TMPDIR/absent.json" cr-out-of-band bugbot-out-of-band type:docs
    [ "$output" = "cr-out-of-band,bugbot-out-of-band" ]
    echo '{"merge_gates": {"override_labels": ["cr-out-of-band"]}}' > "$BATS_TEST_TMPDIR/omits.json"
    known_labels "$BATS_TEST_TMPDIR/omits.json" cr-out-of-band bugbot-out-of-band type:docs
    [ "$output" = "cr-out-of-band,bugbot-out-of-band" ]
}

@test "override labels: every label a merge gate honours is in the config-blind fallback set" {
    # Read from the gate code itself, so a new override label cannot reach a gate
    # without also reaching the ledger.
    local core="$REPO_ROOT/agents/scripts/core" honoured
    honoured="$(grep -v '^[[:space:]]*#' -h "$core"/merge-gates.sh "$core"/merge-gates.d/*.sh \
        | grep -oE '[a-z]+(-[a-z]+)*-out-of-band' | sort -u)"
    [ "$(wc -l <<< "$honoured")" -ge 7 ]
    mapfile -t labels <<< "$honoured"
    known_labels "$BATS_TEST_TMPDIR/absent.json" "${labels[@]}"
    [ "$(tr ',' '\n' <<< "$output" | sort -u)" = "$honoured" ]
}
