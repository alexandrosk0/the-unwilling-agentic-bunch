#!/usr/bin/env bash
# agents/scripts/core/merge-gates.d/10-gate-filter.sh
# ----------------------------------------------------------------------------
# The one GATE_FILTER jq program — the field projection run by standalone
# `jq -f` (or by `gh api graphql --jq` when jq is absent)
# that turns the GraphQL response into the fixed-order field stream the poll
# loop reads with `mapfile`. Relocated VERBATIM from merge-gates.sh (the former
# in-function `GATE_FILTER='...'` literal) into a single-quoted global so the
# entry point copies it byte-for-byte (no command-substitution newline trim).
# The three placeholders (__ORCH_USER__, __REQUIRED_CONTEXTS__,
# __BLOCK_ALLOWLIST_RE__) stay UNsubstituted here; poll_merge_gates splices them
# after copying, exactly as before. Field-order map lives at the poll loop's
# `local GATE_FILTER` comment. No logic change — pure relocation (bats is the net).
# ----------------------------------------------------------------------------

# _MG_JQ_DISPOSITION_DEF — the ONE reader for every override disposition trail
# (cr-disposition, plan-lock-disposition): a `<prefix>:<reason>` label, or a
# `<prefix>:<reason>` marker LINE in the PR body. Prepended to the gate filter
# below and to safe-admin-merge.sh's jq programs, so the poller and the admin
# path accept exactly the same attestations. A marker counts only when:
#   * it starts its line (leading blanks and a `-`/`*` list bullet are
#     tolerated) — prose or a quoted error text that merely mentions the prefix
#     does not attest anything;
#   * it sits outside an HTML comment (a template placeholder never counts);
#   * its reason, on that same line, is non-empty and does not start with `<`:
#     pasting the playbook placeholder or the gate's own error text
#     (`plan-lock-disposition:<reason>`) is not a reason.
# A label's reason must start right after the colon, neither blank nor `<`.
# The body is split into lines before the match, so a blank marker never
# borrows the next line as its reason. The host's CR finding gate applies the
# same rule. disposition_reasons() returns the accepted reasons themselves
# (label suffixes first, then body-marker remainders), so a caller can check
# WHAT a trail names (the plan-lock slug check); disposition() is "any reason
# accepted" over the same reader, and planlock_disposition_subjects() is the
# SUBJECT of each plan-lock reason (the slug list it opens with, cut at the
# first spaced dash, `:` or `(`), control-free and space-joined: the input
# every merge actor hands to _mg_planlock_slug_report. Control characters
# (C0 and C1, spelled out: RE2's [[:cntrl:]] is ASCII-only) and Unicode spaces
# such as a no-break space are folded to ASCII before the cut, and the cut's
# separator class is ASCII, so Oniguruma jq and gh's RE2-based gojq cut a
# reason the same way. Only the subject names
# a slug, so a path or word in the why-part of one slug's line (`... touches
# docs/plans/INDEX.md`) never names a lock called `docs`. (NB: no apostrophes
# in these single-quoted jq strings.)
# shellcheck disable=SC2016  # single-quoted jq literal — $-refs are jq vars, not bash
_MG_JQ_DISPOSITION_DEF='
def disposition_reasons($labels; $body; $prefix):
  def _reason_filled:
    gsub("^[[:space:]]+|[[:space:]]+$"; "") as $r
    | ($r | length) > 0 and ($r | startswith("<") | not);
  ("^[[:blank:]]*([-*][[:blank:]]+)?" + $prefix + ":") as $lead
  | [ ($labels[] | select(startswith($prefix + ":"))
       | .[(($prefix | length) + 1):] | select(test("^[^[:space:]<]"))),
      (($body // "")
       | gsub("<!--[\\s\\S]*?-->"; "") | gsub("<!--[\\s\\S]*$"; "")
       | splits("\r?\n")
       | select(test($lead; "i")) | sub($lead; ""; "i") | select(_reason_filled)) ];
def disposition($labels; $body; $prefix):
  disposition_reasons($labels; $body; $prefix) | length > 0;
def planlock_disposition_subjects($labels; $body):
  disposition_reasons($labels; $body; "plan-lock-disposition")
  | map(gsub("[[:cntrl:]\u0080-\u009f]"; " ")
        | gsub("[\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]"; " ")
        | sub("([ \t]+(\u2014|\u2013|--?)[ \t]|[:(]).*$"; ""))
  | join(" ");
'

# shellcheck disable=SC2016  # single-quoted jq literal — $-refs are jq vars, not bash
_MG_GATE_FILTER_TEMPLATE="$_MG_JQ_DISPOSITION_DEF"'
.data.repository.pullRequest as $pr
| ($pr.headRefOid // "") as $sha
| ([$pr.labels.nodes[]?.name]) as $labels
# selfImpOnly — TRUE iff the PR diff is ENTIRELY under docs/self-improvement/**
# (the self-improvement backlog / postmortem ledger). Such a PR auto-skips the
# CR + Bugbot gates (user ask 2026-06-20; plan self-improvement-pr-review-exemption).
# Fail-safe to FALSE on any uncertainty: an empty file list (length 0, the vacuous
# all() guarded out), a >100-file page (pageInfo.hasNextPage, cannot see every
# path), or absent files (legacy fixtures) all yield FALSE for full gates. Computed
# here; consumed by the Bugbot bucket + the CR belt-and-suspenders downgrade below.
# (NB: no apostrophes in this single-quoted jq filter string.)
| (($pr.files.nodes // []) | map(.path)) as $changedPaths
| (($pr.files.pageInfo.hasNextPage // false)) as $filesOverflow
| (($changedPaths | length) > 0
   and ($filesOverflow | not)
   and ($changedPaths | all(startswith("docs/self-improvement/")))) as $selfImpOnly
# dependabotActionsBump — Dependabot author AND a dependabot/github_actions/*
# head (the cr-finding-gate action scope): the one silent-CR shape that still
# passes at grace expiry, since CR never reviews bot PRs.
| (((($pr.author.login) // "") | IN("dependabot", "dependabot[bot]"))
   and ((($pr.headRefName) // "") | startswith("dependabot/github_actions/"))) as $dependabotActionsBump
| ($labels | any(. == "tests-out-of-band")) as $tests
| ($labels | any(. == "perf-out-of-band")) as $perf
| ($labels | any(. == "intent-out-of-band")) as $intent
| ($labels | any(. == "plan-lock-out-of-band")) as $planlock
| ($labels | any(. == "cr-out-of-band")) as $cr
# Stale-override guard inputs (merge-pipeline-01): the latest LabeledEvent
# createdAt per LABEL-REACTIVE override label. tests-/perf-out-of-band guard
# workflows that read labels LIVE and re-run on `labeled` (coverage-gate.yml,
# perf-pr-fast.yml) — a failing run that COMPLETED before the label landed was
# evaluated under a different label-world, so its FAIL must not be downgraded;
# the labeled-triggered re-run (guaranteed by the workflow trigger) supersedes
# it within minutes and the poll simply defers until then. intent-/plan-lock-
# out-of-band are deliberately EXEMPT: their workflows are label-blind and have
# no `labeled` trigger, so the pre-label red is exactly as accurate post-label
# (the gate-side downgrade IS the dismissal mechanism, not a claim the run
# would now pass) and a freshness demand would wedge the gate until an
# unrelated push.
# Missing-timestamp semantics are TWO distinct cases:
#  * timeline field ABSENT (legacy fixture / pre-guard caller): "" label-time,
#    "anything >= empty" is true — pre-guard behaviour preserved.
#  * timeline PRESENT but no application event for an ACTIVE label (the
#    `last:100` window truncated it away — >100 label events landed after the
#    application): FAIL CLOSED with a far-future sentinel, refusing the
#    downgrade. An un-timestampable active override must not waive a red run
#    (CR #2033 finding); the operator escape is the same as any stale
#    override — a fresh run or re-apply after the noise subsides.
| ([$pr.timelineItems.nodes[]? | select((.label.name // "") != "")]) as $labelEvents
| (($pr.timelineItems // null) != null) as $timelineKnown
| ((([$labelEvents[] | select(.label.name == "tests-out-of-band") | (.createdAt // "")] | sort | last) // "")
   | if $timelineKnown and . == "" then "9999-12-31T23:59:59Z" else . end) as $testsAt
| ((([$labelEvents[] | select(.label.name == "perf-out-of-band") | (.createdAt // "")] | sort | last) // "")
   | if $timelineKnown and . == "" then "9999-12-31T23:59:59Z" else . end) as $perfAt
# crDisposition — an explicit operator attestation supplied EITHER as a label
# prefixed `cr-disposition:` (e.g. `cr-disposition:rate-limit-acked`) OR as a
# grep-able `cr-disposition:<reason>` marker line in the PR BODY. Whenever
# `cr-out-of-band` would downgrade a CR block, this disposition is REQUIRED —
# `cr-out-of-band` alone is NOT honoured (PR-3 cr-out-of-band-disposition-trail,
# generalising the PR-2 cr-rate-limit-code-pr-auto-pause requirement to EVERY
# cr-out-of-band downgrade): it proves the operator consciously waived CR review
# with a recorded reason rather than reflexively slapping a generic override on.
# Body match: a `cr-disposition:<reason>` line outside an HTML comment with a
# filled-in reason — the shared disposition() reader (_MG_JQ_DISPOSITION_DEF).
# (NB: no apostrophes in this single-quoted jq filter string.)
| disposition($labels; $pr.body; "cr-disposition") as $crdisposition
# planlockdisposition — the same trail, required by plan-lock-out-of-band
# (process 2026-09-12): the label ALONE no longer downgrades a red Plan-lock gate.
| disposition($labels; $pr.body; "plan-lock-disposition") as $planlockdisposition
| ($labels | any(. == "bugbot-out-of-band")) as $bb
# Dedup key is (check-suite createdAt, startedAt), NOT startedAt alone. A rerun
# stays in one check suite, so old-FAILURE/new-SUCCESS ties on the first key and
# falls through to startedAt (the rerun-to-green case this dedup exists for). But
# two DIFFERENT runs publishing one check name — a push or body edit superseding
# an in-flight run, whose concurrency group cancels the elder — order by suite
# age, which tracks what the GitHub required-check evaluation reads: the newest
# run. Ordering those by startedAt instead reported green on a PR that GitHub then
# refused to merge (`405 ... is cancelled`, PR #2071).
# Deliberately NOT workflowRun.databaseId: GitHub types it `Int` (signed 32-bit)
# and live run ids are ~15x past that ceiling, so the query would error and the
# gate would return GH_API_DOWN — failing closed on every merge. A DateTime sorts
# identically with no integer. Contexts with no checkSuite tie at "" and order by
# startedAt exactly as before.
| ((($pr.commits.nodes[0].commit.statusCheckRollup.contexts.nodes) // [])
   | map(. + {_k: (if .__typename == "CheckRun" then ["CheckRun", (.name // "")]
                   else ["StatusContext", (.context // "")] end),
              _r: (.checkSuite.createdAt // "")})
   | group_by(._k) | map(sort_by([._r, (.startedAt // "")]) | .[-1])
   | map(del(._k, ._r))) as $ctxAll
# The All-checks-green aggregate re-derives THIS verdict for native auto-merge;
# counting it would only add a verdict that lags the checks it reads, so skip it.
# It is a commit status; heads from before that carry a check run of the same name.
| ([$ctxAll[] | select((if .__typename == "CheckRun" then .name else .context end) != "All checks green (block-on-any-red)")]) as $ctx
# $dupMasked — check NAMES where the dedup above discarded a BLOCKING context
# from a DIFFERENT check suite than the one it kept. With the suite-aware key the
# kept context matches what GitHub evaluates, so this is not a gate failure; it is
# the shape that made PR #2071 unmergeable while every check read green, and it is
# invisible once the collapse has run. Naming it puts the reason for a possible
# `405 ... is cancelled` on screen BEFORE the merge is attempted, instead of
# leaving an operator or an autonomous loop with no red check to point at.
# Cross-suite ONLY: a rerun stays in one suite, so old-FAILURE/new-SUCCESS is the
# normal healthy path and must stay silent — warning on it would fire for every PR
# ever fixed by a rerun. Winner-blocking cases are excluded too: the gate already
# blocks on those, so a warning adds nothing.
# The discarded twin must itself be BLOCKING, under the same predicate $failing
# uses below (required, or name-matched and not advisory-named). An advisory
# check cannot fail the gate and cannot produce a 405, so naming one here would
# be a warning about something that can never bite.
# The aggregate is dropped here too, as in $ctx above: every newer event cancels
# its older run, and the resulting re-run warning would name a check this gate
# never reads.
| ((($pr.commits.nodes[0].commit.statusCheckRollup.contexts.nodes) // [])
   | map(select(.__typename == "CheckRun" and .name != "All checks green (block-on-any-red)"))
   | map(. + {_n: (.name // ""), _s: (.checkSuite.createdAt // "")})
   | group_by(._n)
   | map(select(length > 1))
   | map(sort_by([._s, (.startedAt // "")]) as $g
         | ($g | .[-1]) as $win
         | ($g | .[0:-1]) as $rest
         | select((((($win.conclusion) // "") | IN("FAILURE","TIMED_OUT","CANCELLED","ACTION_REQUIRED","STARTUP_FAILURE")) | not)
                  and ($rest | any((((.conclusion) // "") | IN("FAILURE","TIMED_OUT","CANCELLED","ACTION_REQUIRED","STARTUP_FAILURE"))
                                   and ((.isRequired == true)
                                        or (._n | (test("__BLOCK_ALLOWLIST_RE__"; "i")
                                                   and (ascii_downcase | contains("advisory") | not))))
                                   and (._s != $win._s))))
         | $win._n)) as $dupMasked
| ([$ctx[] | select(.isRequired == true)]) as $req
# $blocking — the set the gate must wait on: REQUIRED contexts PLUS every
# non-required, non-advisory-named check (block-on-any-red — the allow-list
# regex now matches all names). The $failing set below already unions these
# (the #923 fix), but the PENDING count historically counted only $req — so a
# non-required blocking check still IN_PROGRESS (not yet terminal) was
# invisible: not failing (not terminal) and not pending (not required) →
# GATES_PASSED fired before ASAN/Coverage/Bucket finished and the merge beat
# the sanitizer to the line (#1237/#1232/#1227/#1220/#1198 ASAN/Coverage
# escapes). Counting $blocking (not $req) for pending closes it.
| ([$ctx[] | select(
      (.isRequired == true)
      or ((if .__typename == "CheckRun" then (.name // "") else (.context // "") end)
          | (test("__BLOCK_ALLOWLIST_RE__"; "i")
             and (ascii_downcase | contains("advisory") | not))))]) as $blocking
| (__REQUIRED_CONTEXTS__) as $reqNames
| ([$ctxAll[] | (if .__typename == "CheckRun" then (.name // "") else (.context // "") end)]) as $ctxNames
| ([$reqNames[] | select(. as $n | ($ctxNames | any(. == $n)) | not)]) as $reqAbsent
| ([$ctx[] | select(
      ((.__typename == "CheckRun" and .status == "COMPLETED" and ((.conclusion // "") | IN("FAILURE","TIMED_OUT","CANCELLED","ACTION_REQUIRED","STARTUP_FAILURE"))) or
       (.__typename == "StatusContext" and ((.state // "") | IN("FAILURE","ERROR"))))
      and
      # A failing check blocks if it is REQUIRED (unchanged), OR it is ANY
      # non-required check whose name does not contain "advisory"
      # (block-on-any-red — the spliced regex matches every name; see the
      # MERGE_GATES_BLOCK_ALLOWLIST_RE comment for the full rationale + the
      # curated-era history: #923 Coverage escape closed 2026-06-06; Perf
      # PR-fast 2026-06-07; Android security gate 2026-06-09 — the advisory
      # mobile jobs let a green develop ship mobile breakage #1021/#1064; Fuzz
      # smoke 2026-06-16 — #1301 merged past a RED fuzz-smoke whose libFuzzer
      # driver failed to compile, paired with the continue-on-error guard on
      # the stochastic fuzz STEP so only the deterministic build/ctest reds the
      # check). The curated list grew one gate-escape at a time; the flip
      # retires the curation so the next escape class is impossible by
      # construction. A red on an "advisory"-named check (none exist post-
      # rename; the token is the sanctioned future escape) still passes.
      ((.isRequired == true)
       or ((if .__typename == "CheckRun" then (.name // "") else (.context // "") end)
           | (test("__BLOCK_ALLOWLIST_RE__"; "i")
              and (ascii_downcase | contains("advisory") | not)))))]) as $failing
# Downgrade arms. tests/perf carry the stale-override freshness conjunct: the
# failing run must have completed — or, when completedAt is null (the repo
# fixtures treat that as a realistic COMPLETED shape), STARTED — at-or-after
# the latest label application: a run started post-label is definitionally a
# post-label evaluation. "" label-time = no timeline data = legacy behaviour;
# ISO-8601 Z strings compare correctly as strings. A run with NEITHER
# timestamp and a known label-time fails closed (no downgrade).
# intent/plan-lock: no freshness conjunct (see the $labelEvents comment above);
# plan-lock needs $planlockdisposition instead.
# $labelReactiveRed binds the name-predicate-only set once so $staleOverride
# below is derived by SUBTRACTION — the freshness rule exists in exactly one
# place and the two sets can never drift out of complement.
| ([$failing[] | select(
      ($tests and .__typename == "CheckRun" and .name == "Test-delta gate") or
      ($perf  and .__typename == "CheckRun" and ((.name // "") | startswith("Perf PR-fast"))))]) as $labelReactiveRed
| ([$failing[] | select(
      ($tests and .__typename == "CheckRun" and .name == "Test-delta gate" and ((.completedAt // .startedAt // "") >= $testsAt)) or
      ($perf  and .__typename == "CheckRun" and ((.name // "") | startswith("Perf PR-fast")) and ((.completedAt // .startedAt // "") >= $perfAt)) or
      ($intent and .__typename == "CheckRun" and .name == "Intent section") or
      ($planlock and $planlockdisposition and .__typename == "CheckRun" and .name == "Plan-lock gate") or
      # cr-out-of-band + disposition also discounts the CR finding gate
      # StatusContext / CheckRun ("CR findings..." / "CR finding gate") —
      # otherwise the waiver that exists to clear a stuck CR check leaves
      # ci_pend/ci_fail non-zero forever (tooling 2026-08-18: label inert
      # until re-run; merge-gates must be self-consistent even before the
      # labeled re-run posts success).
      ($cr and $crdisposition and .__typename == "StatusContext"
        and ((.context // "") | test("^CR findings"; "i"))) or
      ($cr and $crdisposition and .__typename == "CheckRun"
        and ((.name // "") | test("^CR finding"; "i"))))]) as $downgraded
# $staleOverride — the label-reactive reds whose downgrade the freshness
# conjunct REFUSED (label applied after the run completed). Surfaced as fields
# 33/34 so the poll loop can print an actionable WARN instead of a silent
# block.
| ($labelReactiveRed - $downgraded) as $staleOverride
# $crall skips blank-bodied COMMENTED reviews by CR. A reply to a review thread
# creates one, on whatever head was current when the reply was posted; it is a
# reply, not a review of that head. Counted, a reply after a push read as
# "COMMENTED (no Actionable header)" and passed a head CR never reviewed, and a
# reply after a real review on the same head displaced that review body and hid
# its Actionable count. The host CR finding gate applies the same rule (#1996).
| ([$pr.reviews.nodes[] | select((.author.login == "coderabbitai" or .author.login == "coderabbitai[bot]")
      and (.state != "COMMENTED" or ((.body // "") | test("[^[:space:]]"))))]) as $crall
| (if ($crall | length) == 0 then "NONE"
   else (([$crall[] | select(.commit.oid == $sha)]) as $cur
         | if ($cur | length) == 0 then "STALE" else ($cur | sort_by(.submittedAt) | .[-1].state) end) end) as $crstate
| (if ($crall | length) == 0 then ""
   else (([$crall[] | select(.commit.oid == $sha)]) as $cur
         | if ($cur | length) > 0 then ($cur | sort_by(.submittedAt) | .[-1].body // "")
           else ($crall | sort_by(.submittedAt) | .[-1].body // "") end) end) as $crbody
# $croutside — the count of findings CR could only put in a review body, under
# "Outside diff range comments (N)": GitHub refuses an inline comment on a line
# outside the diff, so such a finding opens no thread, and a body holding only
# these has no "Actionable comments posted" header either. Read as a clean
# COMMENTED, four of them (two Major) passed the CR gate on the layer repo PR #5.
# Every CR review on the head counts, not only the latest: the largest count
# wins, so a later review of the same head cannot hide an earlier one, and one
# that repeats the section is not counted twice. With no review on the head, the
# stale body the verdict is read from. The heading is matched only at the start
# of a line, behind the quote marks and markup CR puts there, so finding text
# that quotes the phrase does not count.
| ([$crall[] | select(.commit.oid == $sha) | .body // ""]) as $crheadbodies
| ([(if ($crheadbodies | length) > 0 then $crheadbodies[] else $crbody end)
    | ([split("\n")[]
        | capture("^[>[:space:]]*(<details>)?[[:space:]]*(<summary>)?(<strong>)?(\\*\\*)?[[:space:]]*(\u26a0\ufe0f?)?[[:space:]]*Outside diff range comments? \\((?<n>[0-9]{1,6})\\)"; "i")
        | .n | tonumber] | add // 0)] | max // 0) as $croutside
# $crcommentbodies — every coderabbitai-authored PR conversation comment body,
# bound once and shared by the three skip classifiers below ($crskip,
# $crreviewskipped, $crratelimited).
| ([$pr.comments.nodes[]?
    | select(.author.login == "coderabbitai" or .author.login == "coderabbitai[bot]")
    | (.body // "")]) as $crcommentbodies
# $crskip (size-skip) — ONLY the too-many-files skip. The HTML marker
# `skip review by coderabbit.ai` is NOT reason-specific: CR stamps it on EVERY
# skip comment (path filters, docs-only, trivial diff, review-available-on-
# request) — so the marker alone must never classify. Both the marker arm and
# the structural-heading arm additionally require the "too many files" reason
# text in the SAME body (tooling 2026-08-06 cr-path-filter-skip-false-block:
# the old marker-alone disjunct routed every path-filter skip into the
# size-skip hard-block arm with unactionable "split the PR" advice).
| ($crcommentbodies
   | any(
       (contains("skip review by coderabbit.ai")
        or test("##[[:space:]]*Review skipped"; "i"))
       and (ascii_downcase | contains("too many files")))) as $crskip
# pureDocs — the PR diff is strictly docs/ , backlog/ , or any *.md ANYWHERE.
# NARROWER than is-pure-docs-diff.sh, which admits agents/scripts/ and the
# agent-layer gitlink + .gitmodules for the local build cadence only: gate shell
# is executable and CR reviews it (tooling 2026-08-16
# cr-gate-greens-on-rate-limited-review), and a .gitmodules change can repoint
# the URL of the mount, so a bump PR stays a code PR here (merge-gates.md § Bump-PR
# gate profile). Used by the rate-limit auto-downgrade (deliverable 1): a
# rate-limit skip on a pure-docs PR is harmless to fast-pass (markdown is never
# compiled), while a rate-limit skip on a CODE PR must pause / require an
# explicit disposition (deliverable 2). Also gates the comment-based arm of
# $crreviewskipped below (bound here, above it, for that reason). Fail-safe
# FALSE on an empty file list, a >100-file page (cannot see every path), or
# absent files.
| (($changedPaths | length) > 0
   and ($filesOverflow | not)
   and ($changedPaths | all(test("^(docs/|backlog/|.*[.]md$)")))) as $pureDocs
# crReviewSkipped — the GENERIC terminal "Review skipped" (docs-only /
# path-filtered / trivial diff per .coderabbit.yaml), read from EITHER surface:
#  (a) the "CodeRabbit" StatusContext is SUCCESS and its description says
#      "Review skipped" WITHOUT "too many files"; OR
#  (b) the diff is pure-docs AND a CR conversation comment carries the
#      structural "## Review skipped" heading WITHOUT "too many files". CR
#      frequently posts the skip comment while its StatusContext description
#      reads "Review completed" (observed on the same run for a path-filter
#      skip), so keying on the status description alone misses the fact and the
#      PR falls through to the NONE grace/size-skip arms instead of this
#      terminal pass. The $pureDocs guard exists because comments — unlike the
#      head-scoped StatusContext — persist across pushes: without it a stale
#      skip comment from a docs-only head could fast-pass a FRESH CODE push
#      before CR re-runs. A pure-docs diff is harmless to fast-pass; a code
#      diff with a genuine path-filter skip falls back to the NONE
#      grace-then-pass below (slower, never wedged).
# Both arms must keep the NON-terminal look-alikes out. On the comment surface
# the "## Review skipped" heading requirement excludes "## Review available on
# request" (manual-trigger repos — a review CAN still be triggered, so NONE
# grace + the auto-nudge must keep working) and "## Review limit reached"
# (rate limit — TEMPORARY, handled by $crratelimited below). On the STATUS
# surface those same states hide INSIDE a "Review skipped: ..." description —
# observed live: "Review skipped: manual review required for this OSS
# repository" — so the status arm must exclude the manual-trigger and
# rate-limit reason texts explicitly, not rely on the "Review skipped" prefix
# discriminating (CR round 2 on PR #2017).
# This is TERMINAL — CR processed the PR and declined an incremental review,
# so no inline review will ever land and the NONE+status-SUCCESS grace must
# NOT wait it out (PR #976 burned ~10 cycles on a docs-only PR). Distinct from
# $crskip (the too-many-files BLOCK); this is a PASS signal.
| (([$pr.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[]?
     | select(.__typename == "StatusContext" and .context == "CodeRabbit"
              and (.state == "SUCCESS"))
     | (.description // "")]
    | any((test("review skipped"; "i"))
          and ((test("too many files"; "i")) | not)
          and ((test("manual review required"; "i")) | not)
          and ((test("available on request"; "i")) | not)
          and ((test("rate.?limit"; "i")) | not)
          and ((test("limit reached"; "i")) | not)))
   or ($pureDocs
       and ($crcommentbodies
            | any(test("##[[:space:]]*Review skipped"; "i")
                  and ((ascii_downcase | contains("too many files")) | not))))) as $crreviewskipped
# crRunClean — the newest "CodeRabbit" CheckRun on the head
# from CodeRabbit itself (app slug coderabbitai, highest databaseId)
# COMPLETED with SUCCESS. CR now
# reports as a check run and posts NO review when a head is clean, so without
# this a clean head reads NONE (grace-then-pass) or, after an earlier review,
# STALE_UNKNOWN (block). The rollup is the head commit, so a run on an older
# SHA never counts. SKIPPED (manual review required), NEUTRAL (rate limited),
# FAILURE, ACTION_REQUIRED and in-progress runs are not clean; neither is a
# same-named check from another app. Settle guard: the run must have completed
# at least 60 s ago. On live heads CR posts its review object a few seconds
# BEFORE the run completes, but a poll landing between a SUCCESS run and a
# later review with findings would merge past it, and the poller gets no
# re-trigger on the review event (the merge-beats-review race, #1332). The
# date parse sits in try: a jq build without strptime then reads only this
# signal as not clean instead of aborting the whole filter on every poll.
| ([$pr.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[]?
    | select(.__typename == "CheckRun" and .name == "CodeRabbit"
             and ((.checkSuite.app.slug // "") == "coderabbitai"))]
   | sort_by(.databaseId // 0) | last) as $crrun
| (($crrun != null) and (($crrun.status // "") == "COMPLETED")
   and (($crrun.conclusion // "") == "SUCCESS")
   and (($crrun.completedAt // "") as $done
        | $done != "" and ((try (now - ($done | fromdateiso8601)) catch -1) >= 60))) as $crrunclean
# crRateLimited — CR declined / deferred the review because it hit its rate
# limit (PR-2 cr-review-skipped-pure-docs-auto-downgrade /
# cr-rate-limit-code-pr-auto-pause). Distinct from $crreviewskipped (a clean
# path-filtered/docs skip, a PASS) and $crskip (the too-many-files size skip):
# a rate-limit skip is TEMPORARY — CR will re-review once its quota recovers, so
# it must NOT be treated as a terminal pass on a CODE PR. Read from BOTH the CR
# conversation-comment bodies AND the "CodeRabbit" StatusContext description
# (CR surfaces the rate-limit on either surface). Regex tolerates "rate limit",
# "rate-limited", "rate limited", and the common "try again later" phrasing.
# (NB: no apostrophes in this single-quoted jq filter string.)
| ([$pr.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[]?
    | select(.__typename == "StatusContext" and .context == "CodeRabbit")
    | (.description // "")]) as $crstatusdescs
| (($crcommentbodies + $crstatusdescs)
   | any(test("rate.?limit"; "i") or test("try again later"; "i"))) as $crratelimited
# crRateLimitDocsPass — may the label-free pure-docs rate-limit auto-downgrade
# adjudicate gate 2 (and discount the pending CR findings context from ci_pend)?
# $crratelimited above is read from EVERY CR comment ever posted, so on its own
# it lets a notice from a long-gone head wave through a head CR has reviewed
# WITH findings. All four must hold:
#   * the diff is pure-docs;
#   * CR has never reviewed the PR ($crall empty) — a real review verdict, on
#     any commit, is adjudicated by the review arms, never by a rate-limit note;
#   * no unresolved CR thread is open (an open finding is not waived by quota);
#   * the rate-limit signal is on the CURRENT head: the head commit own
#     "CodeRabbit" StatusContext says so (head-scoped by construction), or a CR
#     comment carrying the notice names the head SHA (CR lists the commit range
#     it was asked to review). A notice that names no SHA is not provably about
#     this head — comments persist across pushes — so it does not count.
| ([$pr.reviewThreads.nodes[] | select(.isResolved == false and .isOutdated == false
    and any(.comments.nodes[]; .author.login == "coderabbitai" or .author.login == "coderabbitai[bot]"))]
   | length) as $cropen
| (($sha | length) >= 6
   and (($crstatusdescs | any(test("rate.?limit"; "i") or test("try again later"; "i")))
        or ($crcommentbodies
            | any((test("rate.?limit"; "i") or test("try again later"; "i"))
                  and test("(^|[^0-9a-f])" + $sha[0:7]; "i"))))) as $crratelimitedhead
| ($pureDocs and (($crall | length) == 0) and ($cropen == 0) and $crratelimitedhead) as $crratelimitdocspass
# crManualOnly — the head "CodeRabbit" status is the OSS manual-trigger state
# ("Review skipped: manual review required for this OSS repository" / "Review
# available on request"): CR posted SUCCESS without reviewing and will not
# review until a human asks. Read by the NONE arm so the status-only
# grace-then-pass never passes such a head.
| ($crstatusdescs
   | any(test("manual review required"; "i") or test("available on request"; "i"))) as $crmanualonly
# Bugbot (cursor[bot]) — mirrors the $crall/$crstate machinery. $bball = all
# reviews authored by cursor[bot] (its summary review, always state COMMENTED).
# $bbterminal = TRUE when a cursor[bot] CONVERSATION (issue) comment body carries
# a couldn.t-run / usage-limit status message. The regex uses couldn.t (a jq `.`
# wildcard, NOT a literal apostrophe) so it (a) stays inside the bash
# single-quoted filter — a literal apostrophe here would close the string — and
# (b) tolerates a straight or unicode apostrophe. $bbstate folds the head-review
# state, the terminal signal, the engaged-but-stale signal, and the no-activity
# signal into one token — decision order is load-bearing (see the bash bucket):
# a head review wins, else TERMINAL (no-wedge), else STALE (prior-commit review
# → grace), else ABSENT (Bugbot-free / not engaged → never waited on).
# Like $crall, $bball skips blank-bodied COMMENTED nodes: a thread reply, not a
# review of the head it lands on.
| ([$pr.reviews.nodes[] | select((.author.login == "cursor" or .author.login == "cursor[bot]")
      and (.state != "COMMENTED" or ((.body // "") | test("[^[:space:]]"))))]) as $bball
| ([$pr.comments.nodes[]?
    | select(.author.login == "cursor" or .author.login == "cursor[bot]")
    | (.body // "")]
   | any(test("couldn.t run"; "i") or test("usage limit"; "i"))) as $bbterminal
| (([$bball[] | select(.commit.oid == $sha)]) as $bbcur
   | if ($bbcur | length) > 0 then ($bbcur | sort_by(.submittedAt) | .[-1].state)
     elif $bbterminal then "TERMINAL"
     elif ($bball | length) > 0 then "STALE"
     else "ABSENT" end) as $bbstate
| (
    ($pr.state // "UNKNOWN"),
    $sha,
    (((($pr.commits.nodes[0].commit.statusCheckRollup.contexts.pageInfo.hasNextPage // false)
       or ($pr.reviews.pageInfo.hasNextPage // false)
       or ($pr.reviewThreads.pageInfo.hasNextPage // false)
       or ($pr.comments.pageInfo.hasNextPage // false)
       or ($pr.labels.pageInfo.hasNextPage // false)
       or (any($pr.reviewThreads.nodes[]?; .comments.pageInfo.hasNextPage // false)))) | tostring),
    ($tests | tostring),
    ($perf | tostring),
    ($req | length),
    ([$failing[] | select(. as $f | ($downgraded | any(
          .__typename == $f.__typename
          and (if $f.__typename == "CheckRun"
               then (.name // "") == ($f.name // "")
               else (.context // "") == ($f.context // "") end))) | not)] | length),
    ([$blocking[] | select(
        (
          (.__typename == "CheckRun" and .status != "COMPLETED") or
          (.__typename == "StatusContext" and ((.state // "") | IN("PENDING","EXPECTED")))
        )
        # Once gate 2 is adjudicated to WARN — cr-out-of-band + disposition
        # (tooling 2026-08-18) or the pure-docs rate-limit auto-downgrade
        # (tooling 2026-08-16, gated by $crratelimitdocspass) — the CR findings
        # context is the same signal; it must not hold ci_pend.
        and (((($cr and $crdisposition) or $crratelimitdocspass) and (
               (.__typename == "StatusContext" and ((.context // "") | test("^CR findings"; "i")))
               or (.__typename == "CheckRun" and ((.name // "") | test("^CR finding"; "i")))
             )) | not))] | length),
    ($downgraded | length),
    ([$downgraded[] | if .__typename == "CheckRun" then (.name // "") else (.context // "") end] | join(", ")),
    $crstate,
    (($crbody | split("\n"))[0] // ""),
    $cropen,
    ([$pr.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[]?
      | if (.__typename == "StatusContext" and .context == "CodeRabbit") then .state
        elif (.__typename == "CheckRun"
              and ((.name == "CodeRabbit") or (.name == "CR findings (0 actionable)"))
              and (.conclusion != null))
          then (if ((.conclusion) | IN("SUCCESS","NEUTRAL","SKIPPED")) then "SUCCESS" else .conclusion end)
        else empty end] | (.[0] // "ABSENT")),
    # Threads CR opened on the head: only the first comment of a thread. A CR
    # reply in a thread someone else opened is not evidence that CR reviewed
    # the head, the same rule as the blank-body filter on $crall.
    ([$pr.reviewThreads.nodes[]? | .comments.nodes[0]? // empty
      | select((.author.login == "coderabbitai" or .author.login == "coderabbitai[bot]") and (.commit.oid // "") == $sha)] | length),
    (([$pr.comments.nodes[] | select(.author.__typename != "Bot" and ((.author.login // "") | ascii_downcase) != ("__ORCH_USER__" | ascii_downcase))] | length)
     + ([$pr.reviewThreads.nodes[] | select(.isResolved == false and .isOutdated == false
          and any(.comments.nodes[]; .author.__typename != "Bot" and ((.author.login // "") | ascii_downcase) != ("__ORCH_USER__" | ascii_downcase)))] | length)),
    ($pr.reviewDecision // "NONE"),
    ($pr.mergeStateStatus // "UNKNOWN"),
    ($cr | tostring),
    ($crskip | tostring),
    (if ([$pr.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[]?
          | select((.__typename == "StatusContext" and .context == "CodeRabbit")
                or (.__typename == "CheckRun"
                    and ((.name == "CodeRabbit") or (.name == "CR findings (0 actionable)"))))] | length) > 0
     then 1 else 0 end),
    ($reqAbsent | join(", ")),
    ($reqAbsent | length),
    ($crreviewskipped | tostring),
    $bbstate,
    ([$pr.reviewThreads.nodes[] | select(.isResolved == false and .isOutdated == false
        and any(.comments.nodes[]; .author.login == "cursor" or .author.login == "cursor[bot]"))] | length),
    ($bb | tostring),
    ($selfImpOnly | tostring),
    ($pureDocs | tostring),
    ($crratelimited | tostring),
    ($crdisposition | tostring),
    ([$pr.reviewThreads.nodes[] | select(.isResolved == false and .isOutdated == false)] | length),
    ([$pr.reviewThreads.nodes[] | select(.isResolved == false and .isOutdated == false
        and any(.comments.nodes[]; .author.__typename != "Bot" and ((.author.login // "") | ascii_downcase) != ("__ORCH_USER__" | ascii_downcase)))] | length),
    ([$staleOverride[].name] | join(", ")),
    ($staleOverride | length),
    ($dupMasked | join(", ")),
    ($dupMasked | length),
    ($dependabotActionsBump | tostring),
    # headRefName (may be empty, so never the LAST field)
    ($pr.headRefName // ""),
    # planLockOobRefused — label on a red Plan-lock gate, no disposition
    (($planlock and ($planlockdisposition | not)
      and ($failing | any(.__typename == "CheckRun" and .name == "Plan-lock gate"))) | tostring),
    # crRateLimitDocsPass — the pure-docs rate-limit auto-downgrade may fire
    ($crratelimitdocspass | tostring),
    # crManualOnly — head CodeRabbit status is the OSS manual-trigger skip
    ($crmanualonly | tostring),
    # crRunClean — the newest coderabbitai CodeRabbit check run on the head is SUCCESS
    ($crrunclean | tostring),
    # planLockReasons — every accepted plan-lock-disposition reason, control
    # characters blanked and space-joined, behind an "r:" sentinel so the
    # field is never empty. Read by the plan-lock slug check (a waiver needs a
    # reason naming each colliding lock slug).
    ("r:" + planlock_disposition_subjects($labels; $pr.body)),
    # crOutsideDiff — CR findings posted only in a review body (always numeric)
    $croutside,
    # crReviewedCommit — the commit of the newest CodeRabbit review, behind a "c:"
    # sentinel (empty when CR never reviewed). Read only to size the unreviewed delta.
    ("c:" + (if ($crall | length) == 0 then "" else ($crall | sort_by(.submittedAt) | .[-1].commit.oid // "") end))
  )
'
