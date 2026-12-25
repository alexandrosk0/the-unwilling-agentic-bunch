#!/usr/bin/env bats
# tests/bats/governance_banner.bats
# ----------------------------------------------------------------------------
# Bats coverage for the SessionStart governance banners in
# agents/scripts/core/clear-session-context.sh: governance.loop_mode and
# governance.auto_merge resolve env var > project.config.json > fallback.
# Regression: a `python3` that exists but cannot run (the Windows Store stub)
# must not pin every mode to its fallback.
#
# Requires: bash, bats, a working python.
# ----------------------------------------------------------------------------

# Empty until setup makes it: teardown also runs when setup skips or fails before that.
SANDBOX=""

setup() {
    REPO_ROOT="$(git rev-parse --show-toplevel)"
    export REPO_ROOT
    SANDBOX="$(mktemp -d)"
    export SANDBOX
    mkdir -p "$SANDBOX/proj"
    unset SMATCHET_LOOP_MODE SMATCHET_AUTOMERGE SMATCHET_AUTONOMY SMATCHET_PROJECT_CONFIG PC_CONFIG_FILE
    # The hook calls real `p4 info` under the p4 VCS; keep it hermetic.
    export SMATCHET_AGENT_VCS=git
}

teardown() {
    rm -rf "$SANDBOX"
}

# _run_hook <config-json> — run the SessionStart hook against a temp project.
_run_hook() {
    printf '%s' "$1" > "$SANDBOX/proj/project.config.json"
    CLAUDE_PROJECT_DIR="$SANDBOX/proj" CLAUDE_SESSION_ID=bats \
        bash "$REPO_ROOT/agents/scripts/core/clear-session-context.sh" < /dev/null >/dev/null 2>&1 || true
    [ -f "$SANDBOX/proj/.session-context.md" ]
}

@test "auto_merge on in config prints the auto-merge banner" {
    _run_hook '{"governance":{"auto_merge":"on"}}'
    grep -q '^## === auto-merge: on ===' "$SANDBOX/proj/.session-context.md"
}

@test "auto_merge absent falls back to off (no banner)" {
    _run_hook '{"governance":{}}'
    run grep -q 'auto-merge: on' "$SANDBOX/proj/.session-context.md"
    [ "$status" -ne 0 ]
}

@test "no governance block at all falls back to off" {
    _run_hook '{}'
    run grep -q 'auto-merge: on' "$SANDBOX/proj/.session-context.md"
    [ "$status" -ne 0 ]
    grep -q '^## === loop-mode: in ===' "$SANDBOX/proj/.session-context.md"
}

@test "SMATCHET_AUTOMERGE=off beats config on" {
    export SMATCHET_AUTOMERGE=off
    _run_hook '{"governance":{"auto_merge":"on"}}'
    run grep -q 'auto-merge: on' "$SANDBOX/proj/.session-context.md"
    [ "$status" -ne 0 ]
}

@test "a broken python3 on PATH does not pin config to the fallback" {
    # The working interpreter, resolved before the fake shadows python3; a box
    # that ships only python3 still gets a runnable `python` next to the fake.
    local real="" c p
    for c in python3 python py; do
        p="$(command -v "$c" 2>/dev/null)" || continue
        if "$p" -c "" >/dev/null 2>&1; then real="$p"; break; fi
    done
    [ -n "$real" ]
    mkdir -p "$SANDBOX/bin"
    printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$real" > "$SANDBOX/bin/python"
    printf '#!/usr/bin/env bash\necho "Python was not found" >&2\nexit 9009\n' > "$SANDBOX/bin/python3"
    chmod +x "$SANDBOX/bin/python" "$SANDBOX/bin/python3"
    PATH="$SANDBOX/bin:$PATH" _run_hook '{"governance":{"auto_merge":"on","loop_mode":"on"}}'
    grep -q '^## === auto-merge: on ===' "$SANDBOX/proj/.session-context.md"
    grep -q '^## === loop-mode: on ===' "$SANDBOX/proj/.session-context.md"
}

@test "a value with an embedded newline does not read as on" {
    _run_hook '{"governance":{"auto_merge":"o\nn"}}'
    run grep -q 'auto-merge: on' "$SANDBOX/proj/.session-context.md"
    [ "$status" -ne 0 ]
}

@test "a Python 2 python ahead of a working Python 3 is skipped" {
    local real="" c p
    for c in python3 python py; do
        p="$(command -v "$c" 2>/dev/null)" || continue
        if "$p" -c 'import sys; raise SystemExit(0 if sys.version_info[0] >= 3 else 1)' >/dev/null 2>&1; then real="$p"; break; fi
    done
    [ -n "$real" ]
    mkdir -p "$SANDBOX/bin"
    printf '#!/usr/bin/env bash\nexit 9009\n' > "$SANDBOX/bin/python3"
    # A "Python 2": runs, but fails the version probe.
    printf '#!/usr/bin/env bash\ncase "$*" in *version_info*) exit 1 ;; esac\nexit 0\n' > "$SANDBOX/bin/python"
    printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$real" > "$SANDBOX/bin/py"
    chmod +x "$SANDBOX/bin/python3" "$SANDBOX/bin/python" "$SANDBOX/bin/py"
    PATH="$SANDBOX/bin:$PATH" _run_hook '{"governance":{"auto_merge":"on"}}'
    grep -q '^## === auto-merge: on ===' "$SANDBOX/proj/.session-context.md"
}
