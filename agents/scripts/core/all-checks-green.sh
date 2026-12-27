#!/usr/bin/env bash
# all-checks-green.sh — decision logic of the `All checks green (block-on-any-red)`
# aggregate check (.github/workflows/all-checks-green.yml).
# ----------------------------------------------------------------------------
# WHY (postmortems.md 2026-10-04 PR #2286; backlog infra/2026-10-04-native-auto-
# merge-merges-past-a-red-non-required-check): GitHub's native auto-merge waits
# only on the branch-protection REQUIRED contexts. Block-on-any-red lives in the
# merge-gates poller, which only runs when the merge goes through safe-merge.sh /
# git-janitor / the merge-watcher — so every other arm path (a harness auto-merge
# tool, a GitHub-MCP tool, the web UI, bare `gh pr merge --auto`) merged past a
# red or still-pending NON-required check. This script turns block-on-any-red into
# ONE check GitHub itself can require: it reads the PR head's workflow runs, check
# runs and commit statuses ONCE, publishes the verdict as a commit status on that head
# and exits. It never waits: the workflow runs it again each time another workflow
# finishes, so no runner is held while checks are pending.
#
# RULES — the CI half of merge-gates.d/10-gate-filter.sh, ported to the REST
# checks API (the GraphQL GATE_FILTER also scores CodeRabbit / Bugbot / comments /
# review state, which are not checks, so it cannot be reused verbatim):
#   * latest run per name and app — newest check suite (suite id, monotonic in creation
#     order: the REST stand-in for the filter's checkSuite.createdAt), then the
#     newest run in it (run id, also creation order — unlike started_at it is set
#     on a still-queued re-run); a re-run supersedes, a cancelled concurrency
#     twin in an older suite does not count. A cancelled twin in a NEWER suite
#     does count, and stays red: GitHub's required-check evaluation reads the
#     newest run too (`405 ... is cancelled`). Its red line names the run to
#     re-run (merge-gates.md § The 405 ... is cancelled recovery). Another app's run
#     of the same name replaces nothing: each app's newest run counts. Runs are
#     fetched with filter=all so a queued / in-progress re-run attempt is never
#     hidden behind the completed attempt it replaces;
#   * red = a completed run concluding failure / timed_out / cancelled /
#     action_required / startup_failure, or a status in failure / error;
#     pending = a run not yet completed, or a status in pending / expected;
#   * unfinished workflow run = pending. A job behind `needs:` has no check run
#     until its dependency ends, and a run that replaces a cancelled one can exist
#     before its checks do, so an all-green check list is not proof on its own:
#     every workflow run on the head must have finished. While one has not, a head
#     whose only reds are cancelled checks is pending rather than red (the
#     replacement decides). An advisory job never turns the verdict red, but it
#     does delay green until the workflow run that hosts it ends;
#   * a workflow run can end badly with no red job to read (a workflow file that
#     does not parse, a run cancelled while it waited), so the newest run of a
#     workflow is itself red when it concluded red and none of its jobs did. One
#     exception: a cancelled run counts for nothing when another run of the same
#     workflow succeeded, or failed with a red job, on the head. Two events in the same second can make a
#     concurrency group cancel the NEWER run and keep the older, whose jobs decide;
#   * advisory-name exemption — a check whose NAME contains "advisory" (any case)
#     never blocks, unless it is itself a required context;
#   * self-exclusion — every run / status named exactly like this check;
#   * required-absent — a branch_protection.required_contexts name with no run or
#     status on the head yet counts as pending (it has not reported);
#   * the poller's out-of-band downgrades: tests-out-of-band (Test-delta gate),
#     perf-out-of-band (Perf PR-fast*), intent-out-of-band (Intent section),
#     plan-lock-out-of-band PAIRED with a plan-lock-disposition (label
#     `plan-lock-disposition:<why>` or a PR-body marker line) for the Plan-lock
#     gate, and cr-out-of-band PAIRED with a cr-disposition (same two forms) for
#     the CR finding check + `CR findings*` status — red OR pending. Both trails
#     are read by the poller's OWN jq def, _MG_JQ_DISPOSITION_DEF, sourced from
#     merge-gates.d/10-gate-filter.sh (marker at line start, outside an HTML
#     comment, no `<...>` placeholder reason; labels follow the reason rule), so
#     the aggregate is never laxer than the poller it stands in for. The
#     plan-lock waiver also needs the poller's per-slug rule: every lock slug
#     the red Plan-lock gate run's annotations report must be named by a
#     disposition, parsed by the poller's own merge-gates.d/20-planlock-slugs.sh
#     with its annotation cap (planlock_slugs_named): the gate's slug summary
#     line gives the set at any annotation count. With no lock-table
#     checkout here, the annotations are the only slug source, so a set they
#     cannot give (unreadable, ambiguous, or no summary and possibly
#     truncated) leaves the waiver
#     unapplied and the aggregate red (fail closed). The poller's
#     stale-override freshness conjunct is NOT ported: the two label-reactive
#     checks it guards are themselves required contexts, so GitHub still waits on
#     their post-label re-run directly, and that re-run's completion triggers a
#     fresh evaluation;
#   * usage-capped Bugbot: a "Cursor Bugbot" check run left `queued` after
#     cursor[bot] commented that it hit its usage limit will never finish (#2410),
#     so it is reported as CAPPED and does not hold the verdict: the poller's
#     no-wedge rule. The comment must be about this run (posted at or after its
#     start, less a minute), the run must be older than ACG_SETTLE_SECONDS (60), and
#     it must not be a required context. An unreadable comment list leaves it pending.
#
# LIVE MODE (default — the workflow): one evaluation of one commit, no sleep.
# Env: ACG_REPO (owner/name), ACG_SHA (the commit), GH_TOKEN with statuses: write
# plus read on actions, checks and pull requests.
#   * The PRs judged are the OPEN ones into ACG_BASE (default: the config's
#     branch_protection.branch) whose head is ACG_SHA right now. None (superseded
#     head, merged, closed) -> nothing is published, exit 0: a new head has no
#     aggregate until its own evaluation, and an absent required check blocks.
#   * Statuses belong to the commit, so when several PRs share the head the
#     strictest verdict (red > pending > green) is published for all of them.
#   * The verdict is a commit status whose context is ACG_SELF: success, failure, or
#     pending while anything is pending. It must not be a check run made through the
#     API: GitHub adds one to ANY Actions check suite of the commit, and a required
#     check is read only from the latest suite of each workflow, so a green in an older
#     suite leaves the PR blocked (Smatchet#2870; GitHub docs, "Troubleshooting required
#     status checks"). A status is in no suite.
#   * Branch protection may pin the context to an app (branch_protection.
#     required_checks_app_id). A status response names no app, only its creator, so for
#     GitHub Actions (15368) the creator must be github-actions[bot].
#   * A status cannot be edited: the newest one of a context counts, so each new verdict
#     is a new status. An unchanged verdict is not posted again, unless a later result
#     makes it look out of date to the sweep (STUCK MODE). The description ends in
#     `[as of <time>]`, the time the reads began, so that a result landing before the
#     write counts as later. The full report goes to the job log and summary.
#   * Green needs the head to hold still. The aggregate's own status is read before
#     everything but the PRs, and right before a green is published the PRs and then all
#     statuses, workflow runs and check runs are read again. The verdict is pending if a
#     label, a body or the head changed, if anyone else has written the aggregate since, or
#     if another status, run or check changed. The usual other writer is the CR finding
#     gate: a required job, so it blocks while queued, and its first step puts the aggregate
#     back to pending when a PR changes or gets a review; its end evaluates again. A reset
#     between this last read and the write is hidden by the newer green, so the statuses,
#     runs and checks are read once more after it, and the green is taken back if one was
#     hidden or if any of them changed. The gate run that posted the reset normally still
#     blocks at that time. What remains: a red that lands after that read, until the
#     evaluation its own event or run starts.
#   * ACG_DONE_RUN_ID / _ATTEMPT / _CONCLUSION: the workflow run whose completion
#     triggered this evaluation. It counts as finished, with that conclusion, even if
#     the runs list still lags: no later event would correct that pending verdict. A
#     finished run whose conclusion is unknown counts as unfinished.
#   * Any read failure (after 3 immediate attempts of at most ACG_CALL_TIMEOUT
#     seconds, default 30) -> the aggregate is published
#     as pending, so an earlier green cannot outlive it, and exit 2. Re-running the
#     job clears it, as does the next evaluation.
#   * Evaluations of one commit may overlap (a sweep outside the workflow's per-commit
#     concurrency group). An older pending or red can then be published last, which blocks
#     until the next evaluation; an older green cannot stand, because of the reads above.
#     An evaluation that finds its verdict already on the head writes nothing, so the other
#     one must see the change itself, not only the write.
#
# STUCK MODE: --list-stuck (env ACG_REPO, GH_TOKEN with read scopes) prints a JSON
# array of the open PR heads whose aggregate is missing, unfinished or older than
# another check's or commit status's result although no workflow run is left to trigger
# an evaluation: a lost event, a third-party check that finished last, a failed
# evaluation. A newer green status cannot change a green verdict, so it does not count.
# At most ACG_STUCK_MAX (default 20), picked at random when there are more.
# The workflow's schedule evaluates exactly those. Two or three lists per open PR.
#
# FIXTURE MODE: --fixture <json> evaluates one snapshot and exits — bats replays
# the #2286 check list through it. The JSON carries `check_runs` / `statuses` /
# `workflow_runs` (REST shapes), optional `labels`, `body`, `required_contexts`,
# `self`, and `planlock_annotations` (the red Plan-lock gate run's failure
# messages; absent or null reads as unreadable).
#
# Env (both modes): ACG_SELF (this check's name), ACG_SELF_WORKFLOW (the path of
# the workflow that runs this script; its own runs and jobs are never judged),
# ACG_REQUIRED_CONTEXTS (NEWLINE-separated — check names can contain commas;
# overrides the fixture's / project.config.json's set — set but empty disables the
# required-absent rule). ACG_DETAILS_URL (live: the status's link).
# Test seam: ACG_PER_PAGE (default 100).
#
# Exit: live — 0 verdict published or nothing to judge · 2 usage / API error.
#       fixture — 0 success · 1 failure · 2 usage error · 3 pending.
# Tests: tests/bats/all_checks_green.bats.
# ----------------------------------------------------------------------------
set -uo pipefail

SELF_NAME="${ACG_SELF:-All checks green (block-on-any-red)}"
SELF_WORKFLOW="${ACG_SELF_WORKFLOW:-.github/workflows/all-checks-green.yml}"
# The HOST's project.config.json (its required contexts), never the layer's own.
# First hit wins:
#   1. PC_CONFIG_FILE — an exact file (the host workflow passes
#      ${{ github.workspace }}/project.config.json);
#   2. SMATCHET_PROJECT_CONFIG — project-config.sh's documented escape hatch;
#   3. PROJECT_ROOT — a caller naming the host tree (the host workflow's
#      PROJECT_ROOT=.), read as <PROJECT_ROOT>/project.config.json;
#   4. project-config.sh's own resolution: its superproject rung finds the host
#      when this layer is the host's agent-layer/ submodule; a standalone layer is
#      its own project.
# Nothing climbs from this script's location: inside the agent-layer/ mount
# ../../../project.config.json is the LAYER's config, whose required contexts
# would silently gate a host PR (merge-gates.sh § DUAL-ROOT). With none of these
# (a copy with no project-config.sh beside it) the required-absent rule is inert
# and says so.
CONFIG_FILE=""
_acg_pc="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/scripts/dev/project-config.sh"
if [ -n "${PC_CONFIG_FILE:-}" ]; then
    CONFIG_FILE="$PC_CONFIG_FILE"
elif [ -z "${SMATCHET_PROJECT_CONFIG:-}" ] && [ -n "${PROJECT_ROOT:-}" ]; then
    CONFIG_FILE="${PROJECT_ROOT%/}/project.config.json"
elif [ -f "$_acg_pc" ]; then
    # shellcheck source=scripts/dev/project-config.sh
    PC_ROOTS_ONLY=1 . "$_acg_pc" >/dev/null 2>&1 || true
    CONFIG_FILE="${PC_CONFIG_FILE:-}"
fi

die() { echo "all-checks-green: $*" >&2; exit 2; }

command -v jq >/dev/null 2>&1 || die "jq not on PATH"

# The disposition-trail reader (cr-disposition / plan-lock-disposition) is the
# merge-gates poller's own jq def, _MG_JQ_DISPOSITION_DEF, sourced from its
# gate-filter module (side-effect-free: two string assignments) — ONE reader for
# the poller, safe-admin-merge.sh and this aggregate, never a copy of its regex.
# Fail-closed (exit 2) when it is missing: a lost reader must not degrade to
# honouring no override, or to a looser one. The workflow's sparse checkout of
# agents/scripts/core/ carries merge-gates.d/ with it (cone mode is recursive).
_ACG_GATE_FILTER="$(dirname "${BASH_SOURCE[0]}")/merge-gates.d/10-gate-filter.sh"
[ -f "$_ACG_GATE_FILTER" ] || die "missing $_ACG_GATE_FILTER (the shared disposition reader)"
# shellcheck source=agents/scripts/core/merge-gates.d/10-gate-filter.sh
. "$_ACG_GATE_FILTER"
[ -n "${_MG_JQ_DISPOSITION_DEF:-}" ] || die "$_ACG_GATE_FILTER did not define _MG_JQ_DISPOSITION_DEF"
# The plan-lock per-slug rule's parser and cap, the poller's own module (pure
# functions), on the same fail-closed terms: without it the aggregate cannot
# check a plan-lock waiver, and a waiver it cannot check must not apply.
_ACG_PLANLOCK_SLUGS="$(dirname "${BASH_SOURCE[0]}")/merge-gates.d/20-planlock-slugs.sh"
[ -f "$_ACG_PLANLOCK_SLUGS" ] || die "missing $_ACG_PLANLOCK_SLUGS (the shared plan-lock slug parser)"
# shellcheck source=agents/scripts/core/merge-gates.d/20-planlock-slugs.sh
. "$_ACG_PLANLOCK_SLUGS"
for _acg_fn in _mg_planlock_gate_slugs _mg_planlock_summary_slugs _mg_planlock_slug_report; do
    command -v "$_acg_fn" >/dev/null 2>&1 || die "$_ACG_PLANLOCK_SLUGS did not define $_acg_fn"
done
unset _acg_fn

# acg_jq — jq with the $self / $selfwf bindings ACG_DEFS needs.
acg_jq() { jq --arg self "$SELF_NAME" --arg selfwf "$SELF_WORKFLOW" "$@"; }

# Shared jq defs (input: the document {check_runs, statuses, workflow_runs, labels,
# body, planlock_annotations}; bound through acg_jq):
#   acg_labels — the label names;
#   acg_red_runs — the workflow runs that ended red without a red job on the head;
#   acg_unfinished — the workflow runs still going, this workflow's own excluded;
#   acg_runs — the latest run per check name and app (see RULES), as
#     {kind, name, id, cancelled, state, detail};
#   acg_planlock_waiver_id — the id of the red "Plan-lock gate" run that
#     plan-lock-out-of-band + a plan-lock-disposition would waive, and the only one they
#     do: another app's red of that name had its annotations read by nobody (empty when no
#     waiver is in play). The per-slug rule reads that run's annotations;
#   acg_bugbot_queued — the "Cursor Bugbot" run when it is still queued (empty
#     otherwise), with its start time.
# shellcheck disable=SC2016  # single-quoted jq program — $-refs are jq variables
ACG_DEFS="$_MG_JQ_DISPOSITION_DEF"'
def acg_labels: [.labels[]? | if type == "object" then (.name // "") else . end];
def acg_own: ((.path // "") | sub("@.*$"; "")) == $selfwf;
def acg_unfinished: [.workflow_runs[]? | select((acg_own | not) and ((.status // "") != "completed" or .conclusion == null))];
def acg_red: IN("failure", "timed_out", "cancelled", "action_required", "startup_failure");
def acg_runs:
  ([.workflow_runs[]? | select(acg_own) | .id | tostring]) as $own
  | [.check_runs[]? | select((.name // "") != $self)
     | select(((.details_url // "") | (capture("/actions/runs/(?<r>[0-9]+)") // {r: ""}).r) as $r
              | ($own | any(. == $r)) | not)]
  | group_by([(.name // ""), (.app.id // .app.slug // "")])
  | map(sort_by([(.check_suite.id // 0), (.id // 0)]) as $g
        | $g[-1] + {staleTwin: ((($g[-1].conclusion // "") == "cancelled")
                                and ($g[0:-1] | any((.check_suite.id // 0) != ($g[-1].check_suite.id // 0)
                                                    and (.conclusion // "") != "cancelled")))})
  | map({kind: "check", name: (.name // ""), id: (.id // 0), cancelled: ((.conclusion // "") == "cancelled"),
         started: (.started_at // ""),
         state: (if (.status // "") != "completed" then "pending"
                 elif ((.conclusion // "") | acg_red) then "fail"
                 else "pass" end),
         detail: (if (.status // "") != "completed" then (.status // "queued")
                  elif .staleTwin then "cancelled in a newer workflow run, which GitHub evaluates; re-run that run: \(.details_url // "its details page"), see merge-gates.md § The 405 ... is cancelled recovery"
                  else (.conclusion // "none") end)});
def acg_red_runs:
  ([.check_runs[]? | {r: ((.details_url // "") | (capture("/actions/runs/(?<r>[0-9]+)") // {r: ""}).r),
                      red: (.status == "completed" and ((.conclusion // "") | acg_red))}]) as $jobs
  | [.workflow_runs[]? | select(acg_own | not) | .rid = (.id | tostring)]
  | group_by(.path // .name // "")
  | map(. as $twins | max_by(.id)
        | select(.status == "completed" and ((.conclusion // "") | acg_red))
        | .rid as $rid
        | select($jobs | any(.r == $rid and .red) | not)
        | select((.conclusion == "cancelled"
                  and ($twins | any(.rid as $t | .conclusion as $c | $t != $rid
                                    and ($jobs | any(.r == $t and ($c == "success" or (.red and $c != "cancelled"))))))) | not)
        | {kind: "run", name: "workflow run: \(.name // "?")", id: .id, cancelled: (.conclusion == "cancelled"), state: "fail",
           detail: "\(.conclusion) with no red job to show for it; re-run it: \(.html_url // "see the Actions tab")"});
def acg_bugbot_queued:
  acg_runs | map(select(.name == "Cursor Bugbot" and .state == "pending" and .detail == "queued")) | .[0] // empty;
def acg_planlock_waiver_id:
  acg_labels as $labels
  | if ($labels | any(. == "plan-lock-out-of-band"))
       and disposition($labels; .body; "plan-lock-disposition")
    then (acg_runs | map(select(.name == "Plan-lock gate" and .state == "fail")) | .[0].id // empty)
    else empty end;
'

# The verdict program. Input: the document; $req:
# required-context names; $plnamed: whether the plan-lock per-slug rule passed
# (planlock_slugs_named). Output: {verdict, failing, pending, absent,
# downgraded, exempt, total}.
# shellcheck disable=SC2016  # single-quoted jq program — $-refs are jq variables
ACG_FILTER="$ACG_DEFS"'
acg_labels as $labels
| ($labels | any(. == "tests-out-of-band")) as $tests
| ($labels | any(. == "perf-out-of-band")) as $perf
| ($labels | any(. == "intent-out-of-band")) as $intent
| ($labels | any(. == "plan-lock-out-of-band")) as $planlock
| ($labels | any(. == "cr-out-of-band")) as $cr
| disposition($labels; .body; "cr-disposition") as $crdisp
| disposition($labels; .body; "plan-lock-disposition") as $planlockdisp
| ([$req[] | select(. != $self)]) as $reqNames
| ((.bugbot_capped_run // "") | tostring) as $bbcapped
| ([acg_planlock_waiver_id] | .[0]) as $plid
| acg_runs as $runs
| acg_unfinished as $unfinished
| ([.statuses[]? | select((.context // "") != $self)]
   | group_by(.context // "")
   | map(sort_by([(.updated_at // .created_at // ""), (.id // 0)]) | .[-1])
   | map({kind: "status", name: (.context // ""), id: (.id // 0),
          state: (if ((.state // "") | IN("failure", "error")) then "fail"
                  elif ((.state // "") | IN("pending", "expected")) then "pending"
                  else "pass" end),
          detail: (.state // "none")})) as $stats
| ($runs + $stats + acg_red_runs) as $all
| ([$all[].name]) as $seen
| ([$reqNames[] | . as $n | select(($seen | any(. == $n)) | not)]) as $absent
| def exempt: (.name | ascii_downcase | contains("advisory"))
              and ((.name as $n | $reqNames | any(. == $n)) | not);
  def crwaived: $cr and $crdisp
                and ((.kind == "status" and (.name | test("^CR findings"; "i")))
                     or (.kind == "check" and (.name | test("^CR finding"; "i"))));
  def downgraded: ($tests and .kind == "check" and .name == "Test-delta gate")
                  or ($perf and .kind == "check" and (.name | startswith("Perf PR-fast")))
                  or ($intent and .kind == "check" and .name == "Intent section")
                  or ($planlock and $planlockdisp and $plnamed and .kind == "check" and .name == "Plan-lock gate" and .id == $plid)
                  or crwaived;
  def capped: $bbcapped != "" and .kind == "check" and .name == "Cursor Bugbot" and .detail == "queued"
              and ((.id | tostring) == $bbcapped) and ((.name as $n | $reqNames | any(. == $n)) | not);
  def show: "\(.name) (\(.detail))" | gsub("[[:cntrl:]]"; " ");
  ([$all[] | select(.state == "fail" and (exempt | not) and (downgraded | not))]) as $failing
| ([$all[] | select(.state == "pending" and (exempt | not) and (crwaived | not) and (capped | not))]) as $pending
| (($unfinished | length) > 0 and ($failing | all(.cancelled == true))) as $replaceable
| {verdict: (if ($failing | length) > 0 and ($replaceable | not) then "failure"
             elif (($failing | length) + ($pending | length) + ($absent | length) + ($unfinished | length)) > 0
                  or ($all | length) == 0 then "pending"
             else "success" end),
   failing: [$failing[] | show],
   pending: ([$pending[] | show] + [$unfinished[] | {name: "workflow run: \(.name // "?")", detail: (.status // "queued")} | show]),
   absent: $absent,
   downgraded: [$all[] | select(.state == "fail" and (exempt | not) and downgraded) | show],
   capped: [$all[] | select(.state == "pending" and (exempt | not) and capped) | show],
   exempt: [$all[] | select(.state != "pass" and exempt) | show],
   total: ($all | length)}
'

# required_contexts_json <fixture-or-empty> — JSON array of required-context names.
# Precedence: ACG_REQUIRED_CONTEXTS (set, even empty) > the fixture's
# `required_contexts` > project.config.json § branch_protection.required_contexts
# (live mode only — a fixture stays hermetic). Read with jq (UTF-8-safe for the
# em-dash context names, mirroring merge-gates.sh).
required_contexts_json() {
    local fixture="$1"
    if [ -n "${ACG_REQUIRED_CONTEXTS+x}" ]; then
        printf '%s\n' "$ACG_REQUIRED_CONTEXTS" | jq -R . | jq -sc 'map(select(length > 0))'
    elif [ -n "$fixture" ]; then
        jq -c '[.required_contexts[]?]' "$fixture"
    elif [ -f "$CONFIG_FILE" ]; then
        jq -c '[.branch_protection.required_contexts[]?]' "$CONFIG_FILE"
    else
        echo "all-checks-green: WARN no project.config.json — required-absent rule inert" >&2
        echo '[]'
    fi
}

# planlock_slugs_named <doc.json> — the poller's per-slug disposition rule for a
# plan-lock-out-of-band waiver: print "true" when the waiver may apply, "false"
# when it must not (the reason goes to stderr as the poller's BLOCK line). The
# aggregate has no lock-table checkout, so the colliding slugs come from the red
# Plan-lock gate run's annotations alone (the document's planlock_annotations:
# the failure-level messages, or null when they could not be read or may be
# cut off), parsed by the poller's _mg_planlock_gate_slugs: the gate's slug
# summary line when present, else the per-line slugs under the cap. Each
# slug must be named by a disposition (_mg_planlock_slug_report). FAIL CLOSED:
# annotations that are unreadable, ambiguous or possibly truncated leave the
# set unknown and the waiver does not apply, so the Plan-lock red keeps the
# aggregate red (which blocks only GitHub's native auto-merge; the poller and
# safe-admin-merge.sh re-check the live lock table). An infrastructure-only red
# names no slug, so its disposition stands, as in the poller.
planlock_slugs_named() {
    local doc="$1" id msgs ann set reasons
    id="$(acg_jq -r "$ACG_DEFS"' acg_planlock_waiver_id' "$doc")" || return 1
    if [ -z "$id" ]; then echo true; return 0; fi
    if msgs="$(jq -er '.planlock_annotations | if type == "array" then map(tostring | gsub("[[:cntrl:]\u0080-\u009f]"; " ")) | join("\n") else error("unreadable") end' \
        "$doc" 2>/dev/null)"; then
        ann="$(printf '%s\n' "$msgs" | _mg_planlock_gate_slugs annotations)"
        case "$ann" in
            complete|"complete "*) set="$ann" ;;
            *) set="unknown (from the red run's annotations: ${ann#unknown })" ;;
        esac
    else
        set="unknown (the red Plan-lock gate run's annotations are unreadable)"
    fi
    reasons="$(acg_jq -r "$ACG_DEFS"' planlock_disposition_subjects(acg_labels; .body)' "$doc")" || return 1
    if _mg_planlock_slug_report "$set" "$reasons"; then echo false; else echo true; fi
}

# evaluate <doc.json> <req-json> — print the verdict object.
evaluate() {
    local plnamed
    plnamed="$(planlock_slugs_named "$1")" || return 1
    acg_jq -c --argjson req "$2" --argjson plnamed "$plnamed" "$ACG_FILTER" "$1"
}

# report <verdict-json> — human-readable breakdown (one line per non-green check).
report() {
    jq -r '"all-checks-green: verdict=\(.verdict) — \(.total) other check(s) on the head",
           (.failing[] | "  RED         \(.)"),
           (.pending[] | "  PENDING     \(.)"),
           (.absent[] | "  NOT-YET     \(.) (required context, not reported)"),
           (.downgraded[] | "  DOWNGRADED  \(.) (out-of-band label)"),
           (.capped[] | "  CAPPED      \(.) (Bugbot hit its usage limit; the run will never finish)"),
           (.exempt[] | "  ADVISORY    \(.) (advisory-named, never blocks)")' <<<"$1"
}

# ---------------------------------------------------------------- fixture mode
FIXTURE=""
MODE=evaluate
case "${1:-}" in
    --fixture)
        [ $# -ge 2 ] || die "--fixture requires a path"
        FIXTURE="$2"
        ;;
    --fixture=*)
        FIXTURE="${1#--fixture=}"
        ;;
    --list-stuck) MODE=stuck ;;
    -h|--help)
        awk 'NR > 1 && /^set -uo pipefail/ { exit } NR > 1' "$0"
        exit 0
        ;;
    "") ;;
    *) die "unknown argument: $1 (see --help)" ;;
esac

if [ -n "$FIXTURE" ]; then
    [ -f "$FIXTURE" ] || die "fixture not found: $FIXTURE"
    if [ -z "${ACG_SELF+x}" ]; then
        fixture_self="$(jq -r '.self // empty' "$FIXTURE")" || die "fixture is not valid JSON: $FIXTURE"
        [ -n "$fixture_self" ] && SELF_NAME="$fixture_self"
    fi
    req="$(required_contexts_json "$FIXTURE")" || die "cannot read required contexts"
    v="$(evaluate "$FIXTURE" "$req")" || die "cannot evaluate fixture: $FIXTURE"
    report "$v"
    case "$(jq -r .verdict <<<"$v")" in
        success) exit 0 ;;
        failure) exit 1 ;;
        *) exit 3 ;;
    esac
fi

# ------------------------------------------------------------------- live mode
command -v gh >/dev/null 2>&1 || die "gh not on PATH"
REPO="${ACG_REPO:-${GITHUB_REPOSITORY:-}}"
SHA="${ACG_SHA:-}"
[ -n "$REPO" ] || die "live mode needs ACG_REPO"
[ "$MODE" = stuck ] || [[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || die "ACG_SHA must be a 40-hex commit (got '$SHA')"

int_or() { if [[ "${1:-}" =~ ^[0-9]+$ ]]; then echo "$1"; else echo "$2"; fi; }
PER_PAGE="$(int_or "${ACG_PER_PAGE:-}" 100)"
[ "$PER_PAGE" -ge 1 ] && [ "$PER_PAGE" -le 100 ] || PER_PAGE=100
SETTLE="$(int_or "${ACG_SETTLE_SECONDS:-}" 60)"
CALL_TIMEOUT="$(int_or "${ACG_CALL_TIMEOUT:-}" 30)"
DONE_RUN_ID="$(int_or "${ACG_DONE_RUN_ID:-}" 0)"
DONE_RUN_ATTEMPT="$(int_or "${ACG_DONE_RUN_ATTEMPT:-}" 1)"
DONE_RUN_CONCLUSION="${ACG_DONE_RUN_CONCLUSION:-}"
[[ "$DONE_RUN_CONCLUSION" =~ ^[a-z_]*$ ]] || die "ACG_DONE_RUN_CONCLUSION is not a conclusion"

config_value() { # <jq path> — a scalar from the host config, empty when absent
    [ -f "$CONFIG_FILE" ] || return 0
    jq -r "$1 // empty" "$CONFIG_FILE"
}
REQ="$(required_contexts_json "")" || die "cannot read required contexts"
BASE="${ACG_BASE:-$(config_value .branch_protection.branch)}"
[ -n "$BASE" ] || BASE=develop
APP_ID="$(config_value .branch_protection.required_checks_app_id)"
WORK="$(mktemp -d)" || die "mktemp failed"
trap 'rm -rf "$WORK"' EXIT

# gh_api <args> — `gh api` with a time limit: a call that hangs would otherwise use up
# the job's time and end it with nothing published.
gh_api() { timeout "$CALL_TIMEOUT" gh api "$@"; }

# rest_get <endpoint> <out-file> — GET one JSON document, up to 3 immediate attempts.
rest_get() {
    local attempt
    for attempt in 1 2 3; do
        if gh_api "$1" > "$2" 2>"$WORK/err" && jq -e . "$2" >/dev/null 2>&1; then return 0; fi
        echo "all-checks-green: GET ${1%%\?*} failed (attempt $attempt/3): $(head -n 1 "$WORK/err")" >&2
    done
    return 1
}

# fetch_list <kind> <endpoint> <items-filter> <projection> — every page of a list
# endpoint, each item through <projection>, as an array in $WORK/<kind>.json. A page
# shorter than PER_PAGE is the last one. More than 50 pages is an error: a list cut
# off there must not be judged as complete.
fetch_list() {
    local kind="$1" endpoint="$2" items="$3" proj="$4" page=1 n sep='?'
    case "$endpoint" in *\?*) sep='&' ;; esac
    : > "$WORK/$kind.items"
    while :; do
        rest_get "$endpoint${sep}per_page=$PER_PAGE&page=$page" "$WORK/page" || return 1
        jq -c "$items | .[] | $proj" "$WORK/page" >> "$WORK/$kind.items" || return 1
        n="$(jq "$items | length" "$WORK/page")" || return 1
        [ "$n" -ge "$PER_PAGE" ] || break
        page=$(( page + 1 ))
        [ "$page" -le 50 ] || return 1
    done
    jq -s '.' "$WORK/$kind.items" > "$WORK/$kind.json"
}

# write_status <pending|success|failure> <title> — post the aggregate's commit status.
# GitHub refuses a description over 140 characters: a long title is cut, never the time.
write_status() {
    local creator
    jq -n --arg context "$SELF_NAME" --arg state "$1" --arg title "$2" --arg at "$READ_AT" \
        --arg url "${ACG_DETAILS_URL:-}" "$JQ_TITLE"'
        {state: $state, context: $context, description: "\($title | short) [as of \($at)]"}
         + (if $url != "" then {target_url: $url} else {} end)' > "$WORK/payload.json" || return 1
    if ! gh_api -X POST "repos/$REPO/statuses/$SHA" --input "$WORK/payload.json" > "$WORK/written.json" 2>"$WORK/err"; then
        echo "all-checks-green: POST commit status failed: $(head -n 1 "$WORK/err")" >&2
        return 1
    fi
    creator="$(jq -r '.creator.login // empty' "$WORK/written.json")" || return 1
    if [ "$APP_ID" = 15368 ] && [ "$creator" != "github-actions[bot]" ]; then
        echo "::error title=All checks green — wrong app::the status was created by '${creator:-unknown}', but branch protection only accepts GitHub Actions (app $APP_ID), so it can never satisfy the required context. Publish with the workflow's own GITHUB_TOKEN."
        return 1
    fi
    jq -e --slurpfile sent "$WORK/payload.json" \
        '.state == $sent[0].state and .context == $sent[0].context' "$WORK/written.json" >/dev/null || {
        echo "all-checks-green: GitHub did not store the verdict as sent ($1)" >&2
        return 1
    }
}

# fail_closed <why> — the head could not be judged. Publish that as pending, so an
# earlier green does not stand for a state nobody has read, and end in error.
fail_closed() {
    echo "::error title=All checks green — not evaluated::$1; failing closed. Re-run this job."
    write_status pending "Not evaluated: $1. Re-run the job to retry" \
        || echo "::error title=All checks green — not published::the pending verdict could not be published either; an earlier verdict on ${SHA:0:12} may be out of date."
    exit 2
}

# short — a title cut to what fits a status description next to its time.
# shellcheck disable=SC2016  # single-quoted jq program
JQ_TITLE='
def short: gsub("[[:cntrl:]]"; " ") | if length > 110 then .[0:109] + "…" else . end;
'

# own_status — the aggregate's status in the input array of commit statuses, as {id,
# state, title, at}, or null. `at` is when its reads began; a status written by a step
# that read nothing counts from its creation.
# outdated($checks; $stats) — whether a check run or commit status is no older than the
# reads behind that finished verdict (the input) and could change it. Advisory names
# cannot (this workflow's own jobs are among them). Shared by the sweep and publish(), so
# that a head the sweep lists does not stay listed.
# shellcheck disable=SC2016  # single-quoted jq program
JQ_OWN='
def own_status:
  [.[] | select(.context == $self)] | sort_by(.id // 0) | last
  | if . == null then null else . as $s
    | ((.description // "") | capture("^(?<title>.*) \\[as of (?<at>[0-9TZ:-]+)\\]$") // {title: ., at: ($s.created_at // "")})
      + {id: $s.id, state: $s.state} end;
def outdated($checks; $stats):
  def advisory: ascii_downcase | contains("advisory");
  .at as $t | .state as $state
  | any($checks[]; .name != $self and (.name | advisory | not) and (.completed_at // .started_at // "") >= $t)
    or any($stats[]; .context != $self and ((.context // "") | advisory | not) and (.updated_at // "") >= $t
                     and (.state != "success" or $state != "success"));
def finished: . != null and (.state | IN("success", "failure"));
'

# publish <pending|success|failure> <title> — put the verdict on the head, unless the
# newest status already says it and nothing later makes that look out of date.
publish() {
    if jq -e --arg self "$SELF_NAME" --arg state "$1" --arg title "$2" --slurpfile c "$WORK/checks.json" "$JQ_TITLE$JQ_OWN"'
        . as $stats | own_status
        | . != null and .state == $state and .title == ($title | short)
          and ((finished | not) or (outdated($c[0]; $stats) | not))' "$WORK/stats.json" >/dev/null; then
        echo "all-checks-green: verdict unchanged — the status on the head stands."
    else
        write_status "$1" "$2"
    fi
}

# judge_pr <number> — set $v to the verdict object for one PR on this head.
# planlock_annotations carries the failure-level annotations of the red Plan-lock
# gate run a waiver would cover, or null when the page came back full (more may
# exist, so the list may be cut off), which the per-slug rule refuses.
judge_pr() {
    local id
    jq -n --argjson pr "$1" --slurpfile p "$WORK/prs.json" --slurpfile c "$WORK/checks.json" \
        --slurpfile s "$WORK/stats.json" --slurpfile w "$WORK/runs.json" \
        '($p[0][] | select(.number == $pr)) as $this
         | {check_runs: $c[0], statuses: $s[0], workflow_runs: $w[0], labels: $this.labels,
            body: $this.body, planlock_annotations: null}' > "$WORK/doc.json" || return 1
    id="$(acg_jq -r "$ACG_DEFS"' acg_planlock_waiver_id' "$WORK/doc.json")" || return 1
    if [ -n "$id" ]; then
        rest_get "repos/$REPO/check-runs/$id/annotations?per_page=100" "$WORK/ann.json" || return 1
        jq --slurpfile a "$WORK/ann.json" '.planlock_annotations = (if ($a[0] | length) >= 100 then null
            else [$a[0][] | select((.annotation_level // "failure") == "failure") | (.message // "")] end)' \
            "$WORK/doc.json" > "$WORK/doc.new" && mv "$WORK/doc.new" "$WORK/doc.json" || return 1
    fi
    bugbot_cap "$1" || return 1
    v="$(evaluate "$WORK/doc.json" "$REQ")"
}

# bugbot_cap <pr> — put the id of a queued Cursor Bugbot run that cursor[bot] said it
# cannot serve (its usage-limit comment on this PR) into the document. A comment list
# that cannot be read leaves the run pending: this shortcut must not cost the verdict.
bugbot_cap() {
    local run id since
    run="$(acg_jq -r --argjson settle "$SETTLE" "$ACG_DEFS"'
        acg_bugbot_queued | (.started | fromdateiso8601? // null) as $t
        | select($t != null and (now - $t) >= $settle)
        | "\(.id) \($t - 60 | todateiso8601)"' "$WORK/doc.json")" || return 1
    [ -n "$run" ] || return 0
    id="${run%% *}"; since="${run#* }"
    rest_get "repos/$REPO/issues/$1/comments?since=$since&per_page=100" "$WORK/bugbot.json" || return 0
    jq -e --arg since "$since" 'any(.[]?; .user.login == "cursor[bot]" and .created_at >= $since
            and ((.body // "") | test("usage limit"; "i")))' "$WORK/bugbot.json" >/dev/null || return 0
    jq --arg id "$id" '.bugbot_capped_run = $id' "$WORK/doc.json" > "$WORK/doc.new" && mv "$WORK/doc.new" "$WORK/doc.json"
}

fetch_prs() {
    fetch_list prs "repos/$REPO/pulls?state=open&base=$BASE" '.' \
        '{number, head: .head.sha, base: .base.ref, labels: [.labels[]?.name], body: (.body // "")}'
}

STATUS_FIELDS='{id, context, state, description, created_at, updated_at}'

# fetch_runs / fetch_checks <kind> — the head's workflow runs / check runs, as judged.
fetch_runs() {
    fetch_list "$1" "repos/$REPO/actions/runs?head_sha=$SHA" '.workflow_runs' \
        "{id, name, path, html_url, run_attempt, status, conclusion}
         | if .id == $DONE_RUN_ID and (.run_attempt // 1) <= $DONE_RUN_ATTEMPT and .status != \"completed\"
           then .status = \"completed\" | .conclusion = (\"$DONE_RUN_CONCLUSION\" | if . == \"\" then null else . end) else . end"
}
fetch_checks() {
    fetch_list "$1" "repos/$REPO/commits/$SHA/check-runs?filter=all" '.check_runs' \
        '{id, name, status, conclusion, started_at, completed_at, details_url, app: {id: .app.id}, check_suite: {id: .check_suite.id}}'
}

# checks_moved — read both again: 0 when any is new, gone or in another state than the ones
# judged, 1 when none is, and closed when that cannot be read. Advisory checks that
# are not required and this workflow's own runs cannot change the verdict.
checks_moved() {
    fetch_runs runs.now || fail_closed "the head's workflow runs could not be read again"
    fetch_checks checks.now || fail_closed "the head's check runs could not be read again"
    ! jq -en --arg selfwf "$SELF_WORKFLOW" --arg self "$SELF_NAME" --argjson req "$REQ" --slurpfile r "$WORK/runs.json" --slurpfile rn "$WORK/runs.now.json" \
        --slurpfile c "$WORK/checks.json" --slurpfile cn "$WORK/checks.now.json" '
        def runs: map(select((.path // "") | split("@")[0] != $selfwf) | [.id, .run_attempt, .status, .conclusion]) | sort;
        def checks: map(select(.name != $self and ((.name | ascii_downcase | contains("advisory") | not) or (.name | IN($req[]?)))) | [.id, .status, .conclusion]) | sort;
        ($r[0] | runs) == ($rn[0] | runs) and ($c[0] | checks) == ($cn[0] | checks)' >/dev/null
}

# list_stuck — see STUCK MODE above. A head that cannot be read is skipped with a
# note (the next sweep retries it); the rest are still listed. The heads are taken
# in random order, so those past the cap are not the same ones every time.
list_stuck() {
    local sha max
    max="$(int_or "${ACG_STUCK_MAX:-}" 20)"
    fetch_prs || die "the open pull requests could not be listed"
    : > "$WORK/stuck"
    while IFS= read -r sha; do
        [ "$(wc -l < "$WORK/stuck")" -lt "$max" ] || break
        fetch_list checks "repos/$REPO/commits/$sha/check-runs?filter=latest" '.check_runs' \
            '{name, started_at, completed_at}' || continue
        fetch_list stats "repos/$REPO/commits/$sha/status" '.statuses' "$STATUS_FIELDS" || continue
        jq -e --arg self "$SELF_NAME" --slurpfile c "$WORK/checks.json" "$JQ_OWN"'
            . as $stats | own_status | finished and (outdated($c[0]; $stats) | not)' \
            "$WORK/stats.json" >/dev/null && continue
        fetch_list runs "repos/$REPO/actions/runs?head_sha=$sha" '.workflow_runs' '{path, status, conclusion}' || continue
        acg_jq -e "$ACG_DEFS"' {workflow_runs: .} | acg_unfinished | length == 0' "$WORK/runs.json" >/dev/null || continue
        echo "$sha" >> "$WORK/stuck"
    done < <(jq -r --arg base "$BASE" '[.[] | select(.base == $base) | .head] | unique | .[]' "$WORK/prs.json" | shuf)
    jq -cRn '[inputs]' "$WORK/stuck"
}
if [ "$MODE" = stuck ]; then list_stuck; exit; fi

READ_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
fetch_prs || fail_closed "the open pull requests could not be listed"
prs="$(jq -r --arg sha "$SHA" --arg base "$BASE" \
    '.[] | select(.head == $sha and .base == $base) | .number' "$WORK/prs.json")" \
    || fail_closed "the open pull requests could not be read"
if [ -z "$prs" ]; then
    echo "::notice title=All checks green — nothing to judge::${SHA:0:12} is not the head of an open PR into $BASE (superseded, merged or closed); nothing published."
    exit 0
fi

# The aggregate's own status before the rest: a reset that is already there comes from a
# change the reads below see, and a later one withholds a green (see below).
fetch_list own "repos/$REPO/commits/$SHA/status" '.statuses' "$STATUS_FIELDS" \
    || fail_closed "the head's commit statuses could not be read"
# Workflow runs before check runs: a run that finishes between the two reads is then seen
# as unfinished, and its own completion event evaluates again.
fetch_runs runs || fail_closed "the head's workflow runs could not be read"
fetch_checks checks || fail_closed "the head's check runs could not be read"
# The statuses to judge last: a job that posts one ends after it.
fetch_list stats "repos/$REPO/commits/$SHA/status" '.statuses' "$STATUS_FIELDS" \
    || fail_closed "the head's commit statuses could not be read"

worst=""
: > "$WORK/summary"
for pr in $prs; do
    judge_pr "$pr" || fail_closed "PR #$pr could not be evaluated"
    verdict="$(jq -r .verdict <<<"$v")"
    {
        echo "PR #$pr"
        echo '```'
        report "$v" | sed 's/```/` ` `/g'
        echo '```'
    } >> "$WORK/summary"
    case "$verdict:$worst" in
        failure:*|pending:|pending:success|success:)
            worst="$verdict"
            title="$(jq -r '(.failing | join("; ")) as $red | ((.pending + .absent) | length) as $n
                | if .verdict == "failure" then "Red: \($red)"
                  elif .verdict == "pending" then "Waiting on \([$n, 1] | max) check(s) or workflow run(s)"
                  else "All \(.total) other checks are green" end' <<<"$v")" ;;
    esac
done
if [ "$worst" = success ]; then
    # See LIVE MODE: the pull request may have changed since the first read.
    mv "$WORK/prs.json" "$WORK/prs.before"
    fetch_prs || fail_closed "the open pull requests could not be read again"
    if ! jq -en --arg sha "$SHA" --slurpfile a "$WORK/prs.before" --slurpfile b "$WORK/prs.json" \
        'def mine: map(select(.head == $sha) | .labels |= sort) | sort_by(.number); ($a[0] | mine) == ($b[0] | mine)' >/dev/null; then
        worst=pending
        title="A label, the description or the head changed during the evaluation"
        echo "$title. If the PR is still open, the run that change started evaluates again." >> "$WORK/summary"
    fi
fi
if [ "$worst" = success ]; then
    # After the PRs, not before: a change this read is too late for must also be too late for that one.
    fetch_list last "repos/$REPO/commits/$SHA/status" '.statuses' "$STATUS_FIELDS" \
        || fail_closed "the head's commit statuses could not be read again"
    if ! jq -en --arg self "$SELF_NAME" --slurpfile a "$WORK/own.json" --slurpfile b "$WORK/last.json" \
        "$JQ_OWN"' ($a[0] | own_status | .id?) == ($b[0] | own_status | .id?)' >/dev/null; then
        worst=pending
        title="The pull request changed or got a review during the evaluation"
        echo "$title: the CR finding gate put this check back to pending. The end of that run evaluates again." >> "$WORK/summary"
    elif ! jq -en --arg self "$SELF_NAME" --slurpfile a "$WORK/stats.json" --slurpfile b "$WORK/last.json" \
        'def others: map(select(.context != $self and (.context | ascii_downcase | contains("advisory") | not)) | {context, state}) | sort;
         ($a[0] | others) == ($b[0] | others)' >/dev/null; then
        worst=pending
        title="Another commit status changed during the evaluation"
        echo "$title. The event of that change, or the end of the run that posted it, evaluates again." >> "$WORK/summary"
    elif checks_moved; then
        worst=pending
        title="A check or workflow run changed during the evaluation"
        echo "$title. The end of that run evaluates again." >> "$WORK/summary"
    fi
fi
cat "$WORK/summary"
[ -z "${GITHUB_STEP_SUMMARY:-}" ] || cat "$WORK/summary" >> "$GITHUB_STEP_SUMMARY"
rm -f "$WORK/written.json"
publish "$worst" "$title" || fail_closed "the $worst verdict could not be published"
if [ "$worst" = success ] && [ -e "$WORK/written.json" ]; then
    # A reset between the last read and that write is older than the green, which hides it;
    # another status or check may have changed in that moment too. An overlapping evaluation
    # that saw such a change leaves no trace if the verdict before the green already said so.
    moved=false
    if checks_moved; then moved=true; fi
    rest_get "repos/$REPO/commits/$SHA/statuses?per_page=100&page=1" "$WORK/after.json" \
        || fail_closed "the head's commit statuses could not be read after the green"
    if "$moved" || ! jq -en --arg self "$SELF_NAME" --slurpfile a "$WORK/last.json" --slurpfile w "$WORK/written.json" --slurpfile n "$WORK/after.json" \
        "$JQ_OWN"' (($a[0] | own_status | .id?) // 0) as $seen
        | ($a[0] | map({key: .context, value: .state}) | from_entries) as $was
        | all($n[0][]; .context != $self or .id <= $seen or .id == $w[0].id)
          and all($n[0] | group_by(.context)[] | max_by(.id);
                  .context == $self or (.context | ascii_downcase | contains("advisory")) or .state == $was[.context])' >/dev/null; then
        worst=pending
        title="The pull request, a check or another status changed while the green was written"
        write_status "$worst" "$title" || fail_closed "the green could not be taken back"
    fi
fi
echo "all-checks-green: published '$worst' on ${SHA:0:12} — $title"
