#!/usr/bin/env bats
# tests/bats/script_freshness.bats
# ----------------------------------------------------------------------------
# Bats tests for agents/scripts/core/lib/script-freshness.sh — the shared
# gate-logic staleness detector (gate-tooling-run-from-stale-session-branch,
# process P1). Extracted from merge-gates.sh so pre-ship.sh and the other core
# gates inherit it; staleness in pre-ship fails in the WORSE direction (false
# GREENS — it passes a diff current develop would reject).
#
# Two layers are covered:
#   1. script_freshness_verdict — the fresh/stale/unverifiable classification,
#      driven through the positional blob-injection seam so no git/network is
#      needed, plus real-git cases in a throwaway repo.
#   2. warn_if_script_stale — the advisory wrapper's print/silence policy, and
#      its `set -e` safety (see below).
#
# THE `set -e` CASES ARE THE POINT, not padding. This helper is SOURCED into
# scripts that own their own shell options, several of which run `set -euo
# pipefail`. A bare `var="$(cmd)"` assignment propagates cmd's status, so a
# missing file would kill the calling gate outright. merge-gates.sh's inline
# original was accidentally immune (it used `local var="$(cmd)"`, and `local`'s
# own success masks the failure) — a mask the extraction loses. That regression
# was real: it took down pre-ship.sh's --selftest on first wiring. These tests
# pin the fix.
#
# Requires: bash, git, bats.
# ----------------------------------------------------------------------------

# Empty until setup makes it: teardown also runs when setup skips or fails before that.
SANDBOX=""

setup() {
    REPO_ROOT="$(git rev-parse --show-toplevel)"
    export REPO_ROOT
    LIB="$REPO_ROOT/agents/scripts/core/lib/script-freshness.sh"
    export LIB
    [ -r "$LIB" ]
    SANDBOX="$(mktemp -d)"
    export SANDBOX
}

teardown() {
    # `if`, not `[ … ] && rm`: as the LAST command in teardown a false test makes
    # teardown itself exit non-zero, and bats reports that instead of the real
    # failure. When setup dies at the `[ -r "$LIB" ]` assertion above, SANDBOX is
    # still empty — exactly when the true cause matters most. Same last-command
    # exit-status trap the library documents at its `unverifiable` branch.
    if [ -n "${SANDBOX:-}" ]; then
        rm -rf "$SANDBOX"
    fi
    return 0
}

# ============================================================================
# script_freshness_verdict — classification via the injection seam
# ============================================================================

@test "verdict: identical fingerprints -> fresh" {
    run bash -c '. "$LIB"; script_freshness_verdict "aaa" "aaa" some/path.sh; echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    [[ "$output" == "fresh" ]]
}

@test "verdict: differing fingerprints -> stale" {
    run bash -c '. "$LIB"; script_freshness_verdict "aaa" "bbb" some/path.sh; echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    [[ "$output" == "stale" ]]
}

@test "verdict: empty dev-side fingerprint -> unverifiable (never 'stale')" {
    # An absent develop blob means we could not LOOK, which is a different
    # operator response from "the logic is out of date". Collapsing the two
    # would cry wolf on every offline run.
    run bash -c '. "$LIB"; script_freshness_verdict "aaa" "" some/path.sh; echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    [[ "$output" == "unverifiable" ]]
}

@test "verdict: no relpaths declared -> unverifiable (nothing knowable)" {
    run bash -c '. "$LIB"; script_freshness_verdict "" ""; echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    [[ "$output" == "unverifiable" ]]
}

@test "verdict: outside any git checkout -> unverifiable, not a crash" {
    run bash -c 'cd "$SANDBOX"; . "$LIB"; script_freshness_verdict "" "" some/path.sh; echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    [[ "$output" == "unverifiable" ]]
}

@test "verdict: real git repo with no origin remote -> unverifiable (fetch fails, no stale-compare)" {
    # A failed fetch must NOT fall through to comparing against whatever the local
    # origin/develop happens to be — that would silently measure against an
    # arbitrarily old ref and report a confident, meaningless verdict.
    (
        set -e
        cd "$SANDBOX"; git init -q -b main .
        git config user.email t@l; git config user.name t
        echo x > file.sh; git add -A; git commit -qm base
    )
    run bash -c 'cd "$SANDBOX"; . "$LIB"; script_freshness_verdict "" "" file.sh; echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    [[ "$output" == "unverifiable" ]]
}

# ============================================================================
# Declared globs — expanded against the repo root, never the caller's CWD
# ============================================================================

# A repo with a REAL origin/develop, so fresh/stale is decidable rather than
# collapsing to `unverifiable` the way the no-remote cases above do. File-path
# remote: no network, deterministic.
_mk_repo_with_origin() {
    (
        set -e
        mkdir -p "$SANDBOX/origin"
        git init -q --bare -b develop "$SANDBOX/origin"
        git clone -q "$SANDBOX/origin" "$SANDBOX/work"
        cd "$SANDBOX/work"
        git config user.email t@l; git config user.name t
        mkdir -p rules.d sub
        echo entry            > entry.sh
        echo a                > rules.d/10-a.sh
        echo b                > rules.d/20-b.sh
        echo keep             > sub/.keep
        git add -A; git commit -qm base
        git push -q origin HEAD:develop
        git fetch -q origin develop
    )
}

@test "glob: a declared pattern expands against the repo root, not the caller's CWD" {
    # The bug this pins: pre-ship.sh never cd's to the repo root, so an unquoted
    # pattern at the call site expanded against wherever the gate was invoked
    # from. From any subdirectory it matched nothing, bash passed the literal
    # pattern through, the fingerprint blanked, and the verdict degraded to
    # `unverifiable` — which is SILENT. "Safe to push" with the guard dead.
    _mk_repo_with_origin
    run bash -c 'cd "$SANDBOX/work/sub"; . "$LIB"
        script_freshness_verdict "" "" entry.sh "rules.d/*.sh"
        echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    [[ "$output" == "fresh" ]]
}

@test "glob: the same pattern from the repo root agrees with the subdirectory run" {
    # CWD-independence is the actual property; equality across both is the test.
    _mk_repo_with_origin
    run bash -c 'cd "$SANDBOX/work"; . "$LIB"
        script_freshness_verdict "" "" entry.sh "rules.d/*.sh"
        echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    [[ "$output" == "fresh" ]]
}

@test "glob: an edit under the pattern is SEEN from a subdirectory (not silently dropped)" {
    # Proves the glob's members are really fingerprinted after expansion, rather
    # than the run passing for some unrelated reason.
    _mk_repo_with_origin
    echo drifted > "$SANDBOX/work/rules.d/20-b.sh"
    run bash -c 'cd "$SANDBOX/work/sub"; . "$LIB"
        script_freshness_verdict "" "" entry.sh "rules.d/*.sh"
        echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    [[ "$output" == "stale" ]]
}

# Push a file to origin/develop that the work checkout will NOT have, then make
# origin/develop visible locally without merging it — the shape of a session
# branch that predates a newly added lint rule.
_add_devonly_rule() {
    (
        set -e
        git clone -q "$SANDBOX/origin" "$SANDBOX/other"
        cd "$SANDBOX/other"
        git config user.email t@l; git config user.name t
        mkdir -p rules.d
        echo brandnew > rules.d/30-new.sh
        git add -A; git commit -qm "develop gains a rule"
        git push -q origin HEAD:develop
    )
    git -C "$SANDBOX/work" fetch -q origin develop
}

@test "glob: a file develop has and the checkout LACKS reads stale, not fresh" {
    # The half-set bug: expanding the pattern over the local worktree only means a
    # develop-only file is enumerated on neither side, so both fingerprints omit it
    # equally and the verdict was `fresh` — pre-ship printing "Safe to push" while
    # running a rule set develop had already moved past. One layer below the CWD
    # fix: that corrected WHERE the pattern expands, this corrects what it expands
    # OVER. The unmatched-pattern guard never fired here — the glob matched a
    # strict SUBSET, not nothing.
    _mk_repo_with_origin
    _add_devonly_rule
    # Precondition, so the test cannot pass by the file being absent from develop too.
    run git -C "$SANDBOX/work" cat-file -e origin/develop:rules.d/30-new.sh
    [ "$status" -eq 0 ]
    [ ! -e "$SANDBOX/work/rules.d/30-new.sh" ]

    run bash -c 'cd "$SANDBOX/work"; . "$LIB"
        script_freshness_verdict "" "" entry.sh "rules.d/*.sh"
        echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    # `stale`, NOT `unverifiable`: this is known drift, and unverifiable is silent
    # by default, which would leave the operator with the same false green.
    [[ "$output" == "stale" ]]
}

@test "glob: syncing the missing file back makes it fresh again (no false positive)" {
    # The failure mode a too-eager fix would introduce: every checkout permanently
    # stale. Same fixture, drift resolved.
    _mk_repo_with_origin
    _add_devonly_rule
    git -C "$SANDBOX/work" merge -q origin/develop
    run bash -c 'cd "$SANDBOX/work"; . "$LIB"
        script_freshness_verdict "" "" entry.sh "rules.d/*.sh"
        echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    [[ "$output" == "fresh" ]]
}

@test "glob: a develop-only file is seen from a subdirectory too" {
    # Both halves of the glob handling have to hold at once: root-relative
    # expansion AND develop-side enumeration.
    _mk_repo_with_origin
    _add_devonly_rule
    run bash -c 'cd "$SANDBOX/work/sub"; . "$LIB"
        script_freshness_verdict "" "" entry.sh "rules.d/*.sh"
        echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    [[ "$output" == "stale" ]]
}

@test "glob: a MULTI-LEVEL pattern sees develop-only files too" {
    # The first cut of the develop-side fix stripped the last component and handed
    # the remainder to `ls-tree` as a tree-ish. For `rules/*/*.sh` that is
    # `origin/develop:rules/*` — git does NOT expand wildcards in a rev:path, so it
    # resolved nothing, the develop side came back empty, and the verdict silently
    # returned to `fresh`. Single-level patterns hid it (CodeRabbit, PR #1996).
    (
        set -e
        mkdir -p "$SANDBOX/origin"
        git init -q --bare -b develop "$SANDBOX/origin"
        git clone -q "$SANDBOX/origin" "$SANDBOX/work"
        cd "$SANDBOX/work"
        git config user.email t@l; git config user.name t
        mkdir -p rules/one
        echo entry > entry.sh
        echo a > rules/one/local.sh
        git add -A; git commit -qm base; git push -q origin HEAD:develop
        git clone -q "$SANDBOX/origin" "$SANDBOX/other"
        cd "$SANDBOX/other"
        git config user.email t@l; git config user.name t
        mkdir -p rules/two
        echo devonly > rules/two/develop-only.sh
        git add -A; git commit -qm nested; git push -q origin HEAD:develop
    )
    git -C "$SANDBOX/work" fetch -q origin develop
    run bash -c 'cd "$SANDBOX/work"; . "$LIB"
        script_freshness_verdict "" "" entry.sh "rules/*/*.sh"
        echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    [[ "$output" == "stale" ]]
}

@test "glob: matching honours bash's leading-dot rule, like pathname expansion" {
    # `case` matches a dot-prefixed segment against `*`; pathname expansion does
    # not. Left unequal, the develop side would admit `rules/.hidden/rule.sh` that
    # the local glob can never produce, and a checkout with nothing wrong would
    # read `stale` permanently (CodeRabbit, PR #1996). Neither `*` nor `[.]`
    # matches a leading dot — only a literal one does.
    run bash -c '. "$LIB"
        script_freshness_glob_match "rules/*/*.sh"       "rules/.hidden/rule.sh"  && echo DOT_VIA_STAR
        script_freshness_glob_match "rules/[.]hidden/*.sh" "rules/.hidden/rule.sh" && echo DOT_VIA_BRACKET
        script_freshness_glob_match "rules/.hidden/*.sh" "rules/.hidden/rule.sh"  && echo DOT_VIA_LITERAL
        script_freshness_glob_match "rules/*/*.sh"       "rules/visible/rule.sh"  && echo VISIBLE_OK
        true'
    [ "$status" -eq 0 ]
    # Both must be absent: `*` and `[.]` do not match a leading dot.
    [[ "$output" != *"DOT_VIA_STAR"* ]]
    [[ "$output" != *"DOT_VIA_BRACKET"* ]]
    # An explicit literal dot does match, and ordinary segments are unaffected.
    [[ "$output" == *"DOT_VIA_LITERAL"* ]]
    [[ "$output" == *"VISIBLE_OK"* ]]
}

@test "glob: matcher and real pathname expansion agree on a hidden directory" {
    # The property that actually matters is AGREEMENT between the two sides, so
    # assert it against the shell rather than against my model of the shell.
    mkdir -p "$SANDBOX/agree/rules/.hidden" "$SANDBOX/agree/rules/visible"
    : > "$SANDBOX/agree/rules/.hidden/rule.sh"
    : > "$SANDBOX/agree/rules/visible/rule.sh"
    run bash -c 'cd "$SANDBOX/agree"; . "$LIB"
        for f in rules/*/*.sh; do
            script_freshness_glob_match "rules/*/*.sh" "$f" || echo "DISAGREE_LOCAL:$f"
        done
        # The hidden path exists but pathname expansion excluded it; the matcher
        # must exclude it too.
        script_freshness_glob_match "rules/*/*.sh" "rules/.hidden/rule.sh" && echo DISAGREE_DEV
        true'
    [ "$status" -eq 0 ]
    [[ "$output" != *"DISAGREE_LOCAL"* ]]
    [[ "$output" != *"DISAGREE_DEV"* ]]
}

@test "glob: matching treats / as a hard boundary, like pathname expansion" {
    # `case "$path" in $pattern)` lets `*` swallow `/`, which would make the develop
    # side match paths the local shell glob never produces — the two halves of the
    # comparison would then be over different sets.
    run bash -c '. "$LIB"
        script_freshness_glob_match "rules/*.sh"   "rules/a/b.sh"             && echo CROSSED
        script_freshness_glob_match "rules/*/*.sh" "rules/two/develop-only.sh" && echo NESTED_OK
        script_freshness_glob_match "rules/*/*.sh" "rules/x.sh"               && echo DEPTH_BAD
        true'
    [ "$status" -eq 0 ]
    [[ "$output" != *"CROSSED"* ]]
    [[ "$output" == *"NESTED_OK"* ]]
    [[ "$output" != *"DEPTH_BAD"* ]]
}

@test "glob: a pattern matching NOTHING is unverifiable, never a silently smaller set" {
    # The hole one level up: dropping an unmatched pattern would shrink the
    # declared set and let the remaining files compare clean — a false 'fresh'.
    _mk_repo_with_origin
    run bash -c 'cd "$SANDBOX/work"; . "$LIB"
        script_freshness_verdict "" "" entry.sh "no-such-dir/*.sh"
        echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    [[ "$output" == "unverifiable" ]]
}

@test "glob: expansion survives set -euo pipefail (no unmatched-glob crash)" {
    _mk_repo_with_origin
    run bash -c 'set -euo pipefail; cd "$SANDBOX/work"; . "$LIB"
        script_freshness_verdict "" "" "no-such-dir/*.sh"
        echo "verdict=$SCRIPT_FRESHNESS_VERDICT"
        echo SURVIVED'
    [ "$status" -eq 0 ]
    [[ "$output" == *"verdict=unverifiable"* ]]
    [[ "$output" == *"SURVIVED"* ]]
}

# ============================================================================
# `set -e` safety — the regression that broke pre-ship.sh --selftest
# ============================================================================

@test "set -e: a MISSING declared file degrades to unverifiable, does not kill the caller" {
    run bash -c 'set -euo pipefail; . "$LIB"
        script_freshness_verdict "" "" no/such/file.sh
        echo "verdict=$SCRIPT_FRESHNESS_VERDICT"
        echo "SURVIVED"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"verdict=unverifiable"* ]]
    [[ "$output" == *"SURVIVED"* ]]
}

@test "set -e: warn_if_script_stale on a missing file returns 0 and the caller continues" {
    run bash -c 'set -euo pipefail; . "$LIB"
        warn_if_script_stale "some gate" no/such/file.sh
        echo "SURVIVED"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"SURVIVED"* ]]
}

@test "set -e: warn_if_script_stale outside a git checkout does not kill the caller" {
    run bash -c 'set -euo pipefail; cd "$SANDBOX"; . "$LIB"
        warn_if_script_stale "some gate" any/path.sh
        echo "SURVIVED"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"SURVIVED"* ]]
}

@test "set -u: sourcing and calling with no optional env set is clean" {
    run bash -c 'set -euo pipefail; . "$LIB"
        script_freshness_verdict "aaa" "aaa" p.sh
        warn_if_script_stale "g" p.sh
        echo "SURVIVED"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"SURVIVED"* ]]
}

# ============================================================================
# warn_if_script_stale — print / silence policy
# ============================================================================

@test "warn: stale prints a caveat naming the out-of-date-logic risk" {
    # Real-git stale case: a tracked file whose on-disk content differs from
    # origin/develop. Uses the repo under test (which has an origin) and dirties
    # a file in place is not safe here, so drive it through the seam instead and
    # assert the wrapper's own message path via a stale verdict.
    run bash -c '. "$LIB"
        script_freshness_verdict() { SCRIPT_FRESHNESS_VERDICT=stale; }
        warn_if_script_stale "pre-ship gate logic" p.sh'
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARN"* ]]
    [[ "$output" == *"pre-ship gate logic"* ]]
    [[ "$output" == *"differs from origin/develop"* ]]
    [[ "$output" == *"OUT-OF-DATE"* ]]
}

@test "warn: fresh is completely silent (no noise on the common path)" {
    run bash -c '. "$LIB"
        script_freshness_verdict() { SCRIPT_FRESHNESS_VERDICT=fresh; }
        warn_if_script_stale "pre-ship gate logic" p.sh'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "warn: unverifiable is silent by default (offline is the common local case)" {
    run bash -c '. "$LIB"
        script_freshness_verdict() { SCRIPT_FRESHNESS_VERDICT=unverifiable; }
        warn_if_script_stale "pre-ship gate logic" p.sh'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "warn: unverifiable prints under SCRIPT_FRESHNESS_VERBOSE=1" {
    run bash -c '. "$LIB"
        script_freshness_verdict() { SCRIPT_FRESHNESS_VERDICT=unverifiable; }
        SCRIPT_FRESHNESS_VERBOSE=1 warn_if_script_stale "pre-ship gate logic" p.sh'
    [ "$status" -eq 0 ]
    [[ "$output" == *"freshness unverifiable"* ]]
}

# ============================================================================
# Wiring — the callers actually declare a set that includes the detector itself
# ============================================================================

@test "wiring: merge-gates.sh sources the lib and fingerprints it" {
    grep -q 'lib/script-freshness.sh' "$REPO_ROOT/agents/scripts/core/merge-gates.sh"
    # The detector must be inside its own declared set: a stale copy of it is the
    # one blind spot that would hide every other file's staleness.
    grep -q '"agents/scripts/core/lib/script-freshness.sh"' "$REPO_ROOT/agents/scripts/core/merge-gates.sh"
}

@test "wiring: pre-ship.sh passes its rules glob QUOTED, so the lib expands it" {
    # pre-ship.sh is the consuming product's pre-ship runner; the standalone agent
    # layer has none. Keyed on Source/, not on the file, so a host-side deletion fails.
    [ -d "$REPO_ROOT/Source" ] || skip "scripts/dev/pre-ship.sh is product tooling (standalone agent layer)"
    # Without the quotes the shell expands the pattern at the call site against
    # the invoking CWD and the root-relative expansion in the lib never runs —
    # the fix is inert and the silent-degrade returns. Cheap to un-fix by
    # "tidying" the quotes away, so pin it.
    run grep -n 'lint-rules\.d' "$REPO_ROOT/scripts/dev/pre-ship.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *'"agents/scripts/project/lint-rules.d/*.sh"'* ]]
}

@test "wiring: pre-ship.sh's declared non-glob relpaths all resolve under the repo root" {
    # pre-ship.sh is the consuming product's pre-ship runner; the standalone agent
    # layer has none. Keyed on Source/, not on the file, so a host-side deletion fails.
    [ -d "$REPO_ROOT/Source" ] || skip "scripts/dev/pre-ship.sh is product tooling (standalone agent layer)"
    # A typo'd or relocated declared path fingerprints as missing and degrades the
    # whole check to `unverifiable`, silently. Assert every literal one exists.
    local rel
    for rel in scripts/dev/pre-ship.sh \
               agents/scripts/project/test-lint-rules.sh \
               agents/scripts/core/lib/review-ack.sh \
               agents/scripts/core/lib/script-freshness.sh; do
        grep -q "\"$rel\"" "$REPO_ROOT/scripts/dev/pre-ship.sh"
        [ -e "$REPO_ROOT/$rel" ]
    done
    # …and the glob resolves to a non-empty set. Counting positional parameters
    # would NOT establish that: with no match bash retains the pattern as one
    # literal word, so `set -- <pattern>; [ $# -gt 0 ]` passes on zero matches —
    # the very unmatched-glob-survives-as-a-literal behaviour this suite exists
    # to pin, reproduced in the assertion meant to catch it. Count paths that
    # actually EXIST, the same test the library itself applies.
    local matched=0 f
    for f in "$REPO_ROOT"/agents/scripts/project/lint-rules.d/*.sh; do
        [ -e "$f" ] || continue
        matched=$((matched + 1))
    done
    [ "$matched" -gt 0 ]
}

@test "wiring: pre-ship.sh warns before its PASS line, not at startup" {
    # pre-ship.sh is the consuming product's pre-ship runner; the standalone agent
    # layer has none. Keyed on Source/, not on the file, so a host-side deletion fails.
    [ -d "$REPO_ROOT/Source" ] || skip "scripts/dev/pre-ship.sh is product tooling (standalone agent layer)"
    # A caveat printed ahead of minutes of gate output has scrolled away by the
    # time the verdict lands — and the verdict is what it qualifies.
    local warn_line pass_line
    warn_line="$(grep -n 'warn_if_script_stale' "$REPO_ROOT/scripts/dev/pre-ship.sh" | tail -1 | cut -d: -f1)"
    pass_line="$(grep -n 'pre-ship: PASS — formatted' "$REPO_ROOT/scripts/dev/pre-ship.sh" | tail -1 | cut -d: -f1)"
    [ -n "$warn_line" ]
    [ -n "$pass_line" ]
    [ "$warn_line" -lt "$pass_line" ]
}

# ============================================================================
# glob: a LOCAL-ONLY match is "ahead", not "unknown" (finding #1996)
# ============================================================================
# Under the old literal rule a glob-matched file present here and absent on
# origin/develop blanked BOTH fingerprints -> `unverifiable`, which
# warn_if_script_stale prints NOTHING for. pre-ship.sh declares
# `agents/scripts/project/lint-rules.d/*.sh`, so ANY branch adding one lint rule
# silently switched off the whole freshness caveat — including for the OTHER
# declared files that had genuinely drifted. A detector whose job is to prevent a
# false green produced one.

@test "glob: adding a local-only file does NOT silence a real drift in a sibling" {
    _mk_repo_with_origin
    # entry.sh genuinely drifts from develop...
    echo entry-DRIFTED > "$SANDBOX/work/entry.sh"
    # ...and the branch also adds a brand-new rule that develop has never seen.
    echo local-only > "$SANDBOX/work/rules.d/99-local.sh"
    run bash -c '. "$LIB"
        script_freshness_fetch() { return 0; }
        cd "$SANDBOX/work"
        SCRIPT_FRESHNESS_ROOT_HINT="$SANDBOX/work" \
          script_freshness_verdict "" "" "entry.sh" "rules.d/*.sh"
        echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    # Pre-fix this was `unverifiable` — silent, and the drift in entry.sh lost.
    [[ "$output" == "stale" ]]
}

@test "glob: a local-only file alone (nothing drifted) still reads fresh" {
    _mk_repo_with_origin
    echo local-only > "$SANDBOX/work/rules.d/99-local.sh"
    run bash -c '. "$LIB"
        script_freshness_fetch() { return 0; }
        cd "$SANDBOX/work"
        SCRIPT_FRESHNESS_ROOT_HINT="$SANDBOX/work" \
          script_freshness_verdict "" "" "entry.sh" "rules.d/*.sh"
        echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    # Being AHEAD is not staleness: the local-only file drops out of both sides
    # and the remaining declared files decide. Guards the false-positive side.
    [[ "$output" == "fresh" ]]
}

@test "glob: the develop-side rule is untouched - a file only on develop still reads stale" {
    _mk_repo_with_origin
    # Push a rule to develop the work checkout will not have, without merging.
    (
        set -e
        git clone -q "$SANDBOX/origin" "$SANDBOX/other"
        cd "$SANDBOX/other"; git config user.email t@l; git config user.name t
        mkdir -p rules.d; echo c > rules.d/30-new.sh
        git add -A; git commit -qm add-rule; git push -q origin HEAD:develop
    )
    git -C "$SANDBOX/work" fetch -q origin develop
    run bash -c '. "$LIB"
        script_freshness_fetch() { return 0; }
        cd "$SANDBOX/work"
        SCRIPT_FRESHNESS_ROOT_HINT="$SANDBOX/work" \
          script_freshness_verdict "" "" "entry.sh" "rules.d/*.sh"
        echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$status" -eq 0 ]
    # BEHIND is real drift and must stay `stale` — the #1996 fix must not have
    # made the mirror case permissive too.
    [[ "$output" == "stale" ]]
}

# ============================================================================
# Host pin: a layer mounted as a submodule is current when it matches the commit
# the HOST's origin/develop pins, however far the layer's own develop has moved.
# ============================================================================

# _mk_host_with_layer — $SANDBOX/host mounts the _mk_repo_with_origin repo at layer/,
# pinned on its origin/develop; the layer's develop then moves on.
_mk_host_with_layer() {
    _mk_repo_with_origin
    (
        set -e
        git init -q --bare -b develop "$SANDBOX/host-origin"
        git clone -q "$SANDBOX/host-origin" "$SANDBOX/host"
        cd "$SANDBOX/host"
        git config user.email t@l; git config user.name t
        git -c protocol.file.allow=always submodule --quiet add -b develop "$SANDBOX/origin" layer
        git commit -qm pin; git push -q origin HEAD:develop; git fetch -q origin develop
        cd "$SANDBOX/work"
        echo newer > entry.sh; git commit -qam newer; git push -q origin HEAD:develop
        git -C "$SANDBOX/host/layer" fetch -q origin develop
    )
}
_pin_match() {
    run bash -c '. "$LIB"; cd "$SANDBOX"
        SCRIPT_FRESHNESS_ROOT_HINT="$1" script_freshness_matches_host_pin entry.sh rules.d/10-a.sh && echo match || echo no-match' _ "$1"
}

@test "host pin: a mount behind the layer's develop but at the host's pin matches" {
    _mk_host_with_layer
    run bash -c '. "$LIB"; SCRIPT_FRESHNESS_ROOT_HINT="$SANDBOX/host/layer" script_freshness_verdict "" "" entry.sh; echo "$SCRIPT_FRESHNESS_VERDICT"'
    [ "$output" = "stale" ]
    _pin_match "$SANDBOX/host/layer"
    [ "$output" = "match" ]
}

@test "host pin: a mount the host's develop has moved past does not match" {
    _mk_host_with_layer
    # Another session bumps the pin; this mount stays where it was.
    (
        set -e
        git clone -q "$SANDBOX/host-origin" "$SANDBOX/host2"
        cd "$SANDBOX/host2"; git config user.email t@l; git config user.name t
        git update-index --cacheinfo "160000,$(git -C "$SANDBOX/work" rev-parse HEAD),layer"
        git commit -qm bump; git push -q origin HEAD:develop
    )
    # The helper itself fetches the host's develop, so the bump is seen.
    _pin_match "$SANDBOX/host/layer"
    [ "$output" = "no-match" ]
}

@test "host pin: a locally edited gate file does not match" {
    _mk_host_with_layer
    echo edited > "$SANDBOX/host/layer/rules.d/10-a.sh"
    _pin_match "$SANDBOX/host/layer"
    [ "$output" = "no-match" ]
}

@test "host pin: a standalone checkout has no pin to match" {
    _mk_repo_with_origin
    _pin_match "$SANDBOX/work"
    [ "$output" = "no-match" ]
}

@test "host pin: a failed host fetch does not match" {
    _mk_host_with_layer
    rm -rf "$SANDBOX/host-origin"
    _pin_match "$SANDBOX/host/layer"
    [ "$output" = "no-match" ]
}
