#!/usr/bin/env bats
# check_test_first.bats — agents/scripts/core/check-test-first.sh, the PR-body
# `test-first:` evidence check (docs/agent-rules/ship-loops.md § Test-first).
# The script's own --selftest covers the verdict matrix (characterization order,
# covered-at-merge-base, n/a, HTML-comment stripping, WARN vs blocking); these
# cases pin the edges around it: the not-configured and not-required no-ops, the
# CLI contract, and the GitHub annotation the WARN-first mode relies on.

# Empty until set: teardown deletes it, also when setup skips or fails.
FIX=""

setup() {
    ROOT="$(git rev-parse --show-toplevel)"
    SCRIPT="$ROOT/agents/scripts/core/check-test-first.sh"
    FIX="$(mktemp -d)"
    git init -q -b develop "$FIX"
    git -C "$FIX" config user.email t@t
    git -C "$FIX" config user.name t
    mkdir -p "$FIX/src" "$FIX/tests" "$FIX/docs"
    echo 'int f(){return 1;}' > "$FIX/src/f.cpp"
    printf '{"coverage":{"test_first":{"product_globs":["src/*"],"test_globs":["tests/*"],"blocking":false}}}' \
        > "$FIX/project.config.json"
    git -C "$FIX" add -A
    git -C "$FIX" commit -qm base
    git -C "$FIX" checkout -qb feat
}

# base_cfg <json> — set the rule's config ON THE BASE BRANCH. The checker reads
# it from the merge-base, so a config edit on the PR branch would not count.
base_cfg() {
    git -C "$FIX" checkout -q develop
    printf '%s' "$1" > "$FIX/project.config.json"
    git -C "$FIX" commit -qam cfg
    git -C "$FIX" checkout -q feat
    git -C "$FIX" merge -q --ff-only develop
}

BLOCKING='{"coverage":{"test_first":{"product_globs":["src/*"],"test_globs":["tests/*"],"blocking":true}}}'

teardown() { rm -rf "$FIX"; }

# PROJECT_ROOT pinned: the aggregator exports the real one, which would point
# the script at the repo config instead of the fixture's.
ctf() { (cd "$FIX" && PROJECT_ROOT="$FIX" bash "$SCRIPT" "$@"); }

@test "--selftest passes (both directions)" {
    run bash "$SCRIPT" --selftest
    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS"* ]]
}

@test "no --base is a usage error" {
    run ctf
    [ "$status" -eq 2 ]
}

@test "no coverage.test_first block: not configured, exit 0" {
    echo '{}' > "$FIX/project.config.json"
    echo 'int f(){return 2;}' > "$FIX/src/f.cpp"
    git -C "$FIX" commit -qam change
    run ctf --base develop
    [ "$status" -eq 0 ]
    [[ "$output" == *"not configured"* ]]
}

@test "a PR touching no product code needs no line" {
    echo doc > "$FIX/docs/a.md"
    git -C "$FIX" add -A && git -C "$FIX" commit -qm docs
    PR_BODY="" run ctf --base develop
    [ "$status" -eq 0 ]
    [[ "$output" == *"not required"* ]]
}

@test "WARN-first: a missing line emits a ::warning:: annotation and exits 0" {
    echo 'int f(){return 2;}' > "$FIX/src/f.cpp"
    git -C "$FIX" commit -qam change
    PR_BODY="## Intent" run ctf --base develop
    [ "$status" -eq 0 ]
    [[ "$output" == *"::warning title=test-first::"* ]]
}

@test "blocking: a missing line exits 1" {
    base_cfg "$BLOCKING"
    echo 'int f(){return 2;}' > "$FIX/src/f.cpp"
    git -C "$FIX" commit -qam change
    PR_BODY="## Intent" run ctf --base develop
    [ "$status" -eq 1 ]
    [[ "$output" == *"MISSING"* ]]
}

@test "--body file is read; a fenced line does not count" {
    base_cfg "$BLOCKING"
    echo 'int f(){return 2;}' > "$FIX/src/f.cpp"
    git -C "$FIX" commit -qam change
    printf '```\ntest-first: n/a — fenced\n```\n' > "$FIX/body.md"
    run ctf --base develop --body "$FIX/body.md"
    [ "$status" -eq 1 ]
    printf 'test-first: n/a — signature-preserving refactor\n' > "$FIX/body.md"
    run ctf --base develop --body "$FIX/body.md"
    [ "$status" -eq 0 ]
}

@test "exclude_globs: a change only under an excluded path needs no line" {
    base_cfg '{"coverage":{"test_first":{"product_globs":["src/*"],"exclude_globs":["src/vendor/*"],"test_globs":["tests/*"],"blocking":true}}}'
    mkdir -p "$FIX/src/vendor"
    echo 'int v;' > "$FIX/src/vendor/v.cpp"
    git -C "$FIX" add -A && git -C "$FIX" commit -qm vendor
    PR_BODY="" run ctf --base develop
    [ "$status" -eq 0 ]
    [[ "$output" == *"not required"* ]]
}

@test "WARN-first: a base git cannot resolve annotates and exits 0 (never reds)" {
    echo 'int f(){return 2;}' > "$FIX/src/f.cpp"
    git -C "$FIX" commit -qam change
    PR_BODY="" run ctf --base refs/heads/no-such-base
    [ "$status" -eq 0 ]
    [[ "$output" == *"::warning title=test-first::test-first check could not run"* ]]
}

@test "blocking: a base git cannot resolve exits 2 (cannot verify)" {
    base_cfg "$BLOCKING"
    PR_BODY="" run ctf --base refs/heads/no-such-base
    [ "$status" -eq 2 ]
}

@test "a PR cannot exempt itself by widening test_globs in its own diff" {
    base_cfg "$BLOCKING"
    printf '{"coverage":{"test_first":{"product_globs":["src/*"],"test_globs":["tests/*","src/*"],"blocking":false}}}' \
        > "$FIX/project.config.json"
    echo 'int f(){return 2;}' > "$FIX/src/f.cpp"
    git -C "$FIX" commit -qam "change + self-exemption"
    PR_BODY="" run ctf --base develop
    [ "$status" -eq 1 ]
    [[ "$output" == *"MISSING"* ]]
}
