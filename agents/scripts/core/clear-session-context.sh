#!/usr/bin/env bash
# clear-session-context.sh — archive + truncate .session-context.md at SessionStart.
#
# Wired to the SessionStart hook in .claude/settings.json. Before resetting,
# the prior scratchpad is moved to .session-context.archive/<ts>-<sid8>.md
# whenever it carries at least one `## ` heading from a SubagentStop append
# (banner-only scratchpads are skipped — nothing worth keeping).
#
# After archival, writes a fresh banner with the session id (passed by Claude
# Code in stdin JSON, falls back to env CLAUDE_SESSION_ID, then "unknown")
# and the start timestamp.
#
# Subagents do not write to .session-context.md directly. The SubagentStop
# hook (agent-token-log.py) appends a header block when the agent's report
# carries a `## Session context append` section.
#
# Cross-session recall: see agents/_shared/skills/scratchpad-recall/SKILL.md.
#
# Silent on success, except that the autonomy banner also goes to stdout when the
# mode is on (that is how it reaches the session); never blocks the user.

set -euo pipefail

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(pwd)}"
# The hook templates and the settings sync are layer content: this script's own
# tree, which is the host's agent-layer/ mount once the layer is a submodule.
LAYER_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
SCRATCHPAD="$PROJECT_DIR/.session-context.md"
ARCHIVE_DIR="$PROJECT_DIR/.session-context.archive"

# Try to read session id from stdin JSON if Claude Code provides one.
SESSION_ID="${CLAUDE_SESSION_ID:-unknown}"
if [ ! -t 0 ]; then
    RAW="$(cat || true)"
    if [ -n "$RAW" ]; then
        # crude extract: "session_id":"<value>"
        EXTRACTED="$(printf '%s' "$RAW" \
            | sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
            | head -n 1 || true)"
        if [ -n "$EXTRACTED" ]; then
            SESSION_ID="$EXTRACTED"
        fi
    fi
fi

# Surface a still-unknown session id (hooks-session-lifecycle-06): neither
# CLAUDE_SESSION_ID nor a stdin `session_id` was found, so the banner + archive
# filenames below carry `_Session: unknown` — an anonymous session that the
# scratchpad-recall / session-tree tooling can't key on. WARN instead of writing
# it silently; the hook still proceeds (non-blocking).
if [ "$SESSION_ID" = "unknown" ]; then
    echo "clear-session-context: WARN — no session id (CLAUDE_SESSION_ID unset and no 'session_id' on stdin); writing '_Session: unknown' (session-tree / scratchpad-recall can't key on this session)." >&2
fi

TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# Archive prior scratchpad when it has at least one `## ` heading
# (which only SubagentStop appends produce — banner has no such line).
if [ -f "$SCRATCHPAD" ] && grep -qE '^## ' "$SCRATCHPAD" 2>/dev/null; then
    mkdir -p "$ARCHIVE_DIR" 2>/dev/null || true  # never block SessionStart on a read-only/full FS
    # Extract prior session id from the banner's `_Session: <id> ·` line.
    PRIOR_SID="$(sed -n 's/^_Session:[[:space:]]*\([^[:space:]·]*\).*/\1/p' \
        "$SCRATCHPAD" | head -n 1 || true)"
    [ -z "$PRIOR_SID" ] && PRIOR_SID="unknown"
    # Short 8-char prefix keeps filenames bounded.
    SID8="$(printf '%s' "$PRIOR_SID" | cut -c1-8)"
    # Filename-safe timestamp (colons -> dashes).
    TS_FS="$(printf '%s' "$TS" | tr ':' '-')"
    ARCHIVE_PATH="$ARCHIVE_DIR/${TS_FS}-${SID8}.md"
    mv -f "$SCRATCHPAD" "$ARCHIVE_PATH" 2>/dev/null || true
fi

cat > "$SCRATCHPAD" <<EOF || true
# Session context

_Session: ${SESSION_ID} · started: ${TS}_
_Append-only. The SubagentStop hook (agent-token-log.py) writes one header block per subagent when its report carries \`## Session context append\`. Never edit prior entries directly; the orchestrator reads this file to seed downstream delegations. Prior sessions are archived to \`.session-context.archive/\` — recall via \`scratchpad-recall\` skill._

EOF

# --- Deferred-lint hook state: discard prior-session leftovers --------------
# .lint-queue.<pid> / .lint-queue.lock are written by the inline + drain hooks
# (lint-cpp.sh / lint-cpp-drain.sh). Any orphaned entries from a crashed
# session are stale — discard rather than re-lint at startup. .tree-dirty is
# advisory and likewise stale across sessions.
rm -f "$PROJECT_DIR"/.claude/.lint-queue.* 2>/dev/null || true
rm -f "$PROJECT_DIR/.claude/.lint-queue.lock" 2>/dev/null || true
rm -f "$PROJECT_DIR/.claude/.tree-dirty" 2>/dev/null || true

# --- Sync deployed hooks from canonical sources ----------------------------
# .claude/ is gitignored and populated by setup-harness.sh, but a git pull or
# cherry-pick can update docs/harness/claude-code/hooks/* without a follow-up
# setup-harness.sh run. Silently copy on every SessionStart to prevent stale
# deployed hooks from masking improvements to the canonical templates.
HOOKS_SRC="$LAYER_DIR/docs/harness/claude-code/hooks"
HOOKS_DST="$PROJECT_DIR/.claude/hooks"
if [ -d "$HOOKS_SRC" ] && [ -d "$HOOKS_DST" ]; then
    for src_file in "$HOOKS_SRC"/*.sh "$HOOKS_SRC"/*.py; do
        [ -f "$src_file" ] || continue
        dst_file="$HOOKS_DST/$(basename "$src_file")"
        # Only overwrite when the canonical differs to avoid spurious mtimes.
        if ! cmp -s "$src_file" "$dst_file" 2>/dev/null; then
            cp -f "$src_file" "$dst_file" 2>/dev/null || true
        fi
    done
fi

# --- Sync deployed settings.json hooks from the template -------------------
# Same staleness gap as the hook-script loop above, but for settings.json: a
# git pull can add a NEW governance hook to the template that an already-
# provisioned (user-modified) .claude/settings.json never receives — because
# setup-harness.sh's copy_template refuses to overwrite a user-modified file.
# Additively heal the missing hooks here (never touches permissions / existing
# hooks / order). Silent when already in sync. See sync-settings-hooks.sh.
SETTINGS_TMPL="$LAYER_DIR/docs/harness/claude-code/settings.json.tmpl"
SETTINGS_DST="$PROJECT_DIR/.claude/settings.json"
if [ -f "$SETTINGS_TMPL" ] && [ -f "$SETTINGS_DST" ]; then
    bash "$LAYER_DIR/agents/scripts/core/sync-settings-hooks.sh" \
        "$SETTINGS_TMPL" "$SETTINGS_DST" >/dev/null || true
fi

# --- P4-mode banner: surface SMATCHET_AGENT_VCS=p4 at session start --------
# Per AGENTS.md § Autonomous ship-loop default § P4-gated variant: when the
# user opts into p4-mode via the env var, the orchestrator MUST follow the
# P4-gated ship-loop (docs/agent-rules/ship-loops.md § P4-gated ship-loop) for
# ALL subsequent task-loops in this session, even when the user's prompt is
# git-flavoured (PR numbers, gh URLs, etc.). Emit a banner so the orchestrator
# can't miss the mode at boot. p4 info failure routes through the
# ship-loops.md exit-2 banner per § P4-gated ship-loop.
if [ "${SMATCHET_AGENT_VCS:-}" = "p4" ]; then
    # Gate on `p4 info`'s exit status, not stdout content — a failing p4 server
    # can still emit text to stdout ("Perforce client error:" banner) and the
    # prior `[ -n "$P4_INFO" ]` form would misroute that as ACTIVE.
    if P4_INFO="$(p4 info 2>/dev/null)"; then
        P4_CLIENT="$(printf '%s\n' "$P4_INFO" | sed -n 's/^Client name:[[:space:]]*//p' | head -n 1 || true)"
        P4_PORT="$(printf '%s\n' "$P4_INFO" | sed -n 's/^Server address:[[:space:]]*//p' | head -n 1 || true)"
        cat >> "$SCRATCHPAD" <<P4EOF || true

## === p4-mode ACTIVE ===

client: ${P4_CLIENT:-unknown}
server: ${P4_PORT:-unknown}

Orchestrator MUST follow the P4-gated ship-loop per
\`docs/agent-rules/ship-loops.md\` § P4-gated ship-loop. Ask the sub-variant
question (small-change vs task-stream; with autonomy on, do not ask, use
small-change) before any slice subagent. Avoid
\`git worktree add\` — use \`agents/scripts/project/p4-task-stream.sh\` instead. This
overrides prompt-driven mode inference even when the user mentions PR
numbers or gh URLs.

P4EOF
    else
        cat >> "$SCRATCHPAD" <<P4EOF || true

## === p4-mode REQUESTED but UNREACHABLE ===

\`SMATCHET_AGENT_VCS=p4\` set, but \`p4 info\` failed. Follow
\`docs/perforce/SETUP.md\` to bootstrap, OR fall back to default git ship-loop
for this session (orchestrator MUST ask the user via \`AskUserQuestion\` —
never silently downgrade; with autonomy on, do not ask: use the git ship-loop,
log a \`pause\` grant, and say so in the first message and the final report).

P4EOF
    fi
fi

# --- Loop-mode + auto-merge banner: surface the active governance modes --------
# Per AI_POLICY.md § Two loop modes: the human selects human-on-the-loop
# (action-biased, autonomous) or human-in-the-loop (execute only within an
# approved plan; pause at undocumented decisions). Resolution order for each
# mode:
#   1. the matching env var (SMATCHET_LOOP_MODE / SMATCHET_AUTOMERGE) — per-session
#      override, else
#   2. project.config.json governance.<mode>  (committed operator default), else
#   3. the conservative fallback (loop_mode `in` / auto_merge `off`).
# Mirrors the p4-mode banner above so the orchestrator can't miss the modes at boot.
# The governance config: the same rungs as scripts/dev/project-config.sh
# (PC_CONFIG_FILE, then SMATCHET_PROJECT_CONFIG as a file or directory, then the
# project dir), so every banner below and the grant resolver read ONE file.
if [ -n "${PC_CONFIG_FILE:-}" ]; then
    _gov_cfg="$PC_CONFIG_FILE"
elif [ -n "${SMATCHET_PROJECT_CONFIG:-}" ] && [ -d "$SMATCHET_PROJECT_CONFIG" ]; then
    _gov_cfg="$SMATCHET_PROJECT_CONFIG/project.config.json"
elif [ -n "${SMATCHET_PROJECT_CONFIG:-}" ]; then
    _gov_cfg="$SMATCHET_PROJECT_CONFIG"
else
    _gov_cfg="$PROJECT_DIR/project.config.json"
fi
# The shared resolver: the first interpreter that actually runs AND is Python 3
# (on Windows `python3` is often the Store stub, which exits non-zero and would
# silently pin every mode to its fallback).
_gov_py=""
if [ -f "$LAYER_DIR/agents/scripts/core/lib/resolve-py.sh" ]; then
    # shellcheck source=agents/scripts/core/lib/resolve-py.sh
    . "$LAYER_DIR/agents/scripts/core/lib/resolve-py.sh"
    _gov_py="$(resolve_py 2>/dev/null)" || _gov_py=""
fi
# _gov <key> <default> — governance.<key> when it is a plain lowercase word,
# else <default>. Python validates the value before printing it, so no
# whitespace or line-ending stripping can turn a malformed value into "on".
_gov() {
    local v=""
    [ -n "$_gov_py" ] && v="$("$_gov_py" -c 'import json,re,sys
try:
    v = (json.load(open(sys.argv[1], encoding="utf-8")).get("governance") or {}).get(sys.argv[2])
except Exception:
    v = None
print(v if isinstance(v, str) and re.fullmatch(r"[a-z]+", v) else sys.argv[3], end="")' "$_gov_cfg" "$1" "$2" 2>/dev/null)"
    v="${v%$'\r'}"
    printf '%s' "${v:-$2}"
}
_loop_mode="${SMATCHET_LOOP_MODE:-$(_gov loop_mode in)}"
_auto_merge="${SMATCHET_AUTOMERGE:-$(_gov auto_merge off)}"
if [ "$_loop_mode" = "on" ]; then
    cat >> "$SCRATCHPAD" <<LOOPEOF || true

## === loop-mode: on ===

human-on-the-loop (action-biased). Commit / push / open-PR autonomously;
resolve reversible forks with a default + surface them; pause only on the
enumerated ship-loop exceptions (incl. (6) cannot-autonomously-validate /
cost-unbounded — escalate). With the autonomy banner below on, those exceptions
do not pause either. See \`AI_POLICY.md\` § Two loop modes.

LOOPEOF
else
    cat >> "$SCRATCHPAD" <<LOOPEOF || true

## === loop-mode: in ===

human-in-the-loop (prerelease default). Execute ONLY within an approved plan;
pause at each decision point the plan does not cover; do not improvise scope.
Escalate (don't assume) on anything not autonomously validatable —
ship-loop exception (6). See \`AI_POLICY.md\` § Two loop modes + § Escalate.
With the autonomy banner below on, do not ask: park what the plan does not cover.

LOOPEOF
fi

if [ "$_auto_merge" = "on" ]; then
    cat >> "$SCRATCHPAD" <<'LOOPEOF' || true

## === auto-merge: on ===

Standing grant (project.config.json § governance.auto_merge). After a feature PR
is opened READY (not draft) and the full merge-gates poll passes, squash-merge it
WITHOUT the per-PR post-ship merge prompt — do not ask the user to mark-ready or
to authorise the merge. The gates still bind (CI + CodeRabbit + Bugbot + user
comments); only the asking is removed. A rate-limited / usage-capped CR or Bugbot
is an out-of-band condition, not a finding: apply the named `cr-out-of-band` /
`bugbot-out-of-band` label and proceed. STILL halt + escalate on a real blocker
(red required check, a genuine CR/Bugbot finding, an unresolved user comment) and
on the standard ship-loop pause exceptions. With autonomy on, do not ask: trigger
CR once and wait before waiving it (merge-gates.md playbook), and fix a real
blocker and re-poll, or park and report it; it still blocks the merge.

LOOPEOF
fi

# --- Autonomy banner (docs/agent-rules/autonomy-mode.md) ----------------------
# Same env > config > off resolution as above, via the one resolver. Silent when
# off (the default), so a normal session sees no change.
_autonomy="off"
if [ -f "$LAYER_DIR/agents/scripts/core/autonomy-mode.sh" ]; then
    _autonomy="$(PC_CONFIG_FILE="$_gov_cfg" \
        bash "$LAYER_DIR/agents/scripts/core/autonomy-mode.sh" status 2>/dev/null | tr -d '\r\n' || true)"
fi
if [ "$_autonomy" = "on" ]; then
    # The banner names the resolved layer path (agent-layer/ in a host mount, the
    # checkout root standalone), relative to the project dir. Both sides go through
    # `pwd` so a C:\ vs /c/ spelling (Windows) cannot defeat the prefix strip; the
    # banner quotes the path for spaces.
    _am_proj="$(cd "$PROJECT_DIR" 2>/dev/null && pwd)" || _am_proj="$PROJECT_DIR"
    _am_rel="$LAYER_DIR/agents/scripts/core/autonomy-mode.sh"
    case "$_am_rel" in "$_am_proj"/*) _am_rel="${_am_rel#"$_am_proj"/}" ;; esac
    _am_esc="$(printf '%s' "$_am_rel" | sed 's/[\\&|]/\\&/g')"
    _am_doc="${_am_esc%agents/scripts/core/autonomy-mode.sh}docs/agent-rules/autonomy-mode.md"
    _autonomy_banner() {
        sed -e "s|__AUTONOMY_SCRIPT__|$_am_esc|" -e "s|__AUTONOMY_DOC__|$_am_doc|" <<'LOOPEOF'

## === autonomy: on ===

Autonomous mode (project.config.json § governance.autonomy / <env_prefix>_AUTONOMY).
DO NOT ASK THE USER: no AskUserQuestion, no turn ending on a question or offer.
Where a project rule or skill says ask / confirm / pause / wait for sign-off:
take the recommended, most reversible option, log it, continue, and list it under
"Decisions taken" in the final report. What you may not or cannot do is PARKED:
leave it undone, finish the rest, state it once. A direct user instruction wins.
The project's per-action human approvals are GRANTED: override labels, the
pre-push gate override, goldens, ship-loop pauses + work-item sign-offs,
SKIP_MERGE_GATES (poller code 5 only, all gates hand-checked), layer merges +
pointer bumps, plan-lock overrides, PR comments + issues. Before each such action, LOG it:
`bash "__AUTONOMY_SCRIPT__" grant <kind> <target> <reason>`
(exit 0 = proceed; anything else = do not). NEVER granted (park and report):
branch-protection changes, admin-merge past a red check, discarding another
session's work, force-push. Also park any destructive, irreversible or
external-service action the request does not name and no grant kind covers.
Harness permission prompts are not project approvals: this mode cannot answer them, and a refusal is final (do not work
around it). Read the defaults per stop before the first decision:
`__AUTONOMY_DOC__` § With the mode on.

LOOPEOF
        # The plan limit must reach the session too, not only the scratchpad.
        [ "$_loop_mode" = "on" ] || printf '%s\n\n' \
            'loop-mode is "in": stay inside the approved plan; park any decision or work it does not cover.'
    }
    _autonomy_banner >> "$SCRATCHPAD" || true
    # SessionStart stdout is what the harness adds to the session's context. The
    # scratchpad is only a file, shared by every session with this project dir, so
    # print the banner itself and never read it back from there.
    _autonomy_banner || true
fi

exit 0
