#!/usr/bin/env bash
# develop-tip-required-green.sh — SessionStart nudge when the `develop` TIP has a
# check that is NOT green. Two failure classes, both surfaced:
#
#   REQUIRED red — under block-on-any-red it silently blocks EVERY open PR (each
#   PR inherits develop's red onto its own head); otherwise discovered only when
#   the next author opens a PR and trips over it, mis-attributed to their change
#   (postmortems.md § 2026-07-10 · PR #1698).
#
#   NON-REQUIRED red — post-merge backstop jobs (installer smokes, LTO publish
#   builds) are the ONLY coverage for what PR checks structurally cannot run; a
#   red there blocks nothing, which is exactly how it hides. #1957's installer
#   smokes sat red on develop across three merges (second occurrence of the
#   class — infra/2026-08-05 entry), so the sweep covers required and
#   non-required alike, matching the merge-gate block-on-any-red philosophy.
#   Checks whose NAME marks them advisory are excluded, same as merge-gates.sh.
#
#   CANCELLED is reported as its own why-wording ("result unknown"), not lumped
#   with terminal failures: a develop run cancelled by a superseding push is
#   precisely how #1957's red never announced itself — unknown is NOT green.
#
# (File name kept from the required-only v1 — the SessionStart hook in
# docs/harness/claude-code/settings.json.tmpl references it by path.)
#
# Modes:
#   --nudge (default)  SILENT unless a check on the develop tip is not green
#                      (required or non-required; cancelled counts as unknown-
#                      not-green); then print a short attributable block.
#                      Never blocks (exit 0).
#                      For each red it adds how long it has stood (consecutive
#                      failed runs back to the last green one), and says so when
#                      no commit can be the cause: the MSVC toolset changed, or no
#                      build input did. Read-only.
#   --sweep            for a scheduled workflow (needs issues: write). Takes each
#                      check's latest EXECUTED result over the last develop commits
#                      (a docs-only tip skips the build lanes and would hide a
#                      standing red), and for a push lane red >= SMATCHET_DEVTIP_ISSUE_RUNS
#                      runs opens or refreshes one Issue labelled `build-break`. It
#                      touches only Issues that carry its marker, and closes them once
#                      the check is green. Closed by hand while red: it opens a new one.
#                      A commit it cannot read is left out and named; an Issue is then closed
#                      only when the newest push run is green too. Exit 1 when it cannot write an
#                      Issue, or when it could not read SMATCHET_DEVTIP_ISSUE_RUNS commits or
#                      more: those could hide a red that is due for an Issue.
#   --selftest         fixture-driven test of the pure not-green detector; exit 0/1.
#
# The walk (infra 2026-10-05-runner-image-change-reds-push-only-lane-…): a red
# that stood for 12 runs printed the same block to every session, and named the
# PR that happened to merge last although a hosted-image change was the cause.
#   SMATCHET_DEVTIP_WALK_RUNS    runs read back per check (default 15)
#   SMATCHET_DEVTIP_WALK_CHECKS  reds walked by --nudge (default 3)
#   SMATCHET_DEVTIP_BUDGET_SECS  no new walk request after this long (nudge 15; sweep 240, from the end of the read);
#                                the SessionStart hook is killed at 30
#   SMATCHET_DEVTIP_COMMITS      develop commits --sweep reads (default 30)
#   SMATCHET_DEVTIP_READ_SECS    time --sweep takes to read them (default 300); one that cannot
#                                be read is left out, and named in the log
#   SMATCHET_DEVTIP_REQUEST_SECS time limit of one request, that is one page (default 10)
#   SMATCHET_DEVTIP_ISSUE_RUNS   consecutive reds before an Issue (default 3)
#   SMATCHET_DEVTIP_DOCS_RE      paths that cannot change a build's result (default docs/, *.md)
#
# Repo: $REPO, else the origin remote, else `gh repo view` (which needs GraphQL).
#
# Data layer is injectable for the selftest (no live gh needed):
#   SMATCHET_DEVTIP_REQUIRED_FIXTURE   — file: one required check-name per line.
#   SMATCHET_DEVTIP_CHECKRUNS_FIXTURE  — file: `<name>\t<status>\t<conclusion>` rows
#                                        (latest run per name; newest last wins).
#   SMATCHET_DEVTIP_SHA / _PRHINT      — override the reported tip sha / PR hint.
#
# gh / network absent → degrades to SILENT exit 0 (never wedges SessionStart).
#
# selftest: asserts-failure

set -uo pipefail

_DT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=agents/scripts/core/lib/resolve-repo.sh
. "$_DT_DIR/lib/resolve-repo.sh"

_DT_ISSUE_PREFIX="Develop is red: "
# The sweep's part of an Issue body sits between these two lines; the first names the check, so
# a retitled or relabelled Issue is still found, and text a person adds outside them is kept.
_DT_MARKER_HEAD="<!-- develop-tip-sweep: "
_DT_MARKER_END="<!-- /develop-tip-sweep -->"
# --nudge reads the tip's check runs until this second; the hook around it is killed at 30.
_DT_NUDGE_READ_SECS=12
_DT_DOCS_RE="${SMATCHET_DEVTIP_DOCS_RE:-^docs/|\\.md$}"

# _dt_int <value> <default> — <value> when it is a positive integer, else <default>.
_dt_int() { case "$1" in '' | 0* | *[!0-9]*) printf '%s\n' "$2" ;; *) printf '%s\n' "$1" ;; esac; }

# _dt_api <gh api args...> — one bounded REST call; output only on success. With _DT_LOG set
# (--sweep) a failure also says on stderr which request it was and why; --nudge stays silent.
_dt_api() {
    local out rc=0 secs arg path="" cmd=(gh api)
    secs="$(_dt_int "${SMATCHET_DEVTIP_REQUEST_SECS:-}" 10)"
    if command -v timeout >/dev/null 2>&1; then cmd=(timeout "$secs" gh api); fi
    if [ -n "${_DT_LOG:-}" ]; then out="$("${cmd[@]}" "$@")" || rc=$?
    else out="$("${cmd[@]}" "$@" 2>/dev/null)" || rc=$?; fi
    if [ "$rc" -ne 0 ]; then
        [ -n "${_DT_LOG:-}" ] || return 1
        for arg in "$@"; do case "$arg" in repos/*) path="$arg"; break ;; esac; done
        if [ "$rc" -eq 124 ]; then echo "develop-tip sweep: no answer within $secs s: $path" >&2
        else echo "develop-tip sweep: request failed (exit $rc): $path" >&2; fi
        return 1
    fi
    printf '%s\n' "$out"
}

# _dt_api_pages <path?per_page=100> <list-filter> <row-filter> <deadline> — the rows of every page.
# One call per page, so the time limit of _dt_api is for a page: a develop commit collects check
# runs from every comment and schedule, and 16 pages took longer than the limit together. Fails when
# a page fails, or when $SECONDS reaches <deadline> before the last page.
_dt_api_pages() {
    local page=1 out count all=""
    while :; do
        if [ "$SECONDS" -ge "$4" ]; then
            [ -z "${_DT_LOG:-}" ] || echo "develop-tip sweep: out of time before page $page: $1" >&2
            return 1
        fi
        out="$(_dt_api "$1&page=$page" --jq "($2 | length), ($2 | .[] | $3)")" || return 1
        count="${out%%$'\n'*}"
        case "$count" in '' | *[!0-9]*)
            [ -z "${_DT_LOG:-}" ] || echo "develop-tip sweep: unexpected answer to page $page: $1" >&2
            return 1 ;;
        esac
        [ "$out" = "$count" ] || all+="${out#*$'\n'}"$'\n'
        [ "$count" -ge 100 ] || break
        page=$((page + 1))
    done
    printf '%s' "$all"
}

# _dt_repo — owner/name without a GraphQL call when the origin remote names it.
_dt_repo() {
    local url slug
    [ -n "${REPO:-}" ] && { printf '%s\n' "$REPO"; return 0; }
    url="$(git remote get-url origin 2>/dev/null || true)"
    slug="$(printf '%s\n' "$url" | sed -nE 's#^(https://([^/@]*@)?github\.com/|git@github\.com:|ssh://git@github\.com/)([^/]+/[^/]+)$#\3#p')"
    slug="${slug%.git}"
    [ -n "$slug" ] && { printf '%s\n' "$slug"; return 0; }
    resolve_repo
}

# _dt_check_runs <repo> <sha> <deadline> — `<name>\t<status>\t<conclusion>\t<details_url>`, newest run of a name last.
# The API does NOT guarantee chronological row order across pages (a re-run can arrive
# newest-first, #1752). Emit the timestamp first, sort all rows on it (ISO-8601 sorts
# lexicographically; LC_ALL=C for byte order), then strip it.
_dt_check_runs() {
    local rows
    rows="$(_dt_api_pages "repos/$1/commits/$2/check-runs?per_page=100" .check_runs \
        '[(.started_at // .completed_at // ""), .name, .status, (.conclusion // ""), (.details_url // "")] | @tsv' "$3")" || return 1
    printf '%s\n' "$rows" | LC_ALL=C sort | cut -f2-
}

# _dt_walk <repo> <check-name> <details-url> <deadline> [<event>] — how long <check-name> has
# been red. Reads the runs of the check's own workflow (develop; <event>, else the event of the
# run in the URL) newest first and counts failures back to the last success. A run in which the job did not execute, was cancelled or
# has not finished says nothing and is skipped. Prints
#   <event>\t<count>\t<firstRedSha>\t<firstRedDate>\t<firstRedJob>\t<greenSha|->\t<greenJob|->
# (`-` = no green run within reach, so <count> is a floor). <count> 0 = the newest run with a
# verdict is green. Returns 1 when there is no verdict to report (no such run, not an Actions
# check), and 2 when a read failed or the time ran out: the row, if any, is then a floor too.
_dt_walk() {
    local repo="$1" name="$2" run_id wf event runs row rid sha date jobs concl job
    local count=0 red_sha="" red_date="" red_job="" max rc=0
    max="$(_dt_int "${SMATCHET_DEVTIP_WALK_RUNS:-}" 15)"
    run_id="$(printf '%s\n' "$3" | sed -nE 's#^https://github\.com/[^/]+/[^/]+/actions/runs/([0-9]+)/.*#\1#p')"
    [ -n "$run_id" ] || return 1
    [ "$SECONDS" -lt "$4" ] || return 2
    row="$(_dt_api "repos/$repo/actions/runs/$run_id" --jq '[.workflow_id, .event] | @tsv')" || return 2
    IFS=$'\t' read -r wf event <<<"$row"
    event="${5:-$event}"
    [ -n "$wf" ] && [ -n "$event" ] || return 1
    runs="$(_dt_api "repos/$repo/actions/workflows/$wf/runs?branch=develop&event=$event&per_page=$max" \
        --jq '.workflow_runs[] | [.id, .head_sha, .created_at] | @tsv')" || return 2
    while IFS=$'\t' read -r rid sha date; do
        [ -n "$rid" ] || continue
        [ "$SECONDS" -lt "$4" ] || { rc=2; break; }
        jobs="$(_dt_api_pages "repos/$repo/actions/runs/$rid/jobs?per_page=100" .jobs \
            '[.name, (.conclusion // "none"), .id] | @tsv' "$4")" || { rc=2; break; }
        # "none", not "": read folds an empty tab-separated field into the next one.
        IFS=$'\t' read -r concl job <<<"$(printf '%s\n' "$jobs" | awk -F'\t' -v n="$name" '$1 == n {print $2 "\t" $3; exit}')"
        case "$concl" in
            '' | none | skipped | cancelled) continue ;;
            success | neutral)
                printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$event" "$count" "${red_sha:--}" "${red_date:--}" "${red_job:--}" "$sha" "$job"
                return 0
                ;;
        esac
        count=$((count + 1)); red_sha="$sha"; red_date="$date"; red_job="$job"
    done <<<"$runs"
    [ "$count" -gt 0 ] || return $((rc > 0 ? rc : 1))
    printf '%s\t%s\t%s\t%s\t%s\t-\t-\n' "$event" "$count" "$red_sha" "$red_date" "$red_job"
    return "$rc"
}

# _dt_toolset <repo> <job-id> — `VCToolsVersion=… cl=…` from the notice the report-msvc-toolset
# action left; nothing when either is unknown. Its third token, image=, moves on every image
# rollout and says nothing by itself.
_dt_toolset() {
    local message
    message="$(_dt_api "repos/$1/check-runs/$2/annotations" \
        --jq '[.[] | select(.title == "msvc-toolset") | .message][0] // empty')" || return 1
    message="$(tr ' ' '\n' <<<"$message" | grep -E '^(VCToolsVersion|cl)=' | paste -sd' ' -)"
    case "$message" in *=unknown*) ;; *) printf '%s\n' "$message" ;; esac
}

# _dt_cause <repo> <walk-row> <deadline> — one line when the last-green → first-red step points
# away from a commit; nothing when a commit can be the cause or the data is not there.
_dt_cause() {
    local red_sha red_job green_sha green_job was now files harmless
    IFS=$'\t' read -r _ _ red_sha _ red_job green_sha green_job <<<"$2"
    [ "$green_sha" != "-" ] && [ "$SECONDS" -lt "$3" ] || return 0
    was="$(_dt_toolset "$1" "$green_job" || true)"
    now="$(_dt_toolset "$1" "$red_job" || true)"
    if [ -n "$was" ] && [ -n "$now" ] && [ "$was" != "$now" ]; then
        printf 'toolset changed between the last green and the first red run: %s -> %s. Suspect the runner image before a commit.\n' "$was" "$now"
        return 0
    fi
    [ "$SECONDS" -lt "$3" ] || return 0
    # Only a lane that reports a toolset is known to be a build. For any other lane (docs, shell
    # lint, bats) every path can be an input, so only an empty diff clears the commits.
    if [ -n "$now" ]; then harmless="$_DT_DOCS_RE"; else harmless='^$'; fi
    # A renamed file counts under both names. The compare API lists at most 300 files, so a list
    # that long proves nothing.
    files="$(_dt_api "repos/$1/compare/$green_sha...$red_sha" --jq '.files[] | .filename, (.previous_filename // empty)')" || return 0
    [ "$(printf '%s\n' "$files" | wc -l)" -lt 300 ] || return 0
    grep -Evq -- "($harmless)|^\$" <<<"$files" ||
        echo "no input of this lane changed between the last green and the first red run. Suspect the runner image or an outside service."
}

# _dt_age <walk-row> — the age sentence.
_dt_age() {
    local count red_sha red_date green_sha floor=""
    IFS=$'\t' read -r _ count red_sha red_date _ green_sha _ <<<"$1"
    [ "$green_sha" != "-" ] || floor="at least "
    if [ "$green_sha" = "-" ]; then green_sha="none in the runs read"; else green_sha="${green_sha:0:12}"; fi
    printf 'red for %s%s run(s), since %s (%s); last green: %s\n' "$floor" "$count" "${red_sha:0:12}" "${red_date%%T*}" "$green_sha"
}

# _dt_issues <repo> <deadline> — `<number>\t<check-name>\t<run-url|->` for each open Issue the sweep wrote.
# Anyone can open an Issue that holds the marker, and this one decides what a session reads first
# and whether a red gets an Issue, so only the workflow's own bot and repo members count.
_dt_issues() {
    _dt_api_pages "repos/$1/issues?state=open&per_page=100" . \
        'select(.pull_request | not)
              | select(.user.login == "github-actions[bot]" or (.author_association | IN("OWNER", "MEMBER", "COLLABORATOR")))
              | .number as $n | (.body // "")
              | capture("(?:^|\\n)'"$_DT_MARKER_HEAD"'(?<name>[^\\r\\n]+) -->") as $m
              | [$n, $m.name, ((capture("Latest failing run: (?<u>https://[^[:space:]]+)") | .u) // "-")] | @tsv' "$2"
}

# _dt_issue_for <issue-rows> <check-name> — the number of the sweep's Issue for the check.
_dt_issue_for() {
    printf '%s\n' "$1" | CHECK="$2" awk -F'\t' '$2 == ENVIRON["CHECK"] {print $1; exit}'
}

# ---------------------------------------------------------------------------
# Pure detector: given the required-check names and the tip's latest per-check
# (status<TAB>conclusion) rows, print each NOT-GREEN check on the tip as
# tab-separated `name<TAB>kind<TAB>why` (kind: required|non-required|unknown).
# Tab, not '|': the widened sweep feeds arbitrary workflow job names through
# this record, and a job name may legally contain '|' — it cannot contain a tab
# (the TSV pipeline upstream would already have split it). Empty output = all
# green.
#
# kind=unknown: the caller could not obtain the required set (no branch
# protection visible to this token, or a transient fetch failure — the two are
# indistinguishable here). The sweep still runs — going silent instead was the
# v2 behavior, and it made the nudge permanently blind on any checkout whose
# token cannot read branch protection, defeating the #1957 widening exactly
# where it matters; "unknown" reports the red without guessing its blast
# radius.
#
# NOT-GREEN = the check's latest run on the tip is COMPLETED with a conclusion
# other than success/neutral/skipped. CANCELLED gets its own why-wording —
# "result unknown", not a terminal verdict — because a run cancelled by a
# superseding push is how a real failure stays unannounced (#1957). A later
# re-run of the same check supersedes an earlier cancelled row (newest last
# wins), so a green re-run silences the earlier cancel.
#
# The sweep iterates the tip's ACTUAL check runs — required and non-required
# alike (block-on-any-red philosophy; non-required post-merge backstops are the
# only coverage for what PR checks cannot run). Checks whose name contains
# "advisory" (any case) are exempt ONLY when they are not required — true
# merge-gate parity (10-gate-filter.sh exempts advisory names from the
# allow-list arm, never from the required arm). A required check red on the
# tip blocks every open PR whatever its name says, so it is always reported;
# with kind=unknown the advisory name wins the exemption (can't prove it
# required, and advisory naming is the sanctioned non-blocking convention).
#
# A required check that is simply ABSENT from the tip is (still) NOT red: many
# required contexts are PR-only (Test-delta, Perf PR-fast, Coverage, CR finding
# gate, …) and legitimately never run on a direct develop push — treating
# absence as red false-fires on every session. An in-progress (non-terminal)
# run is also not red (don't nag mid-CI). Detecting a genuinely self-disabled
# required gate is postmortem-owed.sh's absence-present job, which carries the
# expected-present allow-list this script deliberately does not. No I/O —
# unit-testable.
# ---------------------------------------------------------------------------
devtip_not_green() {
    local required_lines="$1" runs_lines="$2"
    local names name status concl kind why r_name r_status r_concl
    # Distinct check names present on the tip, first-seen order.
    names="$(printf '%s\n' "$runs_lines" | awk -F'\t' 'NF && !seen[$1]++ {print $1}')"
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        status=""; concl=""
        while IFS=$'\t' read -r r_name r_status r_concl _; do
            [ "$r_name" = "$name" ] || continue
            status="$r_status"; concl="$r_concl"   # newest last wins
        done <<EOF
$runs_lines
EOF
        [ "$status" = "completed" ] || continue    # in-progress: don't nag mid-CI
        case "$concl" in success | neutral | skipped) continue ;; esac
        if [ -z "$required_lines" ]; then
            kind="unknown"
        elif grep -Fxq -- "$name" <<<"$required_lines"; then
            kind="required"
        else
            kind="non-required"
        fi
        # Advisory-name exemption AFTER classification: it never silences a
        # known-required red (merge-gate parity — see the header note).
        if [ "$kind" != "required" ]; then
            case "$name" in *[Aa][Dd][Vv][Ii][Ss][Oo][Rr][Yy]*) continue ;; esac
        fi
        if [ "$concl" = "cancelled" ]; then
            why="latest run CANCELLED — result unknown (superseded/killed), not green"
        else
            why="latest run terminal ${concl:-<none>}"
        fi
        printf '%s\t%s\t%s\n' "$name" "$kind" "$why"
    done <<EOF
$names
EOF
}

# ---------------------------------------------------------------------------
run_selftest() {
    local req runs out TAB
    TAB="$(printf '\t')"
    req="$(printf 'Windows + MSVC\nDoc anchors + agent contract\nCR finding gate\n')"
    # Case 1: a required check RED on the tip -> reported, kind=required.
    runs="$(printf 'Windows + MSVC\tcompleted\tsuccess\nDoc anchors + agent contract\tcompleted\tfailure\nCR finding gate\tcompleted\tsuccess\n')"
    out="$(devtip_not_green "$req" "$runs")"
    if ! grep -q "^Doc anchors + agent contract${TAB}required${TAB}latest run terminal failure" <<<"$out"; then
        echo "develop-tip-required-green --selftest: FAIL — RED required check not reported as required" >&2; return 1
    fi
    # Case 2: all green -> MUST be silent.
    runs="$(printf 'Windows + MSVC\tcompleted\tsuccess\nDoc anchors + agent contract\tcompleted\tsuccess\nCR finding gate\tcompleted\tsuccess\n')"
    out="$(devtip_not_green "$req" "$runs")"
    if [ -n "$out" ]; then
        echo "develop-tip-required-green --selftest: FAIL — all-green tip reported a red" >&2; return 1
    fi
    # Case 3: a required check ABSENT from the tip (PR-only check, doesn't run on a
    # develop push) -> MUST be silent (absence is not red — avoids the false-fire).
    runs="$(printf 'Windows + MSVC\tcompleted\tsuccess\n')"
    out="$(devtip_not_green "$req" "$runs")"
    if [ -n "$out" ]; then
        echo "develop-tip-required-green --selftest: FAIL — an absent (PR-only) required check was flagged red" >&2; return 1
    fi
    # Case 4: an in-progress (non-terminal) check -> NOT red (don't nag mid-run).
    runs="$(printf 'Windows + MSVC\tin_progress\t\nDoc anchors + agent contract\tcompleted\tsuccess\nCR finding gate\tcompleted\tsuccess\n')"
    out="$(devtip_not_green "$req" "$runs")"
    if grep -q "^Windows + MSVC${TAB}" <<<"$out"; then
        echo "develop-tip-required-green --selftest: FAIL — in-progress check flagged as red" >&2; return 1
    fi
    # Case 5 (#1957 class): a NON-required backstop RED on the tip -> reported,
    # kind=non-required. The required-only v1 was blind to exactly this.
    runs="$(printf 'Windows + MSVC\tcompleted\tsuccess\nWindows x64 installer smoke\tcompleted\tfailure\n')"
    out="$(devtip_not_green "$req" "$runs")"
    if ! grep -q "^Windows x64 installer smoke${TAB}non-required${TAB}latest run terminal failure" <<<"$out"; then
        echo "develop-tip-required-green --selftest: FAIL — red non-required backstop not reported" >&2; return 1
    fi
    # Case 6 (#1957 hiding shape): a CANCELLED develop run -> reported as
    # unknown-not-green, with the distinct why-wording.
    runs="$(printf 'Windows x64 installer smoke\tcompleted\tcancelled\n')"
    out="$(devtip_not_green "$req" "$runs")"
    if ! grep -q "^Windows x64 installer smoke${TAB}non-required${TAB}latest run CANCELLED — result unknown" <<<"$out"; then
        echo "develop-tip-required-green --selftest: FAIL — cancelled run not reported as unknown-not-green" >&2; return 1
    fi
    # Case 7: an advisory-named check red on the tip -> silent (merge-gate parity).
    runs="$(printf 'Mobile texture-guard smoke (Mesa headless GL, advisory)\tcompleted\tfailure\n')"
    out="$(devtip_not_green "$req" "$runs")"
    if [ -n "$out" ]; then
        echo "develop-tip-required-green --selftest: FAIL — advisory check was flagged" >&2; return 1
    fi
    # Case 8: a cancelled run superseded by a later green re-run of the same
    # check (newest last) -> silent; the re-run resolves the unknown.
    runs="$(printf 'Windows x64 installer smoke\tcompleted\tcancelled\nWindows x64 installer smoke\tcompleted\tsuccess\n')"
    out="$(devtip_not_green "$req" "$runs")"
    if [ -n "$out" ]; then
        echo "develop-tip-required-green --selftest: FAIL — superseded cancel not silenced by the green re-run" >&2; return 1
    fi
    # Case 9: an advisory-NAMED check that IS in the required set, red on the
    # tip -> still reported (merge-gate parity: advisory exempts only the
    # non-required arm; a required red blocks every PR whatever its name).
    runs="$(printf 'Sanitizer smoke (advisory)\tcompleted\tfailure\n')"
    out="$(devtip_not_green "$(printf 'Sanitizer smoke (advisory)\n')" "$runs")"
    if ! grep -q "^Sanitizer smoke (advisory)${TAB}required${TAB}latest run terminal failure" <<<"$out"; then
        echo "develop-tip-required-green --selftest: FAIL — advisory-named REQUIRED red was not reported" >&2; return 1
    fi
    # Case 10: required set unavailable (empty) -> the sweep still runs and a
    # red is reported with kind=unknown, not silently dropped (v2 went silent
    # here, which made the nudge permanently blind on tokens that cannot read
    # branch protection).
    runs="$(printf 'Windows x64 installer smoke\tcompleted\tfailure\n')"
    out="$(devtip_not_green "" "$runs")"
    if ! grep -q "^Windows x64 installer smoke${TAB}unknown${TAB}latest run terminal failure" <<<"$out"; then
        echo "develop-tip-required-green --selftest: FAIL — red not reported as kind=unknown with an empty required set" >&2; return 1
    fi
    echo "develop-tip-required-green --selftest: PASS — reports required AND non-required not-green (cancelled = unknown); advisory exempts only non-required; empty required set degrades to kind=unknown; silent on green / in-progress / absent(PR-only) / superseded cancel."
    return 0
}

# ---------------------------------------------------------------------------
gather_and_nudge() {
    local owner_repo="" tip required_lines runs_lines pr_hint

    if [ -n "${SMATCHET_DEVTIP_REQUIRED_FIXTURE:-}" ]; then
        required_lines="$(cat "$SMATCHET_DEVTIP_REQUIRED_FIXTURE" 2>/dev/null || true)"
        runs_lines="$(cat "${SMATCHET_DEVTIP_CHECKRUNS_FIXTURE:-/dev/null}" 2>/dev/null || true)"
        tip="${SMATCHET_DEVTIP_SHA:-<fixture>}"
        pr_hint="${SMATCHET_DEVTIP_PRHINT:-}"
    else
        command -v gh >/dev/null 2>&1 || return 0   # no gh -> silent (never wedge)
        owner_repo="$(_dt_repo)" || return 0
        [ -n "$owner_repo" ] || return 0
        tip="$(_dt_api "repos/$owner_repo/commits/develop" --jq .sha)" || return 0
        [ -n "$tip" ] || return 0
        required_lines="$(_dt_api "repos/$owner_repo/branches/develop/protection/required_status_checks" \
            --jq '.contexts[]?' || true)"
        # required_lines may legitimately come back EMPTY (no classic branch
        # protection visible to this token, rulesets instead, or a transient
        # failure — indistinguishable from here). The sweep still runs: the
        # detector degrades kind to "unknown" rather than dropping reds, so
        # the nudge is not permanently blind on such checkouts.
        runs_lines="$(_dt_check_runs "$owner_repo" "$tip" "$_DT_NUDGE_READ_SECS" || true)"
        pr_hint="$(_dt_api "repos/$owner_repo/commits/$tip/pulls" --jq '.[0].number // empty' || true)"
    fi

    local reds
    reds="$(devtip_not_green "$required_lines" "$runs_lines")"
    [ -n "$reds" ] || return 0   # all green -> silent

    echo "## === develop tip is NOT GREEN — root-cause the introducing commit/PR ==="
    echo "The develop tip (${tip:0:12}${pr_hint:+, PR #$pr_hint}) has check(s) that are not green."
    echo "A RED *required* check is inherited onto every open PR's head under block-on-any-red —"
    echo "the whole repo is blocked until it's fixed. A red *non-required* backstop blocks"
    echo "nothing, which is exactly how it hides (#1957: red across three merges) — it is the"
    echo "only coverage for what PR checks structurally cannot run, so fix it, don't ignore it:"
    local name kind why url walk cause number issues="" walked=0 max_walks deadline
    max_walks="$(_dt_int "${SMATCHET_DEVTIP_WALK_CHECKS:-}" 3)"
    # Counted from the script's start: the reads above spend the same hook timeout.
    deadline="$(_dt_int "${SMATCHET_DEVTIP_BUDGET_SECS:-}" 15)"
    [ -z "$owner_repo" ] || issues="$(_dt_issues "$owner_repo" "$deadline" || true)"
    while IFS=$'\t' read -r name kind why; do
        echo "  - NOT GREEN [$kind]: $name — $why"
        [ -n "$owner_repo" ] || continue
        number="$(_dt_issue_for "$issues" "$name")"
        [ -z "$number" ] || echo "      tracked in Issue #$number — read it before starting a second investigation"
        [ "$walked" -lt "$max_walks" ] && [ "$SECONDS" -lt "$deadline" ] || continue
        walked=$((walked + 1))
        url="$(printf '%s\n' "$runs_lines" | awk -F'\t' -v n="$name" '$1 == n {u = $4} END {print u}')"
        walk="$(_dt_walk "$owner_repo" "$name" "$url" "$deadline")" || [ -n "$walk" ] || continue
        [ "$(cut -f2 <<<"$walk")" != 0 ] || continue
        echo "      $(_dt_age "$walk")"
        cause="$(_dt_cause "$owner_repo" "$walk" "$deadline")"
        [ -z "$cause" ] || echo "      $cause"
    done <<<"$reds"
    if grep -q "$(printf '\t')unknown$(printf '\t')" <<<"$reds"; then
        echo "(kind=unknown: the branch-protection required set was not readable from here, so"
        echo " whether these block PRs is unverified — treat them as potentially blocking.)"
    fi
    echo "(A required RED is usually a merge-before-terminal race, #1237-family; a CANCELLED"
    echo " develop run was superseded/killed and proves nothing — re-run it to learn the truth.)"
    return 0
}

# _dt_latest_executed <repo> <commits> <deadline> <min> — `<name>\t<conclusion>\t<details_url>`: each check's newest
# run that finished with a verdict, over the last <commits> develop commits. Returns 1 when none
# could be read, else 2 when some were left out, 3 when these were <min> or more.
_dt_latest_executed() {
    local shas sha rows all="" unread=0 read=0
    shas="$(_dt_api "repos/$1/commits?sha=develop&per_page=$2" --jq '.[].sha')" || return 1
    [ -n "$shas" ] || return 1
    while IFS= read -r sha; do
        rows="$(_dt_check_runs "$1" "$sha" "$3")" || {
            echo "::warning::develop-tip sweep: commit $sha left out, its check runs could not be read"
            unread=$((unread + 1)); continue
        } >&2
        read=$((read + 1))
        # Reversed, so the newest run of a name on this commit comes first.
        all+="$(printf '%s\n' "$rows" | awk '{l[NR] = $0} END {for (i = NR; i > 0; i--) print l[i]}')"$'\n'
    done <<<"$shas"
    printf '%s' "$all" | awk -F'\t' '$2 == "completed" && $3 != "" && $3 != "skipped" && $3 != "cancelled" && !seen[$1]++ {print $1 "\t" $3 "\t" $4}'
    [ "$read" -gt 0 ] || return 1
    [ "$unread" -lt "$4" ] || return 3
    [ "$unread" -eq 0 ] || return 2
}

# _dt_issue_body <repo> <check> <walk-row> <details-url> <deadline>
_dt_issue_body() {
    local cause red_sha green_sha
    IFS=$'\t' read -r _ _ red_sha _ _ green_sha _ <<<"$3"
    cause="$(_dt_cause "$1" "$3" "$5")"
    printf '%s\n' "$_DT_MARKER_HEAD$2 -->" "\`$2\` is red on \`develop\`: $(_dt_age "$3")." "" \
        "- Latest failing run: $4" "- First red commit: $red_sha"
    [ "$green_sha" = "-" ] || echo "- Changes since the last green run: https://github.com/$1/compare/$green_sha...$red_sha"
    [ -z "$cause" ] || echo "- $cause"
    printf '%s\n' "" "_Written by \`develop-tip-required-green.sh --sweep\`. It refreshes this block while the lane is red and closes the Issue when the lane is green again. Text below the block is kept._" \
        "$_DT_MARKER_END"
}

# _dt_refresh <repo> <number> <block> — replace the sweep's block in the Issue body. Fails, and
# writes nothing, when the block's end line is gone: the rest of the body is then a person's.
_dt_refresh() {
    local old new
    old="$(_dt_api "repos/$1/issues/$2" --jq '.body // ""')" || return 1
    new="$(tr -d '\r' <<<"$old" | BLOCK="$3" HEAD="$_DT_MARKER_HEAD" END_LINE="$_DT_MARKER_END" awk '
        !done && index($0, ENVIRON["HEAD"]) == 1 {skip = 1; done = 1; print ENVIRON["BLOCK"]; next}
        skip && $0 == ENVIRON["END_LINE"] {skip = 0; closed = 1; next}
        !skip {print}
        END {exit !closed}')" || return 1
    _dt_api -X PATCH "repos/$1/issues/$2" -f body="$new" >/dev/null
}

# _dt_close <repo> <number> <url> — close first: a failed comment must not repeat on every sweep.
_dt_close() {
    _dt_api -X PATCH "repos/$1/issues/$2" -f state=closed -f state_reason=completed >/dev/null || return 1
    _dt_api -X POST "repos/$1/issues/$2/comments" -f body="Green again on \`develop\`: $3" >/dev/null ||
        echo "develop-tip sweep: closed #$2 without its comment" >&2
}

sweep() {
    local repo rows issues name concl url walk walked count number body min deadline green partial=0 rc=0
    local _DT_LOG=1
    command -v gh >/dev/null 2>&1 || { echo "develop-tip sweep: gh not on PATH" >&2; return 1; }
    repo="$(_dt_repo)" || { echo "develop-tip sweep: cannot resolve the repo (set REPO)" >&2; return 1; }
    min="$(_dt_int "${SMATCHET_DEVTIP_ISSUE_RUNS:-}" 3)"
    deadline=$((SECONDS + $(_dt_int "${SMATCHET_DEVTIP_READ_SECS:-}" 300)))
    rows="$(_dt_latest_executed "$repo" "$(_dt_int "${SMATCHET_DEVTIP_COMMITS:-}" 30)" "$deadline" "$min")" || partial=$?
    [ "$partial" -ne 1 ] || { echo "develop-tip sweep: cannot read develop's check runs" >&2; return 1; }
    if [ "$partial" -eq 3 ]; then
        echo "develop-tip sweep: $min or more commits left out, so a standing red can be missing here" >&2; rc=1
    fi
    deadline=$((SECONDS + $(_dt_int "${SMATCHET_DEVTIP_BUDGET_SECS:-}" 240)))
    # An unreadable Issue list would read as "no Issue yet" and open a duplicate.
    issues="$(_dt_issues "$repo" "$deadline")" || { echo "develop-tip sweep: cannot list the open Issues" >&2; return 1; }
    # A lane that last ran before those commits still owns its Issue: walk it from the recorded run.
    while IFS=$'\t' read -r number name url; do
        [ -n "$number" ] || continue
        [ "$url" != "-" ] || { echo "Issue #$number names no run, so an old lane cannot be looked up: $name"; continue; }
        CHECK="$name" awk -F'\t' '$1 == ENVIRON["CHECK"] {f = 1} END {exit !f}' <<<"$rows" ||
            rows+=$'\n'"$name"$'\tunseen\t'"$url"
    done <<<"$issues"
    while IFS=$'\t' read -r name concl url; do
        [ -n "$name" ] || continue
        number="$(_dt_issue_for "$issues" "$name")"
        green=0
        case "$concl" in
            success | neutral)
                [ -n "$number" ] || continue
                # With a commit left out, a newer red can be missing: ask the run history below.
                if [ "$partial" -eq 0 ]; then
                    if _dt_close "$repo" "$number" "$url"; then
                        echo "closed #$number: $name is green"
                    else
                        echo "develop-tip sweep: could not close #$number" >&2; rc=1
                    fi
                    continue
                fi
                green=1
                ;;
        esac
        case "$name" in *[Aa][Dd][Vv][Ii][Ss][Oo][Rr][Yy]*) continue ;; esac
        # Push runs only: a lane red on its schedule or a manual run alone is not develop's red.
        walk="$(_dt_walk "$repo" "$name" "$url" "$deadline" push)"
        walked=$?
        IFS=$'\t' read -r _ count _ <<<"$walk"
        if [ "$walked" -eq 1 ]; then echo "no push run with a verdict: $name"; continue; fi
        # A floor that already reaches the threshold is enough to report; less is not a reading.
        if [ "$walked" -eq 2 ] && { [ -z "$count" ] || { [ -z "$number" ] && [ "$count" -lt "$min" ]; }; }; then
            echo "develop-tip sweep: could not read the run history of $name" >&2; rc=1; continue
        fi
        if [ "$count" = 0 ]; then
            if [ "$concl" != unseen ] && [ "$green" -eq 0 ]; then echo "red, but its newest push run is green: $name"
            elif _dt_close "$repo" "$number" "the newest push run of the lane"; then echo "closed #$number: $name is green"
            else echo "develop-tip sweep: could not close #$number" >&2; rc=1; fi
            continue
        fi
        if [ "$green" -eq 1 ]; then echo "Issue #$number stays open, a newer push run is red: $name"; continue; fi
        if [ -z "$number" ] && [ "$count" -lt "$min" ]; then
            echo "red for $count run(s), below $min: $name"; continue
        fi
        body="$(_dt_issue_body "$repo" "$name" "$walk" "$url" "$deadline")"
        if [ -n "$number" ]; then
            if _dt_refresh "$repo" "$number" "$body"; then
                echo "refreshed #$number: $name"
            else
                echo "develop-tip sweep: could not refresh #$number" >&2; rc=1
            fi
        elif number="$(_dt_api -X POST "repos/$repo/issues" -f title="$_DT_ISSUE_PREFIX$name" -f body="$body" \
            -f 'labels[]=build-break' --jq .number)"; then
            echo "opened #$number: $name"
        else
            echo "develop-tip sweep: could not open an Issue for $name" >&2; rc=1
        fi
    done <<<"$rows"
    return "$rc"
}

usage="usage: $0 [--nudge|--sweep|--selftest]"
# --sweep writes Issues, so an argument it does not know must not start it.
if [ "$#" -gt 1 ]; then echo "$usage" >&2; exit 2; fi
case "${1:-}" in
    -h | --help) echo "$usage"; exit 0 ;;
    --sweep) sweep; exit $? ;;
    --selftest) run_selftest; exit $? ;;
    --nudge | "") gather_and_nudge; exit 0 ;;
    *) echo "$usage" >&2; exit 2 ;;
esac
