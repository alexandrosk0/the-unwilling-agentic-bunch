#!/usr/bin/env bash
# review-panel-live-smoke.sh — run one REAL review-panel leg per installed harness.
#
# tests/bats/run_review.bats drives run-review.sh against stub CLIs, so a vendor
# renaming a flag is invisible until the next real panel. This runs the launcher
# for real on a throwaway clone with a one-line work item, first roster model per
# harness, and passes when every launched leg lands a non-empty review file.
#
# It needs vendor logins and spends real tokens, so it does nothing unless
# SMATCHET_LIVE_PANEL_SMOKE=1. It is not named test-*: no CI lane picks it up.
#
# Usage:
#   SMATCHET_LIVE_PANEL_SMOKE=1 bash agents/scripts/core/review-panel-live-smoke.sh [--legs h1,h2]
#
# Exit codes: 0 every leg landed, or skipped; 1 a leg failed (the clone is kept
# for its logs); 2 usage or environment error.

set -euo pipefail

if [ "${SMATCHET_LIVE_PANEL_SMOKE:-0}" != "1" ]; then
    echo "review-panel-live-smoke: SKIP (set SMATCHET_LIVE_PANEL_SMOKE=1; it uses vendor logins and spends tokens)"
    exit 0
fi

self="$(cd "$(dirname "$0")" && pwd)"
layer="$(cd "$self/../../.." && pwd)"
if [ -f "$layer/scripts/dev/project-config.sh" ]; then
    # shellcheck source=scripts/dev/project-config.sh
    PC_ROOTS_ONLY=1 . "$layer/scripts/dev/project-config.sh" || true
fi
roster="${PROJECT_ROOT:-$layer}/project.config.json"
# shellcheck source=agents/scripts/core/lib/resolve-py.sh
. "$self/lib/resolve-py.sh"
PY="$(resolve_py)" || { echo "review-panel-live-smoke: no working python" >&2; exit 2; }

work="$(mktemp -d)"
git clone --quiet --no-hardlinks "$layer" "$work/repo"
item="$work/repo/docs/work/items/01-live-smoke"
mkdir -p "$item"
printf '# Live smoke\n\nAdd a function that returns the larger of two integers. This is a smoke test: one short finding, or none, is enough.\n' \
    > "$item/1-specification.md"
cp "$item/1-specification.md" "$item/2-design.md"
cp "$item/1-specification.md" "$item/3-plan.md"

# The project's own roster, cut to one model per harness.
"$PY" - "$roster" "$work/repo/project.config.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    panel = json.load(fh).get("review-panel")
if not panel or not panel.get("harnesses"):
    sys.exit("review-panel-live-smoke: %s has no review-panel roster" % sys.argv[1])
for harness in panel["harnesses"].values():
    harness["models"] = harness["models"][:1]
with open(sys.argv[2], encoding="utf-8") as fh:
    config = json.load(fh)
config["review-panel"] = panel
with open(sys.argv[2], "w", encoding="utf-8", newline="\n") as fh:
    json.dump(config, fh, indent=2)
PY

cd "$work/repo"
# The claude leg finds its skill through the adapter.
PROJECT_ROOT="$work/repo" bash agents/scripts/core/setup-harness.sh claude-code >/dev/null
git add -A
git -c user.email=smoke@localhost -c user.name=smoke commit --quiet --no-verify -m "live smoke fixture"

rc=0
env -u PROJECT_ROOT -u AGENT_LAYER_ROOT bash agents/scripts/core/run-review.sh --gate pre --subject 01 --round 1 --timeout-minutes 15 "$@" || rc=$?
if [ "$rc" -ne 0 ]; then
    echo "review-panel-live-smoke: FAIL (run-review.sh rc=$rc); fixture kept at $work/repo" >&2
    [ "$rc" -eq 2 ] || rc=1
    exit "$rc"
fi
# Landing is judged by the file existing; an empty review is a failed leg too.
landed=0
for f in "$item"/4-review-1-*.md; do
    [ -f "$f" ] || continue
    if [ ! -s "$f" ]; then
        echo "review-panel-live-smoke: FAIL ($(basename "$f") is empty); fixture kept at $work/repo" >&2
        exit 1
    fi
    landed=$((landed + 1))
done
if [ "$landed" -eq 0 ]; then
    echo "review-panel-live-smoke: FAIL (no review file landed); fixture kept at $work/repo" >&2
    exit 1
fi
rm -rf "$work"
echo "review-panel-live-smoke: PASS ($landed leg(s) landed)"
