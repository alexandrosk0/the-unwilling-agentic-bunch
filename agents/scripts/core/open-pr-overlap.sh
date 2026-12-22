#!/usr/bin/env bash
# open-pr-overlap.sh — name the open PRs that already edit the files a plan-lock claims.
#
# lock-claim.sh runs this after a successful claim. An older PR that already changes
# a claimed file otherwise learns of the claim when its own gate next judges it, and
# then needs a waiver or has to wait for work that started later.
#
# Usage:
#   bash agents/scripts/core/open-pr-overlap.sh <write-set-file> <own-branch> <remote-url>
#
# A write-set entry matches as the plan-lock gate matches it: the exact path, or
# everything under it when it ends in `/`. PRs from <own-branch> of this repository are
# left out.
#
# Advisory: exit 0 whatever it finds (2 on a usage error). WARN lines go to stderr; a
# lookup that could not finish prints a "not checked" notice instead of nothing.
#
# Env:
#   LOCK_PR_OVERLAP=off   skip silently (the edit hook sets it: its claim runs on a
#                         wall-clock budget, and this makes one API call per open PR)
#   LOCK_PR_OVERLAP_MAX   most PRs to look into (default 40, newest first)
#   LOCK_PR_OVERLAP_SECS  most seconds to spend on all requests together (default 30);
#                         the claim has landed already, so this must not hold it up

set -uo pipefail

[ "$#" -eq 3 ] || { echo "usage: bash agents/scripts/core/open-pr-overlap.sh <write-set-file> <own-branch> <remote-url>" >&2; exit 2; }
ws_file="$1" own_branch="$2" remote_url="$3"
[ -f "$ws_file" ] || { echo "open-pr-overlap: write-set file not found: $ws_file" >&2; exit 2; }
[ "${LOCK_PR_OVERLAP:-on}" != off ] || exit 0

notice() { echo "open-pr-overlap: open PRs not checked for overlap: $*" >&2; exit 0; }

max="${LOCK_PR_OVERLAP_MAX:-40}"
case "$max" in ''|*[!0-9]*) max=40 ;; esac

secs="${LOCK_PR_OVERLAP_SECS:-30}"
case "$secs" in ''|*[!0-9]*) secs=30 ;; esac

# api <gh api args> — one request, within what is left of the total budget.
api() {
    local left=$((secs - SECONDS))
    [ "$left" -gt 0 ] || return 124
    if command -v timeout >/dev/null 2>&1; then timeout "$left" gh api "$@"; else gh api "$@"; fi
}
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

command -v gh >/dev/null 2>&1 || notice "gh is not on PATH"
# owner/name from the remote the lock went to, so a fork's claim asks the right repo.
slug="$(printf '%s\n' "$remote_url" | sed -nE 's#^(https?://([^@/]+@)?|ssh://git@|git@)github\.com[:/]+([^/]+/[^/]+)$#\3#p')"
slug="${slug%.git}"
[ -n "$slug" ] || notice "the lock remote is not a github.com repository"

prs="$(api "repos/$slug/pulls?state=open&sort=created&direction=desc&per_page=100" \
    --jq '.[] | "\(.number)|\(.head.repo.full_name // "")|\(.head.ref)"' 2>/dev/null)" || notice "the PR list request failed or ran out of time"

seen=0
while IFS='|' read -r num head_repo head_ref; do
    [ -n "$num" ] || continue
    head_ref="${head_ref%$'\r'}"
    if [ "$head_ref" = "$own_branch" ] && [ "$(lower "$head_repo")" = "$(lower "$slug")" ]; then continue; fi
    if [ "$seen" -ge "$max" ]; then
        echo "open-pr-overlap: looked into the newest $max open PRs only (LOCK_PR_OVERLAP_MAX)" >&2
        break
    fi
    if [ "$SECONDS" -ge "$secs" ]; then
        echo "open-pr-overlap: PR #$num and older ones not checked for overlap: out of time (LOCK_PR_OVERLAP_SECS=$secs)" >&2
        break
    fi
    seen=$((seen + 1))
    files="" page=1
    while :; do
        # One line per file; previous_filename: a rename edits the old path too.
        if ! part="$(api "repos/$slug/pulls/$num/files?per_page=100&page=$page" \
            --jq '.[] | .filename + "\t" + (.previous_filename // "")' 2>/dev/null </dev/null)"; then
            echo "open-pr-overlap: PR #$num not fully checked for overlap: its file list request failed" >&2
            break
        fi
        files="$files$part"$'\n'
        [ "$(printf '%s\n' "$part" | grep -c .)" -eq 100 ] || break
        page=$((page + 1))
    done
    hits="$(awk '{ sub(/\r$/, "") }
        NR == FNR { gsub(/\\/, "/"); sub(/[ \t]+$/, ""); sub(/^\.\//, ""); if ($0 != "" && $0 !~ /^#/) want[$0] = 1; next }
        { for (w in want) if ($0 == w || (w ~ /\/$/ && index($0, w) == 1)) { print "    " $0; break } }
        ' "$ws_file" <(printf '%s' "$files" | tr '\t' '\n') | sort -u)"
    [ -n "$hits" ] || continue
    echo "open-pr-overlap: WARN: open PR #$num ($head_ref) already edits files you just claimed; settle the order with it before you start:" >&2
    printf '%s\n' "$hits" >&2
done <<< "$prs"
exit 0
