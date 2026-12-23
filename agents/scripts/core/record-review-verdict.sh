#!/usr/bin/env bash
# record-review-verdict.sh — stamp the pre-push review-verdict marker for HEAD
# and print the head-bound PR-body verdict line.
#
# The review step of the [pre-first-push gate] leaves no trace, and a recorded
# verdict that names no commit survives pushes it never covered
# (review-verdict-not-bound-to-head, process 2026-08-13: one verdict rode
# through six review-fix pushes). This script is the single stamping point for
# both enforcement layers:
#   1. Prints `adversarial-code-review: <tail> (head=<sha>)` for the PR body —
#      CI (doc-validation.yml `Intent section`) rejects a body whose head= does
#      not match the PR head, so every push invalidates the prior verdict.
#   2. Writes `$GIT_DIR/review-verdict-<head-sha>` — the pre-push hook
#      (scripts/git-hooks/pre-push, section E) refuses to push a feature branch
#      whose HEAD carries no marker.
# Neither layer can prove the review RAN; they prove a claim was recorded for
# THIS commit, which makes a skipped or stale review visible instead of silent.
#
# Grammar validation alone left a hole a hand-written tail could walk through:
# `"n/a — <plausible reason>"` passes the checker with no review having run at
# all (PR #2219: a verdict was recorded purely to satisfy this gate, before any
# review tool had been invoked, on a diff substantive enough to warrant one).
# So for a SUBSTANTIVE diff (strict-zone touch, or >= REVIEW_LINE_THRESHOLD
# changed first-party C++ lines vs <base-ref> — the exact test
# scripts/dev/pre-ship.sh's push gate already applies) this script additionally
# requires a current, fingerprint-matching `.review-ack` + `.review-findings.json`
# pair before recording ANY tail, findings-form or "n/a" alike — the same
# machine-checkable proof `pre-ship.sh --ack-review` requires, reused via
# agents/scripts/core/lib/review-ack.sh rather than re-implemented here. The
# artifact's `criteria_skipped` list must also be empty. A
# genuinely trivial diff (docs, comments, renames, non-C++, or first-party C++
# under the line threshold) is untouched: "n/a — <reason>" stays a one-liner,
# no artifact required. This is honest about its limit, same as the artifact
# check it reuses: it closes "recorded without reviewing", not a determined
# forgery of the artifact — see pre-ship.sh's own comment on that trade-off.
# "Substantive" is scoped to first-party C++ (RA_CPP_GLOBS, lib/review-ack.sh:
# the core, plugin, standalone and test trees plus each Unreal plugin's own
# Source/ tree, never its ThirdParty/ copies). A diff on the review-enforcement
# surface (RA_ENFORCEMENT_GLOBS: this script, the hooks, CI, …) is covered by the
# `independent-review:` line instead, which CI requires (--independent below).
#
# Usage:
#   bash record-review-verdict.sh "N findings, <disposition>" [<base-ref>]
#   bash record-review-verdict.sh "n/a — <reason>"            [<base-ref>]
#     # <base-ref> defaults to origin/develop (ra_is_substantive's default) —
#     # pass the SAME <base-ref> here as was used for `pre-ship.sh --ack-review`;
#     # a mismatch fingerprints a different diff and REFUSES as "no proof".
#   bash record-review-verdict.sh "<tail>" [<base-ref>] --reviewer "<who>"
#     # who read the diff: "code-review agent", a bot, a person. The line carries
#     # `; reviewer: <who>`; without the flag it says `reviewer: self`, so a
#     # self-review never reads as an outside one. An "n/a" tail names nobody.
#   bash record-review-verdict.sh "<tail>" [<base-ref>] --sync-pr <n>
#     # opt-in: after stamping, write the line into PR #<n>'s body — replace its
#     # live `adversarial-code-review:` line (never one inside <!-- -->) or
#     # append one — via gh (tooling 2026-08-16-verdict-head-hex-hand-copied-
#     # into-pr-body: the hand-copied head= hex is a typo class). The rewrite
#     # goes through lib/pr-body-edit.sh, which refuses a body that lost a
#     # `lock-slug:` / `holds-lock:` line. No gh on PATH -> a message, exit 0.
#   bash record-review-verdict.sh --independent "<reviewer>; N findings[, <disposition>]"
#     # prints `independent-review: … (head=<sha>)`, the second line a diff on
#     # the review-enforcement surface needs (check-pr-intent.sh
#     # --independent-review): a review by someone other than the author.
#   bash record-review-verdict.sh --selftest
#
# Exit: 0 = tail validated + marker written + line printed; 1 = tail rejected
# by the verdict grammar (unfilled placeholders included) OR a substantive diff
# has no matching review-ack/artifact pair; 2 = usage / not a git repo / no
# HEAD / the review-ack library is unreadable / the marker could not be written
# (infra, not a real gate result);
# 3 = marker written + line printed, but --sync-pr could not update the PR body.
#
# Bypass (logged, discouraged, mirrors pre-ship.sh): SMATCHET_SKIP_REVIEW_GATE=1
#
# selftest: asserts-failure
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$SELF_DIR/$(basename "${BASH_SOURCE[0]}")"
CHECKER="$SELF_DIR/check-pr-intent.sh"
REVIEW_ACK_LIB="$SELF_DIR/lib/review-ack.sh"
PR_BODY_EDIT_LIB="$SELF_DIR/lib/pr-body-edit.sh"
# Line-start prefix of check-pr-intent.sh's verdict_re (list bullet, checkbox,
# emphasis around the key): --sync-pr replaces whatever line the checker would
# read as the verdict, so a `- adversarial-code-review:` line is not left behind
# ahead of an appended one.
# shellcheck disable=SC2016  # the backticks are regex characters, not expansions
VERDICT_LINE_RE='^\s*(?:[-*+]\s+)?(?:\[[ xX]\]\s+)?[*_`]*adversarial-code-review[*_`]*\s*:'

# _require_review_proof <base_ref> — rc 0 when the current branch diff either
# isn't substantive or carries a current, fingerprint-matching review-ack +
# .review-findings.json artifact; rc 1 (with operator instructions) otherwise.
# Split out of _record so the artifact check runs before ANY tail — including a
# grammatically-perfect "n/a" — reaches the marker file.
_require_review_proof() {
    local base_ref="$1"
    if [ ! -r "$REVIEW_ACK_LIB" ]; then
        echo "record-review-verdict: cannot read $REVIEW_ACK_LIB (incomplete checkout?)" >&2
        return 2
    fi
    # shellcheck source=agents/scripts/core/lib/review-ack.sh
    if ! . "$REVIEW_ACK_LIB"; then
        echo "record-review-verdict: failed to source $REVIEW_ACK_LIB" >&2
        return 2
    fi
    if [ "${SMATCHET_SKIP_REVIEW_GATE:-0}" = "1" ]; then
        echo "record-review-verdict: WARN — review-artifact requirement bypassed (SMATCHET_SKIP_REVIEW_GATE=1)." >&2
        return 0
    fi
    # An unresolvable base_ref makes ra_changed_files/ra_changed_lines fail
    # silently (git diff ... 2>/dev/null || true), so ra_is_substantive would
    # see zero files/lines and report "not substantive" — the exact
    # proof-evasion hole this script exists to close (a bad/unfetched
    # <base-ref> would otherwise let a substantive diff record an unproven
    # verdict). Fail loud instead of silently treating it as trivial.
    if ! git rev-parse --verify --quiet "${base_ref}^{commit}" >/dev/null; then
        echo "record-review-verdict: base ref '$base_ref' does not resolve — cannot judge substantiveness (fetch it or pass a valid <base-ref>)" >&2
        return 2
    fi
    # The same tree view pre-ship.sh fingerprints (untracked files included), or a
    # pre-ship-made ack over a diff with a new, never-added file could never match.
    ra_ita_untracked quiet || return 2
    ra_is_substantive branch "$base_ref" || return 0
    local reason="$RA_SUBSTANTIVE_REASON" want_fp have_fp findings_fp
    want_fp="$(ra_fingerprint branch "$base_ref")"
    have_fp="$(ra_read_marker branch)"
    findings_fp="$(ra_findings_fingerprint || true)"
    if [ "$have_fp" = "$want_fp" ] && [ -n "$findings_fp" ] && [ "$findings_fp" = "$want_fp" ]; then
        # A review that skipped one of its own read-first criteria is not a gate
        # review, however fresh its stamp.
        local skipped skipped_rc=0
        skipped="$(ra_findings_criteria_skipped)" || skipped_rc=$?
        if [ "$skipped_rc" -ne 0 ]; then
            echo "record-review-verdict: WARN — .review-findings.json has no criteria_skipped list, so a partial review cannot be told from a full one (agents/core/code-review.md § Gate artifacts)." >&2
        elif [ -n "$skipped" ]; then
            {
                echo "record-review-verdict: REFUSED — the review of this diff skipped criteria it must read first:"
                printf '%s\n' "$skipped" | sed 's/^/    - /'
                echo "  Have the reviewer read them and finish the review, then record again."
            } >&2
            return 1
        fi
        echo "record-review-verdict: review-artifact proof verified for this diff (fingerprint matches)."
        return 0
    fi
    cat >&2 <<EOF
record-review-verdict: REFUSED — substantive diff ($reason) has no proof a review ran.
  A verdict — findings-form OR "n/a" alike — on THIS diff needs a current,
  fingerprint-matching .review-ack + .review-findings.json pair: the same proof
  scripts/dev/pre-ship.sh --ack-review already requires before push
  (ship-loops.md § [pre-first-push gate] item 1). This closes the hole where a
  hand-written "n/a — <reason>" satisfied the gate with no review behind it.
  1) run the project's code-review subagent (agents/core/code-review.md) on the
     diff vs $base_ref; it writes .review-findings.json. The harness's built-in
     /code-review command does not write that file,
  2) bash scripts/dev/pre-ship.sh --ack-review $base_ref
  3) re-run this script.
  (Emergency bypass: SMATCHET_SKIP_REVIEW_GATE=1 — logged, discouraged.)
EOF
    return 1
}

_record() {
    local tail_text="$1" base_ref="${2:-origin/develop}"
    local top gitdir head line body out
    # The review-ack lib's pathspecs and its project.config.json read are relative to the
    # work-tree top; from a subdirectory they match nothing and every diff reads as not
    # substantive, so the proof check would be skipped. Its other callers cd first too.
    top="$(git rev-parse --show-toplevel 2>/dev/null)" \
        || { echo "record-review-verdict: not inside a git work tree" >&2; return 2; }
    cd "$top" || { echo "record-review-verdict: cannot cd to $top" >&2; return 2; }
    gitdir="$(git rev-parse --git-dir 2>/dev/null)" \
        || { echo "record-review-verdict: not inside a git repository" >&2; return 2; }
    head="$(git rev-parse --verify HEAD 2>/dev/null)" \
        || { echo "record-review-verdict: no HEAD commit to bind the verdict to" >&2; return 2; }
    _require_review_proof "$base_ref" || return $?
    case "$tail_text" in
        [Nn]/[Aa]*) ;;
        *) tail_text="${tail_text}; reviewer: ${REVIEWER:-self}" ;;
    esac
    line="adversarial-code-review: ${tail_text} (head=${head:0:12})"
    # Validate through the REAL checker (never a second copy of the grammar —
    # the CI copy already drifted once; see --check-workflow-sync there), so an
    # unfilled placeholder tail ("<disposition>", "<reason …>") is rejected here
    # at recording time, not later on the PR. The synthetic body exists only to
    # satisfy the checker's Intent requirement; PR_HEAD_SHA exercises the head
    # binding against the sha we just stamped.
    body="## Intent"$'\n\n'"(record-review-verdict validation shim)"$'\n\n'"$line"
    if ! out="$(printf '%s' "$body" | PR_HEAD_SHA="$head" bash "$CHECKER" 2>&1)"; then
        echo "record-review-verdict: verdict tail rejected by the verdict grammar:" >&2
        printf '%s\n' "$out" | sed 's/^/    /' >&2
        echo "record-review-verdict: expected \"N findings, <disposition>\" or \"n/a — <reason>\"" >&2
        echo "  with the placeholders FILLED (ship-loops.md § [pre-first-push gate] item 5)." >&2
        return 1
    fi
    # Checked explicitly: main calls `_record … || exit $?`, which switches
    # `set -e` off inside this function, so an unchecked failed write would
    # fall through, print the line and exit 0 with no marker behind it.
    if ! printf '%s\n' "$line" > "$gitdir/review-verdict-$head"; then
        echo "record-review-verdict: could not write the verdict marker $gitdir/review-verdict-$head — nothing recorded" >&2
        return 2
    fi
    printf '%s\n' "$line"
}

# _sync_pr <pr> — copy the verdict line just stamped for HEAD into PR #<pr>'s
# body (opt-in --sync-pr). rc 0 synced, or no gh (nothing attempted); rc 3 the
# body was not updated (the local marker stands either way).
_sync_pr() {
    local pr="$1" gitdir head line repo old new rc=0
    if ! command -v gh >/dev/null 2>&1; then
        echo "record-review-verdict: --sync-pr: gh not on PATH — PR #${pr} body NOT updated; paste the line above into it." >&2
        return 0
    fi
    gitdir="$(git rev-parse --git-dir)" || return 3
    head="$(git rev-parse --verify HEAD)" || return 3
    line="$(cat "$gitdir/review-verdict-$head")" || return 3
    # shellcheck source=agents/scripts/core/lib/resolve-repo.sh
    . "$SELF_DIR/lib/resolve-repo.sh"
    # shellcheck source=agents/scripts/core/lib/pr-body-edit.sh
    . "$PR_BODY_EDIT_LIB"
    if ! repo="$(resolve_repo)"; then
        echo "record-review-verdict: --sync-pr: cannot resolve owner/name (set REPO=owner/name) — PR #${pr} body NOT updated." >&2
        return 3
    fi
    old="$(mktemp)" || return 3
    new="$(mktemp)" || { rm -f "$old"; return 3; }
    # Two attempts: pbe_write refuses (rc 3) when the body changed between the
    # fetch and the PATCH — another edit landed. Re-derive from the new body
    # once; a second collision gives up rather than racing an active editor.
    local attempt write_rc
    for attempt in 1 2; do
        write_rc=0
        if ! pbe_fetch "$repo" "$pr" "$old" \
            || ! pbe_upsert_line "$VERDICT_LINE_RE" "$line" "$old" "$new"; then
            rc=3
            break
        fi
        pbe_write "$repo" "$pr" "$old" "$new" || write_rc=$?
        if [ "$write_rc" -eq 0 ]; then
            rc=0
            break
        fi
        rc=3
        if [ "$write_rc" -ne 3 ] || [ "$attempt" -ne 1 ]; then break; fi
        echo "record-review-verdict: --sync-pr: ${repo}#${pr} body changed mid-sync — re-reading it once." >&2
    done
    rm -f "$old" "$new"
    if [ "$rc" -ne 0 ]; then
        echo "record-review-verdict: --sync-pr: ${repo}#${pr} body NOT updated (verdict still recorded locally)." >&2
        return "$rc"
    fi
    echo "record-review-verdict: ${repo}#${pr} body now carries the verdict line."
}

run_selftest() {
    local tmpd out head marker
    tmpd="$(mktemp -d)" \
        || { echo "record-review-verdict --selftest: FAIL — mktemp failed" >&2; return 1; }
    if ! git -C "$tmpd" init -q \
        || ! git -C "$tmpd" -c user.email=selftest@local -c user.name=selftest \
               -c commit.gpgsign=false commit -q --allow-empty -m seed; then
        rm -rf "$tmpd"
        echo "record-review-verdict --selftest: FAIL — could not build the temp repo" >&2
        return 1
    fi
    head="$(git -C "$tmpd" rev-parse HEAD)"
    marker="$(git -C "$tmpd" rev-parse --git-dir)"
    case "$marker" in /*) ;; *) marker="$tmpd/$marker" ;; esac
    marker="$marker/review-verdict-$head"
    # Rejection cases run FIRST — they must leave NO marker behind, and the
    # ordering makes that assertable (the pass case below stamps this same path).
    # An unfilled findings-form placeholder MUST be rejected, for the grammar
    # reason, with nothing stamped.
    out="$(cd "$tmpd" && bash "$SELF" "0 findings, <disposition>" HEAD 2>&1)" && {
        rm -rf "$tmpd"
        echo "record-review-verdict --selftest: FAIL — accepted an unfilled findings placeholder" >&2
        return 1
    }
    case "$out" in
        *"rejected by the verdict grammar"*) ;;
        *) rm -rf "$tmpd"
           echo "record-review-verdict --selftest: FAIL — placeholder tail rejected for the wrong reason:" >&2
           printf '%s\n' "$out" | sed 's/^/    /' >&2
           return 1 ;;
    esac
    if [ -e "$marker" ]; then
        rm -rf "$tmpd"
        echo "record-review-verdict --selftest: FAIL — marker stamped despite a rejected tail" >&2
        return 1
    fi
    # The unfilled n/a placeholder MUST be rejected too.
    out="$(cd "$tmpd" && bash "$SELF" "n/a — <reason the diff is trivial>" HEAD 2>&1)" && {
        rm -rf "$tmpd"
        echo "record-review-verdict --selftest: FAIL — accepted an unfilled n/a placeholder" >&2
        return 1
    }
    if [ -e "$marker" ]; then
        rm -rf "$tmpd"
        echo "record-review-verdict --selftest: FAIL — marker stamped despite a rejected n/a tail" >&2
        return 1
    fi
    # An empty tail is a usage error, not a stamp.
    out="$(cd "$tmpd" && bash "$SELF" "" HEAD 2>&1)" && {
        rm -rf "$tmpd"
        echo "record-review-verdict --selftest: FAIL — accepted an empty tail" >&2
        return 1
    }
    # A valid tail MUST stamp the marker and print the head-bound line.
    out="$(cd "$tmpd" && bash "$SELF" "0 findings" HEAD)" || {
        rm -rf "$tmpd"
        echo "record-review-verdict --selftest: FAIL — rejected a valid bare-count tail" >&2
        return 1
    }
    case "$out" in
        *"(head=${head:0:12})"*) ;;
        *) rm -rf "$tmpd"
           echo "record-review-verdict --selftest: FAIL — printed line is not bound to HEAD:" >&2
           printf '%s\n' "$out" | sed 's/^/    /' >&2
           return 1 ;;
    esac
    if [ ! -f "$marker" ]; then
        rm -rf "$tmpd"
        echo "record-review-verdict --selftest: FAIL — valid tail left no marker at $marker" >&2
        return 1
    fi

    # --- Substantive-diff artifact-proof gate (the PR #2219 hole) -----------------
    # A SEPARATE fixture: a strict-zone C++ edit, so ra_is_substantive trips. Mirrors
    # scripts/dev/pre-ship.sh's own selftest fixture (same shared lib, same rule).
    local tmp2 fhead fmarker fp
    tmp2="$(mktemp -d)" \
        || { rm -rf "$tmpd"; echo "record-review-verdict --selftest: FAIL — mktemp failed (tmp2)" >&2; return 1; }
    if ! (
        set -e
        cd "$tmp2"
        git init -q -b base .
        git config user.email selftest@local
        git config user.name selftest
        git config commit.gpgsign false
        printf '{"lint":{"zones":{"strict":["Source/Core/src/Sync/"]}}}\n' > project.config.json
        mkdir -p Source/Core/src/Sync
        echo "// base" > Source/Core/src/Sync/SelfTest.cpp
        git add -A && git commit -qm base
        git checkout -qb feature
        printf '// edit\nint self_test_fn() { return 1; }\n' >> Source/Core/src/Sync/SelfTest.cpp
        git commit -aqm edit
    ); then
        rm -rf "$tmpd" "$tmp2"
        echo "record-review-verdict --selftest: FAIL — could not build the substantive-diff fixture" >&2
        return 1
    fi
    fhead="$(git -C "$tmp2" rev-parse HEAD)"
    fmarker="$(git -C "$tmp2" rev-parse --git-dir)"
    case "$fmarker" in /*) ;; *) fmarker="$tmp2/$fmarker" ;; esac
    fmarker="$fmarker/review-verdict-$fhead"
    # A substantive (strict-zone) diff with NO review-ack / artifact MUST be
    # refused — even a grammatically-perfect "n/a" (the exact #2219 shape: a
    # plausible-sounding justification with no review behind it).
    out="$(cd "$tmp2" && bash "$SELF" "n/a — trivial" base 2>&1)" && {
        rm -rf "$tmpd" "$tmp2"
        echo "record-review-verdict --selftest: FAIL — recorded an n/a verdict on a substantive diff with NO review proof" >&2
        return 1
    }
    case "$out" in
        *"has no proof a review ran"*) ;;
        *) rm -rf "$tmpd" "$tmp2"
           echo "record-review-verdict --selftest: FAIL — unproven substantive diff rejected for the wrong reason:" >&2
           printf '%s\n' "$out" | sed 's/^/    /' >&2
           return 1 ;;
    esac
    if [ -e "$fmarker" ]; then
        rm -rf "$tmpd" "$tmp2"
        echo "record-review-verdict --selftest: FAIL — marker stamped despite no review proof" >&2
        return 1
    fi
    # The same refusal from a SUBDIRECTORY of the work tree: the lib's pathspecs are
    # top-relative, so a run from below the top must not read the diff as trivial.
    out="$(cd "$tmp2/Source/Core" && bash "$SELF" "n/a — trivial" base 2>&1)" && {
        rm -rf "$tmpd" "$tmp2"
        echo "record-review-verdict --selftest: FAIL — recorded an unproven verdict when run from a subdirectory" >&2
        return 1
    }
    case "$out" in
        *"has no proof a review ran"*) ;;
        *) rm -rf "$tmpd" "$tmp2"
           echo "record-review-verdict --selftest: FAIL — subdirectory run rejected for the wrong reason:" >&2
           printf '%s\n' "$out" | sed 's/^/    /' >&2
           return 1 ;;
    esac
    # Same diff, findings-form tail — the proof gate blocks the TAIL SHAPE, not
    # just the n/a escape, so this MUST be refused too.
    if (cd "$tmp2" && bash "$SELF" "3 findings, all fixed" base >/dev/null 2>&1); then
        rm -rf "$tmpd" "$tmp2"
        echo "record-review-verdict --selftest: FAIL — recorded a findings-form verdict on a substantive diff with NO review proof" >&2
        return 1
    fi
    # A review-ack + artifact recorded for some OTHER diff (mismatched
    # fingerprint) MUST still be refused — a stale proof is not proof.
    (cd "$tmp2" && printf 'branch\t%064d\n' 0 > .review-ack &&
        printf '{"fingerprint":"%064d"}\n' 0 > .review-findings.json)
    if (cd "$tmp2" && bash "$SELF" "n/a — trivial" base >/dev/null 2>&1); then
        rm -rf "$tmpd" "$tmp2"
        echo "record-review-verdict --selftest: FAIL — recorded a verdict against a stale review-ack fingerprint" >&2
        return 1
    fi
    # A CURRENT, matching review-ack + artifact pair -> the verdict records
    # normally (both the artifact-proof check and the underlying grammar check
    # pass; the recorded fingerprint is the diff's REAL one, from ra_fingerprint
    # itself — never re-derived here, to avoid a second copy of that hash rule).
    fp="$(
        cd "$tmp2" || exit 1
        # shellcheck source=agents/scripts/core/lib/review-ack.sh
        . "$REVIEW_ACK_LIB"
        ra_fingerprint branch base
    )" || {
        rm -rf "$tmpd" "$tmp2"
        echo "record-review-verdict --selftest: FAIL — could not compute the fixture's own fingerprint" >&2
        return 1
    }
    (cd "$tmp2" && printf 'branch\t%s\n' "$fp" > .review-ack &&
        printf '{"fingerprint":"%s","reviewer":"selftest","criteria_skipped":[]}\n' "$fp" > .review-findings.json)
    out="$(cd "$tmp2" && bash "$SELF" "0 findings" base)" || {
        rm -rf "$tmpd" "$tmp2"
        echo "record-review-verdict --selftest: FAIL — refused a verdict with a current, matching review-ack + artifact" >&2
        return 1
    }
    case "$out" in
        *"(head=${fhead:0:12})"*) ;;
        *) rm -rf "$tmpd" "$tmp2"
           echo "record-review-verdict --selftest: FAIL — proven substantive-diff verdict not bound to its HEAD:" >&2
           printf '%s\n' "$out" | sed 's/^/    /' >&2
           return 1 ;;
    esac
    if [ ! -f "$fmarker" ]; then
        rm -rf "$tmpd" "$tmp2"
        echo "record-review-verdict --selftest: FAIL — a proven substantive-diff verdict left no marker" >&2
        return 1
    fi
    # An untracked C++ file beside the diff: pre-ship.sh fingerprints it (intent-to-add),
    # so an ack it made must verify here too, and the file must stay untracked after.
    fp="$(
        cd "$tmp2" || exit 1
        printf 'int untracked_fn() { return 2; }\n' > Source/Core/src/Sync/Untracked.cpp
        # shellcheck source=agents/scripts/core/lib/review-ack.sh
        . "$REVIEW_ACK_LIB"
        ra_ita_untracked quiet || exit 1
        ra_fingerprint branch base
    )" || {
        rm -rf "$tmpd" "$tmp2"
        echo "record-review-verdict --selftest: FAIL — could not fingerprint the untracked-file fixture" >&2
        return 1
    }
    (cd "$tmp2" && printf 'branch\t%s\n' "$fp" > .review-ack &&
        printf '{"fingerprint":"%s","reviewer":"selftest","criteria_skipped":[]}\n' "$fp" > .review-findings.json)
    if ! (cd "$tmp2" && bash "$SELF" "0 findings" base >/dev/null 2>&1); then
        rm -rf "$tmpd" "$tmp2"
        echo "record-review-verdict --selftest: FAIL — refused a pre-ship-style ack over a diff with an untracked file" >&2
        return 1
    fi
    if [ -z "$(git -C "$tmp2" ls-files --others --exclude-standard -- Source/Core/src/Sync/Untracked.cpp)" ]; then
        rm -rf "$tmpd" "$tmp2"
        echo "record-review-verdict --selftest: FAIL — the untracked file was left registered in the index" >&2
        return 1
    fi
    rm -f "$tmp2/Source/Core/src/Sync/Untracked.cpp"
    # SMATCHET_SKIP_REVIEW_GATE=1 bypasses the artifact requirement (documented
    # emergency escape, mirrors pre-ship.sh) even with NO proof at all.
    (cd "$tmp2" && rm -f .review-ack .review-findings.json)
    if ! (cd "$tmp2" && SMATCHET_SKIP_REVIEW_GATE=1 bash "$SELF" "n/a — bypass" base >/dev/null 2>&1); then
        rm -rf "$tmpd" "$tmp2"
        echo "record-review-verdict --selftest: FAIL — SMATCHET_SKIP_REVIEW_GATE=1 bypass broken" >&2
        return 1
    fi
    # An unresolvable base_ref MUST be refused, not silently treated as "no
    # substantive diff" — ra_changed_files/ra_changed_lines swallow a bad ref's
    # git-diff error (2>/dev/null || true), so without this guard a substantive
    # diff against a never-fetched <base-ref> would record an unproven verdict.
    out="$(cd "$tmp2" && bash "$SELF" "n/a — trivial" no-such-ref-xyz 2>&1)" && {
        rm -rf "$tmpd" "$tmp2"
        echo "record-review-verdict --selftest: FAIL — recorded a verdict against an unresolvable base_ref" >&2
        return 1
    }
    case "$out" in
        *"does not resolve"*) ;;
        *) rm -rf "$tmpd" "$tmp2"
           echo "record-review-verdict --selftest: FAIL — unresolvable base_ref rejected for the wrong reason:" >&2
           printf '%s\n' "$out" | sed 's/^/    /' >&2
           return 1 ;;
    esac

    # --- Fingerprint must survive the ack-before-commit seam (Bugbot, PR #2221) ---
    # A branch that ALREADY has a prior first-party C++ commit, then acks the
    # NEXT delta while it's still uncommitted, then commits it: the fingerprint
    # recorded pre-commit (base...old-HEAD + worktree) must still match the one
    # recomputed post-commit (base...new-HEAD + empty worktree). Before the
    # commit-invariant _ra_branch_base fix this diverged whenever the two edits
    # touched the same file, because "diff A + diff B" concatenated two separate
    # hunks for that file while "diff A-to-C" (post-commit) produced one.
    local tmp3 fp3
    tmp3="$(mktemp -d)" \
        || { rm -rf "$tmpd" "$tmp2"; echo "record-review-verdict --selftest: FAIL — mktemp failed (tmp3)" >&2; return 1; }
    if ! (
        set -e
        cd "$tmp3"
        git init -q -b base .
        git config user.email selftest@local
        git config user.name selftest
        git config commit.gpgsign false
        printf '{"lint":{"zones":{"strict":["Source/Core/src/Sync/"]}}}\n' > project.config.json
        mkdir -p Source/Core/src/Sync
        echo "// base" > Source/Core/src/Sync/SelfTest.cpp
        git add -A && git commit -qm base
        git checkout -qb feature
        # Prior first-party C++ commit already on the branch, touching the SAME
        # file the next (to-be-acked) edit will also touch.
        printf '// first edit\n' >> Source/Core/src/Sync/SelfTest.cpp
        git commit -aqm first-edit
        # The delta to be reviewed/acked is left UNCOMMITTED here, mirroring
        # pre-ship.sh --ack-review running before the final commit.
        printf 'int self_test_fn() { return 1; }\n' >> Source/Core/src/Sync/SelfTest.cpp
    ); then
        rm -rf "$tmpd" "$tmp2" "$tmp3"
        echo "record-review-verdict --selftest: FAIL — could not build the ack-before-commit fixture" >&2
        return 1
    fi
    fp3="$(
        cd "$tmp3" || exit 1
        # shellcheck source=agents/scripts/core/lib/review-ack.sh
        . "$REVIEW_ACK_LIB"
        ra_fingerprint branch base
    )" || {
        rm -rf "$tmpd" "$tmp2" "$tmp3"
        echo "record-review-verdict --selftest: FAIL — could not compute the pre-commit fingerprint" >&2
        return 1
    }
    (cd "$tmp3" && printf 'branch\t%s\n' "$fp3" > .review-ack &&
        printf '{"fingerprint":"%s","reviewer":"selftest","criteria_skipped":[]}\n' "$fp3" > .review-findings.json)
    (cd "$tmp3" && git commit -aqm final)
    if ! (cd "$tmp3" && bash "$SELF" "0 findings" base >/dev/null 2>&1); then
        rm -rf "$tmpd" "$tmp2" "$tmp3"
        echo "record-review-verdict --selftest: FAIL — committing the acked delta invalidated its fingerprint" >&2
        return 1
    fi

    rm -rf "$tmpd" "$tmp2" "$tmp3"

    # The verdict line names who reviewed: the flag's value, `self` without it, nobody on n/a.
    local rv rv_dir
    rv_dir="$(mktemp -d)" || return 1
    git -C "$rv_dir" init -q
    git -C "$rv_dir" -c user.email=selftest@local -c user.name=selftest \
        -c commit.gpgsign=false commit -q --allow-empty -m seed
    rv="$(cd "$rv_dir" && bash "$SELF" "1 finding, fixed" HEAD --reviewer "code-review agent" 2>&1
        bash "$SELF" "0 findings" HEAD 2>&1
        bash "$SELF" "n/a — typo fix" HEAD --reviewer x 2>&1
        bash "$SELF" "0 findings" HEAD --reviewer "x (head=0000000)" 2>&1 || echo "rc=$?"
        bash "$SELF" "0 findings" HEAD --reviewer "" 2>&1 || echo "rc=$?"
        bash "$SELF" --independent "bot; 0 findings" --reviewer x 2>&1 || echo "rc=$?")"
    rm -rf "$rv_dir"
    if [ "$(sed -E 's/ \(head=[0-9a-f]{12}\)$//' <<< "$rv" | grep -c -x \
            -e 'adversarial-code-review: 1 finding, fixed; reviewer: code-review agent' \
            -e 'adversarial-code-review: 0 findings; reviewer: self' \
            -e 'adversarial-code-review: n/a — typo fix' -e 'rc=2')" -ne 6 ]; then
        echo "record-review-verdict --selftest: FAIL — reviewer field wrong:" >&2
        printf '%s\n' "$rv" | sed 's/^/    /' >&2
        return 1
    fi

    # --independent: a named reviewer is printed head-bound; a self-review is refused.
    local ind
    if ! ind="$(bash "$SELF" --independent "code-review agent run; 1 finding, fixed" 2>&1)"; then
        echo "record-review-verdict --selftest: FAIL — --independent refused a named reviewer:" >&2
        printf '%s\n' "$ind" | sed 's/^/    /' >&2
        return 1
    fi
    case "$ind" in
        "independent-review: code-review agent run; 1 finding, fixed (head="*")") ;;
        *) echo "record-review-verdict --selftest: FAIL — --independent printed an unexpected line: $ind" >&2
           return 1 ;;
    esac
    if bash "$SELF" --independent "self; 0 findings" >/dev/null 2>&1; then
        echo "record-review-verdict --selftest: FAIL — --independent accepted a self-review" >&2
        return 1
    fi
    echo "record-review-verdict --selftest: PASS"
}

# --sync-pr <n> may sit anywhere; the remaining words keep their positions.
SYNC_PR=""
REVIEWER=""
_reviewer_set=0
_args=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        --sync-pr)
            [ "$#" -ge 2 ] || { echo "record-review-verdict: --sync-pr needs a PR number" >&2; exit 2; }
            SYNC_PR="$2"; shift 2 ;;
        --sync-pr=*) SYNC_PR="${1#--sync-pr=}"; shift ;;
        --reviewer)
            [ "$#" -ge 2 ] || { echo "record-review-verdict: --reviewer needs a name" >&2; exit 2; }
            REVIEWER="$2"; _reviewer_set=1; shift 2 ;;
        --reviewer=*) REVIEWER="${1#--reviewer=}"; _reviewer_set=1; shift ;;
        *) _args+=("$1"); shift ;;
    esac
done
set -- "${_args[@]+"${_args[@]}"}"
# Validated before anything is stamped: never guess at a PR number.
if [ -n "$SYNC_PR" ] && ! [[ "$SYNC_PR" =~ ^[1-9][0-9]*$ ]]; then
    echo "record-review-verdict: --sync-pr takes a PR number, got '$SYNC_PR'" >&2
    exit 2
fi

# One line, and no parentheses or angle brackets: the name must not forge a `(head=…)`
# binding or read as an unfilled placeholder. --independent names its reviewer in the tail.
if [ "$_reviewer_set" -eq 1 ]; then
    case "$REVIEWER:${1:-}" in
        :* | *:--independent*)
            echo "record-review-verdict: --reviewer needs a name, and does not go with --independent" >&2
            exit 2 ;;
    esac
fi
case "$REVIEWER" in
    *$'\n'* | *'('* | *')'* | *'<'* | *'>'*)
        echo "record-review-verdict: --reviewer takes a plain one-line name, got '$REVIEWER'" >&2
        exit 2 ;;
esac

# _record_independent <"reviewer; N findings[, disposition]"> — print the
# `independent-review:` line for HEAD, validated by the same checker CI runs.
# No marker: the pre-push hook keys on the author's own verdict, not this one.
_record_independent() {
    local tail_text="$1" head files line rc=0
    head="$(git rev-parse --verify HEAD 2>/dev/null)" || {
        echo "record-review-verdict: no HEAD to bind the independent review to" >&2
        return 2
    }
    line="independent-review: ${tail_text} (head=${head:0:12})"
    files="$(mktemp)" || return 2
    # Any enforcement-surface path makes the checker require the line.
    printf '%s\n' "agents/scripts/core/check-pr-intent.sh" > "$files"
    PR_HEAD_SHA="$head" bash "$CHECKER" --independent-review --changed-files "$files" <<< "$line" >/dev/null || rc=$?
    rm -f "$files"
    if [ "$rc" -ne 0 ]; then
        echo "record-review-verdict: rejected '$tail_text' — expected \"<reviewer>; N findings[, <disposition>]\" naming someone other than the author" >&2
        return 1
    fi
    printf '%s\n' "$line"
}

case "${1:-}" in
    --selftest) run_selftest; exit $? ;;
    --help | -h) sed -n '2,65p' "$0"; exit 0 ;;
    --independent)
        [ -n "${2:-}" ] || {
            echo "record-review-verdict: usage: --independent \"<reviewer>; N findings[, <disposition>]\"" >&2
            exit 2
        }
        _record_independent "$2"
        exit $?
        ;;
    --independent=*)
        _record_independent "${1#--independent=}"
        exit $?
        ;;
    "")
        echo "record-review-verdict: missing verdict tail." >&2
        echo "  usage: bash record-review-verdict.sh \"N findings, <disposition>\" | \"n/a — <reason>\" [<base-ref>] [--sync-pr <n>]" >&2
        exit 2
        ;;
    *)
        _record "$1" "${2:-}" || exit $?
        if [ -n "$SYNC_PR" ]; then
            _sync_pr "$SYNC_PR" || exit $?
        fi
        ;;
esac
