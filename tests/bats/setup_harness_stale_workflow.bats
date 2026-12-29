#!/usr/bin/env bats
# tests/bats/setup_harness_stale_workflow.bats — refresh_stale_workflow.
#
# setup-harness.sh links each saved workflow into .claude/workflows/. link_file
# skips a destination that exists, so a plain-file copy that no longer matches
# its source (a hardlink orphaned by a submodule update, or an old cp fallback)
# kept running by name with its old model pins. refresh_stale_workflow removes
# such a copy so link_file relinks it, and leaves a current file or a symlink.
#
# The cases load the real function out of setup-harness.sh; the script's top
# level is not sourced, so nothing touches the real repo.
#
# Requires: bash, bats.

BASE=""

setup() {
    LAYER_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    SCRIPT="$LAYER_ROOT/agents/scripts/core/setup-harness.sh"
    BASE="$(mktemp -d)"
    mkdir -p "$BASE/src" "$BASE/host/.claude/workflows"
    printf 'new\n' > "$BASE/src/w.js"
}

teardown() { rm -rf "$BASE" 2>/dev/null || true; }

run_refresh() {
    run bash -c '
        set -euo pipefail
        eval "$(sed -n -e "/^refresh_stale_workflow() {/,/^}/p" "$1")"
        cd "$2"
        refresh_stale_workflow .claude/workflows/w.js "$3"' _ "$SCRIPT" "$BASE/host" "$BASE/src/w.js"
}

@test "a stale plain copy is removed and reported" {
    printf 'old\n' > "$BASE/host/.claude/workflows/w.js"
    run_refresh
    [ "$status" -eq 0 ]
    [[ "$output" == *"refresh    .claude/workflows/w.js"* ]]
    [ ! -e "$BASE/host/.claude/workflows/w.js" ]
}

@test "a current copy is left alone silently" {
    cp "$BASE/src/w.js" "$BASE/host/.claude/workflows/w.js"
    run_refresh
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ -f "$BASE/host/.claude/workflows/w.js" ]
}

@test "a missing destination is a silent no-op" {
    run_refresh
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "a hardlink to the source keeps its inode" {
    ln "$BASE/src/w.js" "$BASE/host/.claude/workflows/w.js" || skip "no hardlink support"
    before="$(ls -i "$BASE/host/.claude/workflows/w.js" | cut -d' ' -f1)"
    run_refresh
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(ls -i "$BASE/host/.claude/workflows/w.js" | cut -d' ' -f1)" = "$before" ]
}

@test "a symlink to a different file is left alone" {
    printf 'other\n' > "$BASE/src/other.js"
    ln -s "$BASE/src/other.js" "$BASE/host/.claude/workflows/w.js" 2>/dev/null || true
    [ -L "$BASE/host/.claude/workflows/w.js" ] || skip "no symlink support"
    run_refresh
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ -L "$BASE/host/.claude/workflows/w.js" ]
}

@test "both workflow loops call it directly before link_file" {
    run grep -A1 'refresh_stale_workflow ".claude/workflows/' "$SCRIPT"
    [ "$(printf '%s\n' "$output" | grep -c 'refresh_stale_workflow ".claude/workflows/')" -eq 2 ]
    [ "$(printf '%s\n' "$output" | grep -c '^ *link_file ".claude/workflows/')" -eq 2 ]
}

@test "the token-tracking links are refreshed before link_file" {
    run grep -A1 'refresh_stale_workflow "\$tt_dst" "\$ROOT/\$tt_src"' "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *'link_file "$tt_dst" "$tt_src"'* ]]
    for p in skills/agent-tokens/SKILL.md hooks/agent-token-log.py hooks/agents-statusline.py hooks/skill-load-log.py; do
        grep -qF "\".claude/$p:${p##*/}\"" "$SCRIPT"
        [ -f "$LAYER_ROOT/agents/_shared/token-tracking/${p##*/}" ]
    done
}

@test "a missing source leaves the destination in place" {
    printf 'old\n' > "$BASE/host/.claude/workflows/w.js"
    rm "$BASE/src/w.js"
    run_refresh
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ -f "$BASE/host/.claude/workflows/w.js" ]
}
