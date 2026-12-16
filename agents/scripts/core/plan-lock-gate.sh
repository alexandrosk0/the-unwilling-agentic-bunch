#!/usr/bin/env bash
# plan-lock-gate.sh — Layer C decision logic of the plan-lock enforcement
# (the fail-CLOSED server-side hard net). Run directly in CI by
# .github/workflows/plan-lock-gate.yml (computes the changed set from git), or
# SOURCE it and call plan_lock_gate_decide with an injected changed-file list
# for a headless bats run (so the gate's logic is testable without a real PR).
#
# Reds (exit 1) when this PR's changed files overlap a refs/locks/* claim's
# write_set owned by a DIFFERENT branch (github.head_ref != the lock's `branch`).
# Comparison basis is the declared write_set ONLY (never raw other-open-PR
# changed-file overlap — that re-introduces the file-overlap-as-trigger coupling
# and false-trips adjacent/stacked PRs). Non-circular: does NOT require THIS PR
# to have filed a lock. Identity keyed on BRANCH (never owner/AGENT_ID). Honours
# the 14-day staleness cutoff (symmetric with Layer B); an empty/detached lock
# branch is unattributable -> non-blocking. Reuses the ONE shared coverage
# primitive (lock-table-cache.sh), so a path Layer B blocks, this blocks too.
#
# Unbypassable except the `plan-lock-out-of-band` label PLUS a
# `plan-lock-disposition:<reason>` label or PR-body line whose reason opens with
# the lock slug(s) crossed, then why (registered in merge-gates.sh's CI-downgrade path; the label
# alone is not honoured). The merge gate refuses that override for a STALE
# collision red (no live overlap left — re-run instead); an infrastructure red
# (lock table undetermined, base ref unresolvable) keeps it as the escape. It
# tells the two apart from this script's ::error annotations with
# PLAN_LOCK_GATE_INFRA_RE below. See plan-lock-enforcement.md items 5-7.

set -uo pipefail

# PLAN_LOCK_GATE_INFRA_RE — words every INFRASTRUCTURE ::error line below
# carries and the collision line never does (grep -E, case-insensitive).
# merge-gates.sh matches the failing run's annotations against it to tell a
# stale-able collision red from an infra red; plan_lock_gate.bats pins both
# halves, so a reworded message cannot silently move a red between the classes.
# shellcheck disable=SC2034  # read by merge-gates.sh, which sources this file
PLAN_LOCK_GATE_INFRA_RE='undetermined|unavailable|does not resolve|failed|missing|not sourced|not inside a git'

# PLAN_LOCK_GATE_SLUGS_PREFIX — the fixed opening of the slug-summary line, the
# FIRST ::error the gate prints on a collision red:
#   plan-lock-gate: plan-lock-slugs: <K> [<slug>,<slug>,…] — <prose>
# It lists every colliding lock slug (sorted, de-duplicated, K of them), so a
# reader never has to rebuild the set from per-lock lines GitHub may have cut
# off at its 10-error-annotations-per-step cap. Its byte-for-byte twin is
# MERGE_GATES_PLANLOCK_SLUGS_PREFIX in merge-gates.d/20-planlock-slugs.sh (the
# readers' parser); plan_lock_gate.bats pins that the two agree.
# shellcheck disable=SC2034  # read by plan_lock_gate.bats and the readers' twin
PLAN_LOCK_GATE_SLUGS_PREFIX='plan-lock-gate: plan-lock-slugs: '

# PLAN_LOCK_GATE_FILES_SHOWN — how many file paths one annotation lists before
# it says "and N more"; the job summary always lists every file.
PLAN_LOCK_GATE_FILES_SHOWN="${PLAN_LOCK_GATE_FILES_SHOWN:-20}"
case "$PLAN_LOCK_GATE_FILES_SHOWN" in ''|*[!0-9]*|0) PLAN_LOCK_GATE_FILES_SHOWN=20 ;; esac

# _plg_esc <text> — escape a value for a workflow-command message (% CR LF), so
# a path cannot end an annotation early or inject a second one.
_plg_esc() {
  local v="${1//%/%25}"
  v="${v//$'\r'/%0D}"
  printf '%s' "${v//$'\n'/%0A}"
}

# _plg_list <file> … — the first PLAN_LOCK_GATE_FILES_SHOWN args, escaped and
# comma-joined, plus "and N more" when there are more.
_plg_list() {
  local out="" i=0 f
  for f in "$@"; do
    i=$((i + 1))
    [ "$i" -le "$PLAN_LOCK_GATE_FILES_SHOWN" ] || break
    out="${out:+$out, }$(_plg_esc "$f")"
  done
  [ "$#" -le "$PLAN_LOCK_GATE_FILES_SHOWN" ] \
    || out="$out, and $(( $# - PLAN_LOCK_GATE_FILES_SHOWN )) more (the job summary lists every file)"
  printf '%s' "$out"
}

# _plg_md <text> — a path for one Markdown list line: CR/LF shown as \r / \n.
_plg_md() {
  local v="${1//$'\r'/\\r}"
  printf '%s' "${v//$'\n'/\\n}"
}

# _plg_unquote <line> — undo git's C-quoting of a path, as `git diff
# --name-only` (and `gh pr diff --name-only`) print a name holding a non-ASCII
# byte, a control byte, '"' or '\' ("docs/\303\251.md" -> docs/é.md). Read
# raw, such a name matched no lock and the gate passed it. A line that does not
# both open and close with '"' is printed as is: git quotes every name holding
# a '"', so an unquoted line is literal. rc 1 (prints nothing usable) on an
# escape git never writes, a truncated octal or \000: the caller fails closed.
# Byte-wise (C locale), so a multi-byte character is never split or merged.
_plg_unquote() {
  local LC_ALL=C
  local s="$1" out="" c o i=0 n
  case "$s" in \"*\") ;; *) printf '%s' "$s"; return 0 ;; esac
  s="${s:1:${#s}-2}"
  n="${#s}"
  while [ "$i" -lt "$n" ]; do
    c="${s:i:1}"; i=$((i + 1))
    if [ "$c" != "\\" ]; then
      [ "$c" != '"' ] || return 1   # a bare quote inside: not git's quoting
      out+="$c"; continue
    fi
    [ "$i" -lt "$n" ] || return 1
    c="${s:i:1}"; i=$((i + 1))
    case "$c" in
      a) out+=$'\a' ;; b) out+=$'\b' ;; t) out+=$'\t' ;; n) out+=$'\n' ;;
      v) out+=$'\v' ;; f) out+=$'\f' ;; r) out+=$'\r' ;;
      '"') out+='"' ;; "\\") out+="\\" ;;
      [0123])
        o="$c${s:i:2}"
        case "$o" in [0123][01234567][01234567]) ;; *) return 1 ;; esac
        [ "$o" != 000 ] || return 1
        i=$((i + 2))
        printf -v c '%b' "\\0$o"
        out+="$c" ;;
      *) return 1 ;;
    esac
  done
  printf '%s' "$out"
}

# Decide on a changed-file list read from stdin. return 0 = clean, 1 = red.
# $3 picks the list's shape:
#   nul        — NUL-terminated names, byte for byte: what both production
#                callers feed (the CI entry point below, from `git diff -z`;
#                merge-gates.sh's stale-red re-check, from the PR files API).
#                Nothing is unquoted, so any name works, spaces, newlines and
#                non-ASCII bytes included.
#   (default)  — one name per line, e.g. plain `git diff --name-only` output;
#                a git C-quoted line is unquoted first (_plg_unquote), and one
#                that does not unquote cleanly is judged undetermined (fail
#                closed), never skipped.
# Requires lock-table-cache.sh already sourced (ltc_covering_slugs) + LTC_PROJ
# set. $2, when non-empty, is a Markdown file (the job's $GITHUB_STEP_SUMMARY)
# that gets the per-file detail; a failed write there never changes the verdict.
#
# Every lock covering a file is reported (ltc_covering_slugs), not just the
# first: a file two locks cover crosses both, so each needs its own
# disposition, and it is listed under each lock's line.
#
# Annotation shape: ONE line per lock slug, never one per file. GitHub keeps
# at most 10 error annotations per step, and the merge actors recover the
# colliding slugs from them, so a per-file shape made any PR touching 10+
# locked files unwaivable (Smatchet #2719). On a collision red, in order:
#   1. the slug summary (PLAN_LOCK_GATE_SLUGS_PREFIX): every colliding slug.
#      Its prose carries "overlaps the write set of plan-lock" with no quote
#      after it, so a reader that predates it classifies the red as a
#      collision (a slug like fix-missing-x must not read as infra) yet takes
#      no slug from it;
#   2. at most two infrastructure lines: one folding every changed-file name
#      that is not valid git quoting, one folding every file the lock table
#      could not judge (before the per-lock lines, so the cap cannot drop them);
#   3. one line per slug, naming its files, ending in the legacy collision
#      phrase "… overlaps the write set of plan-lock '<slug>', held by a
#      different branch." (a reader that predates the summary still parses it,
#      and with 9 or more slugs it counts 10+ gate lines and fails closed).
plan_lock_gate_decide() { # $1 = head ref (this PR's branch), $2 = optional detail file, $3 = nul|""
  local head="$1" detail="${2:-}" delim=$'\n' now cutoff f u covering rc infra_rc="" s n line
  local -a pairs=() infra=() badname=() hit=() slugs=() files=()
  [ "${3:-}" != nul ] || delim=''
  if ! command -v ltc_covering_slugs >/dev/null 2>&1; then
    echo "::error::plan-lock-gate: lock-table-cache.sh not sourced (ltc_covering_slugs missing)."
    return 1
  fi
  now="$(date -u +%s 2>/dev/null || echo 0)"
  cutoff=$(( now - 14 * 24 * 3600 ))
  while IFS= read -r -d "$delim" f || [ -n "$f" ]; do
    [ -n "$f" ] || continue
    if [ -n "$delim" ]; then
      # The trailing x keeps a name's own trailing newline through $( ).
      if ! u="$(_plg_unquote "$f" && printf x)"; then
        badname+=("$f")
        continue
      fi
      f="${u%x}"
    fi
    covering="$(ltc_covering_slugs "$f" other "$head" "$cutoff" 2>/dev/null)"; rc=$?
    case "$rc" in
      0) n="${#hit[@]}"
         while IFS= read -r s; do   # covered: every slug is a colliding lock
           [ -n "$s" ] || continue
           pairs+=("$s"$'\t'"$f"); hit+=("$s")
         done <<< "$covering"
         # Covered, yet no lock named: nothing a disposition could cite, so
         # the file is undetermined (fail closed), never clean.
         if [ "${#hit[@]}" -eq "$n" ]; then
           infra+=("$f"); [ -n "$infra_rc" ] || infra_rc=0
         fi ;;
      1) ;;            # table available, no covering lock -> clean
      *)               # 2 (undetermined) / unexpected -> FAIL CLOSED.
        # Layer C is the fail-closed hard net: unlike Layers A/B (advisory,
        # fail-open), an unverifiable lock state here must red, not silently
        # pass — a net that can't evaluate its input must fail loud.
        infra+=("$f"); [ -n "$infra_rc" ] || infra_rc="$rc"
        ;;
    esac
  done
  [ "${#pairs[@]}" -gt 0 ] || [ "${#infra[@]}" -gt 0 ] || [ "${#badname[@]}" -gt 0 ] || return 0

  if [ "${#pairs[@]}" -gt 0 ]; then
    # From the slug list, never the pairs: a path may hold a newline.
    while IFS= read -r s; do slugs+=("$s"); done \
      < <(printf '%s\n' "${hit[@]}" | LC_ALL=C sort -u)
    line="$(IFS=,; printf '%s' "${slugs[*]}")"
    echo "::error::${PLAN_LOCK_GATE_SLUGS_PREFIX}${#slugs[@]} [$(_plg_esc "$line")] — this PR overlaps the write set of plan-lock(s) held by other branches, listed here. One line per lock follows; each lock needs its own disposition."
  fi
  # The infrastructure line goes right after the summary, ahead of the
  # per-lock lines: with 8+ locks those would push it past the 10-per-step
  # cap, and a dropped infra line turns an infra red into a "stale" collision.
  if [ "${#badname[@]}" -gt 0 ]; then
    echo "::error::plan-lock-gate: lock coverage undetermined for ${#badname[@]} changed-file name(s) that are not valid git C-quoting ($(_plg_list "${badname[@]}")); the fail-closed gate refuses to pass on an unverifiable lock state. Re-run this gate; if it keeps failing, the override stays the escape: the 'plan-lock-out-of-band' label PLUS a 'plan-lock-disposition:<reason>' label or PR-body line saying why."
  fi
  if [ "${#infra[@]}" -gt 0 ]; then
    echo "::error::plan-lock-gate: lock table unavailable/undetermined (rc=${infra_rc}) while evaluating ${#infra[@]} changed file(s) ($(_plg_list "${infra[@]}")); the fail-closed gate refuses to pass on an unverifiable lock state. Fix the refs/locks fetch and re-run this gate. If it keeps failing, the override stays the escape (the merge gate never treats an infrastructure red as stale): the 'plan-lock-out-of-band' label PLUS a 'plan-lock-disposition:<reason>' label or PR-body line saying why."
  fi
  if [ "${#pairs[@]}" -gt 0 ]; then
    for s in "${slugs[@]}"; do
      files=()
      for line in "${pairs[@]}"; do
        [ "${line%%$'\t'*}" = "$s" ] && files+=("${line#*$'\t'}")
      done
      n="${#files[@]}"
      echo "::error::plan-lock-gate: ${n} changed file(s) ($(_plg_list "${files[@]}")) — each overlaps the write set of plan-lock '$(_plg_esc "$s")', held by a different branch. File or extend a lock (agents/scripts/core/lock-claim-update.sh <slug> <write-set-file>) or coordinate. Override: apply the 'plan-lock-out-of-band' label PLUS a 'plan-lock-disposition:$(_plg_esc "$s")' label or a PR-body line 'plan-lock-disposition: $(_plg_esc "$s") — <why crossing it is safe>' (the slug opens the reason; the label alone is not honoured). If '$(_plg_esc "$s")' is later released or ages past the 14-day cutoff, re-run this gate instead: the merge gate refuses to override a collision red that no longer collides."
    done
  fi

  if [ -n "$detail" ]; then
    {
      echo "## Plan-lock gate"
      echo
      for s in ${slugs[@]+"${slugs[@]}"}; do  # (empty-array-safe under set -u on bash < 4.4)
        echo "### plan-lock \`$s\` (held by a different branch)"
        echo
        for line in "${pairs[@]}"; do
          [ "${line%%$'\t'*}" = "$s" ] && printf -- "- \`%s\`\n" "$(_plg_md "${line#*$'\t'}")"
        done
        echo
      done
      if [ "${#badname[@]}" -gt 0 ]; then
        echo "### Changed-file names that are not valid git C-quoting"
        echo
        for f in "${badname[@]}"; do printf -- "- \`%s\`\n" "$(_plg_md "$f")"; done
        echo
      fi
      if [ "${#infra[@]}" -gt 0 ]; then
        echo "### Lock table undetermined (rc=${infra_rc}) for"
        echo
        for f in "${infra[@]}"; do printf -- "- \`%s\`\n" "$(_plg_md "$f")"; done
        echo
      fi
    } >> "$detail" 2>/dev/null || true
  fi
  return 1
}

_plan_lock_gate_main() {
  local base="${PLAN_LOCK_BASE_REF:-develop}" head="${PLAN_LOCK_HEAD_REF:-}" root lib changed
  root="$(git rev-parse --show-toplevel 2>/dev/null || echo "")"
  [ -n "$root" ] || { echo "::error::plan-lock-gate: not inside a git repo."; exit 1; }

  # DUAL-ROOT (plan agent-surface-extraction-repo, Phase A row 5f). This gate is
  # the one blocking case in the lock subsystem: it reads BOTH trees in one
  # function, and `$root` was standing in for both.
  #
  #   lock-table-cache.sh is LAYER content. Phase C's `git rm -r agents/` deletes
  #   $root/agents/ from the host, so the `[ -f "$lib" ] || exit 1` below — this
  #   script's own fail-CLOSED guard — hard-exits 1 on the FIRST post-flip PR,
  #   wedging every PR in the repo with a message about a missing file.
  #
  #   LTC_PROJ means the tree that holds docs/plans/, which is the HOST. Left as
  #   $root it would point at the layer post-flip, where there are no plans: the
  #   lock table would come back empty and this fail-closed net would pass every
  #   collision silently — the worse of the two failures, because it is green.
  #
  # A single substitution cannot fix both; each root goes to the tree it means.
  # Pre-flip both resolve to $root exactly as before.
  # Best-effort with explicit fallbacks to $root, the single value both sites
  # used before. This gate is fail-CLOSED, so leaving a root unset would abort
  # under `set -u` with an "unbound variable" — technically still red, but a
  # cryptic red that reads like a bug in the gate rather than a lock verdict.
  _plg_pc="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/scripts/dev/project-config.sh"
  if [ -f "$_plg_pc" ]; then
      # shellcheck source=scripts/dev/project-config.sh
      . "$_plg_pc" 2>/dev/null || true
  else
      unset PROJECT_ROOT AGENT_LAYER_ROOT  # no config beside this script (a fixture copy): its own tree, never an inherited root
  fi
  : "${AGENT_LAYER_ROOT:=$root}"
  : "${PROJECT_ROOT:=$root}"

  lib="$AGENT_LAYER_ROOT/agents/scripts/core/lock-table-cache.sh"
  [ -f "$lib" ] || { echo "::error::plan-lock-gate: $lib missing. If the agent layer is a submodule, run: git submodule update --init --recursive"; exit 1; }
  # shellcheck source=agents/scripts/core/lock-table-cache.sh
  . "$lib"
  export LTC_PROJ="$PROJECT_ROOT"

  # Fail-CLOSED on an unresolvable base: a hard net that can't compute its
  # changed set must red LOUD, never silently green on an empty set (the
  # dead-net failure class — NOT the perf-pr-fast `|| true` mask). The
  # plan-lock-out-of-band label + a plan-lock-disposition is the escape if a
  # transient infra blip wedges a legit PR.
  if ! git rev-parse --verify --quiet "origin/${base}^{commit}" >/dev/null 2>&1; then
    echo "::error::plan-lock-gate: origin/${base} does not resolve (shallow checkout or a missing 'git fetch origin ${base}'). Refusing to evaluate an EMPTY changed-set — fix the base fetch and re-run. If it keeps failing, the override stays the escape (the merge gate never treats an infrastructure red as stale): 'plan-lock-out-of-band' PLUS a 'plan-lock-disposition:<reason>' label or PR-body line."
    exit 1
  fi
  # NUL-separated names (-z), never quoted, read byte for byte: a name git
  # would C-quote (a non-ASCII byte, a newline) must reach the lock match as
  # the path itself, or it matches no lock and the gate passes it. Into a file,
  # because a shell variable cannot hold the NULs.
  changed="$(mktemp 2>/dev/null)" || { echo "::error::plan-lock-gate: mktemp failed; cannot hold the changed-file list."; exit 1; }
  # shellcheck disable=SC2064  # expand now: $changed is local to this function
  trap "rm -f '$changed'" EXIT
  # --no-renames: a rename is a write to BOTH paths, so both are judged — with
  # rename detection on, git lists only the new side and a file moved out of a
  # locked path passed. The merge gate's re-check matches this by adding each
  # renamed file's previous_filename.
  if ! git -c core.quotePath=false diff -z --no-renames --name-only "origin/${base}...HEAD" > "$changed" 2>/dev/null; then
    echo "::error::plan-lock-gate: 'git diff origin/${base}...HEAD' failed."
    exit 1
  fi

  if plan_lock_gate_decide "$head" "${GITHUB_STEP_SUMMARY:-}" nul < "$changed"; then
    echo "plan-lock-gate: no cross-branch plan-lock collision."
    exit 0
  fi
  exit 1
}

if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  _plan_lock_gate_main
fi
