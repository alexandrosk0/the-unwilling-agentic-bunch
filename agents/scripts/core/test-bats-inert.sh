#!/usr/bin/env bash
# test-bats-inert.sh — fail when a bats test holds an assertion that cannot fail.
#
# `! cmd` in the middle of a @test, and every test but the last in a
# `[ a ] && [ b ]` chain, check nothing: bash does not exit on them under
# `set -e`. The rule and its limits are in bats_inert_audit.py.
#
# Usage:
#   test-bats-inert.sh               every tests/bats/*.bats changed vs <base>
#   test-bats-inert.sh --all         every tests/bats/*.bats
#   BATS_INERT_BASE=<ref>            the base (default origin/develop)
#
# Auto-enrolled by scripts/dev/test-all.sh. With no base ref it scans every file.
#
# Exit codes: 0 clean, 1 at least one inert assertion, 2 no working python.

set -euo pipefail

_tbi_self="$(cd "$(dirname "$0")" && pwd)"
if [ -f "$_tbi_self/../../../scripts/dev/project-config.sh" ]; then
    # shellcheck source=scripts/dev/project-config.sh
    PC_ROOTS_ONLY=1 . "$_tbi_self/../../../scripts/dev/project-config.sh" || true
fi
cd "${PROJECT_ROOT:-$_tbi_self/../../..}"

# shellcheck source=agents/scripts/core/lib/resolve-py.sh
. "$_tbi_self/lib/resolve-py.sh"
PY="$(resolve_py)" || { echo "test-bats-inert: no working python" >&2; echo "Passed: 0  Failed: 0"; exit 2; }

base="${BATS_INERT_BASE:-origin/develop}"
files=()
if [ "${1:-}" != "--all" ] && fork="$(git merge-base "$base" HEAD 2>/dev/null)"; then
    # Committed, staged and unstaged edits, plus new untracked files.
    while IFS= read -r -d '' f; do
        if [ -f "$f" ]; then files+=("$f"); fi
    done < <(git diff -z --name-only --diff-filter=d "$fork" -- 'tests/bats/*.bats'
             git ls-files -z --others --exclude-standard -- 'tests/bats/*.bats')
else
    for f in tests/bats/*.bats; do
        if [ -f "$f" ]; then files+=("$f"); fi
    done
fi

if [ "${#files[@]}" -eq 0 ]; then
    echo "test-bats-inert: no changed bats file"
    echo "Passed: 1  Failed: 0"
    exit 0
fi

rc=0
"$PY" "$_tbi_self/bats_inert_audit.py" "${files[@]}" || rc=$?
if [ "$rc" -eq 0 ]; then
    echo "Passed: ${#files[@]}  Failed: 0"
    exit 0
fi
echo "Passed: 0  Failed: 1"
exit 1
