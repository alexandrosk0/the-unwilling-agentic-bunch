#!/usr/bin/env bats
# tests/bats/plan_lock_gate.bats
# ----------------------------------------------------------------------------
# Bats tests for agents/scripts/core/plan-lock-gate.sh — Layer C decision logic.
# The decision function is exercised headless (sourced + an injected changed-file
# list + a synthetic lock table via LTC_ROWS_OVERRIDE); the fail-CLOSED base and
# three-dot symmetry are exercised against a throwaway git fixture.
# ----------------------------------------------------------------------------

setup() {
    REPO_ROOT="$(git rev-parse --show-toplevel)"
    GATE="$REPO_ROOT/agents/scripts/core/plan-lock-gate.sh"
    LIB="$REPO_ROOT/agents/scripts/core/lock-table-cache.sh"
    ROWS="$(mktemp)"
    # Dynamic "fresh" epoch (now) so the <14-day-cutoff collision cases never
    # expire on calendar time. A feat/other (cross) lock covering two paths.
    FRESH="$(date -u +%s)"
    {
        printf 'feat/other\t%s\totherslug\tSource/Core/src/Sync/Foo.cpp\n' "$FRESH"
        printf 'feat/other\t%s\totherslug\tSource/Core/src/Persistence/\n' "$FRESH"
    } > "$ROWS"
    export LTC_ROWS_OVERRIDE="$ROWS"
    export LTC_PROJ="$REPO_ROOT"
    export SMATCHET_REGISTRY_OS=posix
}
teardown() { rm -f "$ROWS"; }

# stdin = changed files; sources both libs in a subshell and runs the decider.
run_decide() { # $1 = head ref, $2 = newline-separated changed paths
    ( . "$LIB" >/dev/null 2>&1; . "$GATE" >/dev/null 2>&1
      printf '%s\n' "$2" | plan_lock_gate_decide "$1" )
}

@test "decide: a changed file overlapping an OTHER-branch lock reds (collision)" {
    run run_decide my-feature "Source/Core/src/Sync/Foo.cpp"
    [ "$status" -eq 1 ]
    [[ "$output" == *"otherslug"* ]]
    [[ "$output" == *"::error"* ]]
}

@test "decide: a dir-prefix overlap with an OTHER-branch lock reds" {
    run run_decide my-feature "Source/Core/src/Persistence/Db.cpp"
    [ "$status" -eq 1 ]
    [[ "$output" == *"otherslug"* ]]
}

@test "decide: my OWN branch's lock never blocks me (head == lock branch)" {
    run run_decide feat/other "Source/Core/src/Sync/Foo.cpp"
    [ "$status" -eq 0 ]
}

@test "decide: a changed file under no lock passes" {
    run run_decide my-feature "Source/Core/src/Ui/Unlocked.cpp"
    [ "$status" -eq 0 ]
}

@test "decide: a STALE (>14d) other-branch lock is non-blocking (F3)" {
    printf 'feat/other\t1\toldslug\tSource/Core/src/Sync/Foo.cpp\n' > "$ROWS"
    run run_decide my-feature "Source/Core/src/Sync/Foo.cpp"
    [ "$status" -eq 0 ]
}

@test "decide: an empty/detached lock branch is unattributable (non-blocking)" {
    # "detached" is the literal lock-claim.sh used to record from a detached HEAD.
    for br in '' detached; do
        printf '%s\t%s\tnobr\tSource/Core/src/Sync/Foo.cpp\n' "$br" "$(date -u +%s)" > "$ROWS"
        run run_decide my-feature "Source/Core/src/Sync/Foo.cpp"
        [ "$status" -eq 0 ]
    done
}

@test "decide: an UNDETERMINED lock table (rc=2) FAILS CLOSED (hard-net contract)" {
    # Unlike Layers A/B (advisory, fail-open), the Layer C hard net must red on
    # an unverifiable lock state, not silently pass. Force rc=2 via a stub.
    run bash -c ". '$LIB' >/dev/null 2>&1; . '$GATE' >/dev/null 2>&1
        ltc_covering_slugs() { return 2; }
        printf 'Source/Core/src/Sync/Foo.cpp\n' | plan_lock_gate_decide my-feature"
    [ "$status" -eq 1 ]
    [[ "$output" == *"undetermined"* ]]
}

# A lock table of three cross-branch locks, one directory each.
three_locks() {
    local t; t="$(date -u +%s)"
    {
        printf 'feat/a\t%s\talpha-lock\tSource/A/\n' "$t"
        printf 'feat/b\t%s\tbeta-lock\tSource/B/\n' "$t"
        printf 'feat/c\t%s\tgamma-lock\tSource/C/\n' "$t"
    } > "$ROWS"
}

@test "decide: one slug over 15 files -> a slug summary + ONE per-lock line, never one per file" {
    # GitHub keeps 10 error annotations per step; a per-file shape made a 10+
    # file red unwaivable (Smatchet #2719). Two lines, whatever the file count.
    local files="" i
    for i in $(seq 1 15); do files+="Source/Core/src/Persistence/F$i.cpp"$'\n'; done
    run run_decide my-feature "$files"
    [ "$status" -eq 1 ]
    [ "$(grep -c '^::error' <<<"$output")" -eq 2 ]
    [ "$(sed -n 1p <<<"$output")" = "::error::plan-lock-gate: plan-lock-slugs: 1 [otherslug] — this PR overlaps the write set of plan-lock(s) held by other branches, listed here. One line per lock follows; each lock needs its own disposition." ]
    line2="$(sed -n 2p <<<"$output")"
    [[ "$line2" == "::error::plan-lock-gate: 15 changed file(s) (Source/Core/src/Persistence/F1.cpp, "* ]]
    [[ "$line2" == *"F15.cpp) — each overlaps the write set of plan-lock 'otherslug', held by a different branch. File or extend"* ]]
    [[ "$line2" == *"'plan-lock-disposition:otherslug' label or a PR-body line 'plan-lock-disposition: otherslug — <why crossing it is safe>'"* ]]
}

@test "decide: 3 slugs over 12 files -> summary lists all three sorted, then one line per lock" {
    three_locks
    local files="" d i
    for d in C A B; do for i in 1 2 3 4; do files+="Source/$d/f$i.cpp"$'\n'; done; done
    run run_decide my-feature "$files"
    [ "$status" -eq 1 ]
    [ "$(grep -c '^::error' <<<"$output")" -eq 4 ]
    [[ "$(sed -n 1p <<<"$output")" == "::error::plan-lock-gate: plan-lock-slugs: 3 [alpha-lock,beta-lock,gamma-lock] — "* ]]
    [[ "$(sed -n 2p <<<"$output")" == *"4 changed file(s) (Source/A/f1.cpp, Source/A/f2.cpp, Source/A/f3.cpp, Source/A/f4.cpp) — each overlaps the write set of plan-lock 'alpha-lock'"* ]]
    [[ "$(sed -n 3p <<<"$output")" == *"plan-lock 'beta-lock', held by"* ]]
    [[ "$(sed -n 4p <<<"$output")" == *"plan-lock 'gamma-lock', held by"* ]]
}

@test "decide: a long file list is capped per annotation; the job summary lists every file" {
    local files="" i sum
    for i in $(seq 1 7); do files+="Source/Core/src/Persistence/F$i.cpp"$'\n'; done
    sum="$(mktemp)"
    run bash -c ". '$LIB' >/dev/null 2>&1; . '$GATE' >/dev/null 2>&1
        PLAN_LOCK_GATE_FILES_SHOWN=3
        printf '%s' '$files' | plan_lock_gate_decide my-feature '$sum'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"7 changed file(s) (Source/Core/src/Persistence/F1.cpp, Source/Core/src/Persistence/F2.cpp, Source/Core/src/Persistence/F3.cpp, and 4 more (the job summary lists every file)) — each overlaps"* ]]
    grep -qx '### plan-lock `otherslug` (held by a different branch)' "$sum"
    [ "$(grep -c '^- `Source/Core/src/Persistence/F[0-9]*.cpp`$' "$sum")" -eq 7 ]
    rm -f "$sum"
}

@test "decide: a path's % / CR / LF is escaped, so it cannot end or inject an annotation" {
    run run_decide my-feature "Source/Core/src/Persistence/a%0Ab.cpp"
    [ "$status" -eq 1 ]
    [ "$(grep -c '^::error' <<<"$output")" -eq 2 ]
    [[ "$output" == *"(Source/Core/src/Persistence/a%250Ab.cpp)"* ]]
    run run_decide my-feature $'Source/Core/src/Persistence/c\rd.cpp'
    [ "$status" -eq 1 ]
    [[ "$output" == *"(Source/Core/src/Persistence/c%0Dd.cpp)"* ]]
    [[ "$output" != *$'\r'* ]]
    # LF cannot arrive inside a stdin line, so pin the escaper itself.
    # Through a variable: Git Bash drops a CR written inside $( ) itself.
    local raw=$'x\ny\rz%'
    [ "$(. "$GATE" >/dev/null 2>&1; _plg_esc "$raw")" = "x%0Ay%0Dz%25" ]
}

@test "decide: the summary reads as a collision to a pre-summary reader, yet yields it no slug" {
    # An older merge actor classifies a red by "overlaps the write set of
    # plan-lock" before its infra regex, and takes slugs only after the phrase
    # with a quote. The summary must hit the first and never the second, or a
    # slug like fix-missing-x makes an old reader call a collision red infra.
    printf 'feat/other\t%s\tfix-missing-x\tSource/X/\n' "$(date -u +%s)" > "$ROWS"
    run run_decide my-feature "Source/X/a.cpp"
    [ "$status" -eq 1 ]
    local sum; sum="$(sed -n 1p <<<"$output")"
    [[ "$sum" == *"plan-lock-slugs: 1 [fix-missing-x]"* ]]
    [[ "$sum" == *"overlaps the write set of plan-lock"* ]]
    [[ "$sum" != *"overlaps the write set of plan-lock '"* ]]
}

@test "decide: a mixed red prints summary, then the infra line, then the per-lock lines" {
    # The infra line must precede the per-lock lines: with 8+ locks they would
    # push it past GitHub's 10-per-step cap and the red would read as stale.
    run bash -c ". '$LIB' >/dev/null 2>&1; . '$GATE' >/dev/null 2>&1
        ltc_covering_slugs() { case \"\$1\" in u*) return 2 ;; *) printf 'lock-%s' \"\${1%%.*}\"; return 0 ;; esac; }
        printf '%s\n' a.cpp b.cpp c.cpp d.cpp e.cpp f.cpp g.cpp h.cpp i.cpp u1.cpp | plan_lock_gate_decide my-feature"
    [ "$status" -eq 1 ]
    [ "$(grep -c '^::error' <<<"$output")" -eq 11 ]
    [[ "$(sed -n 1p <<<"$output")" == "::error::plan-lock-gate: plan-lock-slugs: 9 ["* ]]
    [[ "$(sed -n 2p <<<"$output")" == "::error::plan-lock-gate: lock table unavailable/undetermined (rc=2) while evaluating 1 changed file(s) (u1.cpp);"* ]]
    [[ "$(sed -n 3p <<<"$output")" == *"plan-lock 'lock-a', held by"* ]]
}

@test "decide: every undetermined file folds into ONE infrastructure line" {
    run bash -c ". '$LIB' >/dev/null 2>&1; . '$GATE' >/dev/null 2>&1
        ltc_covering_slugs() { return 2; }
        for i in \$(seq 1 12); do printf 'f%s.cpp\n' \"\$i\"; done | plan_lock_gate_decide my-feature"
    [ "$status" -eq 1 ]
    [ "$(grep -c '^::error' <<<"$output")" -eq 1 ]
    [[ "$output" == "::error::plan-lock-gate: lock table unavailable/undetermined (rc=2) while evaluating 12 changed file(s) (f1.cpp, "* ]]
    [[ "$output" == *"unverifiable lock state"* ]]
    [[ "$output" != *"plan-lock-slugs"* ]]
}

@test "PLAN_LOCK_GATE_SLUGS_PREFIX: the gate and the readers' parser agree byte for byte" {
    local a b
    a="$(. "$GATE" >/dev/null 2>&1; printf '%s' "$PLAN_LOCK_GATE_SLUGS_PREFIX")"
    b="$(. "$REPO_ROOT/agents/scripts/core/merge-gates.d/20-planlock-slugs.sh"; printf '%s' "$MERGE_GATES_PLANLOCK_SLUGS_PREFIX")"
    [ -n "$a" ]
    [ "$a" = "$b" ]
}

@test "round trip: the readers' parser recovers every slug from the gate's own output, even cut to 10 annotations" {
    # 12 locks -> 13 gate lines; GitHub would keep the first 10. The re-check
    # sees them all; the annotation reader sees 10 and trusts the summary.
    local i t files="" out
    t="$(date -u +%s)"
    : > "$ROWS"
    for i in $(seq 10 21); do
        printf 'feat/o%s\t%s\tlock-%s\tSource/L%s/\n' "$i" "$t" "$i" "$i" >> "$ROWS"
        files+="Source/L$i/x.cpp"$'\n'
    done
    run run_decide my-feature "$files"
    [ "$status" -eq 1 ]
    [ "$(grep -c '^::error' <<<"$output")" -eq 13 ]
    local want="lock-10 lock-11 lock-12 lock-13 lock-14 lock-15 lock-16 lock-17 lock-18 lock-19 lock-20 lock-21"
    out="$(. "$REPO_ROOT/agents/scripts/core/merge-gates.d/20-planlock-slugs.sh"; printf '%s\n' "$output" | _mg_planlock_gate_slugs recheck)"
    [ "$out" = "complete $want" ]
    out="$(. "$REPO_ROOT/agents/scripts/core/merge-gates.d/20-planlock-slugs.sh"
        printf '%s\n' "$output" | head -n 10 | sed 's/^::error::\(plan-lock-gate:\)/\1/' | _mg_planlock_gate_slugs annotations)"
    [ "$out" = "complete $want" ]
}

@test "PLAN_LOCK_GATE_INFRA_RE: the collision message never matches it; the undetermined one does" {
    # merge-gates.sh classifies a red run as a (stale-able) collision or an
    # infra failure from these messages. A collision line that picked up an
    # infra word would make every stale collision red un-refusable; an infra
    # line that lost them would make a persistent infra red un-overridable.
    local re
    re="$(. "$GATE" >/dev/null 2>&1; printf '%s' "$PLAN_LOCK_GATE_INFRA_RE")"
    [ -n "$re" ]
    run run_decide my-feature "Source/Core/src/Sync/Foo.cpp"
    [ "$status" -eq 1 ]
    [[ "$output" == *"overlaps the write set"* ]]
    [ "$(grep -ciE "$re" <<<"$output")" -eq 0 ]
    run bash -c ". '$LIB' >/dev/null 2>&1; . '$GATE' >/dev/null 2>&1
        ltc_covering_slugs() { return 2; }
        printf 'Source/Core/src/Sync/Foo.cpp\n' | plan_lock_gate_decide my-feature"
    [ "$status" -eq 1 ]
    grep -qiE "$re" <<<"$output"
}

# ---- path bytes + multi-lock coverage -------------------------------------

# stdin = NUL-separated changed files (the CI entry point's own feed).
run_decide_nul() { # $1 = head ref, $2.. = changed paths
    local head="$1"; shift
    ( . "$LIB" >/dev/null 2>&1; . "$GATE" >/dev/null 2>&1
      printf '%s\0' "$@" | plan_lock_gate_decide "$head" "" nul )
}

@test "decide (nul): a non-ASCII path, a path with a space, and one with a newline under a lock all red" {
    local t; t="$(date -u +%s)"
    {
        printf 'feat/other\t%s\taccent-lock\tdocs/\303\251.md\n' "$t"
        printf 'feat/other\t%s\tspace-lock\tdocs/with space.md\n' "$t"
        printf 'feat/other\t%s\tnl-lock\tdocs/nl/\n' "$t"
    } > "$ROWS"
    run run_decide_nul my-feature $'docs/\303\251.md'
    [ "$status" -eq 1 ]
    [[ "$output" == *"plan-lock-slugs: 1 [accent-lock]"* ]]
    [[ "$output" == *$'(docs/\303\251.md)'* ]]
    run run_decide_nul my-feature "docs/with space.md"
    [ "$status" -eq 1 ]
    [[ "$output" == *"plan-lock-slugs: 1 [space-lock]"* ]]
    run run_decide_nul my-feature $'docs/nl/a\nb.md' "docs/free.md"
    [ "$status" -eq 1 ]
    [[ "$output" == *"plan-lock-slugs: 1 [nl-lock]"* ]]
    [[ "$output" == *"(docs/nl/a%0Ab.md)"* ]]
    [ "$(grep -c '^::error' <<<"$output")" -eq 2 ]
}

@test "decide (newline): a git C-quoted line is unquoted before matching; a malformed one fails closed" {
    printf 'feat/other\t%s\taccent-lock\tdocs/\303\251.md\n' "$(date -u +%s)" > "$ROWS"
    run run_decide my-feature '"docs/\303\251.md"'
    [ "$status" -eq 1 ]
    [[ "$output" == *"plan-lock-slugs: 1 [accent-lock]"* ]]
    [[ "$output" == *$'(docs/\303\251.md)'* ]]
    run run_decide my-feature '"docs/tab\there \"q\" back\\slash.md"'
    [ "$status" -eq 0 ]
    # Escapes that are not git's (or a truncated octal) never pass silently.
    run run_decide my-feature '"docs/bad\q.md"'
    [ "$status" -eq 1 ]
    [[ "$output" == *"undetermined"* ]]
    run run_decide my-feature '"docs/\30"'
    [ "$status" -eq 1 ]
    [[ "$output" == *"undetermined"* ]]
    [ "$(. "$GATE" >/dev/null 2>&1; _plg_unquote '"a\tb\\\"c\303\251"')" = $'a\tb\\"c\303\251' ]
    [ "$(. "$GATE" >/dev/null 2>&1; _plg_unquote 'plain "x".md')" = 'plain "x".md' ]
}

@test "decide: a file covered by TWO locks reports both slugs (summary, per-lock lines, job summary)" {
    local t sum; t="$(date -u +%s)"
    {
        printf 'feat/b\t%s\tzeta-lock\tdocs/plans/\n' "$t"
        printf 'feat/a\t%s\talpha-lock\tdocs/plans/INDEX.md\n' "$t"
        printf 'feat/a\t%s\talpha-lock\tdocs/\n' "$t"
    } > "$ROWS"
    sum="$(mktemp)"
    run bash -c ". '$LIB' >/dev/null 2>&1; . '$GATE' >/dev/null 2>&1
        printf 'docs/plans/INDEX.md\n' | plan_lock_gate_decide my-feature '$sum'"
    [ "$status" -eq 1 ]
    [ "$(grep -c '^::error' <<<"$output")" -eq 3 ]
    [[ "$(sed -n 1p <<<"$output")" == "::error::plan-lock-gate: plan-lock-slugs: 2 [alpha-lock,zeta-lock] — "* ]]
    [[ "$(sed -n 2p <<<"$output")" == *"(docs/plans/INDEX.md) — each overlaps the write set of plan-lock 'alpha-lock', held by"* ]]
    [[ "$(sed -n 3p <<<"$output")" == *"(docs/plans/INDEX.md) — each overlaps the write set of plan-lock 'zeta-lock', held by"* ]]
    grep -qx '### plan-lock `alpha-lock` (held by a different branch)' "$sum"
    grep -qx '### plan-lock `zeta-lock` (held by a different branch)' "$sum"
    [ "$(grep -cxF -- '- `docs/plans/INDEX.md`' "$sum")" -eq 2 ]
    rm -f "$sum"
    # The readers' parser needs a disposition per slug: naming one is refused.
    local set
    set="$(. "$REPO_ROOT/agents/scripts/core/merge-gates.d/20-planlock-slugs.sh"; printf '%s\n' "$output" | _mg_planlock_gate_slugs recheck)"
    [ "$set" = "complete alpha-lock zeta-lock" ]
    run bash -c ". '$REPO_ROOT/agents/scripts/core/merge-gates.d/20-planlock-slugs.sh'; _mg_planlock_slug_report '$set' 'alpha-lock'"
    [ "$status" -eq 0 ]
    [[ "$output" == *"colliding lock slug(s): zeta-lock."* ]]
    run bash -c ". '$REPO_ROOT/agents/scripts/core/merge-gates.d/20-planlock-slugs.sh'; _mg_planlock_slug_report '$set' 'alpha-lock zeta-lock'"
    [ "$status" -eq 1 ]
}

@test "decide: a 'covered' answer that names no slug fails closed (undetermined), never clean" {
    run bash -c ". '$LIB' >/dev/null 2>&1; . '$GATE' >/dev/null 2>&1
        ltc_covering_slugs() { printf '\n'; return 0; }
        printf 'docs/x.md\n' | plan_lock_gate_decide my-feature"
    [ "$status" -eq 1 ]
    [[ "$output" == *"undetermined"* ]]
}

@test "ltc_covering_slugs: every covering lock, sorted and de-duplicated; ltc_covering_slug keeps the first" {
    local t; t="$(date -u +%s)"
    {
        printf 'feat/b\t%s\tzeta\tdocs/plans/\n' "$t"
        printf 'feat/a\t%s\talpha\tdocs/plans/INDEX.md\n' "$t"
        printf 'feat/a\t%s\talpha\tdocs/\n' "$t"
        printf 'my-feature\t%s\tmine\tdocs/\n' "$t"
    } > "$ROWS"
    run bash -c ". '$LIB' >/dev/null 2>&1; ltc_covering_slugs docs/plans/INDEX.md other my-feature"
    [ "$status" -eq 0 ]
    [ "$output" = $'alpha\nzeta' ]
    run bash -c ". '$LIB' >/dev/null 2>&1; ltc_covering_slug docs/plans/INDEX.md other my-feature"
    [ "$status" -eq 0 ]
    [ "$output" = "zeta" ]
    run bash -c ". '$LIB' >/dev/null 2>&1; ltc_covering_slugs src/x.cpp other my-feature"
    [ "$status" -eq 1 ]
    [ -z "$output" ]
}

# ---- fail-CLOSED base + three-dot symmetry (against a throwaway git fixture) --

planlock_repo() {
    PROJ="$(mktemp -d)"; PROJ="$(cd "$PROJ" && pwd -P)"
    git -C "$PROJ" init -q -b develop
    git -C "$PROJ" config user.email t@local
    git -C "$PROJ" config user.name t
    echo base > "$PROJ/base.txt"; git -C "$PROJ" add -A; git -C "$PROJ" commit -qm base
    mkdir -p "$PROJ/agents/scripts/core"
    for x in lock-table-cache.sh _lock-json.py session-registry-lib.sh locks-show.sh; do
        cp "$REPO_ROOT/agents/scripts/core/$x" "$PROJ/agents/scripts/core/$x"
    done
}
planlock_repo_teardown() { rm -rf "$PROJ" 2>/dev/null || true; }

@test "main: fail-CLOSED when origin/develop does not resolve (no silent empty set)" {
    planlock_repo
    # No origin/develop ref -> base unresolvable -> red LOUD, not a silent pass.
    run bash -c "cd '$PROJ' && PLAN_LOCK_BASE_REF=develop PLAN_LOCK_HEAD_REF=my-feature LTC_ROWS_OVERRIDE='$ROWS' bash '$GATE'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"does not resolve"* ]]
    planlock_repo_teardown
}

@test "main: three-dot origin/develop...HEAD set equals Layer B's merge-base..HEAD set" {
    planlock_repo
    git -C "$PROJ" update-ref refs/remotes/origin/develop develop
    ( cd "$PROJ" && git checkout -q -b my-feature \
        && mkdir -p Source/Core/src/Sync && echo y > Source/Core/src/Sync/Foo.cpp \
        && git add -A && git commit -qm change )
    three="$(git -C "$PROJ" diff --name-only origin/develop...HEAD | sort)"
    twodot="$(git -C "$PROJ" diff --name-only "$(git -C "$PROJ" merge-base origin/develop HEAD)"..HEAD | sort)"
    [ "$three" = "$twodot" ]
    [[ "$three" == *"Source/Core/src/Sync/Foo.cpp"* ]]
    planlock_repo_teardown
}

@test "main: a clean PR (no cross-branch overlap) passes green" {
    planlock_repo
    git -C "$PROJ" update-ref refs/remotes/origin/develop develop
    ( cd "$PROJ" && git checkout -q -b my-feature \
        && mkdir -p Source/Core/src/Ui && echo y > Source/Core/src/Ui/Free.cpp \
        && git add -A && git commit -qm free )
    run bash -c "cd '$PROJ' && PLAN_LOCK_BASE_REF=develop PLAN_LOCK_HEAD_REF=my-feature LTC_ROWS_OVERRIDE='$ROWS' bash '$GATE'"
    [ "$status" -eq 0 ]
    [[ "$output" == *"no cross-branch"* ]]
    planlock_repo_teardown
}

@test "main: a cross-branch overlap reds the gate (end-to-end)" {
    planlock_repo
    git -C "$PROJ" update-ref refs/remotes/origin/develop develop
    ( cd "$PROJ" && git checkout -q -b my-feature \
        && mkdir -p Source/Core/src/Sync && echo y > Source/Core/src/Sync/Foo.cpp \
        && git add -A && git commit -qm collide )
    run bash -c "cd '$PROJ' && PLAN_LOCK_BASE_REF=develop PLAN_LOCK_HEAD_REF=my-feature LTC_ROWS_OVERRIDE='$ROWS' bash '$GATE'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"otherslug"* ]]
    planlock_repo_teardown
}

@test "main: a non-ASCII / space / newline path in the real diff still reds (no C-quoted miss)" {
    planlock_repo
    git -C "$PROJ" update-ref refs/remotes/origin/develop develop
    local t; t="$(date -u +%s)"
    {
        printf 'feat/other\t%s\taccent-lock\tdocs/\303\251.md\n' "$t"
        printf 'feat/other\t%s\tspace-lock\tdocs/with space.md\n' "$t"
        printf 'feat/other\t%s\tnl-lock\tdocs/nl/\n' "$t"
    } > "$ROWS"
    ( cd "$PROJ" && git -c core.quotePath=true checkout -q -b my-feature && mkdir -p docs/nl \
        && echo y > $'docs/\303\251.md' && echo y > "docs/with space.md" && echo y > $'docs/nl/a\nb.md' \
        && git add -A && git commit -qm paths )
    run bash -c "cd '$PROJ' && git config core.quotePath true && PLAN_LOCK_BASE_REF=develop PLAN_LOCK_HEAD_REF=my-feature LTC_ROWS_OVERRIDE='$ROWS' bash '$GATE'"
    [ "$status" -eq 1 ]
    [[ "$(sed -n 1p <<<"$output")" == "::error::plan-lock-gate: plan-lock-slugs: 3 [accent-lock,nl-lock,space-lock] — "* ]]
    [[ "$output" == *$'(docs/\303\251.md)'* ]]
    # NTFS stores no newline (Git Bash swaps in a look-alike), so the escaped
    # form can only show off Windows.
    case "${OSTYPE:-}" in
        msys*|cygwin*) ;;
        *) [[ "$output" == *"(docs/nl/a%0Ab.md)"* ]] ;;
    esac
    [[ "$output" == *"(docs/with space.md)"* ]]
    planlock_repo_teardown
}

@test "main: a rename OUT of a locked path reds (the old side is a write to the lock)" {
    planlock_repo
    ( cd "$PROJ" && mkdir -p Source/L && echo body > Source/L/a.cpp && git add -A && git commit -qm locked )
    git -C "$PROJ" update-ref refs/remotes/origin/develop develop
    printf 'feat/other\t%s\tl-lock\tSource/L/\n' "$(date -u +%s)" > "$ROWS"
    ( cd "$PROJ" && git checkout -q -b my-feature && mkdir -p Source/free \
        && git mv Source/L/a.cpp Source/free/a.cpp && git commit -qm move-out )
    run bash -c "cd '$PROJ' && PLAN_LOCK_BASE_REF=develop PLAN_LOCK_HEAD_REF=my-feature LTC_ROWS_OVERRIDE='$ROWS' bash '$GATE'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"plan-lock-slugs: 1 [l-lock]"* ]]
    [[ "$output" == *"(Source/L/a.cpp)"* ]]
    planlock_repo_teardown
}

@test "main: a rename INTO a locked path reds" {
    planlock_repo
    ( cd "$PROJ" && mkdir -p Source/free && echo body > Source/free/b.cpp && git add -A && git commit -qm free )
    git -C "$PROJ" update-ref refs/remotes/origin/develop develop
    printf 'feat/other\t%s\tl-lock\tSource/L/\n' "$(date -u +%s)" > "$ROWS"
    ( cd "$PROJ" && git checkout -q -b my-feature && mkdir -p Source/L \
        && git mv Source/free/b.cpp Source/L/b.cpp && git commit -qm move-in )
    run bash -c "cd '$PROJ' && PLAN_LOCK_BASE_REF=develop PLAN_LOCK_HEAD_REF=my-feature LTC_ROWS_OVERRIDE='$ROWS' bash '$GATE'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"plan-lock-slugs: 1 [l-lock]"* ]]
    [[ "$output" == *"(Source/L/b.cpp)"* ]]
    planlock_repo_teardown
}

# ---- what the CI entry point relaxes to a WARN: merge-clean overlaps and
# abandoned locks (against a fixture with a real remote) ----------------------

# $PROJ clones $PROJ/../remote.git: develop has Source/shared.cpp (20 lines);
# my-feature (checked out) edits line 2 of it. Lock `holder-lock` (feat/holder)
# claims that file.
relax_repo() {
    planlock_repo
    REMOTE="$PROJ.remote.git"
    git init -q --bare -b develop "$REMOTE"
    mkdir -p "$PROJ/Source"
    seq 1 20 > "$PROJ/Source/shared.cpp"
    git -C "$PROJ" add -A; git -C "$PROJ" commit -qm shared
    git -C "$PROJ" remote add origin "$REMOTE"
    git -C "$PROJ" push -q origin develop
    git -C "$PROJ" fetch -q origin
    git -C "$PROJ" checkout -q -b my-feature
    sed -i.bak 's/^2$/two/' "$PROJ/Source/shared.cpp"; rm -f "$PROJ/Source/shared.cpp.bak"
    git -C "$PROJ" commit -qam mine
    printf 'feat/holder\t%s\tholder-lock\tSource/shared.cpp\n' "$(date -u +%s)" > "$ROWS"
}
relax_repo_teardown() { rm -rf "$REMOTE"; planlock_repo_teardown; }
# Push feat/holder = develop + one commit made by running $1 in its tree.
push_holder() {
    git -C "$PROJ" checkout -q -b feat/holder develop
    ( cd "$PROJ" && eval "$1" && git add -A && git commit -qm holder ) || return 1
    git -C "$PROJ" push -q origin feat/holder
    git -C "$PROJ" checkout -q my-feature
    git -C "$PROJ" branch -qD feat/holder
    git -C "$PROJ" update-ref -d refs/remotes/origin/feat/holder
}
run_gate() { # env assignments as args; PR_BODY, when set, is the event's PR body
    local ev="$PROJ/.git/event.json"
    rm -f "$ev"
    [ -z "${PR_BODY+x}" ] || jq -n --arg b "$PR_BODY" '{pull_request: {body: $b}}' > "$ev"
    run bash -c 'cd "$1" && shift && exec env GITHUB_EVENT_PATH=.git/event.json PLAN_LOCK_BASE_REF=develop PLAN_LOCK_HEAD_REF=my-feature "$@"' _ \
        "$PROJ" "LTC_ROWS_OVERRIDE=$ROWS" "$@" bash "$GATE"
}

@test "main: a disjoint edit to a claimed file merges clean -> WARN naming slug, file and both heads, green" {
    relax_repo
    push_holder "sed -i.bak 's/^19\$/nineteen/' Source/shared.cpp; rm -f Source/shared.cpp.bak"
    theirs="$(git -C "$REMOTE" rev-parse feat/holder)"
    mine="$(git -C "$PROJ" rev-parse HEAD)"
    run_gate
    [ "$status" -eq 0 ]
    [[ "$output" == *"::warning::plan-lock-gate: 1 changed file(s) (Source/shared.cpp) are in the write set of plan-lock 'holder-lock', and merge clean with its branch 'feat/holder' (PR $mine, lock branch $theirs)"* ]]
    [ "$(grep -c '^::error' <<<"$output")" -eq 0 ]
    relax_repo_teardown
}

@test "main: an overlapping hunk in the claimed file stays red" {
    relax_repo
    push_holder "sed -i.bak 's/^2\$/zwei/' Source/shared.cpp; rm -f Source/shared.cpp.bak"
    run_gate
    [ "$status" -eq 1 ]
    [[ "$(grep '^::error' <<<"$output" | head -n1)" == "::error::plan-lock-gate: plan-lock-slugs: 1 [holder-lock]"* ]]
    [ "$(grep -c '^::warning' <<<"$output")" -eq 0 ]
    relax_repo_teardown
}

@test "main: a holder that has not changed the claimed file yet keeps it red (its edit is still to come)" {
    relax_repo
    push_holder "echo plan > plan.md"
    run_gate
    [ "$status" -eq 1 ]
    [[ "$output" == *"plan-lock-slugs: 1 [holder-lock]"* ]]
    [[ "$output" == *"has no edit of the file outstanding yet"* ]]
    relax_repo_teardown
}

@test "main: a merge=union attribute does not make an overlapping hunk look clean" {
    relax_repo
    printf '* merge=union\n' > "$PROJ/.gitattributes"
    ( cd "$PROJ" && git add -A && git commit -qm attrs )
    push_holder "printf '* merge=union\n' > .gitattributes; sed -i.bak 's/^2\$/zwei/' Source/shared.cpp; rm -f Source/shared.cpp.bak"
    run_gate
    [ "$status" -eq 1 ]
    [[ "$output" == *"plan-lock-slugs: 1 [holder-lock]"* ]]
    relax_repo_teardown
}

@test "main: a holder whose only edit of the file already landed keeps it red" {
    relax_repo
    push_holder "sed -i.bak 's/^19\$/nineteen/' Source/shared.cpp; rm -f Source/shared.cpp.bak"
    # Its edit reaches develop as a squash, and this PR merges develop in.
    ( cd "$PROJ" && git checkout -q develop && sed -i.bak 's/^19$/nineteen/' Source/shared.cpp && rm -f Source/shared.cpp.bak \
        && git commit -qam squash && git push -q origin develop && git checkout -q my-feature && git merge -q -m sync develop )
    run_gate
    [ "$status" -eq 1 ]
    [[ "$output" == *"no edit of the file outstanding yet"* ]]
    relax_repo_teardown
}

@test "main: a holder stacked on this PR, with no edit of its own, keeps the file red" {
    relax_repo
    # develop moves, the holder branches from this PR and merges develop: two merge bases.
    ( cd "$PROJ" && git checkout -q develop && echo d > d.txt && git add -A && git commit -qm d && git push -q origin develop \
        && git checkout -q -b feat/holder my-feature && git merge -q -m sync develop && git push -q origin feat/holder \
        && git checkout -q my-feature && git branch -qD feat/holder && git merge -q -m sync2 develop )
    run_gate
    [ "$status" -eq 1 ]
    [[ "$output" == *"plan-lock-slugs: 1 [holder-lock]"* ]]
    relax_repo_teardown
}

@test "decide: a sort that fails before the relax pass keeps the collision red" {
    run bash -c ". '$LIB' >/dev/null 2>&1; . '$GATE' >/dev/null 2>&1
        ltc_covering_slugs() { echo otherslug; }
        _PLG_PR_COMMIT=deadbeef; sort() { return 1; }
        printf 'Source/Core/src/Sync/Foo.cpp\n' | plan_lock_gate_decide my-feature"
    [ "$status" -eq 1 ]
}

@test "main: a relaxed overlap lists its files in the job summary" {
    relax_repo
    push_holder "sed -i.bak 's/^19\$/nineteen/' Source/shared.cpp; rm -f Source/shared.cpp.bak"
    run_gate GITHUB_STEP_SUMMARY=.git/sum.md
    [ "$status" -eq 0 ]
    grep -qxF '### plan-lock `holder-lock`: overlaps that do not block' "$PROJ/.git/sum.md"
    grep -qxF -- '- `Source/shared.cpp`' "$PROJ/.git/sum.md"
    relax_repo_teardown
}

@test "main: the merge test judges per file: a conflict elsewhere keeps only its own file red" {
    relax_repo
    ( cd "$PROJ" && echo mine > Source/other.cpp && git add -A && git commit -qm other )
    printf 'feat/holder\t%s\tholder-lock\tSource/other.cpp\n' "$(date -u +%s)" >> "$ROWS"
    push_holder "sed -i.bak 's/^19\$/nineteen/' Source/shared.cpp; rm -f Source/shared.cpp.bak; echo theirs > Source/other.cpp"
    run_gate
    [ "$status" -eq 1 ]
    [[ "$output" == *"::warning::plan-lock-gate: 1 changed file(s) (Source/shared.cpp) are"* ]]
    [[ "$output" == *"::error::plan-lock-gate: 1 changed file(s) (Source/other.cpp) — each overlaps"* ]]
    relax_repo_teardown
}

@test "main: a claimed file this PR renamed, with the holder's edit in conflict, is not excused under its old name" {
    relax_repo
    ( cd "$PROJ" && git mv Source/shared.cpp Source/moved.cpp && git commit -qm move )
    push_holder "sed -i.bak 's/^2\$/zwei/' Source/shared.cpp; rm -f Source/shared.cpp.bak"
    run_gate
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::plan-lock-gate: 1 changed file(s) (Source/shared.cpp) — each overlaps"* ]]
    relax_repo_teardown
}

@test "main: a lock whose branch is not on the remote blocks while fresh, warns past the grace period" {
    relax_repo
    run_gate
    [ "$status" -eq 1 ]
    [[ "$output" == *"plan-lock-slugs: 1 [holder-lock]"* ]]
    [[ "$output" == *"not on the remote yet"* ]]
    printf 'feat/holder\t%s\tholder-lock\tSource/shared.cpp\n' "$(( $(date -u +%s) - 25 * 3600 ))" > "$ROWS"
    run_gate
    [ "$status" -eq 0 ]
    [[ "$output" == *"::warning::plan-lock-gate: plan-lock 'holder-lock' covers 1 changed file(s) (Source/shared.cpp), but its branch 'feat/holder' is not on the remote and the lock was last claimed 25 h ago"* ]]
    # The grace period is a knob, and a malformed one is the default.
    run_gate PLAN_LOCK_ABSENT_GRACE_SECS=360000
    [ "$status" -eq 1 ]
    run_gate PLAN_LOCK_ABSENT_GRACE_SECS=soon
    [ "$status" -eq 0 ]
    relax_repo_teardown
}

@test "main: a remote that does not answer never reads as an absent branch (stays red)" {
    relax_repo
    printf 'feat/holder\t%s\tholder-lock\tSource/shared.cpp\n' "$(( $(date -u +%s) - 48 * 3600 ))" > "$ROWS"
    git -C "$PROJ" remote set-url origin "$PROJ/no-such-remote.git"
    run_gate
    [ "$status" -eq 1 ]
    [[ "$output" == *"the remote did not answer"* ]]
    relax_repo_teardown
}

@test "decide: a sourced caller (no PR commit) relaxes nothing, even past the grace period" {
    printf 'feat/holder\t%s\tholder-lock\tSource/shared.cpp\n' "$(( $(date -u +%s) - 48 * 3600 ))" > "$ROWS"
    run run_decide my-feature "Source/shared.cpp"
    [ "$status" -eq 1 ]
    [[ "$output" == *"plan-lock-slugs: 1 [holder-lock]"* ]]
}

@test "main: a live lock of this PR's own branch with no body marker is a WARN, never a red" {
    relax_repo
    printf 'my-feature\t%s\tmy-lock\tSource/shared.cpp\n' "$(date -u +%s)" > "$ROWS"
    PR_BODY="## Intent" run_gate
    [ "$status" -eq 0 ]
    [[ "$output" == *"::warning::plan-lock-gate: this PR's branch holds plan-lock(s) my-lock, but the PR body has no bare 'lock-slug: <slug>' line"* ]]
    # A commented-out marker releases nothing, so it does not count.
    PR_BODY="<!-- lock-slug: my-lock -->" run_gate
    [[ "$output" == *"::warning::"* ]]
    PR_BODY=$'x\r\nlock-slug: my-lock\r\n' run_gate
    [ "$status" -eq 0 ]
    [ "$(grep -c '^::warning' <<<"$output")" -eq 0 ]
    PR_BODY=$'x\nholds-lock: my-lock' run_gate
    [ "$(grep -c '^::warning' <<<"$output")" -eq 0 ]
    # No body passed (not a PR run), and a branch that holds nothing: silent.
    run_gate
    [ "$(grep -c '^::warning' <<<"$output")" -eq 0 ]
    printf 'feat/holder\t%s\tholder-lock\tSource/free.cpp\n' "$(date -u +%s)" > "$ROWS"
    PR_BODY="## Intent" run_gate
    [ "$status" -eq 0 ]
    [ "$(grep -c '^::warning' <<<"$output")" -eq 0 ]
    relax_repo_teardown
}

# ---- generated paths: no lock can hold one ----------------------------------

@test "main: a lock claiming a generated path does not red a PR that regenerates it; a real overlap still does" {
    planlock_repo
    printf '{"plan_locks": {"generated_paths": ["docs/plans/INDEX.md"]}}\n' > "$PROJ/project.config.json"
    git -C "$PROJ" add -A; git -C "$PROJ" commit -qm config
    git -C "$PROJ" update-ref refs/remotes/origin/develop develop
    local t; t="$(date -u +%s)"
    {
        printf 'feat/other\t%s\tplan-lock-a\tdocs/plans/INDEX.md\n' "$t"
        printf 'feat/other\t%s\tplan-lock-b\tdocs/plans/\n' "$t"
    } > "$ROWS"
    ( cd "$PROJ" && git checkout -q -b my-feature && mkdir -p docs/plans \
        && echo x > docs/plans/INDEX.md && git add -A && git commit -qm index )
    run bash -c "cd '$PROJ' && SMATCHET_PROJECT_ROOT_OVERRIDE=1 AGENT_LAYER_ROOT='$REPO_ROOT' PROJECT_ROOT='$PROJ' PLAN_LOCK_BASE_REF=develop PLAN_LOCK_HEAD_REF=my-feature LTC_ROWS_OVERRIDE='$ROWS' bash '$GATE'"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^::' <<<"$output")" -eq 0 ]
    ( cd "$PROJ" && echo y > docs/plans/real.md && git add -A && git commit -qm real )
    run bash -c "cd '$PROJ' && SMATCHET_PROJECT_ROOT_OVERRIDE=1 AGENT_LAYER_ROOT='$REPO_ROOT' PROJECT_ROOT='$PROJ' PLAN_LOCK_BASE_REF=develop PLAN_LOCK_HEAD_REF=my-feature LTC_ROWS_OVERRIDE='$ROWS' bash '$GATE'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"plan-lock-slugs: 1 [plan-lock-b]"* ]]
    [[ "$output" == *"(docs/plans/real.md)"* ]]
    planlock_repo_teardown
}

@test "ltc_is_generated_path: exact entries only; a missing, malformed or keyless config lists none" {
    local d; d="$BATS_TEST_TMPDIR"
    is_gen() { LTC_PROJ="$d" bash -c '. "$1" >/dev/null 2>&1; ltc_is_generated_path "$2"' _ "$LIB" "$1"; }
    run is_gen docs/INDEX.md; [ "$status" -eq 1 ]
    printf '{"plan_locks": {"generated_paths": ["docs/INDEX.md", "docs/t.md"]}}\n' > "$d/project.config.json"
    run is_gen docs/INDEX.md; [ "$status" -eq 0 ]
    run is_gen ./docs/t.md; [ "$status" -eq 0 ]
    run is_gen docs/INDEX.md.bak; [ "$status" -eq 1 ]
    run is_gen docs/; [ "$status" -eq 1 ]
    run is_gen $'docs/INDEX.md\ndocs/t.md'; [ "$status" -eq 1 ]
    run is_gen 'docs/*'; [ "$status" -eq 1 ]
    printf '{"plan_locks": {"generated_paths": "docs/INDEX.md"}}\n' > "$d/project.config.json"
    run is_gen docs/INDEX.md; [ "$status" -eq 1 ]
    printf '{"plan_locks"' > "$d/project.config.json"
    run is_gen docs/INDEX.md; [ "$status" -eq 1 ]
    printf '{}' > "$d/project.config.json"
    run is_gen docs/INDEX.md; [ "$status" -eq 1 ]
}

# ---- _lock-json.py encoding: lock paths stay UTF-8 bytes whatever the
# interpreter's default encoding (Windows: the ANSI code page) ---------------

LOCK_JSON() { printf '%s' "$REPO_ROOT/agents/scripts/core/_lock-json.py"; }
# The interpreter the scripts use: `python3` is a Store stub on many Windows hosts.
PY() { ( . "$LIB" >/dev/null 2>&1; _ltc_pybin ); }

@test "_lock-json lock-rows: a JSON-escaped non-ASCII path is emitted as UTF-8 on a cp1252 stdout" {
    # build-claim stores write_set paths \u-escaped; on cp1252 they came out
    # as \xe9, which never matches git's UTF-8 name.
    local out
    out="$(printf '[{"branch":"b","slug":"s","started":"2026-01-01T00:00:00Z","write_set":["docs/\\u00e9.md"]}]' \
        | PYTHONIOENCODING=cp1252 "$(PY)" "$(LOCK_JSON)" lock-rows | cut -f4)"
    [ "$out" = $'docs/\303\251.md' ]
}

@test "_lock-json lock-rows: raw UTF-8 input a cp1252 decoder rejects still yields its rows" {
    # U+00C1 is C3 81 in UTF-8; 0x81 is undefined in cp1252, so decoding stdin
    # with it raised and the whole table came back empty (every lock gone).
    local out
    out="$(printf '[{"branch":"b","slug":"s","started":"2026-01-01T00:00:00Z","write_set":["docs/\303\201.md","x.md"]}]' \
        | PYTHONIOENCODING=cp1252 "$(PY)" "$(LOCK_JSON)" lock-rows | cut -f4)"
    [ "$out" = $'docs/\303\201.md\nx.md' ]
}

@test "_lock-json build-claim: a UTF-8 write-set file reads under a non-UTF-8 locale, and odd bytes round-trip" {
    local ws json out
    ws="$(mktemp)"
    printf 'docs/\303\251.md\nraw/\377.md\n' > "$ws"
    json="$(env PYTHONUTF8=0 PYTHONCOERCECLOCALE=0 PYTHONIOENCODING= LC_ALL=POSIX \
        SLUG=s BRANCH=b WS_FILE="$ws" "$(PY)" "$(LOCK_JSON)" build-claim)"
    rm -f "$ws"
    out="$(printf '[%s]' "$json" | env PYTHONUTF8=0 PYTHONCOERCECLOCALE=0 PYTHONIOENCODING= LC_ALL=POSIX \
        "$(PY)" "$(LOCK_JSON)" lock-rows | cut -f4)"
    [ "$out" = $'docs/\303\251.md\nraw/\377.md' ]
}
