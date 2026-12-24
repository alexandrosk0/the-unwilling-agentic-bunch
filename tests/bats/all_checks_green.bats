#!/usr/bin/env bats
# tests/bats/all_checks_green.bats
# ----------------------------------------------------------------------------
# Bats coverage for agents/scripts/core/all-checks-green.sh — the decision logic of
# the `All checks green (block-on-any-red)` aggregate check
# (the host's .github/workflows/all-checks-green.yml; host backlog
# infra/2026-10-04-native-auto-merge-merges-past-a-red-non-required-check, host
# postmortems.md 2026-10-04 #2286). The workflow-wiring cases read the host's
# workflows and skip in a standalone layer checkout.
#
# Fixture: tests/fixtures/all_checks_green_pr2286.json — PR #2286's real head
# check list (52 runs + 2 statuses, final states). `replay <ts>` rebuilds the head
# as GitHub showed it at <ts>: runs not yet started are dropped, runs completed
# later read in_progress. The three replay timestamps are the postmortem's.
#
# Live-mode cases run one evaluation against a stub `gh` that serves canned REST
# pages and records every check run written.
#
# Requires: bash, bats, jq (the wiring cases also python3 with PyYAML).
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

# host_wf_query <python expr> — evaluate an expression over the host's workflows:
# `wf` maps file name -> parsed YAML, `on(w)` is a workflow's trigger mapping, `acg`
# is all-checks-green.yml. Prints the result, one line per list item.
host_wf_query() {
    python3 - "$(dirname "$WF")" "$1" <<'PY'
import glob, os, sys
import yaml
wf = {os.path.basename(p): yaml.safe_load(open(p, encoding="utf-8")) for p in glob.glob(sys.argv[1] + "/*.yml")}
def on(w):
    t = w.get("on", w.get(True))
    if isinstance(t, str):
        t = [t]
    return {k: None for k in t} if isinstance(t, list) else t
def types(w, event):
    return (on(w).get(event) or {}).get("types", ["opened", "synchronize", "reopened"])
acg = wf["all-checks-green.yml"]
r = eval(sys.argv[2])
print("\n".join(map(str, r)) if isinstance(r, (list, set)) else r)
PY
}

@test "workflow wiring: ACG_SELF == script default == the api-reported marker, and no job carries the name" {
    host_wf
    [ "$(grep -cxF "          ACG_SELF: $SELF" "$WF")" -eq 1 ]
    grep -qF "ACG_SELF:-$SELF}" "$ACG"
    [ "$(grep -cxF "# ci-required-context: api-reported $SELF" "$WF")" -eq 1 ]
    # A job of that name would publish its own conclusion as the required context.
    run host_wf_query '[j for w in wf.values() for j, d in w["jobs"].items() if d.get("name", j) == "'"$SELF"'"]'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "workflow wiring: every workflow that runs on pull requests is watched, by its exact name" {
    host_wf
    # An unlisted workflow that finishes last would leave the aggregate pending for good.
    run host_wf_query '(lambda pr, listed: ["missing: " + n for n in sorted(pr - listed)] + ["stale: " + n for n in sorted(listed - pr)])(
        {w["name"] for w in wf.values() if any(e.startswith("pull_request") and types(w, e) != ["closed"] for e in on(w))},
        set(on(acg)["workflow_run"]["workflows"]))'
    [ "$status" -eq 0 ]
    [ -z "$output" ] || { echo "$output"; false; }
    [ "$(host_wf_query 'len(on(acg)["workflow_run"]["workflows"])')" -gt 10 ]
}

@test "workflow wiring: CR finding gate starts on every PR change that can alter the verdict" {
    host_wf
    # Its start puts a finished aggregate back to pending and its end re-reads the
    # labels and body, so the aggregate needs no pull_request trigger of its own.
    run host_wf_query '{"opened","synchronize","reopened","labeled","unlabeled","edited","ready_for_review"} - set(types(wf["cr-finding-gate.yml"], "pull_request"))'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(host_wf_query 'sorted(on(acg)["workflow_run"]["types"])' | tr '\n' ' ')" = "completed requested " ]
    [ "$(host_wf_query 'wf["cr-finding-gate.yml"]["name"]')" = "CR finding gate" ]
}

@test "workflow wiring: a comment-triggered CR gate run's name resolves back to its PR" {
    host_wf
    local fmt re
    fmt="$(host_wf_query 'wf["cr-finding-gate.yml"]["run-name"]' | sed -n "s/.*format('\([^']*\)'.*/\1/p")"
    [ -n "$fmt" ]
    host_wf_query 'acg["jobs"]["resolve"]["steps"][0]["run"]' > "$BATS_TEST_TMPDIR/resolve.sh"
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    printf '#!/usr/bin/env bash\necho "$2" >> "$GH_LOG"\necho abc123\n' > "$BATS_TEST_TMPDIR/bin/gh"
    chmod +x "$BATS_TEST_TMPDIR/bin/gh"
    export GH_LOG="$BATS_TEST_TMPDIR/gh.log" GITHUB_OUTPUT="$BATS_TEST_TMPDIR/out" REPO=o/r
    sed -i 's/abc123/[abc123]/' "$BATS_TEST_TMPDIR/bin/gh"
    RUN_TITLE="${fmt/\{0\}/2286}" PATH="$BATS_TEST_TMPDIR/bin:$PATH" run bash "$BATS_TEST_TMPDIR/resolve.sh"
    [ "$status" -eq 0 ]
    [ "$(cat "$GH_LOG")" = "repos/o/r/pulls/2286" ]
    [ "$(cat "$GITHUB_OUTPUT")" = "shas=[abc123]" ]
    # Any other title (a PR title is free text) is refused, never guessed at.
    RUN_TITLE="fix: CR finding gate: comment on #7" PATH="$BATS_TEST_TMPDIR/bin:$PATH" run bash "$BATS_TEST_TMPDIR/resolve.sh"
    [ "$status" -eq 1 ]
    [ "$(wc -l < "$GH_LOG")" -eq 1 ]
}

@test "workflow wiring: least privilege, no PR code, one evaluation per commit" {
    host_wf
    [ "$(host_wf_query 'acg["permissions"]')" = "{}" ]
    [ "$(host_wf_query 'sorted(j + ":" + k for j, d in acg["jobs"].items() for k, v in d["permissions"].items() if v == "write")')" = "evaluate:checks" ]
    # Checkout takes no ref / repository, so workflow_run gets the default branch.
    [ "$(host_wf_query 'str([sorted(s["with"]) for d in acg["jobs"].values() for s in d["steps"] if "checkout" in s.get("uses", "")])')" = \
      "[['persist-credentials', 'sparse-checkout', 'submodules'], ['persist-credentials', 'sparse-checkout', 'submodules']]" ]
    # A checkout that hangs leaves time for the step that publishes pending.
    [ "$(host_wf_query 'acg["jobs"]["evaluate"]["steps"][0]["timeout-minutes"] < acg["jobs"]["evaluate"]["timeout-minutes"]')" = "True" ]
    [ "$(host_wf_query 'any("${{" in s.get("run", "") for d in acg["jobs"].values() for s in d["steps"])')" = "False" ]
    [ "$(host_wf_query 'sorted(on(acg))' | tr '\n' ' ')" = "check_run schedule status workflow_dispatch workflow_run " ]
    [ "$(host_wf_query 'acg["jobs"]["evaluate"]["concurrency"]["cancel-in-progress"]')" = "False" ]
}

# gha <event_name> <event json> [resolve result] [resolve shas] — what the workflow
# does with one event: `<head it evaluates> <concurrency group>`, or `skip`. Runs the
# real `if:`, matrix and group expressions through a small evaluator.
gha() {
    gha_eval "$WF" "$@"
}

# reset_step <event_name> <event json> — `run` or `skip`: whether CR finding gate puts
# the aggregate back to pending on that event.
reset_step() {
    gha_eval "$(dirname "$WF")/cr-finding-gate.yml" "$@"
}

gha_eval() {
    python3 - "$@" <<'PY'
import json, re, sys
import yaml
wf = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
name, event = sys.argv[2], json.loads(sys.argv[3])
result, shas = (sys.argv[4:] + ["skipped", ""][len(sys.argv) - 4:])[:2]
ctx = {"github": {"event_name": name, "event": event, "run_id": "RUN", "repository": "o/r"}, "inputs": event.get("inputs", {}),
       "needs": {"resolve": {"result": result, "outputs": {"shas": shas}}}}
def get(path):
    v = ctx
    for k in path.split("."):
        v = v.get(k) if isinstance(v, dict) else None
    return "" if v is None else v
def ev(expr):
    out = []
    for t in re.findall(r"'[^']*'|[A-Za-z_][\w.\-]*|&&|\|\||!=|==|!|[(),]|\s+|.", expr):
        if t in ("&&", "||", "!"):
            out.append({"&&": " and ", "||": " or ", "!": " not "}[t])
        elif re.match(r"(github|needs|inputs|matrix)\.", t):
            out.append("get(%r)" % t)
        else:
            out.append(" " if t.isspace() else t)
    return eval("(" + "".join(out) + ")", {"get": get, "cancelled": lambda: False, "fromJSON": json.loads,
        "contains": lambda a, b: b.lower() in a.lower() if isinstance(a, str) else b in a, "format": lambda f, *a: f.format(*a)})
unwrap = lambda s: re.search(r"\$\{\{(.*)\}\}", s, re.S).group(1)
if "cr-gate" in wf["jobs"]:
    print("run" if ev(wf["jobs"]["cr-gate"]["steps"][0]["if"]) else "skip")
    sys.exit()
job = wf["jobs"]["evaluate"]
if not ev(job["if"]):
    print("skip")
    sys.exit()
for sha in ev(unwrap(job["strategy"]["matrix"]["sha"])):
    ctx["matrix"] = {"sha": sha}
    print(sha, re.sub(r"\$\{\{.*\}\}", lambda m: str(ev(unwrap(m.group(0)))), job["concurrency"]["group"], flags=re.S))
PY
}

@test "workflow wiring: which events evaluate which head, under which concurrency group" {
    host_wf
    local on_pr='"event": "pull_request", "head_sha": "S"'
    [ "$(gha workflow_run "{\"action\": \"completed\", \"workflow_run\": {\"name\": \"Shell lint\", $on_pr}}")" = "S all-checks-green-S" ]
    [ "$(gha workflow_run "{\"action\": \"requested\", \"workflow_run\": {\"name\": \"CR finding gate\", $on_pr}}")" = "S all-checks-green-S" ]
    [ "$(gha workflow_run "{\"action\": \"requested\", \"workflow_run\": {\"name\": \"Shell lint\", $on_pr}}")" = "skip" ]
    [ "$(gha workflow_run '{"action": "completed", "workflow_run": {"name": "CR finding gate", "event": "pull_request_review", "head_sha": "S"}}')" = "S all-checks-green-S" ]
    [ "$(gha workflow_run '{"action": "completed", "workflow_run": {"name": "Shell lint", "event": "push", "head_sha": "D"}}')" = "skip" ]
    # A comment-triggered run names develop's head; only the resolved PR head counts.
    local comment='{"action": "completed", "workflow_run": {"name": "CR finding gate", "event": "issue_comment", "head_sha": "D"}}'
    [ "$(gha workflow_run "$comment" success '["P"]')" = "P all-checks-green-P" ]
    [ "$(gha workflow_run "$comment" success '[]')" = "skip" ]
    [ "$(gha workflow_run "$comment" failure '')" = "skip" ]
    [ "$(gha workflow_run "$comment" skipped '')" = "skip" ]
    [ "$(gha schedule '{}' success '["P","Q"]' | tr '\n' ';')" = "P all-checks-green-P;Q all-checks-green-Q;" ]
    [ "$(gha schedule '{}' success '[]')" = "skip" ]
    [ "$(gha workflow_dispatch '{"inputs": {"sha": "S"}}')" = "S all-checks-green-S" ]
    [ "$(gha check_run '{"action": "completed", "check_run": {"head_sha": "S", "app": {"slug": "cursor"}}}')" = "S all-checks-green-S" ]
    [ "$(gha check_run '{"action": "completed", "check_run": {"head_sha": "S", "app": {"slug": "github-actions"}}}')" = "skip" ]
    [ "$(gha status '{"state": "success", "sha": "S"}')" = "S all-checks-green-S" ]
    # A service that starts again after a green must put it back to pending.
    [ "$(gha status '{"state": "pending", "sha": "S"}')" = "S all-checks-green-S" ]
    [ "$(host_wf_query 'acg["jobs"]["evaluate"]["steps"][-1]["env"]["ACG_SHA"]')" = '${{ matrix.sha }}' ]
    [ "$(host_wf_query 'acg["jobs"]["evaluate"]["steps"][-1]["env"]["ACG_DONE_RUN_ID"]')" = "\${{ github.event.action == 'completed' && github.event.workflow_run.id || '' }}" ]
    [ "$(host_wf_query 'acg["jobs"]["evaluate"]["steps"][-1]["env"]["ACG_DONE_RUN_CONCLUSION"]')" = '${{ github.event.workflow_run.conclusion }}' ]
}

@test "workflow wiring: any change to the PR puts the aggregate to pending before the required CR finding gate can pass" {
    host_wf
    local l t open='"pull_request": {"state": "open", "head": {"repo": {"full_name": "o/r"}}}' gate='wf["cr-finding-gate.yml"]["jobs"]["cr-gate"]'
    for l in tests-out-of-band perf-out-of-band intent-out-of-band plan-lock-out-of-band cr-out-of-band \
             "cr-disposition:rate-limited" "plan-lock-disposition:docs only"; do
        [ "$(reset_step pull_request "{\"action\": \"unlabeled\", \"label\": {\"name\": \"$l\"}, $open}")" = run ]
    done
    # Not only waivers: removing the Intent section turns a check that is not required red,
    # and a reopened PR or a branch moved back to an earlier head starts every check again.
    [ "$(reset_step pull_request "{\"action\": \"edited\", \"changes\": {\"body\": {\"from\": \"## Intent\"}}, $open}")" = run ]
    while read -r t; do
        [ "$(reset_step pull_request "{\"action\": \"$t\", $open}")" = run ]
    done < <(host_wf_query 'types(wf["cr-finding-gate.yml"], "pull_request")')
    for l in pull_request_review pull_request_review_comment issue_comment; do
        [ "$(reset_step "$l" "{\"action\": \"created\", $open}")" = skip ]
    done
    # A fork's token cannot write, and the required gate must still be able to pass there.
    [ "$(reset_step pull_request "{\"action\": \"edited\", ${open/o\/r/fork\/r}}")" = skip ]
    # Nothing would ever finish the check on a merged head.
    [ "$(reset_step pull_request '{"action": "unlabeled", "label": {"name": "cr-out-of-band"}, "pull_request": {"state": "closed", "head": {"repo": {"full_name": "o/r"}}}}')" = skip ]
    # The gate blocks while queued only if it is required, and only if no run is dropped.
    jq -e '.branch_protection.required_contexts | index("CR finding gate")' "$(dirname "$WF")/../../project.config.json" >/dev/null
    [ "$(host_wf_query "$gate[\"name\"]")" = "CR finding gate" ]
    [ "$(host_wf_query "\"concurrency\" in $gate or \"concurrency\" in wf[\"cr-finding-gate.yml\"]")" = "False" ]
    [ "$(host_wf_query "$gate[\"steps\"][0].get(\"continue-on-error\", False)")" = "False" ]
    # The step itself, against a stub gh: right name, right head, taken over by the script.
    host_wf_query "$gate[\"steps\"][0][\"run\"]" > "$BATS_TEST_TMPDIR/reset.sh"
    run grep -F '${{' "$BATS_TEST_TMPDIR/reset.sh"
    [ "$status" -eq 1 ]
    [ "$(host_wf_query "$gate[\"steps\"][0][\"env\"][\"SELF\"]")" = "$SELF" ]
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    # Fails while $GH_FAIL holds a number above 0, counting it down.
    cat > "$BATS_TEST_TMPDIR/bin/gh" <<'GH'
#!/usr/bin/env bash
echo call >> "$GH_LOG.calls"
n="$(cat "$GH_FAIL" 2>/dev/null || echo 0)"
if [ "$n" -gt 0 ]; then echo "$(( n - 1 ))" > "$GH_FAIL"; exit 1; fi
printf "%s\n" "$@" > "$GH_LOG"
GH
    printf '#!/usr/bin/env bash\necho "sleep $1" >> "$GH_LOG.calls"\n' > "$BATS_TEST_TMPDIR/bin/sleep"
    chmod +x "$BATS_TEST_TMPDIR/bin/gh" "$BATS_TEST_TMPDIR/bin/sleep"
    export GH_LOG="$BATS_TEST_TMPDIR/gh.log" GH_FAIL="$BATS_TEST_TMPDIR/fail"
    REPO=o/r SHA=abc SELF="$SELF" DETAILS_URL=u PATH="$BATS_TEST_TMPDIR/bin:$PATH" run bash "$BATS_TEST_TMPDIR/reset.sh"
    [ "$status" -eq 0 ]
    for l in "repos/o/r/check-runs" "name=$SELF" "head_sha=abc" "status=in_progress" "external_id=acg:reset"; do grep -qxF "$l" "$GH_LOG"; done
    [ "$(wc -l < "$GH_LOG.calls")" -eq 1 ]
    # One failed call is tried again; three fail the required job.
    echo 1 > "$GH_FAIL"
    REPO=o/r SHA=abc SELF="$SELF" DETAILS_URL=u PATH="$BATS_TEST_TMPDIR/bin:$PATH" run bash "$BATS_TEST_TMPDIR/reset.sh"
    [ "$status" -eq 0 ]
    [ "$(cat "$GH_LOG.calls")" = $'call\ncall\nsleep 5\ncall' ]
    grep -qE 'timeout [0-9]+ gh api' "$BATS_TEST_TMPDIR/reset.sh"
    rm "$GH_LOG.calls"
    echo 3 > "$GH_FAIL"
    REPO=o/r SHA=abc SELF="$SELF" DETAILS_URL=u PATH="$BATS_TEST_TMPDIR/bin:$PATH" run bash "$BATS_TEST_TMPDIR/reset.sh"
    [ "$status" -ne 0 ]
    [ "$(cat "$GH_LOG.calls")" = $'call\nsleep 5\ncall\nsleep 10\ncall' ]
}

@test "nothing waits: neither the script nor the workflow sleeps or loops on other checks" {
    run grep -nE '^[^#]*\b(sleep|SLEEP_BIN|--watch)\b' "$ACG"
    [ "$status" -eq 1 ]
    host_wf
    run grep -nE '^[^#]*\b(sleep|--watch)\b' "$WF"
    [ "$status" -eq 1 ]
    [ "$(host_wf_query 'max(d["timeout-minutes"] for d in acg["jobs"].values())')" -le 10 ]
}

# ---------- unfinished workflow runs ----------

@test "an unfinished workflow run holds an all-green check list pending (a needs: job has no check yet)" {
    replay final "$GREEN_EDIT | .workflow_runs = [{id: 1, name: \"Build and test\", path: \".github/workflows/build-and-test.yml\", status: \"in_progress\"}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 3 ]
    [[ "$output" == *"PENDING     workflow run: Build and test (in_progress)"* ]]
    replay final "$GREEN_EDIT | .workflow_runs = [{id: 1, name: \"Build and test\", path: \".github/workflows/build-and-test.yml\", status: \"completed\", conclusion: \"success\"}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
    # Finished with a conclusion nobody has read yet is not proof of anything.
    replay final "$GREEN_EDIT | .workflow_runs = [{id: 1, name: \"Build and test\", path: \".github/workflows/build-and-test.yml\", status: \"completed\", conclusion: null}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 3 ]
}

@test "a workflow run that ended red with no red job is red, unless a newer run of it replaced it" {
    local run='{id: 1, name: "CodeQL", path: ".github/workflows/codeql.yml", status: "completed"}' c
    for c in failure startup_failure cancelled timed_out action_required; do
        replay final "$GREEN_EDIT | .workflow_runs = [$run + {conclusion: \"$c\"}]"
        run bash "$ACG" --fixture "$SNAP"
        [ "$status" -eq 1 ]
        [[ "$output" == *"RED         workflow run: CodeQL ($c with no red job to show for it"* ]]
    done
    replay final "$GREEN_EDIT | .workflow_runs = [$run + {conclusion: \"cancelled\"}, $run + {id: 2, conclusion: \"success\"}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
    # Some jobs green and the run red: nothing on the head says why, so it stays red.
    replay final "$GREEN_EDIT | .workflow_runs = [$run + {conclusion: \"failure\"}]
        | .check_runs += [{id: 5, name: \"lane\", status: \"completed\", conclusion: \"success\", check_suite: {id: 6}, details_url: \"https://github.com/o/r/actions/runs/1/job/5\"}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    # A red job explains its run, and the job rules decide (this one is advisory).
    replay final "$GREEN_EDIT | .workflow_runs = [$run + {conclusion: \"failure\"}]
        | .check_runs += [{id: 5, name: \"lane (advisory)\", status: \"completed\", conclusion: \"failure\", check_suite: {id: 6}, details_url: \"https://github.com/o/r/actions/runs/1/job/5\"}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
}

@test "a newer run cancelled before it had a job defers to its older twin's jobs (#2844, #2810)" {
    # Two label events in one second: the concurrency group cancelled the higher id.
    local job='{id: 5, name: "Test-delta twin", status: "completed", check_suite: {id: 6}, details_url: "https://github.com/o/r/actions/runs/1/job/5"}'
    local twins='{name: "Coverage gate (test-delta)", path: ".github/workflows/coverage-gate.yml", status: "completed"}'
    twins="[$twins + {id: 1, conclusion: \"success\"}, $twins + {id: 2, conclusion: \"C\"}]"
    replay final "$GREEN_EDIT | .workflow_runs = ${twins/\"C\"/\"cancelled\"} | .check_runs += [$job + {conclusion: \"success\"}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
    replay final "$GREEN_EDIT | .workflow_runs = ${twins/\"C\"/\"cancelled\"} | .check_runs += [$job + {conclusion: \"failure\"}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    # An older twin that was itself cut short proves nothing, however green its jobs.
    local cut="${twins/\"success\"/\"cancelled\"}"
    replay final "$GREEN_EDIT | .workflow_runs = ${cut/\"C\"/\"cancelled\"} | .check_runs += [$job + {conclusion: \"success\"}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    # Three runs, all cancelled: the middle one's green job must not hide the first one's.
    local run3='{name: "Coverage gate (test-delta)", path: ".github/workflows/coverage-gate.yml", status: "completed", conclusion: "cancelled"}'
    replay final "$GREEN_EDIT | .workflow_runs = [$run3 + {id: 1}, $run3 + {id: 2}, $run3 + {id: 3}] | .check_runs += [$job + {conclusion: \"cancelled\"},
        $job + {id: 7, conclusion: \"success\", check_suite: {id: 8}, details_url: \"https://github.com/o/r/actions/runs/2/job/7\"}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    # Only a cancellation defers: a newer run that could not start is red.
    replay final "$GREEN_EDIT | .workflow_runs = ${twins/\"C\"/\"startup_failure\"} | .check_runs += [$job + {conclusion: \"success\"}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
}

@test "a cancelled check is pending while a run that may replace it is unfinished, red once none is" {
    local cancelled="$GREEN_EDIT | setrun(\"TSan Linux subset (Clang)\"; \"cancelled\")"
    local running='.workflow_runs = [{id: 9, name: "TSan Linux nightly", path: ".github/workflows/tsan.yml", status: "queued"}]'
    replay final "$cancelled | $running"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 3 ]
    [[ "$output" == *"RED         TSan Linux subset (Clang) (cancelled)"* ]]
    replay final "$cancelled"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
    # A real failure next to it is red at once, whatever is still running.
    replay final "$cancelled | setrun(\"Bucket-E UI tests (Mesa headless GL)\"; \"failure\") | $running"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 1 ]
}

@test "the aggregate's own workflow is never judged: not its runs, not its jobs" {
    # A manual run belongs to the PR head, so its job is on the very list it reads.
    replay final "$GREEN_EDIT
        | .workflow_runs = [{id: 77, name: \"All checks green\", path: \".github/workflows/all-checks-green.yml@refs/heads/x\", status: \"in_progress\"}]
        | .check_runs += [{id: 5, name: \"Some job\", status: \"in_progress\", conclusion: null, check_suite: {id: 6},
                           details_url: \"https://github.com/o/r/actions/runs/77/job/5\"}]"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 0 ]
    # The same job name from any other run still counts.
    jq '.check_runs[-1].details_url = "https://github.com/o/r/actions/runs/777/job/5"' "$SNAP" > "$SNAP.2"
    run bash "$ACG" --fixture "$SNAP.2"
    [ "$status" -eq 3 ]
}

@test "an empty head is pending, never green" {
    jq -n '{check_runs: [], statuses: []}' > "$SNAP"
    run bash "$ACG" --fixture "$SNAP"
    [ "$status" -eq 3 ]
}

@test "usage errors exit 2" {
    run bash "$ACG" --fixture "$BATS_TEST_TMPDIR/absent.json"
    [ "$status" -eq 2 ]
    run bash "$ACG" --bogus
    [ "$status" -eq 2 ]
    run env -u ACG_SHA ACG_REPO=o/r bash "$ACG"
    [ "$status" -eq 2 ]
    run env ACG_REPO=o/r ACG_SHA=develop bash "$ACG"
    [ "$status" -eq 2 ]
}

# ---------- live mode (one evaluation) against a stub gh ----------

HEAD_SHA="dfa2e0ce6c52711d0825e5aa772818785050887f"
OTHER_SHA="1111111111111111111111111111111111111111"

# stub_gh — a `gh` on PATH. GETs read $STUB/<kind>.json (prs | runs | checks |
# status | ann), sliced by page / per_page, and count calls in $STUB/<kind>.count;
# $STUB/<kind>.<N>.fail fails the Nth call, $STUB/<kind>.fail every call. A POST or
# PATCH of a check run is applied to $STUB/checks.json like GitHub would (a new id
# above every other), logged as "<METHOD> <id>" in $STUB/writes, and answered with
# the stored run; $STUB/app overrides the app id, $STUB/write.fail fails it.
stub_gh() {
    STUB="$BATS_TEST_TMPDIR/stub"
    rm -rf "$STUB"; mkdir -p "$STUB/bin"
    cat > "$STUB/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
endpoint=""; method=GET; input=""
while [ $# -gt 0 ]; do
    case "$1" in
        api) ;;
        -X) method="$2"; shift ;;
        --input) input="$2"; shift ;;
        *) endpoint="$1" ;;
    esac
    shift
done
if [ "$method" != GET ]; then
    [ ! -e "$STUB/write.fail" ] || { echo "stub gh: HTTP 403" >&2; exit 1; }
    app="$(cat "$STUB/app" 2>/dev/null || echo 15368)"
    # GitHub stamps the end of a completed run.
    jq --arg t "$(cat "$STUB/now" 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)" \
        'if .status == "completed" then .completed_at = $t else . end' "$input" > "$STUB/sent"; input="$STUB/sent"
    if [ "$method" = POST ]; then
        [ "$endpoint" = repos/o/r/check-runs ]
        id="$(jq '([.check_runs[].id] | max // 0) + 1' "$STUB/checks.json")"
        jq --argjson id "$id" --argjson app "$app" --slurpfile n "$input" \
            '.check_runs += [{conclusion: null, check_suite: {id: 1}} + $n[0] + {id: $id, app: {id: $app}}]' "$STUB/checks.json" > "$STUB/tmp"
    else
        id="${endpoint##*/}"
        jq --argjson id "$id" --slurpfile n "$input" \
            '.check_runs |= map(if .id == $id then . + $n[0] else . end)' "$STUB/checks.json" > "$STUB/tmp"
    fi
    mv "$STUB/tmp" "$STUB/checks.json"
    echo "$method $id" >> "$STUB/writes"
    jq --argjson id "$id" '.check_runs[] | select(.id == $id)' "$STUB/checks.json"
    exit 0
fi
case "$endpoint" in
    */check-runs/*/annotations*) kind=ann; field=. ;;
    */actions/runs\?head_sha=*) kind=runs; field=.workflow_runs ;;
    */check-runs\?filter=latest*)
        # The per-head read of --list-stuck: one file per head.
        sha="${endpoint#*/commits/}"; cat "$STUB/own.${sha%%/*}.json"; exit 0 ;;
    */check-runs\?filter=all*) kind=checks; field=.check_runs ;;
    */status\?*)
        # --list-stuck reads one status file per head when there is one.
        sha="${endpoint#*/commits/}"
        if [ -e "$STUB/status.${sha%%/*}.json" ]; then cat "$STUB/status.${sha%%/*}.json"; exit 0; fi
        kind=status; field=.statuses ;;
    */pulls\?state=open*) kind=prs; field=. ;;
    */issues/2286/comments\?since=*) kind=bugbot; field=. ;;
    *) echo "stub gh: unexpected endpoint $endpoint" >&2; exit 1 ;;
esac
n=$(( $(cat "$STUB/$kind.count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STUB/$kind.count"; echo "$kind" >> "$STUB/order"
if [ -e "$STUB/$kind.fail" ] || [ -e "$STUB/$kind.$n.fail" ]; then echo "stub gh: HTTP 502" >&2; exit 1; fi
page="$(sed -n 's/.*[?&]page=\([0-9]*\).*/\1/p' <<<"$endpoint")"
per="$(sed -n 's/.*[?&]per_page=\([0-9]*\).*/\1/p' <<<"$endpoint")"
src="$STUB/$kind.json"; [ ! -e "$STUB/$kind.$n.json" ] || src="$STUB/$kind.$n.json"
jq -c --argjson p "${page:-1}" --argjson n "${per:-30}" "$field |= .[((\$p - 1) * \$n):(\$p * \$n)]" "$src"
GH
    chmod +x "$STUB/bin/gh"
    # A test sets the time in $STUB/now.
    printf '#!/usr/bin/env bash\nif [ -e "$STUB/now" ]; then cat "$STUB/now"; else exec %s "$@"; fi\n' "$(command -v date)" > "$STUB/bin/date"
    chmod +x "$STUB/bin/date"
    export STUB
    echo '{"workflow_runs": []}' > "$STUB/runs.json"
    pr_json 2286 "$HEAD_SHA" | jq -s . > "$STUB/prs.json"
}

# pr_json <number> <head-sha> [label...] — one open PR as the pulls list shows it.
pr_json() {
    local n="$1" h="$2"; shift 2
    jq -n --argjson n "$n" --arg h "$h" \
        '{number: $n, state: "open", head: {sha: $h}, base: {ref: "develop"}, body: "", labels: [$ARGS.positional[] | {name: .}]}' --args "$@"
}

# serve — put the current $SNAP on the stub as the head's checks and statuses.
serve() {
    jq '{check_runs}' "$SNAP" > "$STUB/checks.json"
    jq '{statuses}' "$SNAP" > "$STUB/status.json"
}

# serve_run <id> <status> [name] — one workflow run on the head.
serve_run() {
    jq -n --argjson id "$1" --arg s "$2" --arg n "${3:-Build and test}" \
        '{workflow_runs: [{id: $id, name: $n, path: ".github/workflows/w.yml", status: $s, run_attempt: 1,
            conclusion: (if $s == "completed" then "success" else null end)}]}' > "$STUB/runs.json"
}

run_live() {
    run env -u GITHUB_REPOSITORY PATH="$STUB/bin:$PATH" ACG_REPO=o/r ACG_SHA="$HEAD_SHA" \
        ACG_REQUIRED_CONTEXTS="$(jq -r '.required_contexts | join("\n")' "$FIXTURE")" "$@" \
        bash "$ACG"
}

run_stuck() {
    run env -u ACG_SHA -u GITHUB_REPOSITORY PATH="$STUB/bin:$PATH" ACG_REPO=o/r ACG_REQUIRED_CONTEXTS= "$@" bash "$ACG" --list-stuck
}

# published — the newest aggregate check run on the head as `<status>/<conclusion>`.
published() {
    jq -r --arg n "$SELF" '[.check_runs[] | select(.name == $n)] | sort_by(.id) | last
        | if . == null then "none" else "\(.status)/\(.conclusion)" end' "$STUB/checks.json"
}

writes() { cat "$STUB/writes" 2>/dev/null || true; }

@test "live: pending -> in_progress check run; all green -> the same run completes as success" {
    stub_gh; replay "2026-10-04T01:43:54Z" "del(.check_runs[] | select(.name == \"$SELF\"))"; serve
    run_live ACG_DETAILS_URL=https://example.test/run
    [ "$status" -eq 0 ]
    [ "$(published)" = "in_progress/null" ]
    jq -e --arg s "$HEAD_SHA" '.check_runs[-1] | .head_sha == $s and .details_url == "https://example.test/run"
        and (.output.title | startswith("Waiting on ")) and (.output.summary | contains("CodeQL analyze (c-cpp) (in_progress)"))' "$STUB/checks.json"
    local own; own="$(jq '.check_runs[-1]' "$STUB/checks.json")"
    replay final "$GREEN_EDIT | del(.check_runs[] | select(.name == \"$SELF\"))"
    jq --argjson o "$own" '.check_runs += [$o]' "$SNAP" > "$SNAP.2" && mv "$SNAP.2" "$SNAP"
    serve
    run_live
    [ "$status" -eq 0 ]
    [ "$(published)" = "completed/success" ]
    [ "$(writes | cut -d' ' -f1 | tr '\n' ' ')" = "POST PATCH " ]
}

@test "live: a blocking red publishes failure while other checks still run, and the job itself succeeds" {
    stub_gh; replay "2026-10-04T01:56:45Z"; serve; serve_run 1 in_progress
    run_live
    [ "$status" -eq 0 ]
    [ "$(published)" = "completed/failure" ]
    [ "$(jq -r '.check_runs[-1].output.title' "$STUB/checks.json")" = "Red: Bucket-E UI tests (Mesa headless GL) (failure)" ]
}

@test "live: a finished green is superseded by a NEW run when a workflow starts again" {
    stub_gh; replay final "$GREEN_EDIT"; serve
    run_live
    [ "$(published)" = "completed/success" ]
    serve_run 50 queued "CR finding gate"
    run_live
    [ "$status" -eq 0 ]
    [ "$(published)" = "in_progress/null" ]
    # A finished run is never reopened: the second write is a POST with a higher id.
    [ "$(writes | cut -d' ' -f1 | tr '\n' ' ')" = "POST POST " ]
}

@test "live: a red clears itself once the failed check is re-run green" {
    stub_gh; replay final "$GREEN_EDIT | setrun(\"Bucket-E UI tests (Mesa headless GL)\"; \"failure\")"; serve
    run_live
    [ "$(published)" = "completed/failure" ]
    jq '.check_runs |= map(if .name == "Bucket-E UI tests (Mesa headless GL)" then .conclusion = "success" else . end)' "$STUB/checks.json" > "$STUB/c" && mv "$STUB/c" "$STUB/checks.json"
    run_live
    [ "$(published)" = "completed/success" ]
}

@test "live: an unchanged verdict is not posted again" {
    stub_gh; replay final "$GREEN_EDIT"; serve
    run_live; run_live
    [ "$status" -eq 0 ]
    [[ "$output" == *"verdict unchanged"* ]]
    [ "$(writes | wc -l)" -eq 1 ]
}

@test "live: a green is withheld when a waiver changed during the evaluation" {
    stub_gh; replay final "$GREEN_EDIT"; serve
    local edit
    for edit in '.[0].labels = []' '.[0].body = "edited"' '.[0].head.sha = "x"' '. = []'; do
        rm -f "$STUB/prs.count" "$STUB/writes"; serve
        pr_json 2286 "$HEAD_SHA" intent-out-of-band | jq -s . > "$STUB/prs.json"
        jq "$edit" "$STUB/prs.json" > "$STUB/prs.2.json"
        run_live
        [ "$status" -eq 0 ]
        [ "$(published)" = "in_progress/null" ]
    done
    # The same labels in another order are no change.
    rm -f "$STUB/prs.count"; serve
    pr_json 2286 "$HEAD_SHA" a b | jq -s . > "$STUB/prs.json"
    jq '.[0].labels |= reverse' "$STUB/prs.json" > "$STUB/prs.2.json"
    run_live
    [ "$(published)" = "completed/success" ]
    # A second read that fails is no proof either.
    rm -f "$STUB/prs.count" "$STUB/prs.2.json"; serve
    touch "$STUB/prs.2.fail" "$STUB/prs.3.fail" "$STUB/prs.4.fail"
    run_live
    [ "$status" -eq 2 ]
    [ "$(published)" = "in_progress/null" ]
}

@test "live: a green is withheld when the PR was changed and the aggregate reset after the check runs were read" {
    local reset="{id: 999999999999, name: \"$SELF\", status: \"in_progress\", conclusion: null, external_id: \"acg:reset\", app: {id: 15368}, check_suite: {id: 1}}"
    stub_gh; replay final "$GREEN_EDIT | setrun(\"Bucket-E UI tests (Mesa headless GL)\"; \"failure\")"; serve
    run_live
    [ "$(published)" = "completed/failure" ]
    # The red is cured; the reset lands between the two reads, so a green would be the newer run.
    jq 'del(.check_runs[] | select(.conclusion == "failure" and (.name | startswith("Bucket-E UI"))))' "$STUB/checks.json" > "$STUB/c" && mv "$STUB/c" "$STUB/checks.json"
    jq ".check_runs += [$reset]" "$STUB/checks.json" > "$STUB/checks.2.json"
    rm -f "$STUB/checks.count" "$STUB/prs.count" "$STUB/writes" "$STUB/order"
    run_live ACG_REQUIRED_CONTEXTS=
    [ "$status" -eq 0 ]
    [[ "$output" == *"The pull request changed during the evaluation"* ]]
    # The PRs are read before the aggregate: the other order would miss more.
    [ "$(cat "$STUB/order")" = $'prs\nruns\nchecks\nstatus\nprs\nchecks' ]
    [ "$(published)" = "in_progress/null" ]
    # A reset the first read saw is taken over, and any other newer run of ours is no reset.
    rm -f "$STUB/checks.2.json" "$STUB/prs.count" "$STUB/checks.count"
    jq ".check_runs += [$reset | .external_id = \"acg:pending:1\"]" "$STUB/checks.json" > "$STUB/checks.2.json"
    run_live ACG_REQUIRED_CONTEXTS=
    [ "$(published)" = "completed/success" ]
    # That read failing is no proof either.
    rm -f "$STUB/checks.2.json" "$STUB/checks.count" "$STUB/prs.count"
    touch "$STUB/checks.2.fail" "$STUB/checks.3.fail" "$STUB/checks.4.fail"
    run_live ACG_REQUIRED_CONTEXTS=
    [ "$status" -eq 2 ]
    [ "$(published)" = "in_progress/null" ]
}

@test "live: a read that hangs is cut off, and the verdict becomes pending" {
    stub_gh; replay final "$GREEN_EDIT"; serve
    run_live
    [ "$(published)" = "completed/success" ]
    sed -i 's|^if \[ -e "$STUB/$kind.fail" \]|[ ! -e "$STUB/$kind.hang" ] \|\| { sleep 8; touch "$STUB/not-cut-off"; }\n&|' "$STUB/bin/gh"
    touch "$STUB/status.hang"
    run_live ACG_CALL_TIMEOUT=1
    [ "$status" -eq 2 ]
    [ ! -e "$STUB/not-cut-off" ]
    # So is a write: the job ends in error, not in the job's own time limit.
    rm -f "$STUB/status.hang"
    sed -i 's|^if \[ "$method" != GET \]; then|&\n[ ! -e "$STUB/write.hang" ] \|\| { sleep 8; touch "$STUB/not-cut-off"; }|' "$STUB/bin/gh"
    touch "$STUB/write.hang"
    run_live ACG_CALL_TIMEOUT=1
    [ "$status" -eq 2 ]
    [ ! -e "$STUB/not-cut-off" ]
    [ "$(published)" = "in_progress/null" ]
}

@test "live: the pending run a reset left is taken over in place" {
    stub_gh; replay final "$GREEN_EDIT | .check_runs += [{id: 999999999999, name: \"$SELF\", status: \"in_progress\", conclusion: null, external_id: \"acg:reset\", app: {id: 15368}, check_suite: {id: 1}}]"; serve
    run_live
    [ "$(writes)" = "PATCH 999999999999" ]
    [ "$(published)" = "completed/success" ]
}

@test "live: a green finishes every unfinished run of ours, also when the newest verdict stands" {
    # The reset was posted between an evaluation's read and its write.
    local two="(.check_runs += [{id: 999999999998, name: \"$SELF\", status: \"in_progress\", conclusion: null, external_id: \"acg:reset\", app: {id: 15368}, check_suite: {id: 1}},
                                {id: 999999999999, name: \"$SELF\", status: \"in_progress\", conclusion: null, external_id: \"acg:pending:1\", app: {id: 15368}, check_suite: {id: 1}}])"
    stub_gh; replay final "$GREEN_EDIT | $two"; serve
    run_live
    [ "$status" -eq 0 ]
    [ "$(writes)" = $'PATCH 999999999998\nPATCH 999999999999' ]
    jq -e --arg n "$SELF" '[.check_runs[] | select(.name == $n and .id >= 999999999998) | .conclusion] == ["success", "success"]' "$STUB/checks.json"
    # The older one appears only after the newest was finished.
    jq '.check_runs |= map(if .id == 999999999998 then .status = "in_progress" | .conclusion = null | .external_id = "acg:reset" else . end)' "$STUB/checks.json" > "$STUB/c" && mv "$STUB/c" "$STUB/checks.json"
    run_live
    [[ "$output" == *"verdict unchanged"* ]]
    [ "$(writes | tail -n 1)" = "PATCH 999999999998" ]
    # While the head is red they only add to the block.
    replay final "$GREEN_EDIT | $two | setrun(\"Bucket-E UI tests (Mesa headless GL)\"; \"failure\")"; serve; rm -f "$STUB/writes"
    run_live
    [ "$(writes)" = "PATCH 999999999999" ]
}

@test "live: an aggregate run this script did not write is superseded, never edited" {
    # GitHub refuses edits to an Actions job's own check run (the old polling job's).
    stub_gh; replay final "$GREEN_EDIT | .check_runs += [{id: 999999999999, name: \"$SELF\", status: \"in_progress\", conclusion: null, external_id: \"uuid\", check_suite: {id: 1}}]"; serve
    run_live
    [ "$status" -eq 0 ]
    [ "$(writes)" = "POST 1000000000000" ]
    [ "$(published)" = "completed/success" ]
}

@test "live: a cancelled run whose replacement has no checks yet stays pending; without one it is red" {
    stub_gh; replay final "$GREEN_EDIT | setrun(\"TSan Linux subset (Clang)\"; \"cancelled\")"; serve
    serve_run 60 queued "TSan Linux nightly"
    run_live
    [ "$(published)" = "in_progress/null" ]
    serve_run 60 completed "TSan Linux nightly"
    run_live
    [ "$(published)" = "completed/failure" ]
}

@test "live: the run whose completion triggered the evaluation counts as finished, a newer attempt of it does not" {
    stub_gh; replay final "$GREEN_EDIT"; serve; serve_run 70 in_progress
    run_live ACG_DONE_RUN_ID=71 ACG_DONE_RUN_ATTEMPT=1
    [ "$(published)" = "in_progress/null" ]
    # The runs list still says in_progress, so the event's conclusion is the only one.
    run_live ACG_DONE_RUN_ID=70 ACG_DONE_RUN_ATTEMPT=1
    [ "$(published)" = "in_progress/null" ]
    run_live ACG_DONE_RUN_ID=70 ACG_DONE_RUN_ATTEMPT=1 ACG_DONE_RUN_CONCLUSION=startup_failure
    [ "$(published)" = "completed/failure" ]
    run_live ACG_DONE_RUN_ID=70 ACG_DONE_RUN_ATTEMPT=1 ACG_DONE_RUN_CONCLUSION=success
    [ "$(published)" = "completed/success" ]
    jq '.workflow_runs[0].run_attempt = 2' "$STUB/runs.json" > "$STUB/r" && mv "$STUB/r" "$STUB/runs.json"
    run_live ACG_DONE_RUN_ID=70 ACG_DONE_RUN_ATTEMPT=1 ACG_DONE_RUN_CONCLUSION=success
    [ "$(published)" = "in_progress/null" ]
}

@test "live: a superseded, merged or closed head publishes nothing" {
    stub_gh; replay final "$GREEN_EDIT"; serve
    pr_json 2286 "$OTHER_SHA" | jq -s . > "$STUB/prs.json"
    run_live
    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing to judge"* ]]
    echo '[]' > "$STUB/prs.json"
    run_live
    [ "$status" -eq 0 ]
    # A PR into another branch is not this gate's to judge.
    pr_json 2286 "$HEAD_SHA" | jq -s 'map(.base.ref = "release")' > "$STUB/prs.json"
    run_live
    [ "$status" -eq 0 ]
    [ -z "$(writes)" ]
}

@test "live: PRs sharing a head get the strictest verdict, in either order" {
    local red="$GREEN_EDIT | setrun(\"Test-delta gate\"; \"failure\")" a b
    a="$(pr_json 2286 "$HEAD_SHA" tests-out-of-band)"; b="$(pr_json 2290 "$HEAD_SHA")"
    for order in "$a $b" "$b $a"; do
        stub_gh; replay final "$red"; serve
        jq -s . <<<"$order" > "$STUB/prs.json"
        run_live
        [ "$status" -eq 0 ]
        [ "$(published)" = "completed/failure" ]
    done
    # The waived PR alone is green.
    stub_gh; replay final "$red"; serve; jq -s . <<<"$a" > "$STUB/prs.json"
    run_live
    [ "$(published)" = "completed/success" ]
}

@test "live: a transient read error is retried at once; a persistent one replaces a green with pending (exit 2)" {
    local kind
    for kind in prs runs checks status; do
        stub_gh; replay final "$GREEN_EDIT"; serve
        : > "$STUB/$kind.1.fail"
        run_live
        [ "$status" -eq 0 ]
        [ "$(published)" = "completed/success" ]
        : > "$STUB/$kind.fail"
        run_live
        [ "$status" -eq 2 ]
        [[ "$output" == *"failing closed"* ]]
        [ "$(published)" = "in_progress/null" ]
    done
    # The next good evaluation completes that pending run.
    rm -f "$STUB"/*.fail
    run_live
    [ "$(published)" = "completed/success" ]
}

@test "live: a verdict that cannot be published, or lands under the wrong app, is an error" {
    stub_gh; replay final "$GREEN_EDIT"; serve; : > "$STUB/write.fail"
    run_live
    [ "$status" -eq 2 ]
    [[ "$output" == *"not published"* ]]
    # Branch protection accepts the context from one app only.
    stub_gh; serve; echo 99 > "$STUB/app"
    jq -n '{branch_protection: {branch: "develop", required_checks_app_id: 15368}}' > "$BATS_TEST_TMPDIR/cfg.json"
    run_live PC_CONFIG_FILE="$BATS_TEST_TMPDIR/cfg.json"
    [ "$status" -eq 2 ]
    [[ "$output" == *"wrong app"* ]]
}

@test "live: every page of every list is read" {
    stub_gh; replay final "$GREEN_EDIT"; serve
    # The red, the unfinished run and the PR each sit past the first page.
    { for i in 1 2 3 4 5 6; do pr_json "$i" "$OTHER_SHA"; done; pr_json 2286 "$HEAD_SHA"; } | jq -s . > "$STUB/prs.json"
    jq -n '{workflow_runs: [range(1; 8) | {id: ., name: "W\(.)", path: "w.yml", status: (if . == 7 then "queued" else "completed" end)}]}' > "$STUB/runs.json"
    run_live ACG_PER_PAGE=5
    [ "$status" -eq 0 ]
    [ "$(published)" = "in_progress/null" ]
    jq -e '.check_runs[-1].output.summary | contains("workflow run: W7 (queued)")' "$STUB/checks.json"
    [ "$(cat "$STUB/checks.count")" -gt 5 ]
    jq '.check_runs |= (map(select(.name == "Bucket-E UI tests (Mesa headless GL)" | not)) + map(select(.name == "Bucket-E UI tests (Mesa headless GL)") | .conclusion = "failure"))' "$STUB/checks.json" > "$STUB/c" && mv "$STUB/c" "$STUB/checks.json"
    run_live ACG_PER_PAGE=5
    [ "$(published)" = "completed/failure" ]
}

@test "live: a plan-lock waiver is checked against the red run's annotations" {
    local ann='[{annotation_level: "failure", message: "plan-lock-gate: '"'"'docs/plans/INDEX.md'"'"' overlaps the write set of plan-lock '"'"'sibling-merged'"'"', held by a different branch."}]'
    stub_gh; replay final "$GREEN_EDIT | setrun(\"Plan-lock gate\"; \"failure\")"; serve
    jq -n "$ann" > "$STUB/ann.json"
    pr_json 2286 "$HEAD_SHA" plan-lock-out-of-band plan-lock-disposition:sibling-merged | jq -s . > "$STUB/prs.json"
    run_live
    [[ "$output" == *"DOWNGRADED  Plan-lock gate (failure)"* ]]
    [ "$(published)" = "completed/success" ]
    pr_json 2286 "$HEAD_SHA" plan-lock-out-of-band plan-lock-disposition:coordinated | jq -s . > "$STUB/prs.json"
    run_live
    [[ "$output" == *"names the colliding lock slug(s): sibling-merged."* ]]
    [ "$(published)" = "completed/failure" ]
    # A full page may be cut off, so its slugs cannot be trusted as complete.
    jq -n "$ann | [range(100) as \$i | .[0]]" > "$STUB/ann.json"
    pr_json 2286 "$HEAD_SHA" plan-lock-out-of-band plan-lock-disposition:sibling-merged | jq -s . > "$STUB/prs.json"
    run_live
    [ "$(published)" = "completed/failure" ]
}

@test "live: check names cannot start a log line or close the summary's code block" {
    stub_gh; replay final "$GREEN_EDIT | .check_runs += [{id: 7, name: \"x\\n::error::forged \`\`\` y\", status: \"completed\", conclusion: \"failure\", check_suite: {id: 8}}]"; serve
    run_live
    [ "$(published)" = "completed/failure" ]
    [ "$(grep -c '^::error::forged' <<<"$output" || true)" -eq 0 ]
    [ "$(jq -r '.check_runs[-1].output.summary' "$STUB/checks.json" | grep -c '```')" -eq 2 ]
}

@test "list-stuck: only open heads whose verdict is missing, pending or out of date, with no workflow run left" {
    local a b c d e f own
    a="$(printf 'a%.0s' {1..40})"; b="$(printf 'b%.0s' {1..40})"; c="$(printf 'c%.0s' {1..40})"
    d="$(printf 'd%.0s' {1..40})"; e="$(printf 'e%.0s' {1..40})"; f="$(printf 'f%.0s' {1..40})"
    stub_gh
    { pr_json 1 "$a"; pr_json 2 "$b"; pr_json 3 "$c"; pr_json 5 "$d"; pr_json 6 "$e"; pr_json 7 "$f"
      pr_json 4 "$HEAD_SHA" | jq '.base.ref = "release"'; } | jq -s . > "$STUB/prs.json"
    echo '{"statuses": []}' > "$STUB/status.json"
    own='{name: $n, status: "completed", conclusion: "success", completed_at: "2026-10-04T02:00:00Z"}'
    heads() { jq -n --arg n "$SELF" "{check_runs: $2}" > "$STUB/own.$1.json"; }
    heads "$a" '[]'
    heads "$b" "[$own + {id: 1}, {id: 2, name: \$n, status: \"in_progress\"}]"
    # c: current. The newest aggregate run is the finished one, and nothing ended after it.
    heads "$c" "[{id: 1, name: \$n, status: \"in_progress\"}, $own + {id: 2}, {id: 3, name: \"x\", status: \"completed\", completed_at: \"2026-10-04T01:59:00Z\"},
        {id: 4, name: \"Evaluate the PR head (advisory)\", status: \"completed\", completed_at: \"2026-10-04T02:05:00Z\"}]"
    # d, e: another app's check ended, or started again, after the verdict.
    heads "$d" "[$own + {id: 2}, {id: 3, name: \"x\", status: \"completed\", completed_at: \"2026-10-04T02:01:00Z\"}]"
    heads "$e" "[$own + {id: 2}, {id: 3, name: \"x\", status: \"queued\", started_at: \"2026-10-04T02:01:00Z\"}]"
    # f: a Bugbot run its usage cap left queued before the verdict does not relist it.
    heads "$f" "[$own + {id: 2}, {id: 3, name: \"Cursor Bugbot\", status: \"queued\", started_at: \"2026-10-04T01:00:00Z\"}]"
    run_stuck
    [ "$status" -eq 0 ]
    [ "$(jq -c sort <<<"$output")" = "[\"$a\",\"$b\",\"$d\",\"$e\"]" ]
    # A finished run left behind does not hide a head from the sweep.
    serve_run 5 completed
    run_stuck
    [ "$(jq length <<<"$output")" -eq 4 ]
    # Past the cap, the pick follows shuf's order rather than the SHA order.
    printf '#!/usr/bin/env bash\nsort -r\n' > "$STUB/bin/shuf"; chmod +x "$STUB/bin/shuf"
    run_stuck ACG_STUCK_MAX=1
    [ "$output" = "[\"$e\"]" ]
    # A run still going will trigger its own evaluation.
    serve_run 5 queued
    run_stuck
    [ "$output" = "[]" ]
    [ -z "$(writes)" ]
}

@test "list-stuck: a commit status that turned after the verdict is listed" {
    local h i=0 want=() late=2026-10-04T02:01:00Z early=2026-10-04T01:59:00Z
    stub_gh; : > "$STUB/prs.lines"
    # head <listed yes|no> <own conclusion> <status state> <status time> [context]
    head() {
        i=$(( i + 1 )); h="$(printf '%040d' "$i")"
        pr_json "$i" "$h" >> "$STUB/prs.lines"
        jq -n --arg n "$SELF" --arg c "$2" '{check_runs: [{id: 9, name: $n, status: "completed", conclusion: $c, completed_at: "2026-10-04T02:00:00Z"}]}' > "$STUB/own.$h.json"
        jq -n --arg s "$3" --arg t "$4" --arg c "${5:-ext}" '{statuses: [{id: 1, context: $c, state: $s, updated_at: $t}]}' > "$STUB/status.$h.json"
        [ "$1" = no ] || want+=("$h")
    }
    head yes success failure "$late"
    head yes success pending "$late"
    head no  success success "$late"
    head no  success failure "$early"
    head no  success failure "$late" "ext (advisory)"
    head yes failure success "$late"
    head no  failure failure "$early"
    # It landed after the reads (started_at) but before the write.
    head yes success failure "$early"
    jq '.check_runs[0].started_at = "2026-10-04T01:58:00Z"' "$STUB/own.$h.json" > "$STUB/o" && mv "$STUB/o" "$STUB/own.$h.json"
    # The same second as the start of the reads: it may not have been read.
    head yes success failure 2026-10-04T02:00:00Z
    jq -s . "$STUB/prs.lines" > "$STUB/prs.json"
    run_stuck
    [ "$status" -eq 0 ]
    [ "$(jq -r 'sort[]' <<<"$output")" = "$(printf '%s\n' "${want[@]}")" ]
}

@test "live: an unchanged verdict that a later result made look old is posted once more, then left alone" {
    stub_gh; replay final "$GREEN_EDIT | setrun(\"Bucket-E UI tests (Mesa headless GL)\"; \"failure\")"; serve
    ext() { jq --arg t "$1" '.statuses |= map(select(.context != "ext")) + [{id: 99, context: "ext", state: "success", created_at: $t, updated_at: $t}]' "$STUB/status.json" > "$STUB/s" && mv "$STUB/s" "$STUB/status.json"; }
    ext 2026-10-04T23:00:00Z
    echo 2026-10-05T00:00:00Z > "$STUB/now"
    run_live
    [ "$(published)" = "completed/failure" ]
    ext 2026-10-05T01:00:00Z
    # Same red, but the sweep would list this head every hour if its verdict stayed older.
    echo 2026-10-05T02:00:00Z > "$STUB/now"
    run_live
    [ "$(writes | wc -l)" -eq 2 ]
    # The time the reads began goes along: the sweep compares with it.
    [ "$(jq -r --arg n "$SELF" '[.check_runs[] | select(.name == $n)] | sort_by(.id) | last | .started_at' "$STUB/checks.json")" = 2026-10-05T02:00:00Z ]
    run_live
    [[ "$output" == *"verdict unchanged"* ]]
    [ "$(writes | wc -l)" -eq 2 ]
}

# ---------- usage-capped Bugbot (#2410) ----------

# queued_bugbot <started_at> — the green baseline plus a Cursor Bugbot run that
# never left `queued`.
queued_bugbot() {
    replay final "$GREEN_EDIT | .check_runs += [{id: 999999999999, name: \"Cursor Bugbot\", status: \"queued\",
        conclusion: null, started_at: \"$1\", completed_at: null, details_url: \"\", check_suite: {id: 999999999999}}]"
    stub_gh; serve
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
    [ "$(published)" = "completed/success" ]
    [[ "$output" == *"CAPPED      Cursor Bugbot (queued)"* ]]
}

@test "bugbot cap: only cursor[bot]'s usage-limit comment about this run declares it" {
    queued_bugbot "2026-11-12T20:13:10Z"
    bugbot_says "cursor[bot]" "2026-11-12T20:13:12Z" "Bugbot is reviewing your changes"
    run_live
    [ "$(published)" = "in_progress/null" ]
    [[ "$output" == *"PENDING     Cursor Bugbot (queued)"* ]]
    bugbot_says "cursor[bot]" "2026-11-12T13:28:18Z" "$CAPPED"
    run_live
    [ "$(published)" = "in_progress/null" ]
    bugbot_says "someone" "2026-11-12T20:13:12Z" "$CAPPED"
    run_live
    [ "$(published)" = "in_progress/null" ]
}

@test "bugbot cap: a run queued for less than the settle window stays pending, comments unread" {
    queued_bugbot "$(jq -nr 'now | todateiso8601')"
    bugbot_says "cursor[bot]" "$(jq -nr 'now | todateiso8601')" "$CAPPED"
    run_live
    [ "$(published)" = "in_progress/null" ]
    [ ! -f "$STUB/bugbot.count" ]
}

@test "bugbot cap: an unreadable comment list leaves the run pending, not an evaluation error" {
    queued_bugbot "2026-11-12T20:13:10Z"
    bugbot_says "cursor[bot]" "2026-11-12T20:13:12Z" "$CAPPED"
    touch "$STUB/bugbot.fail"
    run_live
    [ "$status" -eq 0 ]
    [ "$(published)" = "in_progress/null" ]
    [[ "$output" == *"PENDING     Cursor Bugbot (queued)"* ]]
}

@test "bugbot cap: a required Cursor Bugbot is never waived" {
    queued_bugbot "2026-11-12T20:13:10Z"
    bugbot_says "cursor[bot]" "2026-11-12T20:13:12Z" "$CAPPED"
    run_live ACG_REQUIRED_CONTEXTS="Cursor Bugbot"
    [ "$(published)" = "in_progress/null" ]
}

# ---------- live mode: whose project.config.json ----------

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
        PATH="$STUB/bin:$PATH" ACG_REPO=o/r ACG_SHA="$HEAD_SHA" "$@" \
        bash -c 'cd "$1" && bash agent-layer/agents/scripts/core/all-checks-green.sh' _ "$host"
}

@test "live: with no override the required set is the host config project-config.sh resolves" {
    # A bare three-levels-up climb lands on agent-layer/ once the layer is a
    # submodule, where the LAYER's own project.config.json would swap the layer's
    # required contexts in while gating a host PR. The file must come from
    # project-config.sh's resolution (here its SMATCHET_PROJECT_CONFIG rung).
    local cfg="$BATS_TEST_TMPDIR/host-config.json"
    jq -n '{branch_protection: {required_contexts: ["Host-only required lane"]}}' > "$cfg"
    stub_gh; replay final "$GREEN_EDIT"; serve
    run env -u ACG_REQUIRED_CONTEXTS -u PC_CONFIG_FILE PATH="$STUB/bin:$PATH" \
        ACG_REPO=o/r ACG_SHA="$HEAD_SHA" SMATCHET_PROJECT_CONFIG="$cfg" bash "$ACG"
    [ "$status" -eq 0 ]
    [ "$(published)" = "in_progress/null" ]
    [[ "$output" == *"NOT-YET     Host-only required lane"* ]]
}

@test "live: from a layer mounted as the host's agent-layer/ submodule, the HOST config's required set gates" {
    # Inside the mount, ../../../project.config.json is the LAYER's config; the
    # host's comes from project-config.sh's superproject rung.
    local t="$BATS_TEST_TMPDIR/mount"
    layer_tree "$t/layer"
    host_tree "$t/host"
    git -C "$t/host" -c protocol.file.allow=always submodule add -q "$t/layer" agent-layer
    stub_gh; replay final "$GREEN_EDIT"; serve
    run_from_host "$t/host"
    [ "$status" -eq 0 ]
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
    stub_gh; replay final "$GREEN_EDIT"; serve
    run_from_host "$t/host" PROJECT_ROOT=.
    [ "$status" -eq 0 ]
    [[ "$output" == *"NOT-YET     Host-only required lane"* ]]
    [[ "$output" != *"Layer-only lane"* ]]
    run_from_host "$t/host" PROJECT_ROOT=. PC_CONFIG_FILE="$t/explicit.json"
    [ "$status" -eq 0 ]
    [[ "$output" == *"NOT-YET     Explicit file lane"* ]]
    [[ "$output" != *"Host-only required lane"* ]]
}
