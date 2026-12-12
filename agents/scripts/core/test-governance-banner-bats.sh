#!/usr/bin/env bash
# test-governance-banner-bats.sh — bats wrapper for tests/bats/governance_banner.bats.
#
# Bucket A (CLI) per AGENTS.md § Verification automation. Zero manual steps.
# Auto-enrolled by scripts/dev/test-all.sh via the test-*.sh glob. Added with
# the suite itself (the orphan-bats gate requires every bats file to have a
# wrapper so it actually runs in CI). System under test: the governance banners in agents/scripts/core/clear-session-context.sh —
# see the bats file's header (governance-banner).
#
# Exit codes:
#   0 — every bats test passed
#   1 — at least one bats test failed
#   2 — bats binary missing (BUILD.md § Dev-script CLI tools)
set -uo pipefail
CDPATH='' cd "$(dirname "$0")/../../.." || exit 2

if ! command -v bats >/dev/null 2>&1; then
    echo "test-governance-banner-bats: bats not on PATH (npm i -g bats). See BUILD.md § Dev-script CLI tools." >&2
    echo "Passed: 0  Failed: 0  (skipped — bats missing)"
    exit 2
fi

BATS_FILE="tests/bats/governance_banner.bats"
if [ ! -f "$BATS_FILE" ]; then
    echo "test-governance-banner-bats: $BATS_FILE not found" >&2
    echo "Passed: 0  Failed: 1"
    exit 1
fi

if ! command -v grep >/dev/null 2>&1; then
    echo "test-governance-banner-bats: grep not on PATH; cannot count TAP results." >&2
    echo "Passed: 0  Failed: 1"
    exit 1
fi

OUT="$(bats --tap "$BATS_FILE" 2>&1)"
RC=$?
echo "$OUT"
# grep -c exits 1 on zero matches (a valid count) and >1 on error (fail closed).
PASSED=$(printf '%s\n' "$OUT" | grep -cE '^ok [0-9]+'); PRC=$?
FAILED=$(printf '%s\n' "$OUT" | grep -cE '^not ok [0-9]+'); FRC=$?
if [ "$PRC" -gt 1 ] || [ "$FRC" -gt 1 ]; then
    echo "test-governance-banner-bats: FAIL - counting TAP results errored (grep rc=$PRC/$FRC)." >&2
    echo "Passed: 0  Failed: 1"
    exit 1
fi
echo "Passed: ${PASSED}  Failed: ${FAILED}"
# Zero-run floor (fail-open shape Z): a bats suite that parses to ZERO tests
# (vanished file / TAP parse error) leaves PASSED=FAILED=0 and would exit green.
if [ "$PASSED" -eq 0 ] && [ "$FAILED" -eq 0 ]; then
    echo "$(basename "$0" .sh): FAIL - the bats suite ran ZERO tests (vanished / unparsed)." >&2
    echo "Passed: 0  Failed: 1"
    exit 1
fi
if [ "$FAILED" -gt 0 ] || [ "$RC" -ne 0 ]; then exit 1; fi
exit 0
