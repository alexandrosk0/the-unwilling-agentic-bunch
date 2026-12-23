#!/usr/bin/env bats
# tests/bats/all_checks_green.bats
# ----------------------------------------------------------------------------
# Bats coverage for agents/scripts/core/all-checks-green.sh — the decision logic of
# the `All checks green (block-on-any-red)` aggregate check
# (the host's .github/workflows/all-checks-green.yml; host backlog
# infra/2026-10-04-native-auto-merge-merges-past-a-red-non-required-check, host
# postmortems.md 2026-10-04 #2286). The two workflow-wiring cases read that host
# file and skip in a standalone layer checkout.
#
# Fixture: tests/fixtures/all_checks_green_pr2286.json — PR #2286's real head
# check list (52 runs + 2 statuses, final states). `replay <ts>` rebuilds the head
# as GitHub showed it at <ts>: runs not yet started are dropped, runs completed
# later read in_progress. The three replay timestamps are the postmortem's.
#
# Live-mode cases drive the real poll loop against a stub `gh` (canned REST pages
# per call) with a no-op sleep (ACG_SLEEP_BIN=true).
#
# Requires: bash, bats, jq.
# ----------------------------------------------------------------------------

setup() {
    REPO_ROOT="$(git rev-parse --show-toplevel)"
    ACG="$REPO_ROOT/agents/scripts/core/all-checks-green.sh"
    FIXTURE="$REPO_ROOT/tests/fixtures/all_checks_green_pr2286.json"
    SNAP="$BATS_TEST_TMPDIR/snap.json"
    SELF="All checks green (block-on-any-red)"
    export REPO_ROOT ACG FIXTURE SNAP SELF
    unset ACG_REQUIRED_CONTEXTS ACG_SELF
}

# host_root — the consuming product's tree, found the way layer scripts find it
# (project-config.sh's superproject rung). Inherited roots are dropped first: the
# host's test-all.sh runs a layer suite with PROJECT_ROOT pointed at the layer, and
# the workflow these cases pin is
# the host's own CI file, not layer content. A standalone layer
# checkout resolves to itself, which has no Source/.
host_root() {
    ( unset PROJECT_ROOT AGENT_LAYER_ROOT SMATCHET_PROJECT_ROOT_OVERRIDE \
            PC_CONFIG_FILE SMATCHET_PROJECT_CONFIG
      PC_ROOTS_ONLY=1 . "$REPO_ROOT/scripts/dev/project-config.sh" >/dev/null 2>&1
      printf '%s' "${PROJECT_ROOT:-$REPO_ROOT}" )
}

# host_wf — set WF to the host's all-checks-green.yml. The workflow is the
# consuming product's CI, not the agent layer's: skip in a standalone layer
# checkout (no Source/), never on a mere missing file, so a host-side rename or
# deletion still fails.
host_wf() {
    local host
    host="$(host_root)"
    [ -d "$host/Source" ] || skip "host workflow not present (standalone agent layer)"
    WF="$host/.github/workflows/all-checks-green.yml"
    [ -f "$WF" ]
}

# replay <iso-ts|final> [jq-edit] — the #2286 head as of <ts> (or its final
# state), then an optional jq edit, written to $SNAP.
replay() {
    local ts="$1" edit="${2:-.}"
    if [ "$ts" = "final" ]; then ts="9999-12-31T23:59:59Z"; fi
    jq --arg t "$ts" "
      def setrun(\$n; \$c): .check_runs |= map(if .name == \$n then .status = \"completed\" | .conclusion = \$c else . end);
      def setstatus(\$n; \$s): .statuses |= map(if .context == \$n then .state = \$s else . end);
      .check_runs |= [ .[] | select((.started_at // \"\") <= \$t)
                       | if ((.completed_at // \"\") > \$t)
                         then .status = \"in_progress\" | .conclusion = null | .completed_at = null
                         else . end ]
      | .statuses |= [ .[] | select((.created_at // \"\") <= \$t) ]
      | $edit" "$FIXTURE" > "$SNAP"
}

# The #2286 head with Bucket-E fixed and CodeRabbit reviewed — the green baseline.
GREEN_EDIT='setrun("Bucket-E UI tests (Mesa headless GL)"; "success") | setstatus("CR findings (0 actionable)"; "success")'

# ---------- the #2286 replay (the backlog entry's acceptance cases) ----------

@test "#2286 @ 01:43:54Z (auto-merge armed): six checks still running -> pending" {
    replay "2026-10-04T01:43:54Z"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 3 ]
    [[ "$output" == *"verdict=pending"* ]]
    for c in "Sanitizer (ASAN via MSVC)" "Sanitizer (UBSan via Clang)" "Bucket-E UI tests (Mesa headless GL)" \
             "Bucket-E Jira fixture-backend (Mesa GL, hard)" "CodeQL analyze (c-cpp)"; do
        [[ "$output" == *"PENDING     $c (in_progress)"* ]]
    done
    # The advisory texture-guard lane is running too, but never holds the verdict.
    [[ "$output" == *"ADVISORY    Mobile texture-guard smoke (Mesa headless GL, advisory) (in_progress)"* ]]
}

@test "#2286 @ 01:56:45Z: a red Bucket-E fails fast while other checks still run" {
    replay "2026-10-04T01:56:45Z"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"verdict=failure"* ]]
    [[ "$output" == *"RED         Bucket-E UI tests (Mesa headless GL) (failure)"* ]]
    [[ "$output" == *"PENDING     Sanitizer (UBSan via Clang) (in_progress)"* ]]
}

@test "#2286 @ 01:59:29Z (last required check green -  GitHub merged): aggregate still red" {
    replay "2026-10-04T01:59:29Z"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"RED         Bucket-E UI tests (Mesa headless GL) (failure)"* ]]
}

@test "#2286 @ 01:59:29Z with Bucket-E green: CodeQL analyze in progress -> still pending" {
    replay "2026-10-04T01:59:29Z" "$GREEN_EDIT"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 3 ]
    [[ "$output" == *"PENDING     CodeQL analyze (c-cpp) (in_progress)"* ]]
    [ "$(grep -c '^  PENDING' <<<"$output")" -eq 1 ]
}

@test "#2286 final with only the advisory texture-guard non-green -> success" {
    replay final "$GREEN_EDIT | setrun(\"Mobile texture-guard smoke (Mesa headless GL, advisory)\"; \"failure\")"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
    [[ "$output" == *"verdict=success"* ]]
    [[ "$output" == *"ADVISORY    Mobile texture-guard smoke (Mesa headless GL, advisory) (failure)"* ]]
    # Intent section has three red runs in OLDER suites + a green newest one: no block.
    [[ "$output" != *"Intent section"* ]]
}

# ---------- rule coverage ----------

@test "latest run per name: a red in the NEWEST suite blocks despite older greens" {
    replay final "$GREEN_EDIT | .check_runs |= map(if .name == \"Intent section\" and .check_suite.id == 100675780502 then .conclusion = \"failure\" else . end)"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"RED         Intent section (failure)"* ]]
}

@test "a queued re-run attempt (same suite, newer run id, no started_at) supersedes the red attempt" {
    replay "2026-10-04T01:59:29Z" ".check_runs += [{name: \"Bucket-E UI tests (Mesa headless GL)\", status: \"queued\",
        conclusion: null, started_at: null, id: 999999999999, check_suite: {id: 100675454637}}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 3 ]
    [[ "$output" == *"PENDING     Bucket-E UI tests (Mesa headless GL) (queued)"* ]]
    [[ "$output" != *"RED "* ]]
}

@test "cancelled / timed_out / action_required / startup_failure count as red" {
    for c in cancelled timed_out action_required startup_failure; do
        replay final "$GREEN_EDIT | setrun(\"TSan Linux subset (Clang)\"; \"$c\")"
        run bash "$ACG" --fixture "$SNAP"
        [ "$status" -eq 1 ]
        [[ "$output" == *"RED         TSan Linux subset (Clang) ($c)"* ]]
    done
}

@test "a cancelled twin in a NEWER suite stays red and its line names the run to re-run" {
    # #2296: two labels added at once fired a workflow twice; its concurrency group
    # cancelled the run in the newer suite. GitHub's required-check evaluation reads
    # that newest run too (405 ... is cancelled), so the verdict stays red; the line
    # must say how to clear it, since re-running this aggregate alone cannot.
    replay final "$GREEN_EDIT | .check_runs += [{name: \"TSan Linux subset (Clang)\", status: \"completed\",
        conclusion: \"cancelled\", id: 999999999999, check_suite: {id: 999999999999},
        details_url: \"https://github.com/o/r/actions/runs/42/job/43\"}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"RED         TSan Linux subset (Clang) (cancelled in a newer workflow run, which GitHub evaluates; re-run that run: https://github.com/o/r/actions/runs/42/job/43"* ]]
    [[ "$output" == *"405 ... is cancelled recovery"* ]]
}

@test "a lone cancelled run, or one over an older cancelled twin, keeps the plain cancelled line" {
    replay final "$GREEN_EDIT | setrun(\"TSan Linux subset (Clang)\"; \"cancelled\")
        | .check_runs += [{name: \"TSan Linux subset (Clang)\", status: \"completed\", conclusion: \"cancelled\",
                           id: 999999999999, check_suite: {id: 999999999999}}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"RED         TSan Linux subset (Clang) (cancelled)"* ]]
    [[ "$output" != *"re-run that run"* ]]
}

@test "neutral / skipped conclusions and a success status pass" {
    replay final "$GREEN_EDIT | setrun(\"TSan Linux subset (Clang)\"; \"neutral\") | setrun(\"Pillar 2 scanner\"; \"skipped\")"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
}

@test "a commit status in error is red" {
    replay final "$GREEN_EDIT | setstatus(\"CodeRabbit\"; \"error\")"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"RED         CodeRabbit (error)"* ]]
}

@test "self-exclusion: this check's own running / cancelled runs never count" {
    replay final "$GREEN_EDIT | .check_runs += [
        {name: \"$SELF\", status: \"in_progress\", conclusion: null, id: 1, check_suite: {id: 999999999999}},
        {name: \"$SELF\", status: \"completed\", conclusion: \"cancelled\", id: 2, check_suite: {id: 1}}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
    [[ "$output" != *"$SELF ("* ]]
}

@test "a required context that has not reported yet holds the verdict pending" {
    replay final "$GREEN_EDIT | .check_runs |= map(select(.name != \"Windows + MSVC\"))"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 3 ]
    [[ "$output" == *"NOT-YET     Windows + MSVC (required context, not reported)"* ]]
}

@test "the advisory exemption does not cover a REQUIRED context" {
    replay final "$GREEN_EDIT | setrun(\"Mobile texture-guard smoke (Mesa headless GL, advisory)\"; \"failure\")"
    ACG_REQUIRED_CONTEXTS="Mobile texture-guard smoke (Mesa headless GL, advisory)" run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"RED         Mobile texture-guard smoke (Mesa headless GL, advisory) (failure)"* ]]
}

@test "plan-lock-out-of-band ALONE does not downgrade a red Plan-lock gate (poller parity)" {
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\")"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    # The merge-gates poller requires a plan-lock-disposition trail too; the
    # aggregate must not be laxer than the poller it stands in for.
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-out-of-band\"]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"RED         Plan-lock gate (failure)"* ]]
    # A disposition without the out-of-band label is not an override either.
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-disposition:sibling-merged\"]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
}

# The red Plan-lock gate run's annotations: a collision on lock 'sibling-merged',
# and an infrastructure-only red (no slug).
PL_ANN_SIBLING='.planlock_annotations = ["plan-lock-gate: '"'"'docs/plans/INDEX.md'"'"' overlaps the write set of plan-lock '"'"'sibling-merged'"'"', held by a different branch."]'
PL_ANN_INFRA='.planlock_annotations = ["plan-lock-gate: origin/develop does not resolve (shallow checkout or a missing '"'"'git fetch origin develop'"'"')."]'

@test "plan-lock-out-of-band + a plan-lock-disposition (label or body) downgrades only the Plan-lock gate" {
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-out-of-band\", \"plan-lock-disposition:sibling-merged\"] | $PL_ANN_SIBLING"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
    [[ "$output" == *"DOWNGRADED  Plan-lock gate (failure)"* ]]
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [{name: \"plan-lock-out-of-band\"}] | .body = \"- plan-lock-disposition: overlap is docs-only\" | $PL_ANN_INFRA"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
    # An empty body marker is not a disposition.
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-out-of-band\"] | .body = \"plan-lock-disposition:   \""
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    replay final "$GREEN_EDIT | setrun(\"Pillar 2 scanner\"; \"failure\") | .labels = [\"plan-lock-out-of-band\", \"plan-lock-disposition:x\"]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
}

@test "plan-lock per-slug rule: a disposition that names no colliding slug leaves the Plan-lock red (poller parity)" {
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-out-of-band\", \"plan-lock-disposition:coordinated\"] | $PL_ANN_SIBLING"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"RED         Plan-lock gate (failure)"* ]]
    [[ "$output" == *"no plan-lock-disposition names the colliding lock slug(s): sibling-merged."* ]]
    # Two colliding slugs, one named: still red; both named: downgraded.
    local two='.planlock_annotations = ["plan-lock-gate: '"'"'a'"'"' overlaps the write set of plan-lock '"'"'docs-index'"'"', held by a different branch.", "plan-lock-gate: '"'"'b'"'"' overlaps the write set of plan-lock '"'"'agents-core'"'"', held by a different branch."]'
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-out-of-band\", \"plan-lock-disposition:docs-index\"] | $two"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"slug(s): agents-core."* ]]
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-out-of-band\", \"plan-lock-disposition:docs-index\"] | .body = \"plan-lock-disposition: agents-core (other file)\" | $two"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
    [[ "$output" == *"DOWNGRADED  Plan-lock gate (failure)"* ]]
}

@test "plan-lock per-slug rule: an annotation split by a %0A path still yields its slug (poller parity)" {
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-out-of-band\", \"plan-lock-disposition:coordinated\"] | .planlock_annotations = [\"plan-lock-gate: 'Source/Sync/a\nb.cpp' overlaps the write set of plan-lock 'sync-rework', held by a different branch.\"]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no plan-lock-disposition names the colliding lock slug(s): sync-rework."* ]]
}

@test "plan-lock per-slug rule: a slug in a disposition's why-part is not named (poller parity)" {
    local two='.planlock_annotations = ["plan-lock-gate: '"'"'a'"'"' overlaps the write set of plan-lock '"'"'tracker-refactor'"'"', held by a different branch.", "plan-lock-gate: '"'"'b'"'"' overlaps the write set of plan-lock '"'"'docs'"'"', held by a different branch."]'
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-out-of-band\"] | .body = \"plan-lock-disposition: tracker-refactor — only touches docs/plans/INDEX.md\" | $two"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no plan-lock-disposition names the colliding lock slug(s): docs."* ]]
}

@test "plan-lock per-slug rule: an unlearnable slug set leaves the Plan-lock red (fail closed)" {
    # No annotations at all (unreadable), an ambiguous line, and as many gate
    # lines as GitHub keeps per step (possibly truncated): none gives a set.
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-out-of-band\", \"plan-lock-disposition:sibling-merged\"]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"annotations are unreadable"* ]]
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-out-of-band\", \"plan-lock-disposition:bad_slug\"] | .planlock_annotations = [\"plan-lock-gate: 'a' overlaps the write set of plan-lock 'Bad_Slug', held by a different branch.\"]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ambiguous"* ]]
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-out-of-band\", \"plan-lock-disposition:sibling-merged\"] | .planlock_annotations = [range(10) | \"plan-lock-gate: 'f\\(.)' overlaps the write set of plan-lock 'sibling-merged', held by a different branch.\"]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"may be truncated"* ]]
}

# pl_gate_ann_jq <rows> <changed files> — a jq edit setting planlock_annotations
# to the REAL gate's lines for that lock table (messages only, the first 10
# as GitHub keeps them).
pl_gate_ann_jq() {
    local root; root="$(git rev-parse --show-toplevel)"
    printf '.planlock_annotations = %s' "$(
        ( export LTC_ROWS_OVERRIDE="$1" LTC_PROJ="$root" SMATCHET_REGISTRY_OS=posix
          . "$root/agents/scripts/core/lock-table-cache.sh" >/dev/null 2>&1
          . "$root/agents/scripts/core/plan-lock-gate.sh" >/dev/null 2>&1
          printf '%s\n' "$2" | plan_lock_gate_decide my-feature || true ) \
        | sed -n '1,10s/^::error::\(plan-lock-gate:\)/\1/p' | jq -R . | jq -cs .)"
}

@test "plan-lock per-slug rule: the #2719 replay - 2 slugs over 10 files, both named -> downgraded" {
    # Ten colliding files filled the per-file annotation page and the aggregate
    # refused a waiver that named both locks. The gate's slug summary fixes it.
    local rows="$BATS_TEST_TMPDIR/rows" t files="" i ann
    t="$(date -u +%s)"
    printf 'claude/a\t%s\tatt-w3-s1-tracker-upload\tSource/Up/\nclaude/b\t%s\tinput-ux-w3-tpl-s3-templates\tSource/Tpl/\n' "$t" "$t" > "$rows"
    for i in 1 2 3 4 5 6; do files+="Source/Up/f$i.cpp"$'\n'; done
    for i in 1 2 3 4; do files+="Source/Tpl/f$i.cpp"$'\n'; done
    ann="$(pl_gate_ann_jq "$rows" "$files")"
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-out-of-band\", \"plan-lock-disposition:att-w3-s1-tracker-upload\"] | .body = \"plan-lock-disposition: input-ux-w3-tpl-s3-templates — coordinated\" | $ann"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
    [[ "$output" == *"DOWNGRADED  Plan-lock gate (failure)"* ]]
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-out-of-band\", \"plan-lock-disposition:att-w3-s1-tracker-upload\"] | $ann"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"slug(s): input-ux-w3-tpl-s3-templates."* ]]
}

@test "plan-lock per-slug rule: 12 slugs past the annotation cap -> the summary still requires every slug" {
    local rows="$BATS_TEST_TMPDIR/rows" t files="" i ann labels='"plan-lock-out-of-band"'
    t="$(date -u +%s)"
    : > "$rows"
    for i in $(seq 10 21); do
        printf 'claude/o%s\t%s\tlock-%s\tdocs/l%s/\n' "$i" "$t" "$i" "$i" >> "$rows"
        files+="docs/l$i/x.md"$'\n'
    done
    ann="$(pl_gate_ann_jq "$rows" "$files")"
    for i in $(seq 10 20); do labels+=", \"plan-lock-disposition:lock-$i\""; done
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [$labels] | $ann"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"slug(s): lock-21."* ]]
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [$labels, \"plan-lock-disposition:lock-21\"] | $ann"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
}

@test "a missing shared plan-lock slug parser fails closed (exit 2)" {
    local d="$BATS_TEST_TMPDIR/core"
    mkdir -p "$d/merge-gates.d"
    cp "$ACG" "$d/all-checks-green.sh"
    cp "$REPO_ROOT/agents/scripts/core/merge-gates.d/10-gate-filter.sh" "$d/merge-gates.d/"
    replay final "$GREEN_EDIT"
    run bash "$d/all-checks-green.sh" --fixture "$SNAP"
    [ "$status" -eq 2 ]
    [[ "$output" == *"shared plan-lock slug parser"* ]]
}

@test "tests- / perf- / intent-out-of-band downgrade their named checks" {
    replay final "$GREEN_EDIT | setrun(\"Test-delta gate\"; \"failure\") | setrun(\"Perf PR-fast (windows-2022)\"; \"failure\")
                  | .check_runs |= map(if .name == \"Intent section\" then .conclusion = \"failure\" else . end)
                  | .labels = [{name: \"tests-out-of-band\"}, {name: \"perf-out-of-band\"}, {name: \"intent-out-of-band\"}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^  DOWNGRADED' <<<"$output")" -eq 3 ]
}

@test "cr-out-of-band needs a cr-disposition to release a pending CR findings status" {
    replay final "setrun(\"Bucket-E UI tests (Mesa headless GL)\"; \"success\") | .labels = [\"cr-out-of-band\"]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 3 ]
    [[ "$output" == *"PENDING     CR findings (0 actionable) (pending)"* ]]
    replay final "setrun(\"Bucket-E UI tests (Mesa headless GL)\"; \"success\") | .labels = [\"cr-out-of-band\", \"cr-disposition:rate-limit-acked\"]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
    replay final "setrun(\"Bucket-E UI tests (Mesa headless GL)\"; \"success\") | .labels = [\"cr-out-of-band\"] | .body = \"cr-disposition: rate-limited for hours\""
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
}

# The aggregate reads both disposition trails through the poller's own reader
# (_MG_JQ_DISPOSITION_DEF), so the attestations the poller rejects fail here too.
@test "a placeholder cr-disposition:<reason> (label or body) does not release the CR findings status" {
    local base='setrun("Bucket-E UI tests (Mesa headless GL)"; "success")'
    # The gate's own error text pasted back as a body marker.
    replay final "$base | .labels = [\"cr-out-of-band\"] | .body = \"cr-disposition:<reason>\""
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 3 ]
    [[ "$output" == *"PENDING     CR findings (0 actionable) (pending)"* ]]
    # The same placeholder as a label.
    replay final "$base | .labels = [\"cr-out-of-band\", \"cr-disposition:<reason>\"]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 3 ]
    # A bare prefix label carries no reason at all.
    replay final "$base | .labels = [\"cr-out-of-band\", \"cr-disposition:\"]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 3 ]
}

@test "a disposition marker inside an HTML comment or mid-line prose attests nothing" {
    local base='setrun("Bucket-E UI tests (Mesa headless GL)"; "success")'
    # A PR-template placeholder left in a comment block.
    replay final "$base | .labels = [\"cr-out-of-band\"] | .body = \"## Summary\n<!--\ncr-disposition: rate-limited for hours\n-->\""
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 3 ]
    # An unterminated comment hides the rest of the body too.
    replay final "$base | .labels = [\"cr-out-of-band\"] | .body = \"<!-- todo\ncr-disposition: rate-limited for hours\""
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 3 ]
    # A mention in prose is not a marker line.
    replay final "$base | .labels = [\"cr-out-of-band\"] | .body = \"Add a cr-disposition: line later.\""
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 3 ]
    # The Plan-lock trail is read by the same reader.
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-out-of-band\"] | .body = \"<!-- plan-lock-disposition: overlap is docs-only -->\" | $PL_ANN_INFRA"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    [[ "$output" == *"RED         Plan-lock gate (failure)"* ]]
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-out-of-band\"] | .body = \"plan-lock-disposition:<reason>\" | $PL_ANN_INFRA"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    # Control: the same marker on its own line outside the comment still counts.
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\") | .labels = [\"plan-lock-out-of-band\"] | .body = \"<!-- template -->\n* plan-lock-disposition: overlap is docs-only\" | $PL_ANN_INFRA"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
    [[ "$output" == *"DOWNGRADED  Plan-lock gate (failure)"* ]]
}

@test "the aggregate reads dispositions through the poller's shared reader, not a copy" {
    # One reader: all-checks-green.sh sources merge-gates.d/10-gate-filter.sh and
    # splices _MG_JQ_DISPOSITION_DEF; it never defines its own disposition().
    grep -qF 'merge-gates.d/10-gate-filter.sh' "$ACG"
    grep -qF 'ACG_DEFS="$_MG_JQ_DISPOSITION_DEF"' "$ACG"
    grep -qF 'ACG_FILTER="$ACG_DEFS"' "$ACG"
    run grep -nE '^[[:space:]]*def disposition' "$ACG"
    [ "$status" -eq 1 ]
}

@test "a missing shared disposition reader fails closed (exit 2), never a laxer verdict" {
    local d="$BATS_TEST_TMPDIR/core"
    mkdir -p "$d"
    cp "$ACG" "$d/all-checks-green.sh"
    replay final "$GREEN_EDIT"
    run bash "$d/all-checks-green.sh" --fixture "$SNAP"
    [ "$status" -eq 2 ]
    [[ "$output" == *"shared disposition reader"* ]]
}

@test "workflow wiring: job name == ACG_SELF == script default; always reports" {
    host_wf
    [ "$(grep -cxF "    name: $SELF" "$WF")" -eq 1 ]
    [ "$(grep -cxF "          ACG_SELF: $SELF" "$WF")" -eq 1 ]
    grep -qF "ACG_SELF:-$SELF}" "$ACG"
    # Always-report: no paths filter, no job-level `if:` (a skipped run reads as success).
    run grep -nE '^[[:space:]]*(paths|paths-ignore):|^    if:' "$WF"
    [ "$status" -eq 1 ]
    grep -qE '^    timeout-minutes: [0-9]+$' "$WF"
}

@test "wait budget outlasts the slowest legitimate lane; the job timeout outlasts the budget" {
    host_wf
    budget="$(sed -n 's/^MAX_WAIT="\$(int_or "\${ACG_MAX_WAIT_SECONDS:-}" \([0-9]*\))"$/\1/p' "$ACG")"
    settle="$(sed -n 's/^SETTLE="\$(int_or "\${ACG_SETTLE_SECONDS:-}" \([0-9]*\))"$/\1/p' "$ACG")"
    poll="$(sed -n 's/^POLL="\$(int_or "\${ACG_POLL_SECONDS:-}" \([0-9]*\))"$/\1/p' "$ACG")"
    job_min="$(sed -n 's/^    timeout-minutes: \([0-9]*\)$/\1/p' "$WF")"
    [ -n "$budget" ]
    [ -n "$settle" ]
    [ -n "$poll" ]
    [ -n "$job_min" ]
    # 170 min: CodeQL analyze's 90-min timeout, or Windows + MSVC 45 -> Bucket-E
    # 45 serially, each plus runner queueing.
    [ "$budget" -ge $(( 170 * 60 )) ]
    # The runner must not kill the job before the script's own timeout report:
    # budget + the longest sleep that can start just before the deadline (two
    # settle windows of grace, or a x4-widened poll) + a margin for the last poll.
    grace=$(( 2 * settle > 4 * poll ? 2 * settle : 4 * poll ))
    [ $(( job_min * 60 )) -gt $(( budget + grace + 300 )) ]
}

@test "usage errors exit 2" {
    run bash "$ACG" --fixture "$BATS_TEST_TMPDIR/absent.json"
    [ "$status" -eq 2 ]
    run bash "$ACG" --bogus
    [ "$status" -eq 2 ]
    run env -u ACG_PR ACG_REPO=o/r ACG_SHA=0000000000000000000000000000000000000000 bash "$ACG"
    [ "$status" -eq 2 ]
}

# ---------- live mode (poll loop) against a stub gh ----------

# stub_gh — a `gh` on PATH that serves canned REST responses the way
# `gh api -i` prints them (status line, headers, blank line, body): per kind
# (runs | status | pr | assoc | ann — a check run's annotations) the Nth call
# reads $STUB/<kind>.<N>.json, falling back to
# $STUB/<kind>.json, sliced by the endpoint's page / per_page. Every 200 carries
# an ETag (a checksum of the body); a request whose If-None-Match equals it gets
# a 304 with no body and exit 1, like real gh, and is tallied in $STUB/<kind>.304.
# Seams: $STUB/<kind>.<N>.fail fails that call (no response); $STUB/<kind>.<N>.ratelimited
# answers 403 with X-RateLimit-Remaining 0; $STUB/rl, when present, is sent as
# X-RateLimit-Remaining ($STUB/reset as X-RateLimit-Reset). The sleep stub
# (ACG_SLEEP_BIN="$STUB/bin/sleeplog") logs each sleep to $STUB/sleeps and then
# promotes $STUB/rl.after-sleep to $STUB/rl (a rate-limit reset arriving), and
# advances the fake clock when fake_clock installed one.
stub_gh() {
    STUB="$BATS_TEST_TMPDIR/stub"
    mkdir -p "$STUB/bin"
    cat > "$STUB/bin/gh" <<'GH'
#!/usr/bin/env bash
endpoint=""; inm=""
while [ $# -gt 0 ]; do
    case "$1" in
        api|-i|--include) ;;
        -H) case "$2" in If-None-Match:*) inm="${2#If-None-Match: }" ;; esac; shift ;;
        *) endpoint="$1" ;;
    esac
    shift
done
case "$endpoint" in
    */check-runs/*/annotations*) kind=ann; field="" ;;
    */check-runs*) kind=runs; field=check_runs ;;
    */status*) kind=status; field=statuses ;;
    */commits/*/pulls*) kind=assoc; field="" ;;
    */issues/*/comments*) kind=bugbot; field="" ;;
    */pulls/*) kind=pr; field="" ;;
    *) echo "stub gh: unexpected endpoint $endpoint" >&2; exit 1 ;;
esac
n=$(( $(cat "$STUB/$kind.count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STUB/$kind.count"
reset="$(cat "$STUB/reset" 2>/dev/null || echo 0)"
status_line() {
    printf 'HTTP/2.0 %s\r\n' "$1"
    if [ -f "$STUB/rl" ]; then
        printf 'X-Ratelimit-Remaining: %s\r\nX-Ratelimit-Reset: %s\r\n' "$(cat "$STUB/rl")" "$reset"
    fi
}
[ -e "$STUB/$kind.$n.fail" ] && { echo "stub gh: HTTP 502" >&2; exit 1; }
if [ -e "$STUB/$kind.$n.ratelimited" ]; then
    printf 'HTTP/2.0 403 Forbidden\r\nX-Ratelimit-Remaining: 0\r\nX-Ratelimit-Reset: %s\r\n\r\n{"message":"API rate limit exceeded"}\n' "$reset"
    echo "gh: API rate limit exceeded (HTTP 403)" >&2
    exit 1
fi
f="$STUB/$kind.$n.json"; [ -f "$f" ] || f="$STUB/$kind.json"
page="$(sed -n 's/.*[?&]page=\([0-9]*\).*/\1/p' <<<"$endpoint")"
per="$(sed -n 's/.*[?&]per_page=\([0-9]*\).*/\1/p' <<<"$endpoint")"
if [ -n "$field" ]; then
    body="$(jq -c --arg f "$field" --argjson p "${page:-1}" --argjson n "${per:-30}" \
        '.[$f] |= .[(($p - 1) * $n):($p * $n)]' "$f")"
else
    body="$(jq -c . "$f")"
fi
etag="\"$(printf '%s' "$body" | cksum | cut -d' ' -f1)\""
if [ -n "$inm" ] && [ "$inm" = "$etag" ]; then
    echo "$n" >> "$STUB/$kind.304"
    status_line "304 Not Modified"; printf 'Etag: %s\r\n\r\n' "$etag"
    echo "gh: HTTP 304" >&2
    exit 1
fi
status_line "200 OK"; printf 'Etag: %s\r\n\r\n%s\n' "$etag" "$body"
GH
    cat > "$STUB/bin/sleeplog" <<'SLEEP'
#!/usr/bin/env bash
echo "$1" >> "$STUB/sleeps"
if [ -f "$STUB/rl.after-sleep" ]; then mv "$STUB/rl.after-sleep" "$STUB/rl"; fi
if [ -f "$STUB/now" ]; then echo $(( $(cat "$STUB/now") + $1 )) > "$STUB/now"; fi
SLEEP
    chmod +x "$STUB/bin/gh" "$STUB/bin/sleeplog"
    export STUB
}

# serve <kind-file-stem> — REST-shape the current $SNAP into $STUB/<stem>.json
# (stem: runs | runs.<N> | status | status.<N>).
serve() {
    case "$1" in
        runs*) jq '{total_count: (.check_runs | length), check_runs}' "$SNAP" > "$STUB/$1.json" ;;
        status*) jq '{state: "success", statuses}' "$SNAP" > "$STUB/$1.json" ;;
    esac
}

serve_status_from_final() { replay final "$GREEN_EDIT"; serve status; }

serve_pr() { # <head-sha> [state]
    jq -n --arg h "$1" --arg s "${2:-open}" '{head: {sha: $h}, state: $s, labels: [], body: ""}' > "$STUB/pr.json"
}

# serve_assoc '<jq array>' — the head commit's associated pulls
# (GET .../commits/<sha>/pulls); $h is bound to $HEAD_SHA.
serve_assoc() {
    jq -n --arg h "$HEAD_SHA" "$1" > "$STUB/assoc.json"
}

# fake_clock — a `date` on the stub PATH whose `date +%s` reads $STUB/now, which
# the sleeplog stub advances by each sleep, so the wait budget can run out
# inside a test. Every other `date` call goes to the real binary.
fake_clock() {
    local real
    real="$(command -v date)"
    date +%s > "$STUB/now"
    cat > "$STUB/bin/date" <<CLOCK
#!/usr/bin/env bash
if [ "\$*" = "+%s" ] && [ -f "\$STUB/now" ]; then cat "\$STUB/now"; else exec "$real" "\$@"; fi
CLOCK
    chmod +x "$STUB/bin/date"
}

HEAD_SHA="dfa2e0ce6c52711d0825e5aa772818785050887f"

run_live() {
    run env PATH="$STUB/bin:$PATH" ACG_SLEEP_BIN=true ACG_REPO=o/r ACG_PR=2286 ACG_SHA="$HEAD_SHA" \
        ACG_REQUIRED_CONTEXTS="$(jq -r '.required_contexts | join("\n")' "$FIXTURE")" "$@" \
        bash "$ACG"
}

@test "live: with no override the required set is the host config project-config.sh resolves" {
    # A bare three-levels-up climb lands on agent-layer/ once the layer is a
    # submodule, where the LAYER's own project.config.json would swap the layer's
    # required contexts in while gating a host PR. The file must come from
    # project-config.sh's resolution (here its SMATCHET_PROJECT_CONFIG rung).
    local cfg="$BATS_TEST_TMPDIR/host-config.json"
    jq -n '{branch_protection: {required_contexts: ["Host-only required lane"]}}' > "$cfg"
    stub_gh; replay final "$GREEN_EDIT"; serve runs; serve status; serve_pr "$HEAD_SHA"
    run env -u ACG_REQUIRED_CONTEXTS -u PC_CONFIG_FILE PATH="$STUB/bin:$PATH" ACG_SLEEP_BIN=true \
        ACG_REPO=o/r ACG_PR=2286 ACG_SHA="$HEAD_SHA" ACG_MAX_WAIT_SECONDS=0 \
        SMATCHET_PROJECT_CONFIG="$cfg" bash "$ACG"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Host-only required lane"* ]]
}

# layer_tree <dir> — a minimal agent layer at <dir>: all-checks-green.sh, the gate
# modules it sources, project-config.sh, and the LAYER's own project.config.json
# (required context "Layer-only lane"), committed as its own repo.
layer_tree() {
    mkdir -p "$1/agents/scripts/core/merge-gates.d" "$1/scripts/dev"
    cp "$ACG" "$1/agents/scripts/core/"
    cp "$REPO_ROOT/agents/scripts/core/merge-gates.d/10-gate-filter.sh" \
       "$REPO_ROOT/agents/scripts/core/merge-gates.d/20-planlock-slugs.sh" "$1/agents/scripts/core/merge-gates.d/"
    cp "$REPO_ROOT/scripts/dev/project-config.sh" "$1/scripts/dev/"
    jq -n '{branch_protection: {required_contexts: ["Layer-only lane"]}}' > "$1/project.config.json"
    git -C "$1" init -q -b develop
    git -C "$1" add -A
    git -C "$1" -c user.email=t@t -c user.name=t commit -qm layer
}

# host_tree <dir> — a host repo whose project.config.json requires
# "Host-only required lane".
host_tree() {
    mkdir -p "$1"
    git -C "$1" init -q -b develop
    jq -n '{branch_protection: {required_contexts: ["Host-only required lane"]}}' > "$1/project.config.json"
}

# run_from_host <host> [VAR=value ...] — the live run from the host checkout's
# root, as the host workflow runs it, with no inherited config roots.
run_from_host() {
    local host="$1"
    shift
    run env -u ACG_REQUIRED_CONTEXTS -u PC_CONFIG_FILE -u PROJECT_ROOT -u AGENT_LAYER_ROOT \
        -u SMATCHET_PROJECT_CONFIG -u SMATCHET_PROJECT_ROOT_OVERRIDE \
        PATH="$STUB/bin:$PATH" ACG_SLEEP_BIN=true ACG_REPO=o/r ACG_PR=2286 ACG_SHA="$HEAD_SHA" \
        ACG_MAX_WAIT_SECONDS=0 "$@" \
        bash -c 'cd "$1" && bash agent-layer/agents/scripts/core/all-checks-green.sh' _ "$host"
}

@test "live: from a layer mounted as the host's agent-layer/ submodule, the HOST config's required set gates" {
    # Inside the mount, ../../../project.config.json is the LAYER's config; the
    # host's comes from project-config.sh's superproject rung.
    local t="$BATS_TEST_TMPDIR/mount"
    layer_tree "$t/layer"
    host_tree "$t/host"
    git -C "$t/host" -c protocol.file.allow=always submodule add -q "$t/layer" agent-layer
    stub_gh; replay final "$GREEN_EDIT"; serve runs; serve status; serve_pr "$HEAD_SHA"
    run_from_host "$t/host"
    [ "$status" -eq 1 ]
    [[ "$output" == *"NOT-YET     Host-only required lane"* ]]
    [[ "$output" != *"Layer-only lane"* ]]
}

@test "live: the host workflow's PROJECT_ROOT=. and PC_CONFIG_FILE win over a plain agent-layer/ checkout" {
    # A layer checked out as a plain directory has no superproject link, so only
    # the workflow's own roots can name the host.
    local t="$BATS_TEST_TMPDIR/plain"
    host_tree "$t/host"
    layer_tree "$t/host/agent-layer"
    jq -n '{branch_protection: {required_contexts: ["Explicit file lane"]}}' > "$t/explicit.json"
    stub_gh; replay final "$GREEN_EDIT"; serve runs; serve status; serve_pr "$HEAD_SHA"
    run_from_host "$t/host" PROJECT_ROOT=.
    [ "$status" -eq 1 ]
    [[ "$output" == *"NOT-YET     Host-only required lane"* ]]
    [[ "$output" != *"Layer-only lane"* ]]
    rm -f "$STUB"/*.count
    run_from_host "$t/host" PROJECT_ROOT=. PC_CONFIG_FILE="$t/explicit.json"
    [ "$status" -eq 1 ]
    [[ "$output" == *"NOT-YET     Explicit file lane"* ]]
    [[ "$output" != *"Host-only required lane"* ]]
}

@test "live: the first blocking red fails fast (one poll, ::error names it)" {
    stub_gh; replay "2026-10-04T01:56:45Z"; serve runs; serve status; serve_pr "$HEAD_SHA"
    run_live
    [ "$status" -eq 1 ]
    [ "$(cat "$STUB/runs.count")" -eq 1 ]
    [[ "$output" == *"::error title=All checks green — blocking red::Bucket-E UI tests (Mesa headless GL) (failure)"* ]]
}

@test "live: a cancelled run whose newer twin registers during the grace re-poll does not fail" {
    # Smatchet#2364: a two-label add started perf-pr-fast twice and its concurrency group
    # cancelled the older run; the aggregate read the head before the newer run's check
    # run was listed, and failed at once on a red the newer (green) run superseded.
    stub_gh; serve_pr "$HEAD_SHA"
    replay final "$GREEN_EDIT | setrun(\"TSan Linux subset (Clang)\"; \"cancelled\")"
    serve runs.1; serve status
    replay final "$GREEN_EDIT | setrun(\"TSan Linux subset (Clang)\"; \"cancelled\")
                  | .check_runs += [{name: \"TSan Linux subset (Clang)\", status: \"completed\", conclusion: \"success\",
                                     id: 999999999999, check_suite: {id: 999999999999}}]"
    serve runs
    run_live
    [ "$status" -eq 0 ]
    [[ "$output" == *"only cancelled check(s) are red: TSan Linux subset (Clang) (cancelled)"* ]]
    [[ "$output" == *"PASS — every other check is terminal and green"* ]]
}

@test "live: a cancelled run still newest after the grace re-poll is red" {
    stub_gh; serve_pr "$HEAD_SHA"
    replay final "$GREEN_EDIT | setrun(\"TSan Linux subset (Clang)\"; \"cancelled\")"
    serve runs; serve status
    run_live ACG_SLEEP_BIN="$STUB/bin/sleeplog" ACG_SETTLE_SECONDS=7
    [ "$status" -eq 1 ]
    [ "$(cat "$STUB/runs.count")" -eq 2 ]
    grep -qx 7 "$STUB/sleeps"
    [[ "$output" == *"::error title=All checks green — blocking red::TSan Linux subset (Clang) (cancelled)"* ]]
}

TSAN_CANCELLED='setrun("TSan Linux subset (Clang)"; "cancelled")'
PILLAR_QUEUED='.check_runs |= map(if .name == "Pillar 2 scanner" then .status = "queued" | .conclusion = null | .check_suite.id = 999999999998 else . end)'
PILLAR_QUEUED_OLD='.check_runs |= map(if .name == "Pillar 2 scanner" then .status = "queued" | .conclusion = null | .check_suite.id = 1 else . end)'

@test "live: a cancelled run is not judged while a newer suite is pending, and its late twin supersedes it" {
    # Smatchet#2831: three hours of runner queue sat between the cancelled perf run and the newer
    # run's job, which registers only after its `needs:` predecessor ran.
    stub_gh; serve_pr "$HEAD_SHA"; serve_status_from_final
    replay final "$GREEN_EDIT | $TSAN_CANCELLED | $PILLAR_QUEUED"
    serve runs.1; serve runs.2; serve runs.3
    replay final "$GREEN_EDIT | $TSAN_CANCELLED
                  | .check_runs += [{name: \"TSan Linux subset (Clang)\", status: \"completed\", conclusion: \"success\",
                                     id: 999999999999, check_suite: {id: 999999999999}}]"
    serve runs
    run_live
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(grep -c 'may still be replaced by a newer run: TSan Linux subset (Clang) (cancelled)' <<<"$output")" -eq 3 ]
}

@test "live: a cancelled run nothing replaced is red once the pending checks are done" {
    stub_gh; serve_pr "$HEAD_SHA"; serve_status_from_final
    replay final "$GREEN_EDIT | $TSAN_CANCELLED | $PILLAR_QUEUED"
    serve runs.1; serve runs.2
    replay final "$GREEN_EDIT | $TSAN_CANCELLED"
    serve runs
    run_live
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(cat "$STUB/runs.count")" -eq 4 ]
    [[ "$output" == *"::error title=All checks green — blocking red::TSan Linux subset (Clang) (cancelled)"* ]]
}

@test "live: waiting for a cancelled run's replacement ends red at the budget" {
    stub_gh; fake_clock; serve_pr "$HEAD_SHA"; serve_status_from_final
    replay final "$GREEN_EDIT | $TSAN_CANCELLED | $PILLAR_QUEUED"
    serve runs
    run_live ACG_SLEEP_BIN="$STUB/bin/sleeplog" ACG_MAX_WAIT_SECONDS=300
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Red already: TSan Linux subset (Clang) (cancelled)"* ]]
    [[ "$output" == *"RED         TSan Linux subset (Clang) (cancelled)"* ]]
}

@test "live: with three runs of one check, the cancelled middle one waits for the newest" {
    # Run 1 finished, run 2 was cancelled by run 3, whose job has not registered yet.
    stub_gh; serve_pr "$HEAD_SHA"; serve_status_from_final
    MIDDLE='.check_runs += [{name: "TSan Linux subset (Clang)", status: "completed", conclusion: "cancelled",
                             id: 999999999990, check_suite: {id: 999999999990}}]'
    replay final "$GREEN_EDIT | $PILLAR_QUEUED | $MIDDLE"
    serve runs.1; serve runs.2; serve runs.3
    replay final "$GREEN_EDIT | $MIDDLE | .check_runs += [{name: \"TSan Linux subset (Clang)\", status: \"completed\",
                  conclusion: \"success\", id: 999999999999, check_suite: {id: 999999999999}}]"
    serve runs
    run_live
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "live: a cancelled run with nothing newer pending is red after one grace re-poll" {
    # A job killed by its own timeout-minutes also concludes cancelled; no replacement is coming.
    stub_gh; fake_clock; serve_pr "$HEAD_SHA"; serve_status_from_final
    replay final "$GREEN_EDIT | $TSAN_CANCELLED | $PILLAR_QUEUED_OLD"
    serve runs
    run_live ACG_SLEEP_BIN="$STUB/bin/sleeplog" ACG_MAX_WAIT_SECONDS=900
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(cat "$STUB/runs.count")" -eq 2 ]
    [[ "$output" == *"blocking red::TSan Linux subset (Clang) (cancelled)"* ]]
}

@test "live: a wait after the grace re-poll earns a new grace once nothing newer is pending" {
    stub_gh; fake_clock; serve_pr "$HEAD_SHA"; serve_status_from_final
    replay final "$GREEN_EDIT | $TSAN_CANCELLED"; serve runs.1; serve runs
    replay final "$GREEN_EDIT | $TSAN_CANCELLED | $PILLAR_QUEUED"; serve runs.2
    run_live ACG_SLEEP_BIN="$STUB/bin/sleeplog" ACG_MAX_WAIT_SECONDS=900
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(cat "$STUB/runs.count")" -eq 4 ]
}

@test "live: a cancelled red next to any other red still fails fast" {
    stub_gh; serve_pr "$HEAD_SHA"
    replay final "$GREEN_EDIT | setrun(\"TSan Linux subset (Clang)\"; \"cancelled\")
                  | setrun(\"Bucket-E UI tests (Mesa headless GL)\"; \"failure\")"
    serve runs; serve status
    run_live
    [ "$status" -eq 1 ]
    [ "$(cat "$STUB/runs.count")" -eq 1 ]
    [[ "$output" != *"only cancelled check(s) are red"* ]]
}

@test "live: all green passes only after a settle re-poll sees the same set" {
    stub_gh; replay final "$GREEN_EDIT"; serve runs; serve status; serve_pr "$HEAD_SHA"
    run_live
    [ "$status" -eq 0 ]
    [ "$(cat "$STUB/runs.count")" -eq 2 ]
    [[ "$output" == *"PASS — every other check is terminal and green"* ]]
}

# serve_planlock_waiver <disposition label> <annotation messages jq array> — a
# red Plan-lock gate on the head, plan-lock-out-of-band + the disposition on
# the PR, and the red run's annotations at its check-run id.
serve_planlock_waiver() {
    replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\")"
    serve runs; serve status
    jq -n --arg h "$HEAD_SHA" --arg d "$1" \
        '{head: {sha: $h}, state: "open", labels: [{name: "plan-lock-out-of-band"}, {name: $d}], body: ""}' > "$STUB/pr.json"
    jq -n "$2 | map({annotation_level: \"failure\", message: .})" > "$STUB/ann.json"
}

@test "live: a plan-lock waiver naming the colliding slug read from the red run's annotations downgrades it" {
    stub_gh
    serve_planlock_waiver plan-lock-disposition:sibling-merged \
        '["plan-lock-gate: '"'"'docs/plans/INDEX.md'"'"' overlaps the write set of plan-lock '"'"'sibling-merged'"'"', held by a different branch."]'
    run_live
    [ "$status" -eq 0 ]
    [[ "$output" == *"DOWNGRADED  Plan-lock gate (failure)"* ]]
    [ "$(cat "$STUB/ann.count")" -ge 1 ]
}

@test "live: a plan-lock waiver that names another slug stays red, and an annotation read error is retried" {
    stub_gh
    serve_planlock_waiver plan-lock-disposition:coordinated \
        '["plan-lock-gate: '"'"'docs/plans/INDEX.md'"'"' overlaps the write set of plan-lock '"'"'sibling-merged'"'"', held by a different branch."]'
    touch "$STUB/ann.1.fail"
    run_live
    [ "$status" -eq 1 ]
    [[ "$output" == *"GitHub API error (1/"* ]]
    [[ "$output" == *"RED         Plan-lock gate (failure)"* ]]
    [[ "$output" == *"names the colliding lock slug(s): sibling-merged."* ]]
}

@test "live: a check appearing during the settle window is waited for" {
    stub_gh; serve_pr "$HEAD_SHA"
    replay final "$GREEN_EDIT"; serve runs.1; serve status
    replay final "$GREEN_EDIT | .check_runs += [{name: \"Late lane\", status: \"queued\", conclusion: null, id: 5, check_suite: {id: 100700000000}}]"
    serve runs.2
    replay final "$GREEN_EDIT | .check_runs += [{name: \"Late lane\", status: \"completed\", conclusion: \"success\", id: 5, check_suite: {id: 100700000000}}]"
    serve runs
    run_live
    [ "$status" -eq 0 ]
    [ "$(cat "$STUB/runs.count")" -eq 4 ]
    [[ "$output" == *"waiting on: Late lane (queued)"* ]]
}

@test "live: a moved PR head voids the run (exit 1, superseded)" {
    stub_gh; replay final "$GREEN_EDIT"; serve runs; serve status
    serve_pr "1111111111111111111111111111111111111111"
    run_live
    [ "$status" -eq 1 ]
    [[ "$output" == *"superseded"* ]]
}

# merged_pr — serve the PR as merged (GitHub reports state closed + merged true).
merged_pr() {
    jq -n --arg h "$HEAD_SHA" '{head: {sha: $h}, state: "closed", merged: true, labels: [], body: ""}' > "$STUB/pr.json"
}

@test "live: a merged PR ends the run green as moot when no open PR shares its head" {
    # Even with a red check on the head: there is no merge left to gate, and a
    # FAILURE left on a merged head reads as a gate escape.
    stub_gh; replay "2026-10-04T01:56:45Z"; serve runs; serve status; merged_pr
    serve_assoc '[{number: 2286, state: "closed", head: {sha: $h}}]'
    run_live
    [ "$status" -eq 0 ]
    [[ "$output" == *"verdict moot: PR is merged"* ]]
    [[ "$output" != *"::error"* ]]
}

@test "live: a PR closed without merging ends red, never a moot green" {
    # Check runs belong to the commit: a green here would also be the aggregate
    # of any other PR on this head, re-armed by a later label or body edit.
    stub_gh; replay "2026-10-04T01:56:45Z"; serve runs; serve status; serve_pr "$HEAD_SHA" closed
    serve_assoc '[]'
    run_live
    [ "$status" -eq 1 ]
    [[ "$output" == *"PR closed::PR #2286 is closed without a merge"* ]]
    [[ "$output" != *"verdict moot"* ]]
}

@test "live: a merged PR whose head another open PR shares ends red" {
    stub_gh; replay final "$GREEN_EDIT"; serve runs; serve status; merged_pr
    serve_assoc '[{number: 2286, state: "closed", head: {sha: $h}},
                  {number: 2290, state: "open", head: {sha: $h}},
                  {number: 2291, state: "open", head: {sha: "2222222222222222222222222222222222222222"}}]'
    run_live
    [ "$status" -eq 1 ]
    [[ "$output" == *"head shared::PR #2286 is merged, but open PR(s) #2290 share head"* ]]
    [[ "$output" != *"#2291"* ]]
    [[ "$output" != *"verdict moot"* ]]
}

@test "live: a merged PR whose associated-PR lookup fails ends red (fail-closed)" {
    stub_gh; replay final "$GREEN_EDIT"; serve runs; serve status; merged_pr
    serve_assoc '[]'
    : > "$STUB/assoc.1.fail"
    run_live
    [ "$status" -eq 1 ]
    [[ "$output" == *"could not be listed"* ]]
    [[ "$output" != *"verdict moot"* ]]
}

@test "live: still pending when the budget is spent -> timeout is red" {
    stub_gh; replay "2026-10-04T01:43:54Z"; serve runs; serve status; serve_pr "$HEAD_SHA"
    run_live ACG_MAX_WAIT_SECONDS=0
    [ "$status" -eq 1 ]
    [[ "$output" == *"timed out"* ]]
    [[ "$output" == *"PENDING     CodeQL analyze (c-cpp) (in_progress)"* ]]
}

@test "live: no sleep runs past the wait budget; API errors at the deadline report the pending set" {
    # The API-error backoff (2 x poll, up to 300 s) used to ignore the deadline:
    # nine failures could run ~27 min past the budget, beyond the job's
    # timeout-minutes, so the runner killed the job before the script reported.
    stub_gh; replay "2026-10-04T01:43:54Z"; serve runs; serve status; serve_pr "$HEAD_SHA"
    fake_clock
    for i in 2 3 4 5 6; do : > "$STUB/runs.$i.fail"; done
    run_live ACG_SLEEP_BIN="$STUB/bin/sleeplog" ACG_MAX_WAIT_SECONDS=100 ACG_POLL_SECONDS=90
    [ "$status" -eq 1 ]
    [[ "$output" == *"timed out::the GitHub API failed"* ]]
    [[ "$output" == *"PENDING     CodeQL analyze (c-cpp) (in_progress)"* ]]
    [ "$(awk '{ t += $1 } END { print t }' "$STUB/sleeps")" -le 100 ]
}

@test "live: transient API errors are retried; persistent ones fail closed (exit 2)" {
    stub_gh; replay final "$GREEN_EDIT"; serve runs; serve status; serve_pr "$HEAD_SHA"
    : > "$STUB/runs.1.fail"
    run_live
    [ "$status" -eq 0 ]
    [[ "$output" == *"GitHub API error (1/10)"* ]]
    rm -f "$STUB"/*.count
    for i in 1 2 3; do : > "$STUB/runs.$i.fail"; done
    run_live ACG_MAX_API_FAILURES=3
    [ "$status" -eq 2 ]
    [[ "$output" == *"GitHub API unavailable"* ]]
}

# ---------- live mode: REST budget (conditional requests + rate limit) ----------

@test "live: an unchanged list is revalidated with If-None-Match (a free 304) and its cached body reused" {
    stub_gh; replay final "$GREEN_EDIT"; serve runs; serve status; serve_pr "$HEAD_SHA"
    run_live
    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS — every other check is terminal and green"* ]]
    # Poll 1 fetches; the settle poll's identical lists come back 304.
    [ "$(cat "$STUB/runs.count")" -eq 2 ]
    [ "$(wc -l < "$STUB/runs.304")" -eq 1 ]
    [ "$(wc -l < "$STUB/status.304")" -eq 1 ]
}

@test "live: every page of a paginated list is read (a red on a later page still fails fast)" {
    stub_gh; replay "2026-10-04T01:56:45Z"; serve runs; serve status; serve_pr "$HEAD_SHA"
    run_live ACG_PER_PAGE=5
    [ "$status" -eq 1 ]
    [[ "$output" == *"blocking red::Bucket-E UI tests (Mesa headless GL) (failure)"* ]]
    [ "$(cat "$STUB/runs.count")" -gt 1 ]
    # A full green head across pages passes, and the settle poll is all 304s.
    rm -f "$STUB"/*.count "$STUB"/*.304
    replay final "$GREEN_EDIT"; serve runs; serve status
    run_live ACG_PER_PAGE=20
    [ "$status" -eq 0 ]
    pages="$(( ($(jq '.check_runs | length' "$SNAP") + 19) / 20 ))"
    [ "$(cat "$STUB/runs.count")" -eq $(( pages * 2 )) ]
    [ "$(wc -l < "$STUB/runs.304")" -eq "$pages" ]
}

@test "live: a low REST budget widens the poll interval x4" {
    stub_gh; serve_pr "$HEAD_SHA"
    replay "2026-10-04T01:43:54Z"; serve runs.1; serve status.1
    replay final "$GREEN_EDIT"; serve runs; serve status
    echo 150 > "$STUB/rl"
    run_live ACG_SLEEP_BIN="$STUB/bin/sleeplog" ACG_POLL_SECONDS=90
    [ "$status" -eq 0 ]
    [[ "$output" == *"REST budget low (150 calls left) — poll interval widened to 360s"* ]]
    [ "$(head -n 1 "$STUB/sleeps")" -eq 360 ]
}

@test "live: a nearly exhausted REST budget pauses polling until the reset, within the wait budget" {
    stub_gh; serve_pr "$HEAD_SHA"
    replay "2026-10-04T01:43:54Z"; serve runs.1; serve status.1
    replay final "$GREEN_EDIT"; serve runs; serve status
    echo 10 > "$STUB/rl"; echo 900 > "$STUB/rl.after-sleep"
    echo $(( $(date +%s) + 1000 )) > "$STUB/reset"
    run_live ACG_SLEEP_BIN="$STUB/bin/sleeplog"
    [ "$status" -eq 0 ]
    [[ "$output" == *"has 10 REST calls left; pausing polls"* ]]
    [ "$(head -n 1 "$STUB/sleeps")" -ge 1000 ]
    # The pause never outlasts the wait budget.
    rm -f "$STUB"/*.count "$STUB"/*.304 "$STUB/sleeps"
    echo 10 > "$STUB/rl"; echo 900 > "$STUB/rl.after-sleep"
    run_live ACG_SLEEP_BIN="$STUB/bin/sleeplog" ACG_MAX_WAIT_SECONDS=120
    [ "$status" -eq 0 ]
    [ "$(head -n 1 "$STUB/sleeps")" -le 120 ]
}

@test "live: a rate-limited 403 pauses until the reset instead of counting as an API failure" {
    stub_gh; replay final "$GREEN_EDIT"; serve runs; serve status; serve_pr "$HEAD_SHA"
    : > "$STUB/runs.1.ratelimited"
    echo 900 > "$STUB/rl.after-sleep"
    echo $(( $(date +%s) + 600 )) > "$STUB/reset"
    run_live ACG_SLEEP_BIN="$STUB/bin/sleeplog" ACG_MAX_API_FAILURES=1
    [ "$status" -eq 0 ]
    [[ "$output" == *"rate-limited by GitHub"* ]]
    [[ "$output" != *"GitHub API error"* ]]
    [ "$(head -n 1 "$STUB/sleeps")" -ge 600 ]
}

# ---------- usage-capped Bugbot (#2410) ----------

# queued_bugbot <started_at> — the green baseline plus a Cursor Bugbot run that
# never left `queued`.
queued_bugbot() {
    replay final "$GREEN_EDIT | .check_runs += [{id: 999999999999, name: \"Cursor Bugbot\", status: \"queued\",
        conclusion: null, started_at: \"$1\", completed_at: null, details_url: \"\", check_suite: {id: 999999999999}}]"
    stub_gh; serve runs; serve status; serve_pr "$HEAD_SHA"
}

# bugbot_says <login> <created_at> <body> — the PR's one conversation comment.
bugbot_says() {
    jq -n --arg u "$1" --arg t "$2" --arg b "$3" '[{user: {login: $u}, created_at: $t, body: $b}]' > "$STUB/bugbot.json"
}
CAPPED="<h3>Bugbot couldn't run - usage limit reached</h3>"

@test "bugbot cap: a queued run its usage-limit comment answers does not hold the verdict (#2410)" {
    queued_bugbot "2026-11-12T20:13:10Z"
    bugbot_says "cursor[bot]" "2026-11-12T20:13:12Z" "$CAPPED"
    run_live
    [ "$status" -eq 0 ]
    [[ "$output" == *"CAPPED      Cursor Bugbot (queued)"* ]]
    # The comments are read once; an established cap is not re-fetched.
    [ "$(cat "$STUB/bugbot.count")" -eq 1 ]
}

@test "bugbot cap: a queued run with no usage-limit comment still holds the verdict" {
    queued_bugbot "2026-11-12T20:13:10Z"
    bugbot_says "cursor[bot]" "2026-11-12T20:13:12Z" "Bugbot is reviewing your changes"
    run_live ACG_MAX_WAIT_SECONDS=0
    [ "$status" -eq 1 ]
    [[ "$output" == *"PENDING     Cursor Bugbot (queued)"* ]]
}

@test "bugbot cap: a usage-limit comment from an earlier head does not cover this run" {
    queued_bugbot "2026-11-12T20:13:10Z"
    bugbot_says "cursor[bot]" "2026-11-12T13:28:18Z" "$CAPPED"
    run_live ACG_MAX_WAIT_SECONDS=0
    [ "$status" -eq 1 ]
    [[ "$output" == *"PENDING     Cursor Bugbot (queued)"* ]]
}

@test "bugbot cap: only cursor[bot] can declare it" {
    queued_bugbot "2026-11-12T20:13:10Z"
    bugbot_says "someone" "2026-11-12T20:13:12Z" "$CAPPED"
    run_live ACG_MAX_WAIT_SECONDS=0
    [ "$status" -eq 1 ]
    [[ "$output" == *"PENDING     Cursor Bugbot (queued)"* ]]
}

@test "bugbot cap: a run queued for less than the settle window stays pending, comments unread" {
    queued_bugbot "$(jq -nr 'now | todateiso8601')"
    bugbot_says "cursor[bot]" "$(jq -nr 'now | todateiso8601')" "$CAPPED"
    run_live ACG_MAX_WAIT_SECONDS=0
    [ "$status" -eq 1 ]
    [[ "$output" == *"PENDING     Cursor Bugbot (queued)"* ]]
    [ ! -f "$STUB/bugbot.count" ]
}

@test "bugbot cap: an unreadable comment list leaves the run pending, not an API failure" {
    queued_bugbot "2026-11-12T20:13:10Z"
    bugbot_says "cursor[bot]" "2026-11-12T20:13:12Z" "$CAPPED"
    touch "$STUB/bugbot.1.fail"
    run_live ACG_MAX_WAIT_SECONDS=0 ACG_MAX_API_FAILURES=1
    [ "$status" -eq 1 ]
    [[ "$output" == *"PENDING     Cursor Bugbot (queued)"* ]]
}

@test "bugbot cap: a required Cursor Bugbot is never waived" {
    queued_bugbot "2026-11-12T20:13:10Z"
    bugbot_says "cursor[bot]" "2026-11-12T20:13:12Z" "$CAPPED"
    run_live ACG_REQUIRED_CONTEXTS="Cursor Bugbot" ACG_MAX_WAIT_SECONDS=0
    [ "$status" -eq 1 ]
    [[ "$output" == *"PENDING     Cursor Bugbot (queued)"* ]]
}
