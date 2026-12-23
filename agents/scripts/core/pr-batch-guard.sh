#!/usr/bin/env bash
# pr-batch-guard.sh — PreToolUse guard: keep small and bookkeeping changes out of
# their own pull requests. Fast path for pr_batch_guard.py, which holds the rules;
# policy: docs/agent-rules/ship-loops.md § PR batching.
#
# Runs before every shell call, so a call that cannot create a PR leaves on a
# string match, before any python starts. Always exits 0; no python = allow.
set -u

INPUT="$(cat || true)"
case "$INPUT" in
    *create_pull_request*) ;;
    *gh*pr*create*|*gh*pr*new*) ;;
    *) exit 0 ;;
esac

_dir="${BASH_SOURCE[0]%/*}"
# shellcheck source=agents/scripts/core/lib/resolve-py.sh
. "$_dir/lib/resolve-py.sh" 2>/dev/null || exit 0
PY="$(resolve_py)" || exit 0
printf '%s' "$INPUT" | "$PY" "$_dir/pr_batch_guard.py" || true
exit 0
