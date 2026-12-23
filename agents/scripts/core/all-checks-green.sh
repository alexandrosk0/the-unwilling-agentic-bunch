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
# ONE check GitHub itself can require: it polls the PR head's check runs + commit
# statuses until every OTHER check is terminal, fails fast on the first blocking
# red, and passes only when everything is terminal and green.
#
# RULES — the CI half of merge-gates.d/10-gate-filter.sh, ported to the REST
# checks API (the GraphQL GATE_FILTER also scores CodeRabbit / Bugbot / comments /
# review state, which are not checks, so it cannot be reused verbatim):
#   * latest run per name — newest check suite (suite id, monotonic in creation
#     order: the REST stand-in for the filter's checkSuite.createdAt), then the
#     newest run in it (run id, also creation order — unlike started_at it is set
#     on a still-queued re-run); a re-run supersedes, a cancelled concurrency
#     twin in an older suite does not count. A cancelled twin in a NEWER suite
#     does count, and stays red: GitHub's required-check evaluation reads the
#     newest run too (`405 ... is cancelled`). Its red line names the run to
#     re-run (merge-gates.md § The 405 ... is cancelled recovery), since a re-run
#     of this aggregate alone cannot clear it. Runs are fetched with filter=all so
#     a queued / in-progress re-run attempt is never hidden behind the completed
#     attempt it replaces;
#   * red = a completed run concluding failure / timed_out / cancelled /
#     action_required / startup_failure, or a status in failure / error;
#     pending = a run not yet completed, or a status in pending / expected;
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
#     their post-label re-run directly, and the settle re-poll below sees a re-run
#     that lands after the label;
#   * usage-capped Bugbot: a "Cursor Bugbot" check run left `queued` after
#     cursor[bot] commented that it hit its usage limit will never finish (#2410),
#     so it is reported as CAPPED and does not hold the verdict: the poller's
#     no-wedge rule. The comment must be about this run (posted at or after its
#     start, less a minute), the run must be older than ACG_SETTLE_SECONDS, and it
#     must not be a required context. A comment list that cannot be read leaves it
#     pending.
#
# LIVE MODE (default — the workflow): env ACG_REPO (owner/name), ACG_PR, ACG_SHA
# (the PR head the run is attached to); GH_TOKEN for `gh api`. Polls every
# ACG_POLL_SECONDS (default 90, floor 30). REST BUDGET — each poll reads 2-3
# lists from the 1,000/h per-repo GITHUB_TOKEN budget every workflow shares, so:
#   * every GET is conditional (If-None-Match with the ETag of the last 200 for
#     that page); an unchanged list answers 304, which GitHub does not count
#     against the rate limit, and the cached body is reused;
#   * X-RateLimit-Remaining is read off every response: below ACG_RL_LOW
#     (default 200) the poll interval widens x4; below ACG_RL_STOP (default 50),
#     or on a rate-limited 403/429, polling pauses until X-RateLimit-Reset (the
#     check stays pending meanwhile; the wait budget still bounds it).
# Failure modes:
#   * first blocking red -> exit 1 at once (fail fast), except when every red is a
#     cancelled check run: a concurrency-cancelled run's newer twin can register
#     seconds later, so that exact set gets one ACG_SETTLE_SECONDS re-poll, and
#     is red only if it is still the newest afterwards. It is not judged at all
#     while a check of a NEWER suite is pending: the twin of a job behind `needs:`
#     registers only once that job's predecessor got a runner, hours later on a
#     backed-up queue. A cancelled job with nothing newer pending (its own
#     timeout-minutes reads as cancelled too) goes red after the one re-poll;
#   * all terminal + green -> re-poll after ACG_SETTLE_SECONDS (default 60) and
#     pass only if the check set is unchanged (late checks: a dependent job, the
#     code-scanning result check, a label-triggered re-run);
#   * PR head moved -> exit 1 (this run's verdict is void; the new head gets
#     its own run);
#   * PR merged -> exit 0 with a "verdict moot" notice: a red here would leave
#     a FAILURE check on nearly every merged head (a merge through
#     safe-merge.sh does not wait for this check), which reads as a gate escape
#     to anything auditing merged heads. Not when another OPEN PR has the same
#     head SHA (or that cannot be confirmed): check runs belong to the commit,
#     not the PR, so a green published here would read as THAT PR's aggregate
#     too -> exit 1;
#   * PR closed without merging -> exit 1, for the same reason: a later label
#     or body edit on the closed PR must not turn a shared head green;
#   * still pending at ACG_MAX_WAIT_SECONDS (default 10200 = 170 min) -> exit 1
#     (a timeout is red, fail-closed; re-running the job or any label change
#     clears it). The budget must outlast the slowest LEGITIMATE path, not the
#     typical one: CodeQL analyze alone may run its 90-min timeout-minutes, and
#     Windows + MSVC (45) feeds Bucket-E (45) serially, each after queueing for
#     a runner — 170 min covers either with queue slack. The workflow's
#     timeout-minutes sits above budget + the longest post-deadline sleep, so
#     the script, not the runner, reports the pending set (bats pins it);
#   * ACG_MAX_API_FAILURES (default 10) consecutive API failures -> exit 2;
#     failures still running when the budget is spent end as a timeout (exit 1,
#     with the last judged pending set). No sleep — poll, backoff, rate-limit
#     pause — runs past the budget; only the settle re-poll gets its grace.
# The PR (head, state, labels, body) is re-read every ACG_PR_REFRESH_POLLS
# (default 5) polls and always before a terminal verdict.
#
# FIXTURE MODE: --fixture <json> evaluates one snapshot and exits — bats replays
# the #2286 check list through it. The JSON carries `check_runs` / `statuses`
# (REST shapes), optional `labels`, `body`, `required_contexts`, `self`, and
# `planlock_annotations` (the red Plan-lock gate run's failure messages; absent
# or null reads as unreadable).
#
# Env (both modes): ACG_SELF (this check's name), ACG_REQUIRED_CONTEXTS
# (NEWLINE-separated — check names can contain commas; overrides the fixture's /
# project.config.json's set — set but empty disables the required-absent rule).
# Test seams: ACG_SLEEP_BIN (default `sleep`), ACG_PER_PAGE (default 100).
#
# Exit: 0 success / verdict moot (PR merged, head not shared) · 1 failure (red,
#       timeout, superseded, closed unmerged) · 2 usage / API error · 3 pending
#       (fixture mode only).
# Tests: tests/bats/all_checks_green.bats.
# ----------------------------------------------------------------------------
set -uo pipefail

SELF_NAME="${ACG_SELF:-All checks green (block-on-any-red)}"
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

# Shared jq defs (input: the poll document {check_runs, statuses, labels, body,
# planlock_annotations}):
#   acg_labels — the label names;
#   acg_runs($self) — the latest run per check name (see RULES), as
#     {kind, name, id, cancelled, state, detail};
#   acg_planlock_waiver_id($self) — the id of the red "Plan-lock gate" run that
#     plan-lock-out-of-band + a plan-lock-disposition would waive (empty when no
#     waiver is in play). The per-slug rule reads that run's annotations;
#   acg_bugbot_queued($self) — the "Cursor Bugbot" run when it is still queued
#     (empty otherwise), with its start time.
# shellcheck disable=SC2016  # single-quoted jq program — $-refs are jq variables
ACG_DEFS="$_MG_JQ_DISPOSITION_DEF"'
def acg_labels: [.labels[]? | if type == "object" then (.name // "") else . end];
def acg_runs($self):
  [.check_runs[]? | select((.name // "") != $self)]
  | group_by(.name // "")
  | map(sort_by([(.check_suite.id // 0), (.id // 0)]) as $g
        | $g[-1] + {staleTwin: ((($g[-1].conclusion // "") == "cancelled")
                                and ($g[0:-1] | any((.check_suite.id // 0) != ($g[-1].check_suite.id // 0)
                                                    and (.conclusion // "") != "cancelled")))})
  | map({kind: "check", name: (.name // ""), id: (.id // 0), cancelled: ((.conclusion // "") == "cancelled"), suite: (.check_suite.id // 0), started: (.started_at // ""),
         state: (if (.status // "") != "completed" then "pending"
                 elif ((.conclusion // "") | IN("failure", "timed_out", "cancelled", "action_required", "startup_failure")) then "fail"
                 else "pass" end),
         detail: (if (.status // "") != "completed" then (.status // "queued")
                  elif .staleTwin then "cancelled in a newer workflow run, which GitHub evaluates; re-run that run: \(.details_url // "its details page"), see merge-gates.md § The 405 ... is cancelled recovery"
                  else (.conclusion // "none") end)});
def acg_bugbot_queued($self):
  acg_runs($self) | map(select(.name == "Cursor Bugbot" and .state == "pending" and .detail == "queued")) | .[0] // empty;
def acg_planlock_waiver_id($self):
  acg_labels as $labels
  | if ($labels | any(. == "plan-lock-out-of-band"))
       and disposition($labels; .body; "plan-lock-disposition")
    then (acg_runs($self) | map(select(.name == "Plan-lock gate" and .state == "fail")) | .[0].id // empty)
    else empty end;
'

# The verdict program. Input: the poll document; $self: this check's name; $req:
# required-context names; $plnamed: whether the plan-lock per-slug rule passed
# (planlock_slugs_named). Output: {verdict, failing, pending, absent,
# downgraded, exempt, total, fingerprint}.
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
| acg_runs($self) as $runs
| ([.statuses[]? | select((.context // "") != $self)]
   | group_by(.context // "")
   | map(sort_by([(.updated_at // .created_at // ""), (.id // 0)]) | .[-1])
   | map({kind: "status", name: (.context // ""), id: (.id // 0),
          state: (if ((.state // "") | IN("failure", "error")) then "fail"
                  elif ((.state // "") | IN("pending", "expected")) then "pending"
                  else "pass" end),
          detail: (.state // "none")})) as $stats
| ($runs + $stats) as $all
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
                  or ($planlock and $planlockdisp and $plnamed and .kind == "check" and .name == "Plan-lock gate")
                  or crwaived;
  def capped: $bbcapped != "" and .kind == "check" and .name == "Cursor Bugbot" and .detail == "queued"
              and ((.id | tostring) == $bbcapped) and ((.name as $n | $reqNames | any(. == $n)) | not);
  def show: "\(.name) (\(.detail))";
  ([$all[] | select(.state == "fail" and (exempt | not) and (downgraded | not))]) as $failing
| ([$all[] | select(.state == "pending" and (exempt | not) and (crwaived | not) and (capped | not))]) as $pending
| {verdict: (if ($failing | length) > 0 then "failure"
             elif (($pending | length) + ($absent | length)) > 0 then "pending"
             else "success" end),
   failing: [$failing[] | show],
   pending: [$pending[] | show],
   absent: $absent,
   downgraded: [$all[] | select(.state == "fail" and (exempt | not) and downgraded) | show],
   capped: [$all[] | select(.state == "pending" and (exempt | not) and capped) | show],
   exempt: [$all[] | select(.state != "pass" and exempt) | show],
   cancel_grace_fp: (if ($failing | length) > 0 and ($failing | all(.cancelled == true))
                     then ([$failing[] | "\(.name)|\(.id)"] | sort | join("\n")) else "" end),
   cancel_wait: (($failing | length) > 0
                 and ($failing | all(.cancelled == true
                                     and (.suite as $s | $pending | any((.suite // 0) > $s))))),
   total: ($all | length),
   fingerprint: ([$all[] | "\(.kind)|\(.name)|\(.id)|\(.detail)"] | sort | join("\n"))}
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
    id="$(jq -r --arg self "$SELF_NAME" "$ACG_DEFS"' acg_planlock_waiver_id($self)' "$doc")" || return 1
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
    reasons="$(jq -r "$ACG_DEFS"' planlock_disposition_subjects(acg_labels; .body)' "$doc")" || return 1
    if _mg_planlock_slug_report "$set" "$reasons"; then echo false; else echo true; fi
}

# evaluate <doc.json> <req-json> — print the verdict object.
evaluate() {
    local plnamed
    plnamed="$(planlock_slugs_named "$1")" || return 1
    jq -c --arg self "$SELF_NAME" --argjson req "$2" --argjson plnamed "$plnamed" "$ACG_FILTER" "$1"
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
case "${1:-}" in
    --fixture)
        [ $# -ge 2 ] || die "--fixture requires a path"
        FIXTURE="$2"
        ;;
    --fixture=*)
        FIXTURE="${1#--fixture=}"
        ;;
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
PR="${ACG_PR:-}"
SHA="${ACG_SHA:-}"
if [ -z "$REPO" ] || [ -z "$PR" ] || [ -z "$SHA" ]; then
    die "live mode needs ACG_REPO, ACG_PR and ACG_SHA"
fi
[[ "$PR" =~ ^[0-9]+$ ]] || die "ACG_PR must be a PR number (got '$PR')"
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || die "ACG_SHA must be a 40-hex commit (got '$SHA')"

int_or() { if [[ "${1:-}" =~ ^[0-9]+$ ]]; then echo "$1"; else echo "$2"; fi; }
POLL="$(int_or "${ACG_POLL_SECONDS:-}" 90)"
[ "$POLL" -ge 30 ] || POLL=30
SETTLE="$(int_or "${ACG_SETTLE_SECONDS:-}" 60)"
MAX_WAIT="$(int_or "${ACG_MAX_WAIT_SECONDS:-}" 10200)"
MAX_API_FAIL="$(int_or "${ACG_MAX_API_FAILURES:-}" 10)"
PR_REFRESH="$(int_or "${ACG_PR_REFRESH_POLLS:-}" 5)"
[ "$PR_REFRESH" -ge 1 ] || PR_REFRESH=1
RL_LOW="$(int_or "${ACG_RL_LOW:-}" 200)"
RL_STOP="$(int_or "${ACG_RL_STOP:-}" 50)"
PER_PAGE="$(int_or "${ACG_PER_PAGE:-}" 100)"
[ "$PER_PAGE" -ge 1 ] && [ "$PER_PAGE" -le 100 ] || PER_PAGE=100
SLEEP_BIN="${ACG_SLEEP_BIN:-sleep}"

REQ="$(required_contexts_json "")" || die "cannot read required contexts"
WORK="$(mktemp -d)" || die "mktemp failed"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/cache" || die "mktemp failed"
echo '{"head":"","state":"open","labels":[],"body":""}' > "$WORK/pr.json"
echo '{"id":null,"messages":null}' > "$WORK/planlock_ann.json"
RL_REMAINING=""   # X-RateLimit-Remaining of the last response ("" = not seen)
RL_RESET=""       # X-RateLimit-Reset (epoch seconds) of the last response

# header <name> — a response header's value from $WORK/hdr (case-insensitive).
header() {
    awk -v k="$1" 'BEGIN { k = tolower(k) }
        { i = index($0, ":"); if (i > 0 && tolower(substr($0, 1, i - 1)) == k) {
              v = substr($0, i + 1); sub(/^[ \t]+/, "", v); print v; exit } }' "$WORK/hdr"
}

# rest_get <key> <endpoint> — GET one REST page into $WORK/cache/<key>.body.
# Conditional: sends If-None-Match with the ETag of the last 200 for <key>; a
# 304 (exit non-zero from gh, headers still printed) reuses the cached body and
# costs no rate limit. Records X-RateLimit-Remaining / -Reset.
# Returns 0 ok · 1 error · 3 rate-limited (403/429 with no calls remaining).
rest_get() {
    local key="$1" endpoint="$2" code remaining reset etag=""
    local -a cond=()
    if [ -s "$WORK/cache/$key.etag" ] && [ -f "$WORK/cache/$key.body" ]; then
        etag="$(cat "$WORK/cache/$key.etag")"
        cond=(-H "If-None-Match: $etag")
    fi
    # Exit status deliberately ignored: gh exits non-zero on the 304 this
    # relies on — the status line below is the verdict.
    gh api -i ${cond[@]+"${cond[@]}"} "$endpoint" > "$WORK/raw" 2>"$WORK/raw.err" || :
    awk -v H="$WORK/hdr" -v B="$WORK/body" '
        BEGIN { inhdr = 1; printf "" > H; printf "" > B }
        inhdr { sub(/\r$/, ""); if ($0 == "") { inhdr = 0; next } print > H; next }
        { print > B }' "$WORK/raw"
    code="$(awk 'NR == 1 { print $2; exit }' "$WORK/hdr")"
    remaining="$(header X-RateLimit-Remaining)"
    reset="$(header X-RateLimit-Reset)"
    [[ "$remaining" =~ ^[0-9]+$ ]] && RL_REMAINING="$remaining"
    [[ "$reset" =~ ^[0-9]+$ ]] && RL_RESET="$reset"
    case "$code" in
        2??)
            jq -e . "$WORK/body" >/dev/null 2>&1 || return 1
            mv "$WORK/body" "$WORK/cache/$key.body"
            header ETag > "$WORK/cache/$key.etag"
            return 0 ;;
        304)
            [ -n "$etag" ] || return 1
            return 0 ;;
        403|429)
            if [ "$remaining" = "0" ]; then return 3; fi
            return 1 ;;
        *) return 1 ;;
    esac
}

# fetch_list <kind> <endpoint> <array-field> <projection> — every page of a
# list endpoint, each item through <projection>, into $WORK/<kind>.json. A page
# shorter than PER_PAGE is the last one.
fetch_list() {
    local kind="$1" endpoint="$2" field="$3" proj="$4" page=1 n rc sep='?'
    case "$endpoint" in *\?*) sep='&' ;; esac
    : > "$WORK/$kind.items"
    while :; do
        rc=0
        rest_get "$kind.$page" "$endpoint${sep}per_page=$PER_PAGE&page=$page" || rc=$?
        [ "$rc" -eq 0 ] || return "$rc"
        jq -c --arg f "$field" ".[\$f][]? | $proj" "$WORK/cache/$kind.$page.body" >> "$WORK/$kind.items" || return 1
        n="$(jq --arg f "$field" '.[$f] | length' "$WORK/cache/$kind.$page.body")" || return 1
        [ "$n" -ge "$PER_PAGE" ] || break
        page=$(( page + 1 ))
        [ "$page" -le 50 ] || break   # 5,000 entries: far past any real head
    done
    jq -s '.' "$WORK/$kind.items" > "$WORK/$kind.json"
}

# fetch_checks — the head's check runs + commit statuses (every page) into $WORK.
fetch_checks() {
    fetch_list runs "repos/$REPO/commits/$SHA/check-runs?filter=all" check_runs \
        '{id, name, status, conclusion, started_at, completed_at, details_url, check_suite: {id: .check_suite.id}}' || return
    fetch_list stats "repos/$REPO/commits/$SHA/status" statuses \
        '{id, context, state, created_at, updated_at}' || return
}

# fetch_pr — head SHA, state (open | closed | merged), live labels + body (the
# disposition markers).
fetch_pr() {
    local rc=0
    rest_get pr "repos/$REPO/pulls/$PR" || rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    jq '{head: .head.sha, state: (if .merged == true then "merged" else .state end), labels: [.labels[]?.name], body: (.body // "")}' \
        "$WORK/cache/pr.body" > "$WORK/pr.json.new" || return 1
    mv "$WORK/pr.json.new" "$WORK/pr.json"
}

# nap <seconds> [deadline] — sleep, but never past <deadline> (default: the wait
# budget's DEADLINE; at least 1 s, so a loop past it still yields). Every sleep
# goes through here, so the script — not the runner's timeout-minutes — is what
# reports a spent budget, with the pending set.
nap() {
    local want="$1" left
    left=$(( ${2:-$DEADLINE} - $(date +%s) ))
    [ "$left" -ge 1 ] || left=1
    [ "$want" -le "$left" ] || want="$left"
    "$SLEEP_BIN" "$want"
}

# timeout_red <why> — the wait budget is spent: report the last judged set (what
# a re-run would wait on) and end red. A timeout is red (fail-closed).
timeout_red() {
    if [ -n "${v:-}" ]; then
        report "$v"
    else
        echo "all-checks-green: no poll was judged before the budget ran out."
    fi
    echo "::error title=All checks green — timed out::$1 and the ${MAX_WAIT}s wait budget is spent — a timeout is red (fail-closed). Re-run the job."
    exit 1
}

# poll_wait — sleep before the next poll, sized by the REST budget left: the
# base interval; x4 below RL_LOW; below RL_STOP, until the rate-limit reset.
# Never past the wait budget — the deadline check then reports the timeout.
poll_wait() {
    local wait="$POLL"
    if [ -n "$RL_REMAINING" ] && [ "$RL_REMAINING" -lt "$RL_STOP" ]; then
        wait=$(( ${RL_RESET:-0} - $(date +%s) + 5 ))
        [ "$wait" -ge "$POLL" ] || wait="$POLL"
        echo "::warning title=All checks green — REST budget low::GITHUB_TOKEN has $RL_REMAINING REST calls left; pausing polls up to ${wait}s until the rate-limit reset (this check stays pending meanwhile)."
    elif [ -n "$RL_REMAINING" ] && [ "$RL_REMAINING" -lt "$RL_LOW" ]; then
        wait=$(( POLL * 4 ))
        echo "all-checks-green: REST budget low ($RL_REMAINING calls left) — poll interval widened to ${wait}s."
    fi
    nap "$wait"
}

# other_open_prs_on_sha — print the numbers of the OPEN PRs other than $PR whose
# head is $SHA (the commit's associated pulls). rc 1 when the lookup fails.
other_open_prs_on_sha() {
    local rc=0
    rest_get assoc "repos/$REPO/commits/$SHA/pulls?per_page=100" || rc=$?
    [ "$rc" -eq 0 ] || return 1
    jq -r --arg sha "$SHA" --argjson pr "$PR" \
        '.[] | select(.state == "open" and .number != $pr and .head.sha == $sha) | .number' \
        "$WORK/cache/assoc.body"
}

# pr_superseded — end the run when the PR moved on. A merged PR exits 0: there
# is no merge left to gate, and a red here would sit on the merged head as a
# false gate escape. Check runs belong to the COMMIT, though, so that green is
# also what any other PR with the same head reads: a merged PR whose head an
# open PR shares (or where that cannot be confirmed) exits 1, and so does a PR
# closed without merging, which has no merged head to protect. A moved head
# exits 1 (void; the new head gets its own run).
pr_superseded() {
    local head state others
    head="$(jq -r '.head' "$WORK/pr.json")"
    state="$(jq -r '.state' "$WORK/pr.json")"
    if [ "$state" = "merged" ]; then
        if ! others="$(other_open_prs_on_sha)"; then
            echo "::error title=All checks green — head may be shared::PR #$PR is merged, but the open PRs on ${SHA:0:12} could not be listed; no green is published on a head another PR may share. Re-run the job."
            exit 1
        fi
        if [ -n "$others" ]; then
            echo "::error title=All checks green — head shared::PR #$PR is merged, but open PR(s) #${others//$'\n'/ #} share head ${SHA:0:12}; this check is theirs too, so no moot green is published."
            exit 1
        fi
        echo "::notice title=All checks green — verdict moot::verdict moot: PR #$PR is merged; there is no merge left to gate."
        echo "all-checks-green: verdict moot: PR is merged."
        exit 0
    fi
    if [ "$state" != "open" ]; then
        echo "::error title=All checks green — PR closed::PR #$PR is $state without a merge; no green is published on head ${SHA:0:12}, which another PR may share. Reopening the PR re-runs this check."
        exit 1
    fi
    if [ "$head" != "$SHA" ]; then
        echo "::error title=All checks green — superseded::PR #$PR head moved ${SHA:0:12} -> ${head:0:12}; this run's verdict is void (the new head gets its own run)."
        exit 1
    fi
}

# planlock_waiver_id <doc.json> — the red Plan-lock gate run a plan-lock waiver
# would cover (empty: no waiver in play).
planlock_waiver_id() {
    jq -r --arg self "$SELF_NAME" "$ACG_DEFS"' acg_planlock_waiver_id($self)' "$1"
}

# assemble_doc — the poll's document into $WORK/doc.json. planlock_annotations
# carries the fetched annotations only when they belong to the run the waiver
# covers now; otherwise null (unreadable), which the per-slug rule refuses.
assemble_doc() {
    local id
    jq -n --slurpfile r "$WORK/runs.json" --slurpfile s "$WORK/stats.json" --slurpfile p "$WORK/pr.json" --arg bb "$bugbot_capped" \
        '{check_runs: $r[0], statuses: $s[0], labels: $p[0].labels, body: $p[0].body, planlock_annotations: null,
          bugbot_capped_run: $bb}' \
        > "$WORK/doc.json" || return 1
    id="$(planlock_waiver_id "$WORK/doc.json")" || return 1
    [ -n "$id" ] || return 0
    jq --slurpfile a "$WORK/planlock_ann.json" --arg id "$id" \
        '.planlock_annotations = (if (($a[0].id // "") | tostring) == $id then $a[0].messages else null end)' \
        "$WORK/doc.json" > "$WORK/doc.json.new" && mv "$WORK/doc.json.new" "$WORK/doc.json"
}

# fetch_planlock_annotations — when a plan-lock waiver is in play on the state
# just fetched, read the red Plan-lock gate run's annotations into
# $WORK/planlock_ann.json as {id, messages}: the failure-level messages, or
# null when the page came back full (more may exist, so the list may be cut
# off). The GET is conditional, so re-reading unchanged annotations every poll
# costs no rate limit. rc as rest_get (0 ok · 1 error · 3 rate-limited); a
# failed read is an API failure like any other (retried), never a verdict.
fetch_planlock_annotations() {
    local id rc=0
    assemble_doc || return 1
    id="$(planlock_waiver_id "$WORK/doc.json")" || return 1
    [ -n "$id" ] || return 0
    rest_get "ann.$id" "repos/$REPO/check-runs/$id/annotations?per_page=100" || rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    jq -c --argjson id "$id" '{id: $id, messages: (if (length >= 100) then null
        else [.[]? | select((.annotation_level // "failure") == "failure") | (.message // "")] end)}' \
        "$WORK/cache/ann.$id.body" > "$WORK/planlock_ann.json" || return 1
}

# fetch_bugbot_cap — set $bugbot_capped to the id of a queued Cursor Bugbot run
# that cursor[bot] said it cannot serve (its usage-limit comment), "" otherwise.
# Reads the comments only while that run is queued and past the settle window; an
# id once established is kept while the same run stays queued. rc 0 ok · 1 cannot
# read the fetched runs · 3 rate-limited.
fetch_bugbot_cap() {
    local run id since rc=0
    run="$(jq -n --slurpfile r "$WORK/runs.json" '{check_runs: $r[0]}' \
        | jq -r --arg self "$SELF_NAME" --argjson settle "$SETTLE" "$ACG_DEFS"'
            acg_bugbot_queued($self) | (.started | fromdateiso8601? // null) as $t
            | select($t != null and (now - $t) >= $settle)
            | "\(.id) \($t - 60 | todateiso8601)"')" || return 1
    id="${run%% *}"
    if [ -z "$id" ]; then bugbot_capped=""; return 0; fi
    [ "$id" != "$bugbot_capped" ] || return 0
    bugbot_capped=""
    since="${run#* }"
    rest_get bugbot "repos/$REPO/issues/$PR/comments?since=$since&per_page=100" || rc=$?
    # Only a rate limit is passed on. Any other failure leaves the run pending: a
    # shortcut that cannot be read must not cost the verdict an API failure.
    [ "$rc" -ne 3 ] || return 3
    [ "$rc" -eq 0 ] || return 0
    if jq -e --arg since "$since" 'any(.[]?; .user.login == "cursor[bot]" and .created_at >= $since
            and ((.body // "") | test("usage limit"; "i")))' "$WORK/cache/bugbot.body" >/dev/null; then
        bugbot_capped="$id"
    fi
}

# judge — assemble the poll's document and set $v (verdict object) + $verdict.
judge() {
    assemble_doc || die "cannot assemble poll $poll"
    v="$(evaluate "$WORK/doc.json" "$REQ")" || die "cannot evaluate poll $poll"
    verdict="$(jq -r .verdict <<<"$v")"
}

START="$(date +%s)"
DEADLINE=$(( START + MAX_WAIT ))
poll=0
api_fail=0
settle_fp=""
cancel_grace_fp=""
bugbot_capped=""   # id of a queued Cursor Bugbot run its usage cap will never let finish
echo "all-checks-green: PR #$PR head ${SHA:0:12} — every other check must end green (poll ${POLL}s, settle ${SETTLE}s, budget ${MAX_WAIT}s)."
while :; do
    poll=$(( poll + 1 ))
    pr_fresh=0
    if [ $(( (poll - 1) % PR_REFRESH )) -eq 0 ]; then pr_fresh=1; fi
    fetch_rc=0
    fetch_checks || fetch_rc=$?
    if [ "$fetch_rc" -eq 0 ] && [ "$pr_fresh" -eq 1 ]; then fetch_pr || fetch_rc=$?; fi
    if [ "$fetch_rc" -eq 0 ]; then fetch_bugbot_cap || fetch_rc=$?; fi
    if [ "$fetch_rc" -eq 0 ]; then fetch_planlock_annotations || fetch_rc=$?; fi
    if [ "$fetch_rc" -eq 3 ]; then
        # Rate-limited: not an API failure — wait for the reset, within budget.
        RL_REMAINING=0
        if [ "$(date +%s)" -ge "$DEADLINE" ]; then
            timeout_red "GITHUB_TOKEN REST budget exhausted"
        fi
        echo "all-checks-green: poll $poll — rate-limited by GitHub."
        poll_wait
        continue
    fi
    if [ "$fetch_rc" -ne 0 ]; then
        api_fail=$(( api_fail + 1 ))
        if [ "$api_fail" -ge "$MAX_API_FAIL" ]; then
            echo "::error title=All checks green — GitHub API unavailable::$api_fail consecutive API failures; failing closed. Re-run the job."
            exit 2
        fi
        if [ "$(date +%s)" -ge "$DEADLINE" ]; then
            timeout_red "the GitHub API failed $api_fail time(s) in a row"
        fi
        echo "all-checks-green: poll $poll — GitHub API error ($api_fail/$MAX_API_FAIL): $(head -n 1 "$WORK/raw.err" 2>/dev/null || :) — backing off."
        nap $(( POLL * 2 > 300 ? 300 : POLL * 2 ))
        continue
    fi
    api_fail=0
    if [ "$pr_fresh" -eq 1 ]; then pr_superseded; fi
    judge
    # A terminal verdict is always judged on a fresh PR read (head, labels, body).
    if [ "$verdict" != "pending" ] && [ "$pr_fresh" -eq 0 ]; then
        if ! fetch_pr || ! fetch_planlock_annotations; then
            if [ "$(date +%s)" -ge "$DEADLINE" ]; then
                timeout_red "the PR could not be re-read for a terminal verdict"
            fi
            echo "all-checks-green: poll $poll — PR (or Plan-lock annotation) read failed, re-polling."
            nap "$POLL"
            continue
        fi
        pr_superseded
        judge
    fi
    elapsed=$(( $(date +%s) - START ))
    case "$verdict" in
        failure)
            # A run its workflow's concurrency group cancelled always has a newer run behind
            # it, whose check runs can appear seconds later. When every red is a cancelled
            # check, give that exact set one settle interval to be superseded; the same set
            # still newest after it is a real red. Not judged while a newer suite has a check
            # pending: the twin may sit behind it (`needs:`), and there is time to find out.
            if [ "$(jq -r .cancel_wait <<<"$v")" = true ]; then
                cancel_grace_fp=""
                echo "all-checks-green: poll $poll (+${elapsed}s) — cancelled, may still be replaced by a newer run: $(jq -r '.failing | join("; ")' <<<"$v")."
            else
                cfp="$(jq -r .cancel_grace_fp <<<"$v")"
                if [ -n "$cfp" ] && [ "$cfp" != "$cancel_grace_fp" ] && [ "$(date +%s)" -lt "$DEADLINE" ]; then
                    cancel_grace_fp="$cfp"
                    echo "all-checks-green: poll $poll (+${elapsed}s) — only cancelled check(s) are red: $(jq -r '.failing | join("; ")' <<<"$v"); re-polling in ${SETTLE}s in case a newer run of the same workflow has not registered yet."
                    nap "$SETTLE"
                    continue
                fi
                report "$v"
                echo "::error title=All checks green — blocking red::$(jq -r '.failing | join("; ")' <<<"$v")"
                exit 1
            fi
            ;;
        success)
            fp="$(jq -r .fingerprint <<<"$v")"
            if [ -n "$settle_fp" ] && [ "$fp" = "$settle_fp" ]; then
                report "$v"
                echo "all-checks-green: PASS — every other check is terminal and green (settled, ${elapsed}s)."
                exit 0
            fi
            settle_fp="$fp"
            echo "all-checks-green: poll $poll (+${elapsed}s) — all green; re-polling in ${SETTLE}s for late checks."
            # A green set that has not settled may still take its settle re-poll
            # past the budget (two settle windows of grace); a set that keeps
            # changing beyond that is a timeout like any other.
            if [ "$(date +%s)" -ge $(( DEADLINE + 2 * SETTLE )) ]; then
                report "$v"
                echo "::error title=All checks green — timed out::budget ${MAX_WAIT}s spent before the green set settled. Re-run the job."
                exit 1
            fi
            nap "$SETTLE" $(( DEADLINE + 2 * SETTLE ))
            continue
            ;;
    esac
    settle_fp=""
    echo "all-checks-green: poll $poll (+${elapsed}s) — waiting on: $(jq -r '(.pending + [.absent[] | "\(.) (not reported)"]) | .[0:6] | join("; ")' <<<"$v")$(jq -r 'if ((.pending | length) + (.absent | length)) > 6 then " …" else "" end' <<<"$v")"
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then
        report "$v"
        echo "::error title=All checks green — timed out::still pending after ${MAX_WAIT}s — a timeout is red (fail-closed). Re-run the job once the pending checks finish.$(jq -r 'if (.failing | length) > 0 then " Red already: " + (.failing | join("; ")) else "" end' <<<"$v")"
        exit 1
    fi
    poll_wait
done
