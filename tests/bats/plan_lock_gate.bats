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
    printf '\t%s\tnobr\tSource/Core/src/Sync/Foo.cpp\n' "$(date -u +%s)" > "$ROWS"
    run run_decide my-feature "Source/Core/src/Sync/Foo.cpp"
    [ "$status" -eq 0 ]
}

@test "decide: an UNDETERMINED lock table (rc=2) FAILS CLOSED (hard-net contract)" {
    # Unlike Layers A/B (advisory, fail-open), the Layer C hard net must red on
    # an unverifiable lock state, not silently pass. Force rc=2 via a stub.
    run bash -c ". '$LIB' >/dev/null 2>&1; . '$GATE' >/dev/null 2>&1
        ltc_covering_slug() { return 2; }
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
    [ "$(. "$GATE" >/dev/null 2>&1; _plg_esc $'x\ny\rz%')" = "x%0Ay%0Dz%25" ]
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
        ltc_covering_slug() { case \"\$1\" in u*) return 2 ;; *) printf 'lock-%s' \"\${1%%.*}\"; return 0 ;; esac; }
        printf '%s\n' a.cpp b.cpp c.cpp d.cpp e.cpp f.cpp g.cpp h.cpp i.cpp u1.cpp | plan_lock_gate_decide my-feature"
    [ "$status" -eq 1 ]
    [ "$(grep -c '^::error' <<<"$output")" -eq 11 ]
    [[ "$(sed -n 1p <<<"$output")" == "::error::plan-lock-gate: plan-lock-slugs: 9 ["* ]]
    [[ "$(sed -n 2p <<<"$output")" == "::error::plan-lock-gate: lock table unavailable/undetermined (rc=2) while evaluating 1 changed file(s) (u1.cpp);"* ]]
    [[ "$(sed -n 3p <<<"$output")" == *"plan-lock 'lock-a', held by"* ]]
}

@test "decide: every undetermined file folds into ONE infrastructure line" {
    run bash -c ". '$LIB' >/dev/null 2>&1; . '$GATE' >/dev/null 2>&1
        ltc_covering_slug() { return 2; }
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
        ltc_covering_slug() { return 2; }
        printf 'Source/Core/src/Sync/Foo.cpp\n' | plan_lock_gate_decide my-feature"
    [ "$status" -eq 1 ]
    grep -qiE "$re" <<<"$output"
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
