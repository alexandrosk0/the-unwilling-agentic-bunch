#!/usr/bin/env bash
# lock-release-abandoned.sh — delete another session's plan-lock without asking,
# under the one rule that allows it (docs/agent-rules/autonomy-mode.md):
#   - the lock's branch is gone: neither on the remote nor in this checkout, AND
#   - the lock is at least 14 days old, counted from its last claim or update.
# Anything that cannot be checked keeps the lock: no readable age, no usable
# branch name, no answer from the remote. The rule has no override. A lock it
# keeps needs the user's OK (lock-release.sh).
#
# A lock is another session's claim, so every deletion is logged BEFORE it
# happens, with the whole claim.json, to make it possible to claim it again. If
# the row cannot be written, nothing is deleted. A row whose delete then failed
# is a harmless over-report. Commit the row with your next PR.
#
# The delete is pinned to the commit that was checked, so a lock updated or
# re-claimed in between is kept.
#
# Usage:
#   bash agents/scripts/core/lock-release-abandoned.sh [--check] <slug>
#       --check   say whether the lock may be deleted; log and delete nothing
#
# The plan-locks ruleset lets only admins and GitHub Actions delete a lock. When
# the server refuses, the script prints the command that has Actions
# (lock-release-dispatch.yml) delete exactly the lock that was checked.
#
# Optional environment:
#   LOCK_REMOTE                 git remote holding refs/locks/* (default: origin)
#   PLAN_LOCK_RELEASES_LEDGER   log file (default:
#                               <project>/docs/self-improvement/plan-lock-releases.jsonl)
#   CLAUDE_SESSION_ID           recorded in the row when set
#
# Exit codes:
#   0 — deleted, already absent, or (--check) may be deleted
#   1 — kept: the rule does not allow it, or the lock moved meanwhile
#   2 — argument / environment error, or the row could not be written
#   3 — the remote did not answer, or refused the delete

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MIN_AGE_DAYS=14

say() { echo "lock-release-abandoned: $*" >&2; }
usage() { echo "usage: bash agents/scripts/core/lock-release-abandoned.sh [--check] <slug>" >&2; exit 2; }

check_only=0
if [ "${1:-}" = "--check" ]; then check_only=1; shift; fi
[ "$#" -eq 1 ] || usage
slug="$1"
[[ "$slug" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] || usage
if [ "${SMATCHET_LOCK_BACKEND:-git-ref}" != "git-ref" ]; then
    say "only plan-locks kept as git refs have a branch to check (backend '${SMATCHET_LOCK_BACKEND}')"
    exit 2
fi

# shellcheck source=agents/scripts/core/lib/resolve-py.sh
. "$SCRIPT_DIR/lib/resolve-py.sh"
PY="$(resolve_py)" || { say "python3 (or python) is required"; exit 2; }
HELPER="$SCRIPT_DIR/_lock-json.py"
remote="${LOCK_REMOTE:-origin}"
ref="refs/locks/${slug}"

# rc 2 is git's own "no matching ref", the only answer that means absent.
rc=0
git ls-remote --exit-code "$remote" "$ref" >/dev/null 2>&1 || rc=$?
case "$rc" in
    0) ;;
    2) say "$ref is not on $remote; nothing to delete"; exit 0 ;;
    *) say "$remote did not answer for $ref; nothing was deleted"; exit 3 ;;
esac
if ! git fetch --quiet --no-tags "$remote" "$ref" 2>/dev/null \
    || ! sha="$(git rev-parse --verify --quiet 'FETCH_HEAD^{commit}')"; then
    say "could not fetch $ref from $remote; nothing was deleted"
    exit 3
fi
claim="$(git cat-file blob "${sha}:claim.json" 2>/dev/null)" || claim=""

# Age.
latest="$(printf '%s' "$claim" | "$PY" "$HELPER" latest-ts 2>/dev/null)" || latest=""
epoch="$(LATEST_TS="$latest" "$PY" "$HELPER" iso-to-epoch 2>/dev/null)" || epoch=""
if [[ ! "$epoch" =~ ^[0-9]+$ ]]; then
    say "kept: the age of '$slug' cannot be read from its claim"
    exit 1
fi
age=$(( $(date -u +%s) - epoch ))
if [ "$age" -lt $((MIN_AGE_DAYS * 86400)) ]; then
    say "kept: '$slug' was last claimed or updated $latest, less than $MIN_AGE_DAYS days ago"
    exit 1
fi

# Branch. "detached" is what older claims recorded for a detached HEAD.
branch="$(printf '%s' "$claim" | "$PY" "$HELPER" read-field branch 2>/dev/null)" || branch=""
if [ -z "$branch" ] || [ "$branch" = detached ] || ! git check-ref-format "refs/heads/$branch" 2>/dev/null; then
    say "kept: '$slug' names no usable branch ('$branch'), so it cannot be checked"
    exit 1
fi
if git show-ref --verify --quiet "refs/heads/$branch"; then
    say "kept: the branch '$branch' of '$slug' still exists in this checkout"
    exit 1
fi
rc=0
git ls-remote --exit-code "$remote" "refs/heads/$branch" >/dev/null 2>&1 || rc=$?
case "$rc" in
    2) ;;
    0) say "kept: the branch '$branch' of '$slug' still exists on $remote"; exit 1 ;;
    *) say "kept: $remote did not answer for the branch '$branch' of '$slug', so it cannot be checked"; exit 3 ;;
esac

age_days=$((age / 86400))
say "'$slug' may be deleted: its branch '$branch' is gone and it was last active $latest, $age_days days ago"
[ "$check_only" -eq 0 ] || exit 0

ledger="${PLAN_LOCK_RELEASES_LEDGER:-}"
if [ -z "$ledger" ]; then
    # The project's tree, which is not this script's own when the layer is mounted.
    layer="$(cd "$SCRIPT_DIR/../../.." && pwd)"
    # shellcheck source=scripts/dev/project-config.sh disable=SC1091
    root="$(PC_ROOTS_ONLY=1 . "$layer/scripts/dev/project-config.sh" >/dev/null 2>&1; printf '%s' "${PROJECT_ROOT:-}")"
    [ -n "$root" ] || { say "could not find the project root for the log; '$slug' is kept"; exit 2; }
    ledger="$root/docs/self-improvement/plan-lock-releases.jsonl"
fi
if ! printf '%s' "$claim" | "$PY" -c 'import datetime, json, sys
path, slug, branch, last_active, age_days, sha, session = sys.argv[1:]
row = {
    "ts": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "slug": slug, "branch": branch, "last_active": last_active, "age_days": int(age_days),
    "sha": sha, "session": session, "claim": json.loads(sys.stdin.buffer.read().decode("utf-8")), "schema": 1,
}
with open(path, "a", encoding="utf-8", newline="\n") as f:
    f.write(json.dumps(row, separators=(",", ":")) + "\n")' \
    "$ledger" "$slug" "$branch" "$latest" "$age_days" "$sha" "${CLAUDE_SESSION_ID:-}"; then
    say "could not log the deletion to $ledger; '$slug' is kept"
    exit 2
fi
say "logged to $ledger"

rc=0
LOCK_EXPECT_SHA="$sha" LOCK_REMOTE="$remote" bash "$SCRIPT_DIR/lock-release.sh" "$slug" || rc=$?
if [ "$rc" -eq 3 ]; then
    say "the delete did not go through. If the server refused it (HTTP 403), let GitHub Actions delete this exact lock:"
    echo "  gh workflow run lock-release-dispatch.yml -f slug=$slug -f expect_sha=$sha" >&2
fi
exit "$rc"
