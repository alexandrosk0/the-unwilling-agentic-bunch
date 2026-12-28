#!/usr/bin/env bash
# Fixture: rule 6 NEGATIVE — same var=$(... | head) shape under pipefail, but
# with the explicit `|| true` mitigation the author is meant to add, both with head as
# the last stage and in the middle. Rule 6 must stay silent here.
set -euo pipefail
x=$(printf '%s\n' a b c | head -5 || true)
y=$(printf '%s\n' a b c | head -1 | tr -d ' ' || true)
echo "$x $y"
