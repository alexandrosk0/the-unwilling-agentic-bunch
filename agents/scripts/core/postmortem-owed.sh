#!/usr/bin/env bash
# postmortem-owed.sh — detect gate escapes on recent `develop` merges and nudge
# for a blameless postmortem (see docs/plans/shipped/gate-escape-postmortem.md +
# the gate-escape-postmortem skill). A gate escape = something shipped that a
# gate should have caught; the "gate, don't trust" response is a NEW gate, filed
# via the postmortem's mandatory `### Preventing gate` field.
#
# Triggers (an escape lacking a postmortems.md entry referencing its PR):
#   1. non-SUCCESS check on the merged head (PRIMARY) — a BLOCKING-scope check
#      whose LATEST run was terminal non-SUCCESS (FAILURE, or CANCELLED with no
#      later run) yet merged. The most common escape. "Blocking scope" +
#      "latest-run terminal" follow merge-gates.sh's curation (see CURATION
#      below) so a CANCELLED concurrency twin beside a later SUCCESS / advisory
#      lane / in-progress check never reads as a red required check.
#   2. override label on the merged PR (project.config.json
#      merge_gates.override_labels) — but ONLY when the override was
#      LOAD-BEARING (its gated check did not pass on its own). A moot override
#      (gate green anyway) owes no postmortem.
#   3. a `Revert` commit on develop (a post-merge undo).
#   4. a PR-less direct push to develop — a commit with no `(#N)` subject suffix
#      that no merged PR backs (`commits/{sha}/pulls == 0`). A direct push
#      bypasses review AND every required CI check (the highest-trust escape) yet
#      creates no PR + writes no snapshot, so triggers 1+2 are structurally blind
#      to it.
#   5. cr-context-not-green — the LATEST `CR findings …` StatusContext on the
#      merged head was PENDING / FAILURE / absent (absent judged only past the
#      run-creation grace, once the gate is seen live in the window), the PR
#      carried no `cr-out-of-band` (live label or snapshot overrideLabels), and
#      it is not CR-exempt by policy (Dependabot github-actions bump, diff
#      entirely under docs/self-improvement/**). A merge on a never-green review
#      gate is a gate escape the other triggers cannot see: PENDING is neither
#      terminal-red nor a required context by name.
#   (overdue SMATCHET_DEVIATION is covered by the strict `deviation-overdue` lint.)
#
# Modes:
#   --list     (default) plain "postmortem owed: PR #N — <trigger>" lines.
#   --nudge    SessionStart-formatted block (silent when nothing is owed).
#   --blocking opt-in enforcement: same detection + `--list` output, but EXIT 1
#              when the owed-escape count exceeds POSTMORTEM_BLOCKING_GRACE
#              (default 0 → any owed escape fails). For a CI/pre-merge gate that
#              wants un-postmortemed escapes to actually stop the line, not just
#              nudge. Deliberately NOT wired into SessionStart (that stays
#              advisory) — a caller opts in explicitly. Degrades to advisory
#              exit 0 when gh is unavailable (no gate should hard-fail on a
#              missing/​unauthenticated gh, same fail-open as the other modes),
#              but exits 3 when gh IS available and the merged-PR fetch fails
#              or returns nothing (a window it never read is not a pass).
#
# Mirrors memory-drain-nudge.sh: deterministic check -> nudge, no investigation.
# Default modes (--list / --nudge) are advisory — never block, exit 0 always
# (even without gh; degrades to a notice). Only --blocking can exit non-zero:
# 1 on a real owed-escape count over the grace, 3 when the merged-PR window
# could not be fetched. A failed (or empty) fetch is never reported as clean —
# every mode prints "merged-PR fetch failed (…) — window NOT scanned" on stderr
# and the "merges clean" line is reachable only when rows were actually read.
#
# Test seams (production leaves all unset → identical behaviour):
#   POSTMORTEM_LEDGER             override the postmortems.md path (has_entry).
#   POSTMORTEM_CONFIG_FILE        override project.config.json (override labels +
#                                 required contexts).
#   POSTMORTEM_REQUIRED_CONTEXTS  override the branch-protection required-context
#                                 set (newline/comma separated). Set-but-EMPTY is
#                                 honoured (inert required-by-name scope) so a
#                                 fixture can opt in explicitly. Mirrors
#                                 merge-gates.sh MERGE_GATES_REQUIRED_CONTEXTS.
#   POSTMORTEM_OVERRIDE_LABELS    override the override-label set (space-separated)
#                                 without sourcing project-config.sh (python-free).
#   SNAPSHOT_LEDGER               override merge-snapshots.jsonl path.
#   POSTMORTEM_FETCH_N            merged-PR over-fetch --limit (default SCAN_N*3).
#   POSTMORTEM_FETCH_RETRIES      halvings of that --limit tried after a 5xx /
#                                 timeout before the window reads NOT scanned
#                                 (default 2: 60 → 30 → 15).
#   POSTMORTEM_DIRECTPUSH_SINCE   git-log window for trigger 4 (default 7 days).
#   POSTMORTEM_DIRECTPUSH_MAX     cap on pulls-confirmation gh calls (default 40).
#   POSTMORTEM_ABSENT_GRACE_SECONDS
#                                 age a merge must reach before it is judged by the
#                                 required-ABSENT cross-check (default 3600). Covers
#                                 GitHub's check-suite creation lag; non-numeric →
#                                 default. Notification threshold only — see the
#                                 $ABSENT_GRACE_SECONDS comment.
#
# REQUIRED-CONTEXT EFFECTIVE DATES. The required set read from branch protection
# is TODAY's, but the scan window is historical, so applying it uniformly would
# flag every PR that merged before a context was promoted — merges that were
# entirely correct. Since a promotion date is not persisted anywhere, each
# context is dated from the window itself: the earliest merge on which it was
# observed PRESENT. A PR that merged before that is not judged for it. A context
# observed on NO PR in the window cannot be dated at all — that is either a fresh
# promotion (benign) or a context that never reports (the #1941 escape), and the
# two are indistinguishable — so it is reported ONCE as a WARN rather than as one
# owed escape per PR, which is what would hard-fail `--blocking` at SessionStart.
# An EMPTY rollup is exempt from all of this and always flags: "no check of any
# kind ran" cannot be explained by a late promotion.

set -euo pipefail
# Resolve our own dir BEFORE the repo-root cd (BASH_SOURCE still resolves here)
# so we can source merge-gates.sh by absolute path regardless of cwd.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Host content (docs/self-improvement/postmortems.md, the merge-snapshot ledger) is
# read from PROJECT_ROOT: scripts/dev/project-config.sh resolves it to the
# superproject once this script lives in the agent-layer/ submodule, and to this
# checkout before the flip.
if [ -f "$SCRIPT_DIR/../../../scripts/dev/project-config.sh" ]; then
    # shellcheck source=scripts/dev/project-config.sh
    PC_ROOTS_ONLY=1 . "$SCRIPT_DIR/../../../scripts/dev/project-config.sh" || true
else
    unset PROJECT_ROOT AGENT_LAYER_ROOT  # no config beside this script (a fixture copy): its own tree, never an inherited root
fi
cd "${PROJECT_ROOT:-$SCRIPT_DIR/../../..}"

MODE="list"
case "${1:-}" in
    --nudge) MODE="nudge" ;;
    --blocking) MODE="blocking" ;;
    --list|"") MODE="list" ;;
    *) echo "usage: postmortem-owed.sh [--list|--nudge|--blocking]" >&2; exit 2 ;;
esac

# Blocking-mode grace: number of outstanding owed escapes tolerated before
# --blocking exits non-zero. Default 0 (any owed escape blocks). Raise to
# absorb a known backlog while still catching runaway accumulation. Inert in
# --list / --nudge (those never block).
BLOCKING_GRACE="${POSTMORTEM_BLOCKING_GRACE:-0}"

# Resolve the target repo dynamically (no hardcoded slug — core-scripts-bash-07).
# $REPO overrides (test seam); else derive via gh. Advisory degrade: if the slug
# can't be resolved (gh absent / unauthenticated / not a gh checkout) there is no
# repo to scan, so exit 0 with a notice — same fail-open as the gh check below.
# shellcheck source=agents/scripts/core/lib/resolve-repo.sh
. "$SCRIPT_DIR/lib/resolve-repo.sh"
if ! REPO="$(resolve_repo)"; then
    case "$MODE" in list|blocking) echo "postmortem-owed: cannot resolve repo (set REPO=owner/name or authenticate gh) — skipped (advisory)" >&2 ;; esac
    exit 0
fi
LEDGER="${POSTMORTEM_LEDGER:-docs/self-improvement/postmortems.md}"
CONFIG_FILE="${POSTMORTEM_CONFIG_FILE:-project.config.json}"
SCAN_N="${POSTMORTEM_SCAN_N:-20}"

# Pin the has_entry/has_sha_entry ledger read to origin/develop — the same ref
# the merge scans below trust. Reading the cwd working-tree file nags phantom
# owes when the tree is parked on a stale branch and, worse, false-SUPPRESSES a
# genuinely-owed postmortem when an entry exists only locally (tooling
# 2026-06-19). POSTMORTEM_LEDGER stays an explicit working-file override (the
# bats rig); without it, resolve via `git show` once, falling back to the
# working tree only when origin/develop is unresolvable (degraded, not blind).
if [ -z "${POSTMORTEM_LEDGER+x}" ]; then
    _ledger_tmp="$(mktemp)"
    trap 'rm -f "$_ledger_tmp"' EXIT
    if git show "origin/develop:$LEDGER" > "$_ledger_tmp" 2>/dev/null; then
        LEDGER="$_ledger_tmp"
    fi
fi

# Curated blocking-scope allow-list — SINGLE SOURCE OF TRUTH lives in
# merge-gates.sh as MERGE_GATES_BLOCK_ALLOWLIST_RE. Source it rather than keep a
# hand-synced copy: the duplicate drifted once (a stale branch still carried
# `Bucket-|` after #1259 dropped it from both lists), false-flagging #1258 as a
# gate-escape (tooling.md `postmortem-owed-overreports-nonblocking-and-cancelled-twins`).
# Sourcing is side-effect-free — merge-gates.sh's CLI entry is guarded by
# `[ "${BASH_SOURCE[0]}" = "${0}" ]`, false when sourced (mirrors safe-admin-merge.sh).
# A non-required failing context owes a postmortem (when merged red) only if its
# name matches this regex AND is not "advisory".
# shellcheck source=agents/scripts/core/merge-gates.sh
source "$SCRIPT_DIR/merge-gates.sh"
if [ -z "${MERGE_GATES_BLOCK_ALLOWLIST_RE:-}" ]; then
    echo "postmortem-owed: merge-gates.sh did not export MERGE_GATES_BLOCK_ALLOWLIST_RE — refusing (fail-closed)." >&2
    exit 2
fi
ALLOW_LIST_RE="$MERGE_GATES_BLOCK_ALLOWLIST_RE"

# gh is required; without it, degrade to a quiet notice (advisory tool).
if ! command -v gh >/dev/null 2>&1 || ! gh auth status >/dev/null 2>&1; then
    # --blocking degrades to advisory here too: a missing/unauthenticated gh is
    # an environment gap, not a detected escape, so it must never hard-fail a gate.
    case "$MODE" in list|blocking) echo "postmortem-owed: gh unavailable/unauthenticated — skipped (advisory)" >&2 ;; esac
    exit 0
fi

# Override-label set (config-sourced). POSTMORTEM_OVERRIDE_LABELS overrides the
# config read entirely (tests inject a fixed set, python-independent); production
# leaves it unset and sources project-config.sh.
if [ -n "${POSTMORTEM_OVERRIDE_LABELS+x}" ]; then
    OVERRIDE_LABELS="$POSTMORTEM_OVERRIDE_LABELS"
else
    OVERRIDE_LABELS=""
    # shellcheck source=scripts/dev/project-config.sh
    if . scripts/dev/project-config.sh >/dev/null 2>&1; then
        OVERRIDE_LABELS="${PC_OVERRIDE_LABELS:-}"
    fi
fi

# Required-context ground-truth — branch_protection.required_contexts from
# project.config.json (the authoritative set GitHub branch protection enforces,
# same source merge-gates.sh uses). A failing context flags only if it is in
# this set OR matches ALLOW_LIST_RE. Read UTF-8-safe via jq (the config carries
# an em-dash in "Windows + MSVC (Smatchet light — …)" that python's cp1252
# default open() would mojibake on Windows). jq is a soft dep here; absent →
# empty set (required-by-name scope inert, allow-list scope still applies).
# POSTMORTEM_REQUIRED_CONTEXTS overrides the file read entirely (even to "").
REQ_CTX_JSON='[]'
req_ctx_raw=""
if [ -n "${POSTMORTEM_REQUIRED_CONTEXTS+x}" ]; then
    req_ctx_raw="${POSTMORTEM_REQUIRED_CONTEXTS//,/$'\n'}"
elif [ -f "$CONFIG_FILE" ] && command -v jq >/dev/null 2>&1; then
    req_ctx_raw=$(jq -r '.branch_protection.required_contexts[]? // empty' "$CONFIG_FILE" 2>/dev/null) || req_ctx_raw=""
fi
if [ -n "$req_ctx_raw" ] && command -v jq >/dev/null 2>&1; then
    REQ_CTX_JSON=$(printf '%s\n' "$req_ctx_raw" | jq -R . | jq -sc 'map(select(length>0))') || REQ_CTX_JSON='[]'
fi

# Run-creation grace window for the required-ABSENT detector (below). GitHub
# creates a head's check suite LAGGING the push — measured at ~27 min on #1976
# under backlog (push 21:20Z, `total_count: 0` at 21:25Z, full 15-run set created
# 21:46:58Z, all subsequently green). So a rollup read shortly after a merge can
# show a required context absent that is merely NOT CREATED YET, and there is no
# API field that distinguishes "not yet" from "never" at an instant. A PR merged
# inside this window is therefore NOT judged for absence; it is judged on the next
# sweep once it ages out (this is an after-the-fact detector run at SessionStart —
# reporting an escape one sweep late costs nothing, false-nagging every active
# session costs the detector's credibility). The window is deliberately ~2x the
# measured lag. NOTE this is a *notification* threshold only — it must never be
# read as "absent for < grace is safe to merge"; refusing the merge itself is
# merge-gates.sh's $reqAbsent block, which has no time-based escape hatch.
ABSENT_GRACE_SECONDS="${POSTMORTEM_ABSENT_GRACE_SECONDS:-3600}"
case "$ABSENT_GRACE_SECONDS" in
    ''|*[!0-9]*) ABSENT_GRACE_SECONDS=3600 ;;
esac
# Resolve the window to an absolute ISO-8601 UTC cutoff HERE, with the local jq, so
# the row filter compares plain STRINGS. ISO-8601 UTC sorts lexicographically in
# time order, so `.mergedAt < $cutoff` needs no date builtins in the filter — which
# matters because that filter is executed by `gh`'s EMBEDDED jq, not this one, and
# keeping it to string compare + field selection avoids depending on `now` /
# `fromdateiso8601` being present and identically-behaved there. `date +%s` is POSIX;
# jq's `todate` renders the same `…Z` shape GitHub returns for mergedAt.
ABSENT_CUTOFF_ISO=""
if command -v jq >/dev/null 2>&1; then
    ABSENT_CUTOFF_ISO=$(jq -n --argjson e "$(date +%s)" --argjson g "$ABSENT_GRACE_SECONDS" \
        '($e - $g) | todate' 2>/dev/null | tr -d '"') || ABSENT_CUTOFF_ISO=""
    # An empty cutoff here does NOT degrade safely, and the failure is silent in
    # the worst possible way. `__CUTOFF__` is substituted literally into the row
    # filter, so an empty value makes the test `.mergedAt < ""` — false in jq for
    # every real timestamp — which sets `absent_judgeable` to "0" on EVERY row and
    # switches both required-context detectors off while the script goes on to
    # report `no gate escapes owed`. A detector that reports nothing looks exactly
    # like a clean bill of health: the precise escape class this script exists to
    # catch, in the script itself.
    #
    # jq being ABSENT is not this case — `REQ_CTX_JSON` is `[]` without jq and the
    # `absent` block is separately guarded on `command -v jq`, so that path is off
    # consistently and visibly. The reachable case is jq PRESENT and the cutoff
    # computation failing (a `date +%s` fault, or a jq without `todate`): the
    # guards all pass and only the row filter quietly zeroes.
    if [ -z "$ABSENT_CUTOFF_ISO" ]; then
        echo "WARN: could not compute the required-context grace cutoff (date/jq)." >&2
        echo "WARN: required-absent and required-never-terminal are DISABLED for this run —" >&2
        echo "WARN: a clean result below does NOT mean those checks passed." >&2
    fi
fi

# Expected-present allow-listed NON-required checks (merge-gate-absence-blind-
# nonrequired-allowlist, PR-3). The poller's `$reqAbsent` covers only the
# branch-protection REQUIRED contexts; an allow-listed NON-required check that is
# simply ABSENT from a head's rollup is silently treated as pass — so a PR that
# deletes/renames its own gating workflow makes the check absent and the gate
# self-disables. This is the cross-check: every name here MUST appear on a merged
# PR's rollup; if it is absent, flag it (fail-closed) as an owed escape. We do NOT
# parse workflow `on:` triggers (brittle); the expected-present set is config/env-
# driven and starts EMPTY (inert) — a name is added as each non-required gate is
# trusted to always run on develop PRs. POSTMORTEM_EXPECTED_PRESENT (newline/comma)
# overrides the config read entirely (even to "" — explicit inert opt-in).
EXPECTED_PRESENT_JSON='[]'
exp_present_raw=""
if [ -n "${POSTMORTEM_EXPECTED_PRESENT+x}" ]; then
    exp_present_raw="${POSTMORTEM_EXPECTED_PRESENT//,/$'\n'}"
elif [ -f "$CONFIG_FILE" ] && command -v jq >/dev/null 2>&1; then
    exp_present_raw=$(jq -r '.merge_gates.expected_present_contexts[]? // empty' "$CONFIG_FILE" 2>/dev/null) || exp_present_raw=""
fi
if [ -n "$exp_present_raw" ] && command -v jq >/dev/null 2>&1; then
    EXPECTED_PRESENT_JSON=$(printf '%s\n' "$exp_present_raw" | jq -R . | jq -sc 'map(select(length>0))') || EXPECTED_PRESENT_JSON='[]'
fi

# Known broken-lane check-names (bucket-lane-status-broken-sentinel-auditable, PR-3).
# A block-scope lane whose harness is dead reports a RED conclusion that is NOT a
# product regression — its lane-integrity step wrote `status=broken passed=0
# failed=N` (e.g. a Mesa software-GL collapse: "lane-integrity — bucket-E is
# BROKEN … dead harness, not a regression"). When such a lane is (re-)promoted to
# the block-list, its RED-because-BROKEN must NOT owe a gate-escape postmortem —
# it is an auditable WARN (the harness needs fixing; nothing merged past a real
# gate). This is the machine-readable registry of which lane names are in that
# broken state; a red check matching a name here is downgraded to a WARN line on
# stderr instead of an owed escape. POSTMORTEM_BROKEN_LANES (newline/comma)
# overrides the config read; production starts EMPTY (no lane mis-classified).
BROKEN_LANES_RAW=""
if [ -n "${POSTMORTEM_BROKEN_LANES+x}" ]; then
    BROKEN_LANES_RAW="${POSTMORTEM_BROKEN_LANES//,/$'\n'}"
elif [ -f "$CONFIG_FILE" ] && command -v jq >/dev/null 2>&1; then
    BROKEN_LANES_RAW=$(jq -r '.merge_gates.broken_lanes[]? // empty' "$CONFIG_FILE" 2>/dev/null) || BROKEN_LANES_RAW=""
fi

# is_broken_lane <red-check-trigger> — return 0 when EVERY red-check name in the
# trigger is a known broken lane (so the whole trigger is a broken-harness WARN,
# not an owed escape). A trigger mixing a broken lane with a genuine red check is
# NOT downgraded (the real red still owes). Override parts are ignored here (they
# are handled separately). Returns 1 when no broken-lanes are configured.
is_broken_lane() {
    local trig="$1" red_part name
    [ -n "$BROKEN_LANES_RAW" ] || return 1
    # Extract the "red-check: a, b, c" segment (if any) from the `; `-joined trigger.
    case "$trig" in
        *"red-check: "*) red_part="${trig#*red-check: }"; red_part="${red_part%%;*}" ;;
        *) return 1 ;;   # no red-check part → nothing to downgrade
    esac
    # An override or a skipped poll alongside means a real bypass — never a pure
    # broken-lane WARN.
    case "$trig" in *"override: "*|*"gates-skipped: "*) return 1 ;; esac
    # Every comma-separated red name must be a known broken lane.
    local IFS=','
    for name in $red_part; do
        name="${name#"${name%%[![:space:]]*}"}"   # ltrim
        name="${name%"${name##*[![:space:]]}"}"    # rtrim
        [ -z "$name" ] && continue
        local matched=0 lane
        while IFS= read -r lane; do
            lane="${lane%$'\r'}"   # strip a trailing CR (git-bash jq output on Windows)
            [ -z "$lane" ] && continue
            # Substring match on purpose: lane tokens are config-controlled name
            # fragments. No `grep -iF`: Git for Windows' grep aborts on it when
            # the locale is unset, which read as "no match".
            if [[ "${name,,}" == *"${lane,,}"* ]]; then matched=1; break; fi
        done <<EOF
$BROKEN_LANES_RAW
EOF
        [ "$matched" -eq 1 ] || return 1
    done
    return 0
}

# Already has a postmortem? (a ledger ENTRY HEADING references "PR #<n>")
#
# Takes a PR NUMBER. Sha-keyed dedup (triggers 3+4) belongs to has_sha_entry.
#
# BOTH probes are heading-scoped, and that symmetry is the fix
# (postmortem-owed-prose-mention-false-dedup, tooling P1). Probe 2 always was;
# probe 1 was not, so it matched `PR #N` ANYWHERE in the file — and citing a PR
# in prose is how these entries are normally written ("shipped in PR #1953",
# "concurrently by PR #1078"). The effect was that any PR named in any entry's
# body was PERMANENTLY and SILENTLY exempted from ever being nudged again, in
# the one detector whose job is turning escapes into gates. Measured on the real
# ledger at the time: 12 PR numbers were deduped by prose alone, none of them
# with an entry of their own. #1962 was the reported instance — a genuine
# override escape reported as a clean window.
#
# Scoping is safe against the opposite error (re-nudging a PR that IS
# postmortemed): every PR-keyed heading in the ledger uses the documented
# `## <date> · PR #N[, #M …] · <trigger>` shape, so heading-scoping loses no
# real entry. The only heading carrying a bare `#N` without the `PR ` prefix is
# an Issue reference, which was never in scope here.
# The heading is `## <date> · PR #A[, #B][/#C] · <trigger>`, so `·` delimits the
# fields. Both probes are bounded to the FIRST TWO fields by `[^·]*(·[^·]*)?`,
# which keeps a `#N` in the TRIGGER text from deduping PR N: without it the old
# `.*` spanned the whole heading, so `## … · PR #1948 · … unwedge /#907` deduped
# #907. Same permanent silent suppression as the body-prose leak, one field in.
#
# The leading field is OPTIONAL, and that is load-bearing in both directions:
#   * `## RCA for PR #2006 — …` has no `·` at all and must still dedup (a
#     `·`-requiring anchor broke exactly this shape).
#   * `## 2026-06-07 · coverage.yml (since #834 graduation), fixed by PR #941 · …`
#     carries an unrelated `#834` BEFORE the PR reference, so "first `#` on the
#     line" is also wrong — it dropped this real entry and would have re-nudged
#     #941 forever.
# Verified on the live ledger by PER-PR-NUMBER sweep — every #N appearing in any
# `^## ` heading, asked "does has_entry dedup it?": 98/102 dedup; the 4 that keep
# nudging are all correct exclusions (`#834` = parenthetical annotation, `#863` =
# an Issue not a PR, `#1215`/`#1242` = trigger-prose references). The earlier
# heading-COUNT sweep (54 → 53) validated the two-field bound while missing that
# the escape·collateral shape lost #1571/#1572 — counting matched headings hides
# a heading that still matches via a different number.
has_entry() {  # <pr-number>
    [ -f "$LEDGER" ] || return 1
    # The PR's own entry.
    grep -qE "^#+ [^·]*(·[^·]*)?PR #$1([^0-9]|$)" "$LEDGER" && return 0  # fail-open-ok: a no-match is NOT a clean signal — it falls through to the combined-PR heading probe below
    # Combined-PR postmortem: one blameless RCA can cover several PRs in a single
    # heading written `PR #A, #B, #C` OR slash-joined `PR #A/#B/#C` — only the first
    # carries the literal `PR #` prefix; the rest are bare `, #N` / `/#N`. The `/`
    # in the separator class fixes slash-joined trailers (`#906/#907/#908`) that
    # used to re-flag every SessionStart. `[^·]*` after the first number keeps the
    # whole list inside one field.
    grep -qE "^#+ [^·]*(·[^·]*)?PR #[0-9][^·]*[,[:space:]/]#$1([^0-9]|$)" "$LEDGER" && return 0  # fail-open-ok: no-match falls through to the late-field probes
    # Escape·collateral shape: the live ledger also writes combined RCAs as
    # `## <date> · PR #A (escape) · PR #B, #C (collateral) · <trigger>` — the
    # PR list continues in a THIRD field the two-field bound above cannot reach,
    # so #B/#C silently lost dedup (found by per-PR-number sweep of the ledger;
    # the heading-count sweep that validated the bound missed it). A late field
    # counts ONLY when it carries the shape's own `(escape)`/`(collateral)`
    # annotation after the PR list — "starts with `PR #`" alone was NOT enough:
    # a trigger sentence that happens to LEAD with a PR reference (`· PR #907
    # was reverted …`) matched it and re-opened the permanent-false-dedup hole
    # one shape further out (CodeRabbit, round six). Trigger prose never ends a
    # field with the literal annotation, so requiring it keeps both the `/#907`
    # and the leading-`PR #907` leaks closed. `PR #N` anywhere in a late field
    # WITHOUT the annotation deliberately still nudges: a false nudge is noise
    # once, a false dedup is a permanent silent exemption.
    grep -qE "^#+ .*·[[:space:]]*PR #$1([^0-9][^·]*)?\((escape|collateral)\)" "$LEDGER" && return 0  # fail-open-ok: falls through to the annotated-list trailer probe
    grep -qE "^#+ .*·[[:space:]]*PR #[0-9][^·]*[,[:space:]/]#$1([^0-9][^·]*)?\((escape|collateral)\)" "$LEDGER"
}

# has_sha_entry <sha> — true when the ledger mentions this commit sha in ANY
# form (the sha bounded by non-hex chars), not just the literal `commit <sha>`.
# Existing direct-push / revert postmortems phrase the sha freely — `` `93c63d0f` ``,
# "PR-less direct push 93c63d0f", "(`a678741f` —" — none of which match has_entry's
# `commit <sha>` form. An 8-hex token in a postmortems ledger is a commit sha in
# practice, so bounded-bare matching is the right dedup key for triggers 3+4 (the
# backlog's "deduped by SHA"); the tiny false-dedup risk (an unrelated 8-hex token
# in prose) is acceptable for an advisory nudge.
has_sha_entry() {
    [ -f "$LEDGER" ] || return 1
    grep -qiE "(^|[^0-9A-Fa-f])$1([^0-9A-Fa-f]|\$)" "$LEDGER"
}

# The `Test-delta gate` (coverage-delta-gate.sh) is Core-cpp-scoped: it PASSES any
# diff with zero `Source/Core/src/*.cpp` files (PROD_CHANGES==0 → exit 0), so when a
# flagged PR's SOLE trigger is that red-check AND it touches no Core cpp, the "escape"
# is a false positive — a transient non-terminal check state captured at snapshot time.
# Drop it (same spirit as the revert-subject false-positive fix); genuine Core-cpp
# escapes still flag. `cr-out-of-band` rides in the same shapes but is NOT diff-scoped:
# the label waives the advisory CodeRabbit review AND is the only exit from a WEDGED
# required `CR findings` gate (a body-less on-head review leaves the StatusContext
# stuck PENDING — PR #1948), and in the wedge class the diff scope is irrelevant to
# whether the label was load-bearing. So the drop for a trigger carrying the label is
# additionally conditioned on the gate having actually RULED green — see the de-noise
# branch in the trigger-1 loop (process/2026-08-06-postmortem-owed-cr-override-denoise-
# hides-wedged-gate).
core_scoped_only_trigger() {
    case "$1" in
        "override: cr-out-of-band") return 0 ;;
        "red-check: Test-delta gate") return 0 ;;
        "red-check: Test-delta gate; override: cr-out-of-band") return 0 ;;
        *) return 1 ;;
    esac
}

# True when the merged PR changed at least one Source/Core/src/*.cpp file (the only
# surface the Core-scoped gates above act on). Only the rare flagged PR pays this query.
pr_touches_core_cpp() {
    [ -n "$(gh pr view "$1" --repo "$REPO" --json files --jq '.files[].path' 2>/dev/null \
        | grep -E '^Source/Core/src/.*\.cpp$')" ]
}

# True when the merged PR added/modified at least one *.test.cpp (the test-delta
# the `tests-out-of-band` override stands in for). Used by the moot-override check.
pr_touches_test_files() {
    [ -n "$(gh pr view "$1" --repo "$REPO" --json files --jq '.files[].path' 2>/dev/null \
        | grep -E '\.test\.cpp$')" ]
}

# Collapsed conclusion across EVERY rollup context whose name/context matches the
# given (case-insensitive regex) needle, on the merged PR head: "SUCCESS" only when
# all matching contexts' latest runs are SUCCESS, else the first non-SUCCESS
# conclusion, or "" when none match. Dedupes to the latest run per context
# (group_by name, max startedAt) like the trigger-1 curation, so a CANCELLED twin
# can't mask a real SUCCESS; the "all must be SUCCESS" rule means a second
# matching lane (e.g. a future "Coverage upload" beside "Coverage (…)") can't let
# a moot-check pass on a partial green. jq required (degrades to "").
gate_conclusion() {
    command -v jq >/dev/null 2>&1 || { echo ""; return 0; }
    # gh's `--jq` does NOT accept jq's `--arg`; pass the needle via the
    # environment (`env.NEEDLE`) instead, which gh's bundled jq honours.
    NEEDLE="$2" gh pr view "$1" --repo "$REPO" --json statusCheckRollup --jq '
        [ .statusCheckRollup[]?
          | { n: (.name // .context // ""),
              s: (.startedAt // .completedAt // .createdAt // ""),
              c: (.conclusion // .state // "") }
          | select(.n | test(env.NEEDLE; "i")) ]
        | group_by(.n) | map(sort_by(.s) | .[-1].c)
        | if length == 0 then ""
          elif all(.[]; . == "SUCCESS") then "SUCCESS"
          else (map(select(. != "SUCCESS")) | .[0]) end
    ' 2>/dev/null | tr -d '\r' || echo ""
}

# cr_ruling_at_merge <pr> <merged-at> — set $CR_RULING to what the `CR findings`
# gate said about the head AT THE MERGE: SUCCESS, OVERRIDDEN, PENDING, FAILURE,
# ERROR, ABSENT, or UNKNOWN when it cannot be read. A global, not stdout, so the
# last PR's answer is kept and the callers below share one lookup. Read from the REST status history, because the
# rollup keeps only the NEWEST status per context and that one can postdate the
# merge: stripping the labels off a merged PR re-runs the gate, which posts a
# fresh PENDING (#2370, #2376) or FAILURE (#2751, #2791). A status with no timestamp is kept (unknown is
# not "after").
#
# OVERRIDDEN is a `success` the cr-out-of-band label itself posted (description
# "… gate overridden", .github/actions/cr-finding-gate). It says the waiver
# worked, not that the head was reviewed, so it must never read as the gate
# ruling green on its own (#2561 and six more).
CR_RULING="" CR_RULING_PR=""
cr_ruling_at_merge() {
    local sha rows
    [ "$CR_RULING_PR" != "$1" ] || return 0
    CR_RULING_PR="$1" CR_RULING=UNKNOWN
    sha="$(gh api "repos/$REPO/pulls/$1" --jq '.head.sha // ""' 2>/dev/null | tr -d '\r')" || sha=""
    [ -n "$sha" ] || return 0
    rows="$(gh api --paginate "repos/$REPO/commits/$sha/statuses?per_page=100" --jq '
        .[] | select((.context // "") | startswith("CR findings"))
        | [(.created_at // ""), (.state // ""), (.description // "")] | @tsv' 2>/dev/null)" || return 0
    # Newest first from the API, so a strict `>` keeps the newest of a same-second tie.
    CR_RULING="$(printf '%s\n' "$rows" | tr -d '\r' | awk -F '\t' -v merged="$2" '
        NF >= 2 && (merged == "" || $1 == "" || ($1 "") <= (merged "")) {
            if (!seen || ($1 "") > (best "")) { seen = 1; best = $1; state = toupper($2); desc = $3 }
        }
        END {
            if (!seen) print "ABSENT"
            else if (state == "SUCCESS" && desc ~ /gate overridden/) print "OVERRIDDEN"
            else print state
        }')" || CR_RULING=UNKNOWN
}

# cr_red_at_merge <trigger> — <trigger> with a `CR findings*` name taken out of its
# red-check part when $CR_RULING says the context was not red at the merge.
# Needed because the red-check column reads the newest status, which the gate
# re-posts as FAILURE once the labels come off. OVERRIDDEN leaves the waiver as
# the trigger, unless the label is still there to name it; PENDING and ABSENT are
# left for the cr-context-not-green check below to name.
cr_red_at_merge() {
    local trig="$1"
    case "$CR_RULING" in SUCCESS|OVERRIDDEN|PENDING|ABSENT) ;; *) printf '%s' "$trig"; return 0 ;; esac
    trig="$(printf '%s' "$trig" | awk '
        BEGIN { RS = "\001" }
        {
            n = split($0, part, "; ")
            for (i = 1; i <= n; i++) {
                if (part[i] ~ /^red-check: /) {
                    m = split(substr(part[i], 12), name, ", "); kept = ""
                    for (j = 1; j <= m; j++) if (name[j] !~ /^CR findings/) kept = kept (kept == "" ? "" : ", ") name[j]
                    if (kept == "") continue
                    part[i] = "red-check: " kept
                }
                out = out (out == "" ? "" : "; ") part[i]
            }
            printf "%s", out
        }')"
    if [ "$CR_RULING" = OVERRIDDEN ]; then
        case "$trig" in
            *"override: cr-out-of-band"*) ;;
            *) trig="${trig:+$trig; }override: cr-out-of-band (label removed after the merge)" ;;
        esac
    fi
    printf '%s' "$trig"
}

# cr_waiver_is_moot <pr> <merged-at> — 0 when cr-out-of-band dismissed nothing:
# the gate ruled SUCCESS by itself, or the label greened a PR the gate passes by
# policy anyway. PENDING / red / absent / unreadable keeps the trigger.
cr_waiver_is_moot() {
    cr_ruling_at_merge "$1" "$2"
    case "$CR_RULING" in
        SUCCESS) return 0 ;;
        OVERRIDDEN) pr_cr_review_exempt "$1" ;;
        *) return 1 ;;
    esac
}

# override_is_moot <pr> <label> <merged-at> — return 0 (moot, drop) when the override was
# NON-load-bearing: its gated check passed on the head on its own, so the label
# dismissed nothing. Return 1 (load-bearing → keep / owes a postmortem) otherwise.
# Only a load-bearing override owes a postmortem (postmortems.md 2026-06-08 #991).
# Note: gate_conclusion reads the (possibly post-merge re-run) live rollup, the
# documented lossy fallback. This is why the moot-filter runs on the LIVE-fallback
# path ONLY (see the trigger-1 loop) — never on a snapshot-derived trigger, where
# re-judging against the lossy live rollup could drop a real load-bearing override.
override_is_moot() {
    local pr="$1" label="$2" merged_at="$3"
    case "$label" in
        tests-out-of-band)
            # Moot iff Test-delta gate passed AND the diff actually carried a test
            # delta (the entry's explicit two-part condition, #991).
            [ "$(gate_conclusion "$pr" 'Test-delta gate')" = "SUCCESS" ] && pr_touches_test_files "$pr" ;;
        perf-out-of-band)
            [ "$(gate_conclusion "$pr" 'Perf PR-fast')" = "SUCCESS" ] ;;
        coverage-out-of-band)
            [ "$(gate_conclusion "$pr" 'Coverage')" = "SUCCESS" ] ;;
        intent-out-of-band)
            # Moot iff the Intent section gate passed on its own (gate-specific,
            # like Coverage/Perf). pr-intent-capture-hardening #5 / ADR-0022.
            [ "$(gate_conclusion "$pr" 'Intent section')" = "SUCCESS" ] ;;
        cr-out-of-band|"cr-out-of-band (label removed after the merge)")
            # Moot iff the required `CR findings` StatusContext ruled SUCCESS on
            # its own — then the label dismissed nothing. A SUCCESS the label
            # itself posted is the waiver at work, not a ruling. PENDING / non-SUCCESS /
            # absent means the label was the exit from a wedged or red gate:
            # load-bearing, owes a postmortem, regardless of diff scope. This was
            # the one override exempted from the moot test (routed to a Core-cpp
            # scope heuristic instead), which hid the wedged-gate class (#1948) —
            # process/2026-08-06-postmortem-owed-cr-override-denoise-hides-wedged-gate.
            cr_waiver_is_moot "$pr" "$merged_at" ;;
        *)
            # Unknown label: never treated as moot here.
            return 1 ;;
    esac
}

# filter_moot_overrides <pr> <trigger> <merged-at> — rebuild a `; `-joined trigger string
# keeping every `red-check: …` part and only the LOAD-BEARING `override: …` parts.
# Applied to the LIVE-fallback trigger only (the snapshot path is authoritative —
# see the trigger-1 loop). Prints the filtered trigger (possibly empty).
filter_moot_overrides() {
    local pr="$1" trig="$2" merged_at="$3" out="" part
    local IFS=';'
    set -f   # disable globbing — `for part in $trig` must not glob-expand a part
    for part in $trig; do
        part="${part# }"; part="${part% }"
        [ -z "$part" ] && continue
        case "$part" in
            "override: "*)
                local lbl="${part#override: }"
                if override_is_moot "$pr" "$lbl" "$merged_at"; then
                    continue   # moot — drop
                fi
                out="${out:+$out; }$part" ;;
            *)
                out="${out:+$out; }$part" ;;
        esac
    done
    set +f
    printf '%s' "$out"
}

# fetch_run_facts <run-id> — print "<created_at> <run_attempt>", or fail when
# GitHub gives no usable answer.
fetch_run_facts() {
    local facts
    facts="$(gh api "repos/$REPO/actions/runs/$1" --jq '"\(.created_at) \(.run_attempt)"' 2>/dev/null | tr -d '\r')" || return 1
    case "$facts" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T*Z\ [0-9]*) ;; *) return 1 ;; esac
    printf '%s' "$facts"
}

# run_at_merge <run-id> <mergedAt> — what a late job of this run says about the
# merge: 0 the run was created after it (the job did not exist), 1 created by
# then and re-run since (the latest attempt decides), 2 no proof of a green: no
# usable answer, or a first attempt, whose job was still unfinished.
run_at_merge() {
    local facts
    facts="$(fetch_run_facts "$1")" || return 2
    [[ ! "${facts% *}" > "$2" ]] || return 0
    [ "${facts##* }" -gt 1 ] || return 2
    return 1
}

# is_required_context <name> — is it in the branch-protection required set?
is_required_context() {
    local r
    for r in ${REQ_NAMES[@]+"${REQ_NAMES[@]}"}; do
        [ "$r" != "$1" ] || return 0
    done
    return 1
}

# run_had_started <run-id> <mergedAt> — 0 when GitHub shows that a job of this
# run which started after the merge had also run before it: the run was created
# by then AND has been re-run since. On a first attempt the job's start time is
# its first start. No answer is no proof. Cached: one run holds many contexts.
# This reads the run, not the job: a job still queued at the merge whose run was
# re-run later passes as one that had started.
declare -A RUN_FACTS=()
run_had_started() {
    local facts
    [ -n "$1" ] || return 1
    if [ -z "${RUN_FACTS[$1]+x}" ]; then
        facts="$(fetch_run_facts "$1")" || facts=""
        RUN_FACTS[$1]="$facts"
    fi
    facts="${RUN_FACTS[$1]}"
    [ -n "$facts" ] || return 1
    [[ ! "${facts% *}" > "$2" ]] && [ "${facts##* }" -gt 1 ]
}

# set_present_at_merge <present-column> <mergedAt> <judged-names, one per line>
# Sets PRESENT_AT_MERGE to the `|||`-joined context names that existed at the
# merge. An entry `name<US>id,id` has no run that started by then: it counts only
# if run_had_started proves one of those runs. Judged names (a detector asks
# whether they are present) are always asked about. Other names are asked about
# only while nothing else is present, to tell an empty rollup from one holding
# more than post-merge jobs.
set_present_at_merge() {
    local rest="$1" merged="$2" judged=$'\n'"$3"$'\n' entry name id ids pass want
    local -a late=()
    PRESENT_AT_MERGE=""
    while [ -n "$rest" ]; do
        entry="${rest%%'|||'*}"
        case "$rest" in *'|||'*) rest="${rest#*'|||'}" ;; *) rest="" ;; esac
        name="${entry%%$'\x1f'*}"
        # No judged name at all → no detector asks, so ask GitHub nothing.
        if [ "$name" = "$entry" ] || [ -z "$3" ]; then
            PRESENT_AT_MERGE="${PRESENT_AT_MERGE:+$PRESENT_AT_MERGE|||}$name"
        else
            late+=("$entry")
        fi
    done
    for pass in judged other; do
        for entry in ${late[@]+"${late[@]}"}; do
            [ "$pass" = "judged" ] || [ -z "$PRESENT_AT_MERGE" ] || return 0
            name="${entry%%$'\x1f'*}"
            case "$judged" in *$'\n'"$name"$'\n'*) want="judged" ;; *) want="other" ;; esac
            [ "$want" = "$pass" ] || continue
            IFS=',' read -r -a ids <<<"${entry#*$'\x1f'}"
            for id in ${ids[@]+"${ids[@]}"}; do
                if run_had_started "$id" "$merged"; then
                    PRESENT_AT_MERGE="${PRESENT_AT_MERGE:+$PRESENT_AT_MERGE|||}$name"
                    break
                fi
            done
        done
    done
}

# resolve_red_checks <red-column> <mergedAt> — print the column's `|||`-joined
# entries as `name, name`. An entry `name<US>chain` has a red latest run that
# started after the merge. Walking the chain newest-first, a run whose workflow
# run was created after the merge did not exist then and is skipped; the first
# other run decides, and counts as green only if it has been re-run since (on a
# first attempt its late start is its first, so it was unfinished at the merge).
# A failed lookup keeps the red (an over-nudge, never a silent drop). With no
# run left the check is post-merge only and is dropped, unless it is required
# (merging before a required check exists is itself the escape, and
# required-absent stays silent inside the grace window and for a context it
# cannot date) or the chain ends in `!`: no Actions run had started by the
# merge, so CI may not have been created yet.
resolve_red_checks() {
    local rest="$1" merged="$2" out="" entry name tok toks verdict unbuilt rc
    while [ -n "$rest" ]; do
        entry="${rest%%'|||'*}"
        case "$rest" in *'|||'*) rest="${rest#*'|||'}" ;; *) rest="" ;; esac
        name="${entry%%$'\x1f'*}"
        if [ "$name" != "$entry" ]; then
            verdict=""
            unbuilt=0
            IFS=',' read -r -a toks <<<"${entry#*$'\x1f'}"
            for tok in "${toks[@]}"; do
                case "$tok" in
                    "="*) verdict="${tok#=}"; break ;;
                    "!") unbuilt=1; continue ;;
                esac
                rc=0
                run_at_merge "${tok%:*}" "$merged" || rc=$?
                case "$rc" in
                    0) ;;
                    1) verdict="${tok#*:}"; break ;;
                    *) verdict="R"; break ;;
                esac
            done
            if [ -z "$verdict" ]; then
                verdict="G"
                if [ "$unbuilt" -eq 1 ] || is_required_context "$name"; then
                    verdict="R"
                fi
            fi
            [ "$verdict" = "R" ] || continue
        fi
        out="${out:+$out, }$name"
    done
    printf '%s' "$out"
}

# --- Lossless merge-time snapshot ledger (PRIMARY source for trigger 1+2) -----
# docs/self-improvement/merge-snapshots.jsonl is the committed, append-only
# gate-verdict ledger written by every merge actor at the decision instant
# (docs/adr/0017-merge-time-snapshot-ledger.md). It is LOSSLESS where the live
# `statusCheckRollup` query below is provably lossy — GitHub overwrites rollup
# contexts by name on re-run, and override labels are stripped post-merge
# (merge-gates.sh). So for any in-window merged PR that HAS a ledger line (keyed
# by pr + mergeCommit), derive the escape trigger from the snapshot; fall through
# to the live query ONLY when no ledger entry exists (documented degraded
# fallback for un-instrumented / pre-ledger merges — the detector never goes
# blind). schema=1: {"pr","mergeCommit","redChecks":[...],"overrideLabels":[...]}.
SNAPSHOT_LEDGER="${SNAPSHOT_LEDGER:-docs/self-improvement/merge-snapshots.jsonl}"

# snapshot_trigger <pr> <mergeCommit> [<plan-lock-green>] — print the trigger derived from the most
# recent ledger line matching BOTH pr and mergeCommit (redChecks / overrideLabels
# non-empty, or the gates verdict GATES_SKIPPED), or nothing if no such line
# exists. A GATES_SKIPPED row is a trigger on its own: SKIP_MERGE_GATES bypassed
# the poll, so its empty redChecks means "nothing was evaluated", not "clean",
# and the row would otherwise also suppress the live fallback. Every other
# verdict — GATES_PASSED, another canonical token (merge-snapshot-append.sh
# header) or an unknown one — adds nothing and is never an error: the
# redChecks / overrideLabels parts still decide (fail open on the verdict, as
# the ledger writer is). <plan-lock-green> = 1 is the caller's evidence that
# `Plan-lock gate`, the only check plan-lock-out-of-band waives, was green: then a
# GATES_PASSED row that does not name that check red waived nothing with the
# label, and it is no trigger. redChecks alone is not enough, since a hand-run
# append writes it empty and safe-admin-merge.sh omits a waived PENDING gate.
# A BACKFILLED row (read after the merge, lossy) keeps the label. Requires jq; degrades to "no entry" (empty output)
# when jq is absent so the live fallback still runs.
snapshot_trigger() {
    local pr="$1" mc="$2"
    [ -f "$SNAPSHOT_LEDGER" ] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    jq -rj --argjson pr "$pr" --arg mc "$mc" --arg plGreen "${3:-0}" '
        select(.pr == $pr and .mergeCommit == $mc)
        | [ (if (.gates // "") == "GATES_SKIPPED"
             then "gates-skipped: merge-gate poll bypassed (SKIP_MERGE_GATES)" else empty end),
            (if (.redChecks | length) > 0 then "red-check: " + (.redChecks | join(", ")) else empty end),
            ( ($plGreen == "1" and .gates == "GATES_PASSED" and ((.redChecks // []) | index("Plan-lock gate") | not)) as $planLockGreen
              | .overrideLabels[]?
              | select((. == "plan-lock-out-of-band" and $planLockGreen) | not)
              | "override: " + .) ]
        | join("; ")
    ' "$SNAPSHOT_LEDGER" 2>/dev/null | tail -1 || true
}

# has_snapshot <pr> <mergeCommit> — is there ANY ledger line for this pr+commit?
# (distinguishes "ledger says clean" from "no ledger entry → use live fallback").
has_snapshot() {
    local pr="$1" mc="$2"
    [ -f "$SNAPSHOT_LEDGER" ] || return 1
    command -v jq >/dev/null 2>&1 || return 1
    jq -e --argjson pr "$pr" --arg mc "$mc" \
        'select(.pr == $pr and .mergeCommit == $mc)' \
        "$SNAPSHOT_LEDGER" >/dev/null 2>&1
}

# snapshot_required_contexts <pr> <mergeCommit> — print the MERGE-TIME required
# set recorded in the snapshot (one name per line), or nothing when the row is
# absent, predates the field (schema 1), or recorded [] (config read failed at
# capture — absent info, not an empty requirement). The caller falls back to the
# effective-date heuristic on empty output, so schema-1 history keeps its
# current (weaker) judgement while snapshotted merges get the lookup
# (undatable-required-context-never-fails-blocking).
snapshot_required_contexts() {
    local pr="$1" mc="$2"
    [ -f "$SNAPSHOT_LEDGER" ] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    jq -r --argjson pr "$pr" --arg mc "$mc" '
        select(.pr == $pr and .mergeCommit == $mc)
        | (.requiredContexts // [])[]
    ' "$SNAPSHOT_LEDGER" 2>/dev/null || true
}

# --- cr-context-not-green helpers (cr-gate-greens-with-no-cr-status-on-head) ---
# pr_has_cr_oob <pr> <live-labels> <mergeCommit> — true when the PR carried
# cr-out-of-band, read from the live labels OR the merge-time snapshot's
# overrideLabels (issue-sweep strips override labels off merged PRs, so the
# snapshot is the lossless record). Such a PR is the OVERRIDE trigger's case
# (a load-bearing label owes on its own), never a silent not-green escape.
pr_has_cr_oob() {
    case " $2 " in *" cr-out-of-band "*) return 0 ;; esac
    [ -n "$3" ] && [ -f "$SNAPSHOT_LEDGER" ] && command -v jq >/dev/null 2>&1 || return 1
    jq -e --argjson pr "$1" --arg mc "$3" \
        'select(.pr == $pr and .mergeCommit == $mc) | (.overrideLabels // []) | index("cr-out-of-band")' \
        "$SNAPSHOT_LEDGER" >/dev/null 2>&1
}

# pr_cr_review_exempt <pr> — true for the two PR classes the CR finding gate
# auto-passes by policy (.github/actions/cr-finding-gate): a Dependabot
# github-actions bump, and a diff ENTIRELY under docs/self-improvement/**
# (path-excluded from CodeRabbit; merge-gates.sh $selfImpOnly). REST, and fail
# CLOSED like the action: any gh error or an empty file list is NOT exempt, so
# the PR is still judged (an over-nudge, never a silent exemption).
pr_cr_review_exempt() {
    local meta login ref files
    if meta="$(gh api "repos/$REPO/pulls/$1" --jq '(.user.login // "") + " " + (.head.ref // "")' 2>/dev/null)"; then
        login="${meta%% *}"; ref="${meta#* }"
        case "$login" in
            "dependabot[bot]"|dependabot)
                case "$ref" in dependabot/github_actions/*) return 0 ;; esac ;;
        esac
    fi
    files="$(gh api --paginate "repos/$REPO/pulls/$1/files?per_page=100" --jq '.[].filename' 2>/dev/null)" || return 1
    [ -n "$files" ] || return 1
    # Here-string, not a pipe: under pipefail an early-exiting `grep -q` can
    # SIGPIPE the producer and turn a real match into a non-zero pipeline.
    grep -qv '^docs/self-improvement/' <<<"$files" && return 1  # fail-open-ok: a match means a NON-exempt path exists → not exempt; no-match falls through to the exempt return
    return 0
}

owed=()           # "PR #N — <trigger>"
warns=()          # auditable WARN lines (broken-lane downgrades — not owed escapes)
merged_commits="" # space-delimited set of mergeCommit oids seen this run (trigger 4 reuse)

# --- Trigger 1 + 2: per merged PR (checks + labels), ONE batched gh call ------
# `gh pr list --json statusCheckRollup` returns every PR's checks in a single
# API call — fast enough for a SessionStart hook (no per-PR `gh pr view` loop).
# Each row: number <TAB> mergeCommit-oid <TAB> space-joined-labels <TAB>
# CURATED-red-checks (`|||`-joined, see resolve_red_checks). The mergeCommit column lets us key the lossless
# snapshot-ledger lookup (snapshot_trigger) on pr+mergeCommit before falling
# back to the (lossy) live labels/statusCheckRollup columns.
#
# CURATION (the red-checks column) follows merge-gates.sh's GATE_FILTER so the
# escape detector and the merge gate agree on what "red" means. The red-checks
# column alone is absence-BLIND — a required check that NEVER RAN produces no
# rollup row at all, so it is neither red nor pending, and a "merged with a
# required check absent" escape emits none of the four label/red/revert/deviation
# signals. That is now covered separately by the required-ABSENT cross-check
# below (field 5 vs $reqNames), mirroring merge-gates' pre-merge $reqAbsent block
# so the same escape is caught both before and after the merge.
#   (a) dedupe to the LATEST run per context (group_by name, max startedAt) — a
#       CANCELLED concurrency twin beside a later SUCCESS for the SAME context is
#       dropped (the dominant false positive: every perf/coverage workflow sets
#       cancel-in-progress; the `…/merge` ref run cancels the PR-head run).
#   (b) require a TERMINAL verdict — CheckRun COMPLETED with conclusion in
#       FAILURE/TIMED_OUT/CANCELLED/ACTION_REQUIRED/STARTUP_FAILURE, or
#       StatusContext state FAILURE/ERROR (same set merge-gates.sh blocks on).
#       CANCELLED counts only when it survives dedupe (a) — i.e. it is the
#       LATEST run for its context with no later SUCCESS — so a CANCELLED-latest
#       meant-to-block check that native-merged is an escape (#1566), while the
#       concurrency twin stays invisible; IN_PROGRESS/QUEUED/PENDING never count.
#   (c) require BLOCKING scope — the context is in branch_protection
#       .required_contexts ($reqNames) OR its name matches the meant-to-block
#       allow-list (ALLOW_LIST_RE) and is not "advisory". An advisory / non-
#       allow-list lane can never block a merge, so its red owes no postmortem.
#   (d) skip the `All checks green (block-on-any-red)` aggregate by name (here
#       and in the required-never-terminal column) — it re-derives the verdict
#       of the OTHER checks (all-checks-green.sh), so it is not an independent
#       gate: a real red it saw is already in this column under its own name,
#       and the aggregate alone red or pending (a run the merge raced, a
#       timeout) is no escape. merge-gates.d/10-gate-filter.sh skips it too.
#   (e) skip a run that did not exist at the merge (a `pull_request: closed`
#       job, say) and judge the context by the runs that did; a non-required
#       context with none is no escape, provided some Actions run had started
#       by the merge and the rollup is under its 100-entry page (past that the
#       pre-merge run may be cut off). A start time past mergedAt is not proof,
#       since the rollup keeps only the LATEST attempt and a re-run of a
#       pre-merge run starts late too. resolve_red_checks asks for the workflow
#       run's created_at, which re-runs do not move, and its run_attempt.
# (postmortems.md 2026-06-09 PR #1046–#1072 over-report; #923 allow-list.)
#
# `gh pr list` has no mergedAt sort key, so over-fetch by its default
# createdAt-desc order, then re-sort by mergedAt and keep the most-recently
# MERGED SCAN_N. Without this, a long-lived branch created early but merged
# late falls outside a createdAt-ordered window and its escape is never seen.
FETCH_N="${POSTMORTEM_FETCH_N:-$((SCAN_N * 3))}"
# shellcheck disable=SC2016  # $c/$reqNames are jq variables, not shell expansions
JQ_ROWS='"All checks green (block-on-any-red)" as $aggregate
| (sort_by(.mergedAt) | reverse | .[0:__SCAN_N__]) | .[] | [
    (.number|tostring),
    (.mergeCommit.oid // ""),
    ([.labels[].name] | join(" ")),
    ( (__REQ_CTX__) as $reqNames
      | (.mergedAt // "") as $merged
      # A full page may have lost the pre-merge run of a context.
      | (((.statusCheckRollup // []) | length) >= 100) as $truncated
      # True when no Actions run had started by the merge.
      | ([ (.statusCheckRollup // [])[]
           | select(.__typename == "CheckRun" and (.startedAt // "") != ""
                    and .startedAt <= $merged
                    and ((.detailsUrl // "") | test("/actions/runs/[0-9]+"))) ]
         | length == 0) as $unbuilt
      | def isRed:
          (.__typename == "CheckRun" and (.status // "") == "COMPLETED"
           and ((.conclusion // "") | IN("FAILURE","TIMED_OUT","CANCELLED","ACTION_REQUIRED","STARTUP_FAILURE")))
          or
          (.__typename == "StatusContext" and ((.state // "") | IN("FAILURE","ERROR")));
        # An Actions check run that started after the merge: only these can turn
        # out to be post-merge only (see resolve_red_checks).
        def isLate:
          $merged != "" and .__typename == "CheckRun" and ((.startedAt // "") > $merged)
          and ((.detailsUrl // "") | test("/actions/runs/[0-9]+"));
        # A run that never finished is not a green one: it cannot clear a late red.
        def verdict:
          if isRed or (.__typename == "CheckRun"
                       and ((.status // "") != "COMPLETED" or .conclusion == "STALE"))
          then "R" else "G" end;
        # For a run that started by the merge: one still running then was not
        # green then, however it ended.
        def verdictAtMerge:
          if $merged != "" and .__typename == "CheckRun" and (.completedAt // "") > $merged
          then "R" else verdict end;
        [ ( (.statusCheckRollup // [])
            | group_by(if .__typename == "CheckRun" then "C " + (.name // "")
                       else "S " + (.context // "") end)
            # When the latest run is late, attach the chain newest-first:
            # `<run-id>:<R|G>` per late run, then `=<R|G>` for the newest run
            # that is not late, if any, then `!` when $unbuilt.
            | map(sort_by(.startedAt // .completedAt // .createdAt // "")
                  | reverse | . as $runs | .[0]
                  | . + { chain:
                      (if isLate and ($truncated | not) then
                         ([ $runs[] | isLate ] | index(false)) as $cut
                         | [ $runs[0:($cut // ($runs | length))][]
                             | (.detailsUrl | capture("/actions/runs/(?<id>[0-9]+)") | .id) + ":" + verdict ]
                           + (if $cut == null then [] else [ "=" + ($runs[$cut] | verdictAtMerge) ] end)
                           + (if $unbuilt then [ "!" ] else [] end)
                         | join(",")
                       else "" end) })
            | .[] )
          | (if .__typename == "CheckRun" then (.name // "") else (.context // "") end) as $n
          | .chain as $chain
          | select(
              ($n != $aggregate)
              and
              isRed
              and
              (
                ($reqNames | any(. == $n))
                or
                (($n | test("__ALLOW__"; "i")) and (($n | ascii_downcase | contains("advisory")) | not))
              )
            )
          | if $chain == "" then $n else $n + "\u001f" + $chain end
        ] | unique | join("|||") ),
    # Field 5: every context name. A name none of whose runs started by the merge
    # carries its Actions run ids (name<US>id,id) for set_present_at_merge.
    ( (.mergedAt // "") as $merged
      | [ (.statusCheckRollup // [])[]
          | { n: (if .__typename == "CheckRun" then (.name // "") else (.context // "") end),
              late: ($merged != "" and .__typename == "CheckRun" and ((.startedAt // "") > $merged)),
              id: ((.detailsUrl // "") | [ capture("/actions/runs/(?<id>[0-9]+)") | .id ] | .[0] // "") }
          | select(.n | length > 0) ]
      | group_by(.n)
      | map(if all(.[]; .late)
            then .[0].n + "\u001f" + ([ .[] | .id | select(length > 0) ] | unique | join(","))
            else .[0].n end)
      | join("|||") ),
    ( if ((.mergedAt // "") | length) == 0 then "1"
      elif (.mergedAt < "__CUTOFF__") then "1" else "0" end ),
    ( (__REQ_CTX__) as $reqNames
      | (.mergedAt // "") as $merged
      | [ ( (.statusCheckRollup // [])
            # NOTE: no apostrophes in these comments. JQ_ROWS is a single-quoted
            # shell string, so one would terminate it and silently mangle the whole
            # filter (40 bats failures, found by running them).
            #
            # Only runs that existed AT THE MERGE are evidence about the merge.
            # Without this, the latest run in a group can be a POST-merge re-run: a
            # green required run satisfies the merge, someone re-runs it, and that
            # re-run sitting QUEUED inside the grace window reads as
            # required-never-terminal — a phantom escape on a PR that merged
            # correctly. Re-runs are routine, so this fires on ordinary PRs.
            #
            # A run with NO timestamp at all is KEPT: it cannot be placed relative
            # to the merge, and dropping it would blind the detector to exactly the
            # #1964 shape it exists for. Unknown is not the same as after.
            | map(select(
                ($merged == "")
                or ((.startedAt // .createdAt // .completedAt // "") == "")
                or ((.startedAt // .createdAt // .completedAt // "") <= $merged)
              ))
            | group_by(if .__typename == "CheckRun" then "C " + (.name // "")
                       else "S " + (.context // "") end)
            | map(sort_by(.startedAt // .completedAt // .createdAt // "") | .[-1])
            | .[] )
          | (if .__typename == "CheckRun" then (.name // "") else (.context // "") end) as $n
          | select(
              ($n != $aggregate)
              and
              ($reqNames | any(. == $n))
              and
              (
                (.__typename == "CheckRun" and ((.status // "") != "COMPLETED"))
                or
                (.__typename == "StatusContext" and ((.state // "") | IN("PENDING","EXPECTED")))
              )
            )
          | $n
        ] | unique | join(", ") ),
    (.mergedAt // ""),
    # Field 9: state of the LATEST CR findings StatusContext on the head, or
    # ABSENT when the CR finding gate never posted one (cr-context-not-green).
    ( [ (.statusCheckRollup // [])[]
        | select(.__typename == "StatusContext" and ((.context // "") | startswith("CR findings"))) ]
      | sort_by(.createdAt // .startedAt // "")
      | if length == 0 then "ABSENT" else (.[-1].state // "ABSENT") end )
  ] | @tsv'
JQ_ROWS="${JQ_ROWS//__SCAN_N__/$SCAN_N}"
JQ_ROWS="${JQ_ROWS//__REQ_CTX__/$REQ_CTX_JSON}"
JQ_ROWS="${JQ_ROWS//__ALLOW__/$ALLOW_LIST_RE}"
JQ_ROWS="${JQ_ROWS//__CUTOFF__/$ABSENT_CUTOFF_ISO}"
# --- Buffer the rows before judging (required-absent-judges-history-by-todays-
# required-set, tooling P2) ---------------------------------------------------
# The loop below used to consume this stream directly, one pass. It cannot any
# more: `required-absent` needs to know WHEN each required context started
# reporting, and that is only derivable by looking across the whole window first.
# Judging a PR against TODAYS required set flags every PR that merged before a
# context was promoted — nothing was wrong with those merges — and with
# POSTMORTEM_BLOCKING_GRACE=0 that hard-fails `--blocking` at SessionStart, so a
# routine branch-protection change could wedge every new session.
#
# Buffering is bounded by SCAN_N (default small, tens of rows), so holding the
# window in memory costs nothing meaningful.
#
# FAIL LOUD, NOT CLEAN (postmortem-owed-graphql-504-reads-as-clean, tooling P1).
# The batched rollup query grows with every check context on develop and 504s at
# a large --limit; the fetch used to drop stderr + exit status, leave ROWS empty
# and report "last N merges clean" over a window it never read — hiding #2280 and
# #2286. Now the exit status + first stderr line are kept; a 5xx / timeout is
# retried at a halved --limit (60 → 30 → 15, POSTMORTEM_FETCH_RETRIES halvings);
# any other failure, or zero rows, sets FETCH_FAILED, which prints "window NOT
# scanned" on stderr, suppresses the clean line, and fails --blocking (exit 3).
ROWS=()
FETCH_FAILED=""
_fetch_limit="$FETCH_N"
_fetch_retries="${POSTMORTEM_FETCH_RETRIES:-2}"
case "$_fetch_retries" in ''|*[!0-9]*) _fetch_retries=2 ;; esac
_fetch_out=""
_fetch_err_file="$(mktemp)"
while :; do
    _fetch_rc=0
    _fetch_out="$(gh pr list --repo "$REPO" --base develop --state merged --limit "$_fetch_limit" \
            --json number,labels,mergedAt,mergeCommit,statusCheckRollup --jq "$JQ_ROWS" \
            2>"$_fetch_err_file")" || _fetch_rc=$?
    if [ "$_fetch_rc" -eq 0 ]; then
        # A smaller --limit reads fewer of the newest-CREATED PRs, so a long-lived
        # PR merged recently can drop out of the window without a trace (#2620,
        # #2642, #2659). Say so: the result below covers less than usual.
        if [ "$_fetch_limit" -lt "$FETCH_N" ]; then
            _reduced="postmortem-owed: scanned a REDUCED window (newest $_fetch_limit PRs instead of $FETCH_N, after a GitHub error) — an older PR merged recently may be missed; re-run later"
            # The SessionStart hook hands the session stdout only.
            if [ "$MODE" = nudge ]; then echo "$_reduced"; else echo "$_reduced" >&2; fi
        fi
        break
    fi
    _fetch_first_err="$(head -n 1 "$_fetch_err_file" 2>/dev/null | tr -d '\r' || true)"
    if [ "$_fetch_retries" -gt 0 ] && [ "$_fetch_limit" -gt 1 ] \
       && grep -qiE 'HTTP 5[0-9][0-9]|time[d ]*out' "$_fetch_err_file"; then
        _fetch_limit=$(( _fetch_limit / 2 ))
        _fetch_retries=$(( _fetch_retries - 1 ))
        case "$MODE" in
            list|blocking) echo "postmortem-owed: merged-PR fetch failed (${_fetch_first_err}) — retrying with --limit $_fetch_limit" >&2 ;;
        esac
        continue
    fi
    FETCH_FAILED="${_fetch_first_err:-gh pr list exited $_fetch_rc}"
    _fetch_out=""
    break
done
rm -f "$_fetch_err_file"
while IFS= read -r row; do
    [ -n "$row" ] && ROWS+=("$row")
done < <(printf '%s\n' "$_fetch_out" | tr -d '\r')
if [ -z "$FETCH_FAILED" ] && [ "${#ROWS[@]}" -eq 0 ]; then
    FETCH_FAILED="0 merged PRs returned"
fi
if [ -n "$FETCH_FAILED" ]; then
    echo "postmortem-owed: merged-PR fetch failed (${FETCH_FAILED}) — window NOT scanned" >&2
fi

# The required-context list, decoded ONCE. It is loop-invariant, and re-spawning
# jq per row put SCAN_N extra processes on a SessionStart hook path for an answer
# that never changes.
REQ_NAMES=()
if [ "$REQ_CTX_JSON" != "[]" ] && command -v jq >/dev/null 2>&1; then
    while IFS= read -r _rq; do
        _rq="${_rq%$'\r'}"   # strip a trailing CR (git-bash jq on Windows)
        [ -n "$_rq" ] && REQ_NAMES+=("$_rq")
    done < <(printf '%s\n' "$REQ_CTX_JSON" | jq -r '.[]' 2>/dev/null || true)
fi

# Field 5 → the names that existed at the merge, before anything reads it: the
# dating below, required-absent and absent-allowlisted all mean "was there at the
# merge". JUDGED_NAMES are the names those ask about: today's required set, every
# merge-time set in the ledger (an extra name costs a lookup, never a verdict)
# and the expected-present set. Built once: nearly every row has a late entry.
JUDGED_NAMES="$(
    {
        [ "${#REQ_NAMES[@]}" -eq 0 ] || printf '%s\n' "${REQ_NAMES[@]}"
        if [ -f "$SNAPSHOT_LEDGER" ] && command -v jq >/dev/null 2>&1 && \
           { [ -z "${POSTMORTEM_REQUIRED_CONTEXTS+x}" ] || [ -n "$req_ctx_raw" ]; }; then
            jq -r '(.requiredContexts // [])[]' "$SNAPSHOT_LEDGER" 2>/dev/null || true
        fi
        [ -z "$exp_present_raw" ] || printf '%s\n' "$exp_present_raw"
    } | tr -d '\r' | sed '/^$/d' | sort -u
)"
for _i in "${!ROWS[@]}"; do
    _r="${ROWS[$_i]}"
    _rest="${_r#*$'\t'}"; _rest="${_rest#*$'\t'}"; _rest="${_rest#*$'\t'}"; _rest="${_rest#*$'\t'}"
    _present="${_rest%%$'\t'*}"
    case "$_present" in *$'\x1f'*) ;; *) continue ;; esac
    _head="${_r%"$_rest"}"; _tail="${_rest#*$'\t'}"
    _merged="${_r%$'\t'*}"; _merged="${_merged##*$'\t'}"
    set_present_at_merge "$_present" "$_merged" "$JUDGED_NAMES"
    ROWS[_i]="$_head$PRESENT_AT_MERGE"$'\t'"$_tail"
done

# Earliest merge in the window at which each required context was OBSERVED
# PRESENT. A context absent from a PR that merged BEFORE that date is not an
# escape — the context did not exist (or was not yet wired) then.
declare -A REQ_FIRST_SEEN=()
for _r in "${ROWS[@]}"; do
    [ "${#REQ_NAMES[@]}" -gt 0 ] || break
    # Fields 5 (present names) and 8 (mergedAt) only — cheap re-split.
    _rest="${_r#*$'\t'}"; _rest="${_rest#*$'\t'}"; _rest="${_rest#*$'\t'}"; _rest="${_rest#*$'\t'}"
    _present="${_rest%%$'\t'*}"
    _merged="${_r%$'\t'*}"; _merged="${_merged##*$'\t'}"   # drop field 9, keep field 8
    [ -n "$_merged" ] || continue
    for _rq in "${REQ_NAMES[@]}"; do
        case "|||${_present}|||" in
            *"|||${_rq}|||"*)
                _prev="${REQ_FIRST_SEEN[$_rq]:-}"
                # ISO-8601 UTC timestamps compare correctly as strings.
                if [ -z "$_prev" ] || [ "$_merged" \< "$_prev" ]; then
                    REQ_FIRST_SEEN[$_rq]="$_merged"
                fi ;;
        esac
    done
done

# Earliest merge in the window whose head carried ANY CR findings StatusContext
# (field 9 != ABSENT). The cr-context-not-green trigger judges an ABSENT context
# only on PRs merged at/after it — so a project (or an era) without the CR
# finding gate never reads every merge as an escape.
CR_FIRST_SEEN=""
for _r in "${ROWS[@]}"; do
    _crs="${_r##*$'\t'}"
    [ "$_crs" != "ABSENT" ] || continue
    _merged="${_r%$'\t'*}"; _merged="${_merged##*$'\t'}"
    [ -n "$_merged" ] || continue
    if [ -z "$CR_FIRST_SEEN" ] || [ "$_merged" \< "$CR_FIRST_SEEN" ]; then
        CR_FIRST_SEEN="$_merged"
    fi
done

# A required context present on NO PR in the window cannot be dated, and the two
# explanations point opposite ways: it was promoted so recently nothing has run
# it yet (benign), or it never reports at all (the #1941 escape, and serious).
# Flagging it per-PR would manufacture exactly the SCAN_N-wide phantom sweep this
# fix exists to stop, so it is reported ONCE, loudly, as its own diagnostic —
# signal preserved, wedge removed.
#
# KNOWN GAP, deliberate — and CLOSED for snapshotted merges: `warns` never
# affects the exit code, so a required workflow that stops reporting on EVERY
# PR leaves `--blocking` green *when only the window heuristic is available*.
# Accepted because the alternative re-creates the SessionStart wedge, and the
# two causes are indistinguishable from the window alone. The merge-time
# required set persisted in schema-2 snapshots (merge-snapshot-append.sh
# requiredContexts) removes the ambiguity per merge — those PRs are judged by
# lookup in the loop below and flag per-PR again. This WARN and the dating
# heuristic remain the fallback for pre-schema-2 history.
REQ_UNDATABLE=""
if [ "${#ROWS[@]}" -gt 0 ] && [ "${#REQ_NAMES[@]}" -gt 0 ]; then
    for _rq in "${REQ_NAMES[@]}"; do
        if [ -z "${REQ_FIRST_SEEN[$_rq]:-}" ]; then
            REQ_UNDATABLE="${REQ_UNDATABLE:+$REQ_UNDATABLE, }$_rq"
        fi
    done
fi
if [ -n "$REQ_UNDATABLE" ]; then
    warns+=("required context(s) present on NO merged PR in the last ${SCAN_N}: ${REQ_UNDATABLE} — either just promoted (benign; re-check next sweep) or never reporting at all (the #1941 shape). Not counted as a per-PR escape: undatable, so every PR in the window would flag.")
fi

for row in "${ROWS[@]}"; do
    [ -z "$row" ] && continue
    # Split the 9-field @tsv row by tab MANUALLY (not `IFS=$'\t' read`): tab is
    # IFS-whitespace, so `read` collapses consecutive tabs and DROPS empty middle
    # fields — a row with empty labels but a real red-check ("num⇥mc⇥⇥check")
    # would shift the check into `labels` and blank `redchecks`, silently missing
    # the single most common escape (red required check, no override label).
    # Parameter expansion preserves empty fields. @tsv always emits 9 fields
    # (field 5 = the `|||`-joined PRESENT context names, for the absence checks;
    # field 6 = "1" when the merge is older than the run-creation grace window,
    # i.e. old enough to judge absence — see $ABSENT_GRACE_SECONDS;
    # field 7 = required contexts PRESENT but never terminal — see below;
    # field 8 = mergedAt, for the required-context effective-date check;
    # field 9 = latest CR findings StatusContext state or ABSENT).
    num="${row%%$'\t'*}";         row="${row#*$'\t'}"
    mergecommit="${row%%$'\t'*}"; row="${row#*$'\t'}"
    labels="${row%%$'\t'*}";      row="${row#*$'\t'}"
    redchecks="${row%%$'\t'*}";   row="${row#*$'\t'}"
    present_names="${row%%$'\t'*}";   row="${row#*$'\t'}"
    absent_judgeable="${row%%$'\t'*}"; row="${row#*$'\t'}"
    req_nonterminal="${row%%$'\t'*}";  row="${row#*$'\t'}"
    merged_at="${row%%$'\t'*}";        cr_state="${row#*$'\t'}"
    [ -z "$num" ] && continue
    [ -n "$mergecommit" ] && merged_commits="$merged_commits $mergecommit"
    has_entry "$num" && continue
    trigger=""
    # PRIMARY: lossless ledger first. If this pr+mergeCommit has a snapshot line,
    # the verdict at the merge instant is authoritative — derive the trigger from
    # it and do NOT consult the (lossy) live labels/statusCheckRollup columns.
    if [ -n "$mergecommit" ] && has_snapshot "$num" "$mergecommit"; then
        # The snapshot is the lossless merge-instant authority — take its trigger
        # verbatim and do NOT moot-filter it. The moot-filter consults the LOSSY
        # live rollup, which can read SUCCESS for a check that was red at merge but
        # healed on a post-merge re-run; re-judging a snapshotted override against
        # that would silently DROP a real load-bearing override (false negative —
        # the worse direction for an escape detector). As of the watcher's
        # GATE_SNAPSHOT capture (mandatory-merge-snapshot-on-override-merge,
        # 2026-06-13), an override merge records the bypassed checks IN the snapshot
        # (redChecks names them; a clean merge leaves redChecks=[]), so snapshot_trigger
        # emits a "red-check: <names>" part only when the override was load-bearing —
        # the snapshot self-distinguishes moot from load-bearing without consulting
        # the lossy live rollup. The override-label part still flags regardless (a
        # bypass owes a postmortem); the red-check part adds WHAT it bypassed.
        trigger="$(snapshot_trigger "$num" "$mergecommit")"
        case "$trigger" in
            *"override: plan-lock-out-of-band"*)
                # The gate does not run on label events, so its live conclusion is
                # evidence about the merge.
                if [ "$(gate_conclusion "$num" '^Plan-lock gate$')" = "SUCCESS" ]; then
                    trigger="$(snapshot_trigger "$num" "$mergecommit" 1)"
                fi ;;
        esac
    else
        # FALLBACK (documented degraded path): no ledger entry (un-instrumented /
        # pre-ledger merge) → derive from the live (curated) query, then drop moot
        # (non-load-bearing) override parts (the live rollup is the same in-time
        # source the label decision was made against, so moot-filtering here is
        # self-consistent). Keeps red-checks + load-bearing overrides.
        redchecks="$(resolve_red_checks "$redchecks" "$merged_at")"
        [ -n "$redchecks" ] && trigger="red-check: ${redchecks}"
        if [ -n "$OVERRIDE_LABELS" ] && [ -n "$labels" ]; then
            for lbl in $OVERRIDE_LABELS; do
                case " $labels " in
                    *" $lbl "*) trigger="${trigger:+$trigger; }override: $lbl" ;;
                esac
            done
        fi
        case "$trigger" in
            *"override: cr-out-of-band"*|*"red-check: "*"CR findings"*)
                # Looked up here, not in the subshells below, so it is read once.
                cr_ruling_at_merge "$num" "$merged_at"
                trigger="$(cr_red_at_merge "$trigger")"
                case "$CR_RULING" in SUCCESS|OVERRIDDEN) cr_state="" ;; esac ;;   # settled here
        esac
        [ -n "$trigger" ] && trigger="$(filter_moot_overrides "$num" "$trigger" "$merged_at")"
    fi
    # Broken-lane downgrade (bucket-lane-status-broken-sentinel-auditable, PR-3):
    # a block-scope lane whose harness is DEAD reports RED but is not a regression
    # (status=broken passed=0 failed=N). When the trigger's red-check part is
    # ENTIRELY known-broken lanes (no real red, no override), it is an auditable
    # WARN — the harness needs fixing; nothing merged past a real gate. Emit a WARN
    # line (never silently dropped) and do NOT count it as an owed escape.
    if [ -n "$trigger" ] && is_broken_lane "$trigger"; then
        warns+=("PR #$num — broken-lane (auditable WARN, not an escape): $trigger")
        trigger=""
    fi
    # Required-context ABSENT cross-check (required-check-that-never-reports-is-
    # invisible, infra P1; admin-merge-past-absent-checks-undetected, process P1).
    # Every name in branch_protection.required_contexts MUST appear on a merged
    # PR's rollup: the always-report invariant
    # (docs/agent-rules/ci-required-check-pattern.md) forbids a workflow-level
    # `on.pull_request.paths:` filter on any required check precisely so absence is
    # never legitimate — a required context missing from the rollup means it never
    # reported, and the PR merged past it. That escape emits NO red check, NO
    # override label and NO revert, so it is invisible to every other trigger here;
    # it is exactly how #1941 (`--admin` merge past 22 absent contexts) and
    # #1972-#1974 (merged with zero workflow runs) read as "clean" to this script.
    # Runs on BOTH the snapshot and live paths — a snapshot records the merge-instant
    # red set, not rollup MEMBERSHIP, so absence is only ever observable here.
    # Gated on $absent_judgeable so a merge still inside the run-creation lag window
    # is deferred to the next sweep rather than false-flagged (see
    # $ABSENT_GRACE_SECONDS). Fail-closed: jq absent → REQ_CTX_JSON is '[]' → inert,
    # same degradation as the required-by-name red scope above.
    # MERGE-TIME REQUIRED SET, when the snapshot carries one (schema 2 —
    # undatable-required-context-never-fails-blocking): "was this context
    # required when THIS PR merged?" answered by lookup, so the effective-date
    # heuristic and its undatable WARN-only carve-out don't apply — a context
    # that stops reporting flags per-PR again, with zero promotion-wedge risk
    # (a context absent from the merge-time set is simply not judged). The
    # creation-lag grace ($absent_judgeable) still gates: lag is about run
    # creation, not about which set to judge against. Empty output (no row /
    # schema 1 / recorded-[]) falls back to the effective-date path below.
    # The set-but-EMPTY POSTMORTEM_REQUIRED_CONTEXTS opt-out (header § Test
    # seams: "inert required-by-name scope") disables required-absent judging
    # as a whole, so it must gate the snapshot lookup too — otherwise a
    # schema-2 row silently re-enables the detector the operator explicitly
    # turned off. A NON-empty override only pins today's set; the merge-time
    # snapshot still takes precedence for the PRs it covers.
    snap_req_set=""
    if [ "$absent_judgeable" = "1" ] && command -v jq >/dev/null 2>&1 && \
       { [ -z "${POSTMORTEM_REQUIRED_CONTEXTS+x}" ] || [ -n "$req_ctx_raw" ]; }; then
        snap_req_set="$(snapshot_required_contexts "$num" "$mergecommit")"
    fi
    if [ -n "$snap_req_set" ]; then
        req_absent_names=""
        while IFS= read -r reqname; do
            reqname="${reqname%$'\r'}"
            [ -z "$reqname" ] && continue
            case "|||${present_names}|||" in
                *"|||${reqname}|||"*) ;;   # present (any state — absence is the signal)
                *) req_absent_names="${req_absent_names:+$req_absent_names, }$reqname" ;;
            esac
        done <<< "$snap_req_set"
        if [ -n "$req_absent_names" ]; then
            trigger="${trigger:+$trigger; }required-absent: ${req_absent_names} [merge-time set]"
        fi
    elif [ "$absent_judgeable" = "1" ] && [ "$REQ_CTX_JSON" != "[]" ] && command -v jq >/dev/null 2>&1; then
        req_absent_names=""
        while IFS= read -r reqname; do
            reqname="${reqname%$'\r'}"   # strip a trailing CR (git-bash jq on Windows)
            [ -z "$reqname" ] && continue
            # EFFECTIVE-DATE GATE (required-absent-judges-history-by-todays-
            # required-set). $REQ_CTX_JSON is TODAYs required set, applied
            # uniformly to every PR in the window. A context promoted after this
            # PR merged is absent from its rollup BY DESIGN — nothing was wrong
            # with the merge — but absence alone cannot tell that apart from a
            # genuine escape.
            #
            # EXCEPT when the rollup is EMPTY. "Nothing reported at all" cannot be
            # explained by a late promotion: had the context merely been added
            # since, the OTHER required contexts would still be sitting in the
            # rollup. An empty rollup is the #1941 / #1972-#1974 shape (merged with
            # zero workflow runs) and stays unconditionally flagged — dating is
            # irrelevant when the answer is "no check of any kind ran".
            if [ -n "$present_names" ]; then
                _first_seen="${REQ_FIRST_SEEN[$reqname]:-}"
                # Never observed anywhere in the window: undatable. Reported once,
                # above, rather than manufacturing SCAN_N identical flags here.
                if [ -z "$_first_seen" ]; then continue; fi
                # Merged before the context was first observed reporting: the
                # context did not exist yet. Not an escape.
                if [ -n "$merged_at" ] && [ "$merged_at" \< "$_first_seen" ]; then continue; fi
            fi
            case "|||${present_names}|||" in
                *"|||${reqname}|||"*) ;;   # present (any state — absence is the signal)
                *) req_absent_names="${req_absent_names:+$req_absent_names, }$reqname" ;;
            esac
        done < <(printf '%s\n' "$REQ_CTX_JSON" | jq -r '.[]' 2>/dev/null || true)
        if [ -n "$req_absent_names" ]; then
            trigger="${trigger:+$trigger; }required-absent: ${req_absent_names}"
        fi
    fi
    # Required-context NEVER-TERMINAL cross-check — the OTHER half of the same hole
    # (required-check-that-never-reports-is-invisible, infra P1; #1964's actual shape).
    # A required context can be PRESENT in the rollup and still never have reported:
    # #1964 merged with ten contexts non-green, six of them still `queued`. That is
    # invisible to every signal here — the absent check above sees it as present, and
    # the red-check curation deliberately requires a TERMINAL verdict, so a run stuck
    # in QUEUED/IN_PROGRESS is neither. The merge went past a check that never produced
    # a conclusion, which is the same escape as absence wearing a different mask.
    #
    # Judged only outside the grace window, where it becomes unambiguous: a check that
    # was merely mid-flight at merge reaches a terminal state within minutes, so one
    # still non-terminal an hour later never finished at all. That is why this needs no
    # timing heuristic of its own — it reuses $absent_judgeable and reads a fact, not a
    # guess. (The infra entry proposed a head_sha-mismatch probe for #1964 instead;
    # that does not fit the mechanism — the rollup is fetched via `commits(last: 1)`,
    # so it is scoped to the PR's current head by construction and a foreign-sha run
    # cannot appear in it. Non-terminality is the property that actually distinguishes
    # the #1964 rollup from a healthy one.)
    if [ "$absent_judgeable" = "1" ] && [ -n "$req_nonterminal" ]; then
        trigger="${trigger:+$trigger; }required-never-terminal: ${req_nonterminal}"
    fi
    # Absence-present cross-check (merge-gate-absence-blind-nonrequired-allowlist,
    # PR-3): an allow-listed NON-required check that is configured to always run on
    # develop PRs but is ABSENT from this merged PR's rollup self-disabled the gate
    # (e.g. a PR that deleted its own gating workflow). The live curated path is
    # absence-BLIND for these (only $reqAbsent covers REQUIRED contexts). Cross-check
    # each EXPECTED_PRESENT name against the PR's present-context list (field 5);
    # flag any missing one fail-closed. Skipped on the snapshot path (a snapshot
    # records the merge-instant verdict, not the live rollup membership).
    if [ "$EXPECTED_PRESENT_JSON" != "[]" ] && command -v jq >/dev/null 2>&1; then
        absent_names=""
        while IFS= read -r exp; do
            exp="${exp%$'\r'}"   # strip a trailing CR (git-bash jq output on Windows)
            [ -z "$exp" ] && continue
            # present_names is the `|||`-joined live rollup context names.
            case "|||${present_names}|||" in
                *"|||${exp}|||"*) ;;   # present
                *) absent_names="${absent_names:+$absent_names, }$exp" ;;
            esac
        done < <(printf '%s\n' "$EXPECTED_PRESENT_JSON" | jq -r '.[]' 2>/dev/null || true)
        if [ -n "$absent_names" ]; then
            trigger="${trigger:+$trigger; }absent-allowlisted: ${absent_names}"
        fi
    fi
    # cr-context-not-green (cr-gate-greens-with-no-cr-status-on-head, item 4):
    # the CR finding gate's `CR findings …` StatusContext is how the repo proves a
    # head was reviewed, yet 136 PRs merged with it never green — PENDING (CR
    # never reported), FAILURE, or absent — and none was filed as an escape: a
    # PENDING StatusContext is neither terminal-red (trigger 1) nor required by
    # name (it is posted by the required `CR finding gate` job, which itself
    # goes green), and the poller's grace expiry greens a silent CR. Flag the
    # LATEST state when it is not SUCCESS, unless the PR carried cr-out-of-band
    # (the override trigger owns that case) or is CR-exempt by policy
    # (Dependabot actions bump / self-improvement-only diff). ABSENT is judged
    # only once the merge is past the run-creation grace and the gate is known to
    # be live (some PR in the window carried the context, merged no later than
    # this one). A FAILURE trigger 1 already named is not repeated. Lossy in the
    # safe direction only: a post-merge re-run that greens the context hides it.
    # The opposite re-run — the gate posting PENDING after the merge, when the
    # labels come off — is settled by the status history (cr_ruling_at_merge): a
    # head that was green at the merge owes nothing, and one the waiver greened
    # owes for the waiver, which nothing else records once the label is gone.
    cr_part=""
    case "$cr_state" in
        SUCCESS|"") ;;
        ABSENT)
            if [ "$absent_judgeable" = "1" ] && [ -n "$CR_FIRST_SEEN" ] && [ -n "$merged_at" ] \
               && ! [ "$merged_at" \< "$CR_FIRST_SEEN" ]; then
                cr_part="cr-context-not-green: absent"
            fi ;;
        *) cr_part="cr-context-not-green: $cr_state" ;;
    esac
    case "$trigger" in *"red-check: "*"CR findings"*) cr_part="" ;; esac
    if [ -n "$cr_part" ] && ! pr_has_cr_oob "$num" "$labels" "$mergecommit" \
       && ! pr_cr_review_exempt "$num"; then
        if [ "$cr_state" != "ABSENT" ]; then
            cr_ruling_at_merge "$num" "$merged_at"
            case "$CR_RULING" in
                SUCCESS)    cr_part="" ;;
                OVERRIDDEN) cr_part="override: cr-out-of-band (label removed after the merge)" ;;
                ABSENT)     cr_part="cr-context-not-green: absent" ;;
                UNKNOWN)    ;;   # unreadable: keep what the rollup said
                *)          cr_part="cr-context-not-green: $CR_RULING" ;;
            esac
        fi
        [ -n "$cr_part" ] && trigger="${trigger:+$trigger; }$cr_part"
    fi
    # De-noise: Core-cpp-scoped trigger(s) on a PR that touched no Core cpp = false
    # escape. A trigger carrying the cr-out-of-band part is dropped only when the
    # required `CR findings` gate actually RULED green — evidence, not diff scope
    # (the label is also the only exit from a wedged required gate, where scope is
    # irrelevant; #1948). Evidence source: a snapshot that names a bypassed-RED gate
    # carries a red-check part that already breaks the shape match above (kept), so
    # the triggers reaching this test are redChecks=[] snapshots and live fallbacks —
    # for those the head's status history, bounded to the merge, is the evidence
    # (cr_waiver_is_moot). A green the waiver itself posted is not one.
    if [ -n "$trigger" ] && core_scoped_only_trigger "$trigger" && ! pr_touches_core_cpp "$num"; then
        case "$trigger" in
            *"override: cr-out-of-band"*)
                cr_waiver_is_moot "$num" "$merged_at" && continue ;;
            *)
                continue ;;
        esac
    fi
    [ -n "$trigger" ] && owed+=("PR #$num — $trigger")
done

# --- Trigger 3: Revert commits on develop ------------------------------------
while IFS= read -r line; do
    [ -z "$line" ] && continue
    sha="${line%% *}"
    subject="${line#* }"
    # `git log --grep='^Revert'` matches the pattern against EVERY line of the
    # message (multiline `^`), so a commit whose *body* merely says "Reverts the
    # index row …" / "Reverted the read-only widget …" is a false positive (seen:
    # #512, #199 — feature/docs PRs with revert prose). A genuine revert commit
    # has a SUBJECT of the form `Revert "<original subject>"` (git revert default).
    # Gate on the subject so prose mentions don't manufacture phantom postmortems.
    case "$subject" in
        Revert\ \"*) : ;;
        *) continue ;;
    esac
    # Try to map to a PR number in the commit subject ("(#N)"); else use sha.
    prnum="$(printf '%s' "$line" | grep -oE '#[0-9]+' | head -1 | tr -d '#' || true)"
    if [ -n "$prnum" ]; then
        has_entry "$prnum" && continue
        owed+=("PR #$prnum — revert: $sha")
    else
        has_sha_entry "$sha" && continue
        owed+=("commit $sha — revert (no PR ref)")
    fi
done < <(git log origin/develop --grep='^Revert' --since='30 days ago' \
            --format='%h %s' 2>/dev/null | tr -d '\r' || true)

# --- Trigger 4: PR-less direct pushes to develop -----------------------------
# A commit on develop with no `(#N)` subject suffix that no merged PR backs
# (`commits/{sha}/pulls == 0`) is a direct push — it bypassed review AND every
# required check, writing no PR + no snapshot, so triggers 1+2 never see it
# (postmortems.md 2026-06-07 direct-push 93c63d0f). The `(#N)`-suffix test is a
# cheap git-log prefilter; the per-sha pulls confirmation is what actually
# distinguishes a direct push from a squash-merge with a non-standard subject
# (NOTE: `commits/{sha}/pulls` is the GitHub associated-PR endpoint — strictly
# more precise than the backlog's suggested `gh pr list --search <sha>`, which
# false-matches any PR merely mentioning the sha). Window-bounded
# (POSTMORTEM_DIRECTPUSH_SINCE, default 7 days) because this repo carries many
# historical direct pushes; a 30-day scan would flood the nudge. A sha already in
# the merged-PR set (trigger 1 fetch) skips the gh call (PR-backed by construction).
DIRECTPUSH_SINCE="${POSTMORTEM_DIRECTPUSH_SINCE:-7 days ago}"
DIRECTPUSH_MAX="${POSTMORTEM_DIRECTPUSH_MAX:-40}"
dp_confirmed=0
dp_seen=0
while IFS=$'\t' read -r sha subject; do
    [ -z "$sha" ] && continue
    # Normal squash-merge subjects end with "(#N)" → not a direct push.
    grep -qE '\(#[0-9]+\)' <<<"$subject" && continue
    # Already flagged this run (e.g. a direct-pushed revert caught by trigger 3)?
    case " ${owed[*]-} " in *" commit $sha "*) continue ;; esac
    has_sha_entry "$sha" && continue
    # Cheap path: sha is a known mergeCommit from the trigger-1 fetch → PR-backed.
    # git log gives a SHORT %h; gh pr list gives the FULL 40-char oid — match by
    # prefix (no trailing space in the glob) so the short sha matches the full oid.
    case " $merged_commits " in *" $sha"*) continue ;; esac
    dp_seen=$((dp_seen + 1))
    if [ "$dp_seen" -gt "$DIRECTPUSH_MAX" ]; then
        echo "postmortem-owed: trigger-4 suspect cap ($DIRECTPUSH_MAX) reached; older direct-push candidates not confirmed this run (raise POSTMORTEM_DIRECTPUSH_MAX or narrow POSTMORTEM_DIRECTPUSH_SINCE)." >&2
        break
    fi
    # Confirm not PR-backed. On a gh error (count "?") flag conservatively — a
    # no-(#N) develop commit is rare and a direct push is the highest-trust
    # escape, so over-nudging a rare ambiguous case beats missing a real one.
    cnt="$(gh api "repos/$REPO/commits/$sha/pulls" --jq 'length' 2>/dev/null || echo '?')"
    if [ "$cnt" = "0" ] || [ "$cnt" = "?" ]; then
        owed+=("commit $sha — direct push (no PR/CI/CR)")
        dp_confirmed=$((dp_confirmed + 1))
    fi
done < <(git log origin/develop --no-merges --since="$DIRECTPUSH_SINCE" \
            --format='%h%x09%s' 2>/dev/null | tr -d '\r' || true)

# --- Emit --------------------------------------------------------------------
# Auditable WARNs (broken-lane downgrades) go to stderr ALWAYS — they are never an
# owed escape but must never be silently dropped (bucket-lane-status-broken-
# sentinel-auditable). They do NOT affect the owed exit-state.
if [ "${#warns[@]}" -gt 0 ]; then
    for w in "${warns[@]}"; do
        echo "postmortem-owed: WARN — $w" >&2
    done
fi

if [ "${#owed[@]}" -eq 0 ] && [ -n "$FETCH_FAILED" ]; then
    # Nothing owed from triggers 3+4, but triggers 1+2 never read the window:
    # that is NOT a clean result. The NOT-scanned line was already printed at
    # the fetch; --blocking must not pass a window it never scanned.
    if [ "$MODE" = "blocking" ]; then
        echo "postmortem-owed: merged-PR window NOT scanned — blocking (cannot assert the window is clean)." >&2
        exit 3
    fi
    exit 0
fi

if [ "${#owed[@]}" -eq 0 ]; then
    # Qualify the CLEAN result specifically (gate-tooling-run-from-stale-session-
    # branch, process P1). "no gate escapes owed" from a checkout running months-old
    # detector logic is a false GREEN — the exact reading that let #1941 pass as
    # clean — and unlike a stale BLOCK nobody re-examines it. Advisory: never
    # changes the exit code, and silent unless the logic is verifiably behind.
    # warn_if_script_stale comes from lib/script-freshness.sh via the merge-gates.sh
    # source above; guarded so an older/partial checkout degrades rather than errors.
    # The declared paths are this script's own (layer) files, so they resolve in
    # its own tree — cwd is the HOST (PROJECT_ROOT), where after the flip they do
    # not exist and the check would fall silent as `unverifiable`.
    if command -v warn_if_script_stale >/dev/null 2>&1; then
        case "$MODE" in
            list|blocking)
                SCRIPT_FRESHNESS_ROOT_HINT="$SCRIPT_DIR" \
                warn_if_script_stale "postmortem-owed detector logic" \
                    "agents/scripts/core/postmortem-owed.sh" \
                    "agents/scripts/core/lib/script-freshness.sh"
                ;;
        esac
    fi
    case "$MODE" in
        list|blocking) echo "postmortem-owed: no gate escapes owed a postmortem (last ${#ROWS[@]} merges clean)." ;;
    esac
    exit 0
fi

if [ "$MODE" = "nudge" ]; then
    echo "## === postmortem owed (${#owed[@]}) ==="
    echo "Gate escape(s) detected on recent develop merges. Each owes a blameless"
    echo "postmortem (the \`gate-escape-postmortem\` skill) whose mandatory"
    echo "\`### Preventing gate\` field files a new gate into the self-improvement loop:"
    for o in "${owed[@]}"; do echo "  - $o"; done
    exit 0
fi

# --list / --blocking share the plain-line output.
for o in "${owed[@]}"; do echo "postmortem owed: $o"; done

if [ "$MODE" = "blocking" ] && [ "${#owed[@]}" -gt "$BLOCKING_GRACE" ]; then
    echo "postmortem-owed: ${#owed[@]} escape(s) owed a postmortem exceeds grace ($BLOCKING_GRACE) — blocking." >&2
    exit 1
fi
if [ "$MODE" = "blocking" ] && [ -n "$FETCH_FAILED" ]; then
    echo "postmortem-owed: merged-PR window NOT scanned — blocking (cannot assert the window is clean)." >&2
    exit 3
fi
exit 0
