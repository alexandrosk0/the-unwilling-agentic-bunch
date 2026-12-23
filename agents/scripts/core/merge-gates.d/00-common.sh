#!/usr/bin/env bash
# agents/scripts/core/merge-gates.d/00-common.sh
# ----------------------------------------------------------------------------
# Shared header constants + top-level helpers for merge-gates.sh.
#
# Sourced by the merge-gates.sh entry point (via the explicit load list) AFTER
# it has defined SCRIPT_DIR. Behaviour-preserving relocation of the former
# top-level block: the meant-to-block allow-list constant, the prompt-shim
# lazy-source, and the standalone gh_pr_ready_idempotent function (mirrors
# lint-rules.d/00-common.sh). Also the head workflow-run helpers the poll loop
# shares between its exit-7 and exit-8 probes.
# ----------------------------------------------------------------------------

# ----------------------------------------------------------------------------
# Meant-to-block scope — SINGLE SOURCE OF TRUTH.
# BLOCK-ON-ANY-RED (all-gates-blocking flip): the regex matches EVERY check
# name, so any non-required check that reaches a failing terminal state blocks
# the merge exactly like a required one, and any still-pending check holds
# GATES_PASSED. This is the mechanised form of the AGENTS.md invariant
# "Never merge past ANY red check — required or not" (previously curated:
# Coverage|Sanitizer|Perf PR-fast|Android security gate|Fuzz smoke|
# Bucket launch-smoke|Intent section|Plan-lock gate, grown one #923-class
# gate-escape at a time — this flip retires the curation).
# The ONE remaining exemption is the `advisory`-NAME exclusion in the jq below:
# a check whose name literally contains "advisory" does not block. After the
# all-gates-blocking rename sweep NO lane carries that token; it survives as the
# sanctioned, name-visible convention for any future deliberately-advisory lane
# (an invisible poller-side list is exactly what this flip removes).
# Prereqs that made block-all safe (each lane genuinely green first):
#  * emulator smoke — cold-boot fix removed the ~23% snapshot-restore boot race;
#  * Android NDK — httplib zstd auto-detect pinned OFF (#1604, hermetic);
#  * fuzz smoke — the stochastic fuzz STEP stays continue-on-error on PRs
#    (#1301 design) so only the deterministic build/ctest reds the check;
#  * bucket-C — the per-scenario golden-diff STEP stays advisory-by-design
#    (per-developer GPU goldens; lane-integrity + launch-smoke carry the teeth),
#    so the CHECK reds only on real infra/dead-harness breakage.
# Override hatches, unchanged: tests-/perf-/intent-/plan-lock-out-of-band labels
# downgrade their named checks; SKIP_MERGE_GATES=true is the global bypass.
# Other tooling applies the IDENTICAL scope by sourcing this file
# (safe-admin-merge.sh, postmortem-owed.sh) — change it HERE and every consumer
# follows.
# shellcheck disable=SC2034  # spliced into the GATE_FILTER by the entry point (cross-file).
MERGE_GATES_BLOCK_ALLOWLIST_RE="."

# Source prompt shim so `ask_user_question` is callable from the caller's
# integration flow. Lazy — only if available.
if [ -f "$SCRIPT_DIR/merge-gates-prompt.sh" ]; then
    # shellcheck source=agents/scripts/core/merge-gates-prompt.sh
    source "$SCRIPT_DIR/merge-gates-prompt.sh"
fi

# ----------------------------------------------------------------------------
# _mg_head_runs <owner> <repo> <head sha> — the head's workflow runs, first page,
# one "id<TAB>status<TAB>conclusion<TAB>name<TAB>check-suite id" line per run. Non-zero on a probe
# failure.
# _mg_active_run_count <those lines> — how many are queued or running, i.e. can
# still create check runs on the head.
# ----------------------------------------------------------------------------
_mg_head_runs() {
    gh api "repos/$1/$2/actions/runs" \
        -X GET -f "head_sha=$3" -f per_page=100 \
        --jq '.workflow_runs[] | [.id, .status, (.conclusion // ""), .name, (.check_suite_id // "")] | @tsv' 2>/dev/null
}

_mg_active_run_count() {
    printf '%s\n' "$1" \
        | awk -F'\t' '$2=="queued" || $2=="in_progress" || $2=="waiting" || $2=="pending" || $2=="requested"' \
        | grep -c . || true
}

# _mg_head_suites <owner> <repo> <head sha> — the head's GitHub Actions check
# suites, one "id<TAB>status<TAB>conclusion<TAB>check-run count<TAB>age in
# seconds" line each. The rollup cannot stand in for this list: it collapses
# runs by name and holds no entry at all for a suite with zero check runs.
_mg_head_suites() {
    gh api "repos/$1/$2/commits/$3/check-suites" \
        -X GET -f per_page=100 --paginate \
        --jq '.check_suites[] | select(.app.slug == "github-actions")
              | [.id, .status, (.conclusion // ""), (.latest_check_runs_count // 0),
                 ((now - (.created_at | fromdateiso8601)) | floor)] | @tsv' 2>/dev/null
}

# _mg_phantom_blockers <owner> <repo> <pr> <head sha> — name the check suites that
# can hold mergeStateStatus at BLOCKED while every named check is green, with the
# command that clears each. Two shapes:
#   * a CANCELLED suite: a later attempt passed under the same check name (#2483),
#     or the run was cancelled before any job started (#2402) -> re-run that run;
#   * a suite still QUEUED with no check run 5+ minutes after its creation
#     (#2401, #2408, #2412): GitHub refuses to cancel or re-run it -> new head.
# Prints nothing when neither exists; a failed listing says so. Diagnostic only:
# writes to stdout and always returns 0, so it can never change a verdict.
_mg_phantom_blockers() {
    local owner="$1" repo="$2" pr="$3" sha="$4" suites runs="" cancelled stuck
    if ! suites=$(_mg_head_suites "$owner" "$repo" "$sha"); then
        echo "WARN: could not list the head's check suites; a cancelled or never-started suite may be what holds BLOCKED. List them with: gh api repos/${owner}/${repo}/commits/${sha}/check-suites"
        return 0
    fi
    cancelled=$(awk -F'\t' '$2 == "completed" && $3 == "cancelled" { print $1 "\t" $4 }' <<< "$suites")
    stuck=$(awk -F'\t' '$2 == "queued" && $4 == 0 && $5 >= 300 { printf "%s%s", (n++ ? ", " : ""), $1 }' <<< "$suites")
    if [ -n "$cancelled" ]; then
        # The run list only translates suite ids to run ids and workflow names; a
        # suite it does not cover still prints, with the lookup command.
        runs=$(_mg_head_runs "$owner" "$repo" "$sha") || runs=""
        echo "BLOCK: cancelled check suite(s) on head ${sha:0:8} that the check list does not show; GitHub still evaluates them. Re-run ONE at a time (concurrency cancels simultaneous re-runs). For a check that reads the PR body or title, edit the body instead (merge-gates.md § Duplicate check-name divergence):"
        awk -F'\t' -v api="repos/${owner}/${repo}/actions/runs?check_suite_id=" '
            NR == FNR { if ($5 != "") { run[$5] = $1; name[$5] = $4 } next }
            $1 == "" { next }
            {
                note = ($2 == 0 ? "cancelled before any job started" : "cancelled")
                if ($1 in run) print "  gh run rerun " run[$1] "   # " name[$1] " (suite " $1 ", " note ")"
                else print "  suite " $1 " (" note "): find its run with gh api \"" api $1 "\""
            }' <(printf '%s\n' "$runs") <(printf '%s\n' "$cancelled")
    fi
    if [ -n "$stuck" ]; then
        echo "BLOCK: check suite(s) queued with no check run for over 5 minutes on head ${sha:0:8}: ${stuck}. GitHub can neither cancel nor re-run a run that never started; give the PR a new head: gh pr update-branch ${pr} (no effect when the branch is already up to date with its base; then only its next commit clears this)"
    fi
    return 0
}

# ----------------------------------------------------------------------------
# gh_pr_ready_idempotent <pr_number>
# ----------------------------------------------------------------------------
# H2: positive-check fallback. `gh pr ready` returns non-zero with an English
# stderr message ("not in draft state" / "already marked ready") when called
# against an already-non-draft PR. Matching on English text breaks if `gh`
# updates its wording, ships a localised build, or the user is on a locale-
# overridden CLI. Fall back to a positive state probe via
# `gh pr view --json isDraft`: if the PR is observably non-draft, the
# original `gh pr ready` failure was the benign "already ready" case and we
# can return 0. Any other failure surfaces as exit 6.
gh_pr_ready_idempotent() {
    local prNumber="${1:?gh_pr_ready_idempotent: pr_number required}"
    local out
    if ! out=$(gh pr ready "$prNumber" 2>&1); then
        # Fast path — known English phrases. Cheaper than the extra API call
        # and preserves backward compatibility with the prior contract.
        case "$out" in
            *"not in draft state"*|*"already marked ready"*)
                return 0
                ;;
        esac
        # Positive-check fallback: probe the PR's actual draft state. If it's
        # already non-draft, the `gh pr ready` failure was benign. Robust
        # against `gh` wording changes + locale variation + CLI version drift.
        local is_draft
        if is_draft=$(gh pr view "$prNumber" --json isDraft --jq .isDraft 2>/dev/null); then
            if [ "$is_draft" = "false" ]; then
                return 0
            fi
        fi
        echo "$out" >&2
        return 6
    fi
}
