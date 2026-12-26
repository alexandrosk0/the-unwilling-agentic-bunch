#!/usr/bin/env bash
# lock-release-abandoned.sh — delete another session's plan-lock without asking,
# under the one rule that allows it (docs/agent-rules/autonomy-mode.md):
#   - the lock's branch is gone: on no remote configured here, not in this
#     checkout and not checked out in one of its worktrees, AND
#   - the lock is at least 14 days old, counted from its last claim or update.
# Anything that cannot be checked keeps the lock: no readable age, no usable
# branch name, no answer from any one of the remotes. The rule has no override. A lock it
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
#   3 — a remote did not answer, or the delete did not go through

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

# No remote call may wait for a credential prompt, or for ever. The SSH command
# stays the user's own: GIT_SSH_COMMAND would override core.sshCommand and GIT_SSH.
export GIT_TERMINAL_PROMPT=0
bounded() { if command -v timeout >/dev/null 2>&1; then timeout 60 "$@"; else "$@"; fi; }

# rc 2 is git's own "no matching ref", the only answer that means absent.
rc=0
listed="$(bounded git ls-remote --exit-code "$remote" "$ref" 2>/dev/null)" || rc=$?
case "$rc" in
    0) ;;
    2) say "$ref is not on $remote; nothing to delete"; exit 0 ;;
    *) say "$remote did not answer for $ref; nothing was deleted"; exit 3 ;;
esac
# The commit comes from the listing, not FETCH_HEAD, which any other fetch in
# this checkout replaces. ls-remote matches name tails, so take the exact ref.
sha="$(awk -v ref="$ref" '$2 == ref { print $1 }' <<< "$listed")"
if [ -z "$sha" ]; then say "$ref is not on $remote; nothing to delete"; exit 0; fi
if ! bounded git fetch --quiet --no-tags "$remote" "$ref" 2>/dev/null \
    || ! git cat-file -e "${sha}^{commit}" 2>/dev/null; then
    say "could not fetch $ref at $sha from $remote; nothing was deleted"
    exit 3
fi
claim="$(git cat-file blob "${sha}:claim.json" 2>/dev/null)" || claim=""

# Age: the later of claim and update. One that is set but unreadable, or has no
# time zone, could be the later one, so it keeps the lock.
latest=""
epoch=0
for field in started updated; do
    ts="$(printf '%s' "$claim" | "$PY" "$HELPER" read-field "$field" 2>/dev/null)" || { latest=""; break; }
    [ -n "$ts" ] || continue
    at=""
    if [[ "$ts" =~ T.*(Z|[+-][0-9]{2}:[0-9]{2})$ ]]; then
        at="$(LATEST_TS="$ts" "$PY" "$HELPER" iso-to-epoch 2>/dev/null)" || at=""
    fi
    if [[ ! "$at" =~ ^[0-9]+$ ]]; then latest=""; break; fi
    if [ "$at" -gt "$epoch" ]; then epoch="$at"; latest="$ts"; fi
done
if [ -z "$latest" ]; then
    say "kept: the age of '$slug' cannot be read from its claim"
    exit 1
fi
age=$(( $(date -u +%s) - epoch ))
if [ "$age" -lt $((MIN_AGE_DAYS * 86400)) ]; then
    say "kept: '$slug' was last claimed or updated $latest, less than $MIN_AGE_DAYS days ago"
    exit 1
fi

# Branch. "detached" is what older claims recorded for a detached HEAD. A ref
# path or a remote-tracking name is not a branch name: looked up as one it would
# always read as gone.
remotes="$(git remote)"
branch="$(printf '%s' "$claim" | "$PY" "$HELPER" read-field branch 2>/dev/null)" || branch=""
if [ -z "$branch" ] || [ "$branch" = detached ] || ! git check-ref-format "refs/heads/$branch" 2>/dev/null; then
    usable=0
else
    usable=1
    case "$branch" in HEAD|@|refs/*) usable=0 ;; esac
    while IFS= read -r r; do
        [ -z "$r" ] || [[ "$branch" != "$r"/* ]] || usable=0
    done <<< "$remotes"
fi
if [ "$usable" -eq 0 ]; then
    say "kept: '$slug' names no usable branch ('$branch'), so it cannot be checked"
    exit 1
fi
# A worktree can hold a branch with no commit yet, which has no ref.
trees="$(git worktree list --porcelain)" || { say "kept: the worktrees of this checkout could not be listed, so '$slug' cannot be checked"; exit 2; }
if git show-ref --verify --quiet "refs/heads/$branch" || grep -Fxq "branch refs/heads/$branch" <<< "$trees"; then
    say "kept: the branch '$branch' of '$slug' still exists in this checkout"
    exit 1
fi
# Every configured remote: a contributor's branch can live on a fork. A remote's
# name reads its first fetch URL only, so every other URL it pushes to is asked
# too, and named without the URL, which can hold a credential.
while IFS= read -r r; do
    [ -n "$r" ] || continue
    first="$(git remote get-url "$r" 2>/dev/null)" || first=""
    push_urls="$(git remote get-url --push --all "$r" 2>/dev/null)" || push_urls=""
    where="$r"   # the first line is the name itself, asked whatever its URL
    while IFS= read -r at; do
        if [ "$where" != "$r" ] && { [ -z "$at" ] || [ "$at" = "$first" ]; }; then continue; fi
        rc=0
        bounded git ls-remote --exit-code "$at" "refs/heads/$branch" >/dev/null 2>&1 || rc=$?
        case "$rc" in
            2) ;;
            0) say "kept: the branch '$branch' of '$slug' still exists on $where"; exit 1 ;;
            *) say "kept: $where did not answer for the branch '$branch' of '$slug', so it cannot be checked"; exit 3 ;;
        esac
        where="$r (push URL)"
    done <<< "$r"$'\n'"$push_urls"
done <<< "$(printf '%s\n%s\n' "$remote" "$remotes" | awk '!seen[$0]++')"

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
# 1 = the lock moved. 2 = a refusal of its own (wrong repository), named by it.
# Any other failure is the remote's; a dying git passes its own code through.
if [ "$rc" -gt 2 ]; then
    rc=3
    say "the delete did not go through; the row above over-reports until it does. If the server refused it (HTTP 403), let GitHub Actions delete this exact lock:"
    echo "  gh workflow run lock-release-dispatch.yml -f slug=$slug -f expect_sha=$sha" >&2
fi
exit "$rc"
