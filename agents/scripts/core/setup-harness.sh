#!/usr/bin/env bash
# Set up a per-harness adapter directory by linking into the canonical
# `agents/` tree and copying small adapter templates from
# `docs/harness/<name>/`. Idempotent.
#
# Supported harnesses: claude-code | codex | cursor | pi
#
# Why links: keeps `agents/*.md` the single source of truth — edits to canonical
# agent definitions are visible to the harness immediately, no sync step.
# Templates (`settings.json`, hook shell scripts) are copies so per-machine
# tweaks don't propagate back to the tracked template.
set -euo pipefail

# Dual-root bootstrap (plan agent-surface-extraction-repo, Phase A rows 3a + 4).
# The climb is location-relative so it is correct in both worlds: pre-flip it
# lands on the repo root, post-flip on agent-layer/. project-config.sh resolves
# the HOST tree from there (its superproject rung) and exports both roots.
# Best-effort with explicit fallbacks to this script's own climb — exactly the
# `cd "$(dirname "$0")/../../.."` it did before. A fresh or reduced checkout is
# precisely when setup-harness is run, so it must not acquire a hard dependency
# on a config load succeeding.
_sh_self_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
if [ -f "$_sh_self_root/scripts/dev/project-config.sh" ]; then
    # shellcheck source=scripts/dev/project-config.sh
    . "$_sh_self_root/scripts/dev/project-config.sh" 2>/dev/null || true
else
    unset PROJECT_ROOT AGENT_LAYER_ROOT  # no config beside this script (a fixture copy): its own tree, never an inherited root
fi
: "${AGENT_LAYER_ROOT:=$_sh_self_root}"
: "${PROJECT_ROOT:=$_sh_self_root}"

# This script reads LAYER content (agents/, docs/harness/) and writes HOST-side
# adapter dirs (.claude/, .codex/, .cursor/, .pi/). Pre-flip the two roots are the
# same directory, which is why this rewire is a provable no-op; post-flip they are
# not, and every path below must say which tree it means.
#
# cwd is the HOST root, so every DESTINATION stays a bare `.claude/...` relative
# path exactly as before. ROOT keeps its name but is now explicitly the LAYER
# root: it was already the source-side prefix at every use (`$ROOT/$target`,
# `$ROOT/$f`), so redefining it moves the whole source side in one edit. The two
# uses that were host-side — the generator OUTPUT dirs and check-required-tools.sh
# — are re-pointed at $PROJECT_ROOT individually below.
ROOT="$AGENT_LAYER_ROOT"
cd "$PROJECT_ROOT"

# Resolve a link/copy SOURCE against the layer root. Sources are layer-relative
# by contract (`agents/...`, `docs/harness/...`); an absolute one — the pi package
# under node_modules is the only such caller — is passed through untouched.
_layer_src() {
  case "$1" in
    /*|[A-Za-z]:[\\/]*) printf '%s' "$1" ;;
    *) printf '%s/%s' "$ROOT" "$1" ;;
  esac
}

HARNESS="${1:-}"
if [[ -z "$HARNESS" || "$HARNESS" == "-h" || "$HARNESS" == "--help" ]]; then
  cat <<'EOF'
Usage: bash agents/scripts/core/setup-harness.sh <harness>

Harnesses:
  claude-code   Generate .claude/ with junctions/symlinks into agents/ +
                copies of settings.json, CLAUDE.md, lint hooks.
  codex         Generate .codex/ config/hooks/custom agents from tracked
                templates + verify AGENTS.md and repo-owned git hooks.
  cursor        Generate .cursor/rules/agents.mdc.
  pi            Generate .pi/agents/*.md (pi-native, from agents/{core,project}/)
                + install the subagent extension into .pi/extensions/ with
                project-local agents enabled (trusted-repo defaults).
  git-hooks     Only wire core.hooksPath to scripts/git-hooks (claude-code and
                codex do this too); rewrites an absolute path to this repo's
                own hooks dir to the relative, per-worktree form.

Idempotent — re-running is safe. Edits to .claude/settings.json (or other
templates) survive: a copy that differs from the tracked template is replaced
only when it is a verbatim copy of an earlier version of that template in the
layer's git history ("upgrade"); otherwise it is skipped ("skip-copy").

After clone, run the script for the harness you use. See
docs/harness/SETUP.md for the full mapping.
EOF
  exit 0
fi

# --- Detect OS for link primitives ------------------------------------------
OS="$(uname -s 2>/dev/null || echo Windows)"
case "$OS" in
  MINGW*|MSYS*|CYGWIN*|Windows*) IS_WINDOWS=1 ;;
  *)                              IS_WINDOWS=0 ;;
esac

# --- Helpers ----------------------------------------------------------------

to_win_path() {
  if [[ "$IS_WINDOWS" == "1" ]]; then
    cygpath -w "$1" 2>/dev/null || echo "$1"
  else
    echo "$1"
  fi
}

git_cmd() {
  if git "$@" 2>/dev/null; then
    return 0
  fi
  if command -v git.exe >/dev/null 2>&1; then
    git.exe "$@"
    return $?
  fi
  return 1
}

find_python() {
  local cand path
  for cand in python3 python py; do
    path="$(command -v "$cand" 2>/dev/null)" || continue
    if "$path" -c "" >/dev/null 2>&1; then
      echo "$path"
      return 0
    fi
  done
  return 1
}

# Idempotent dir link.
link_dir() {
  local link="$1" target="$2"
  if [[ -L "$link" && ! -e "$link" ]]; then
    rm -f "$link"
  elif [[ -L "$link" || -d "$link" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$link")"
  if [[ "$IS_WINDOWS" == "1" ]]; then
    local link_win target_win
    link_win="$(to_win_path "$link")"
    target_win="$(to_win_path "$(_layer_src "$target")")"
    cmd.exe //c mklink //J "$link_win" "$target_win" >/dev/null
  else
    ln -s "$(realpath --relative-to="$(dirname "$link")" "$(_layer_src "$target")" 2>/dev/null || _layer_src "$target")" "$link"
  fi
  echo "  link-dir   $link -> $target"
}

# Agent discovery. Canonical defs live under agents/{core,project}/ (the
# portable/project split), but harnesses scan .claude/agents/*.md FLATLY — so
# materialise a flat dir of per-agent links. Flat (not a junction-to-subdirs)
# keeps discovery independent of whether the harness recurses.
#
# Links are HARDLINKS, created directly (no symbolic-link attempt): on Windows a
# symbolic mklink can prompt for elevation and intermittently HANG; mklink //H
# needs no elevation and is reliable. Edits to the canonical file are visible
# through the hardlink (shared inode), same as before.
# Idempotency probe: true when $dest is already a real dir holding exactly the
# canonical agent set, each entry byte-identical to its source. Lets link_agents
# no-op (and stay silent) on an unchanged re-run — matching link_file's contract.
# A junction/symlink, a count mismatch (agent added/removed), or any content
# drift (e.g. a stale cp-fallback copy) fails the probe and forces a rebuild.
#
# The probe now lives in lib/agents-dir-current.sh as `agents_dir_current
# <dest> <layer_root>`: check-harness-provisioned.sh needs the same content
# comparison to see a stale hardlink after a submodule update (rows 4c + 5e),
# and a second copy of this cmp loop would be the DRY failure the plan's
# § Existing utilities reused warns about.
# shellcheck source=agents/scripts/core/lib/agents-dir-current.sh
. "$ROOT/agents/scripts/core/lib/agents-dir-current.sh"
# The subsystem-leaf set (shims below + the Codex leaf report) — one definition
# shared with test-subsystem-docs.sh and test-leaf-doc-discovery.sh.
# shellcheck source=agents/scripts/core/lib/leaf-docs.sh
. "$ROOT/agents/scripts/core/lib/leaf-docs.sh"

link_agents() {
  local dest=".claude/agents" f base
  # Idempotent: skip the clear+relink (and the link-agents echo) when already current.
  agents_dir_current "$dest" "$ROOT" "$PROJECT_ROOT" && return 0
  _clear_dir_link "$dest"
  mkdir -p "$dest"
  # agents/core/ is layer content; agents/project/ stays in the host at the flip.
  for f in "$ROOT"/agents/core/*.md "$PROJECT_ROOT"/agents/project/*.md; do
    [[ -e "$f" ]] || continue
    base="$(basename "$f")"
    # $dest was just cleared, so an existing link here means a same-run basename
    # collision across core/+project/ — warn loudly (the agent would otherwise
    # vanish from discovery silently).
    if [[ -e "$dest/$base" ]]; then
      echo "  WARN  agent basename collision: '$base' in two tiers; '$f' NOT linked (won't be discoverable). Rename one." >&2
      continue
    fi
    if [[ "$IS_WINDOWS" == "1" ]]; then
      cmd.exe //c mklink //H "$(to_win_path "$dest/$base")" "$(to_win_path "$f")" >/dev/null 2>&1 \
        || cp "$f" "$dest/$base"
    else
      ln -s "$(realpath --relative-to="$dest" "$f" 2>/dev/null || printf '%s' "$f")" "$dest/$base"
    fi
  done
  echo "  link-agents  .claude/agents/*.md (flat hardlinks) <- agents/{core,project}/"
}

# Safely remove an existing .claude/agents whether it's a Windows junction, a
# symlink, or a real (possibly partial) directory — WITHOUT recursing into a
# junction's target (which rm -rf would do, deleting the canonical agents/).
_clear_dir_link() {
  local dest="$1"
  [[ -e "$dest" || -L "$dest" ]] || return 0
  if [[ "$IS_WINDOWS" == "1" ]]; then
    # cmd rmdir removes a junction without touching the target; on a real
    # non-empty dir it fails, so fall back to rm -rf (safe: real files only).
    cmd.exe //c rmdir "$(to_win_path "$dest")" >/dev/null 2>&1 || rm -rf "$dest"
  elif [[ -L "$dest" ]]; then
    rm -f "$dest"
  else
    rm -rf "$dest"
  fi
}

# A saved workflow in .claude/workflows/ (or a token-tracking hook or skill file)
# that is a plain file differing from its source is a stale copy: a hardlink left behind by a submodule update (new
# inodes) or an old cp fallback. link_file skips anything that exists, so the
# old script, with its old model pins, would keep running by name. Remove it so
# link_file relinks. A current hardlink or copy compares equal and stays.
refresh_stale_workflow() {
  local dst="$1" src="$2"
  # No source to relink from: keep whatever is there.
  [[ -f "$src" ]] || return 0
  if [[ -f "$dst" && ! -L "$dst" ]] && ! cmp -s "$src" "$dst"; then
    echo "  refresh    $dst (stale copy replaced)"
    rm -f "$dst"
  fi
}

# Idempotent file link.
link_file() {
  local link="$1" target="$2"
  if [[ -e "$link" ]]; then
    return 0
  fi
  # A dangling link is not "already linked": its target moved (the layer's files,
  # once the layer is the agent-layer/ submodule), and `ln -s` onto it fails under
  # set -e. Replace it, as link_dir does.
  if [[ -L "$link" ]]; then
    rm -f "$link"
  fi
  mkdir -p "$(dirname "$link")"
  if [[ "$IS_WINDOWS" == "1" ]]; then
    local link_win target_win
    link_win="$(to_win_path "$link")"
    target_win="$(to_win_path "$(_layer_src "$target")")"
    if ! cmd.exe //c mklink "$link_win" "$target_win" >/dev/null 2>&1; then
      # Copy when the hardlink fails too (as link_agents does): a destination that
      # refresh_stale_workflow just removed must not stay missing or abort setup.
      cmd.exe //c mklink //H "$link_win" "$target_win" >/dev/null 2>&1 \
        || {
          cp "$(_layer_src "$target")" "$link"
          echo "  WARN  $link is a copy, not a link; re-run setup after layer updates" >&2
        }
    fi
  else
    ln -s "$(realpath --relative-to="$(dirname "$link")" "$(_layer_src "$target")" 2>/dev/null || _layer_src "$target")" "$link"
  fi
  echo "  link-file  $link -> $target"
}

# Generate gitignored CLAUDE.md shims beside each subsystem leaf AGENTS.md.
# Claude Code lazy-loads nested CLAUDE.md (not nested AGENTS.md) when a file in
# that dir is touched; the one-line `@AGENTS.md` import pulls in the leaf rules.
# The leaf set is lib/leaf-docs.sh's (tracked AGENTS.md below Source/, minus the
# lint exempt zones), the same set test-subsystem-docs.sh and
# test-leaf-doc-discovery.sh check; registry of leaves: root CONTEXT-MAP.md.
# A shim is written ONLY when no CLAUDE.md exists there yet and the host's ignore
# rules already ignore that path, so the committed tree stays AGENTS.md-only
# (portable to Codex/Cursor, which read AGENTS.md natively). A CLAUDE.md that is
# not our shim — tracked, or the user's own untracked notes — is never
# overwritten; every skip is reported with the fix.
gen_subsystem_claude_shims() {
  local count=0 skipped=0 agents shim
  while IFS= read -r agents; do
    [[ -z "$agents" ]] && continue
    shim="$(dirname "$agents")/CLAUDE.md"
    if [[ -f "$shim" ]] && grep -q '^@AGENTS.md' "$shim" 2>/dev/null; then
      continue
    fi
    if git_cmd ls-files --error-unmatch -- "$shim" >/dev/null 2>&1; then
      echo "  WARN  subsystem-shims: $shim is tracked and does not import the leaf; add an '@AGENTS.md' line to it so Claude Code auto-loads $agents" >&2
      skipped=$((skipped + 1))
      continue
    fi
    if [[ -e "$shim" ]]; then
      echo "  WARN  subsystem-shims: $shim exists (not a generated shim) and was left as is; add an '@AGENTS.md' line to it so Claude Code auto-loads $agents" >&2
      skipped=$((skipped + 1))
      continue
    fi
    if ! git_cmd check-ignore -q -- "$shim" >/dev/null 2>&1; then
      echo "  WARN  subsystem-shims: $shim is not ignored, so it was not written; ignore it (e.g. Source/**/CLAUDE.md in .gitignore) for Claude Code to auto-load $agents" >&2
      skipped=$((skipped + 1))
      continue
    fi
    printf '@AGENTS.md\n\n<!-- Generated gitignored shim (setup-harness.sh). Claude Code lazy-loads nested CLAUDE.md, not AGENTS.md; this imports the sibling leaf rules. Edit AGENTS.md, not this file. -->\n' > "$shim"
    count=$((count + 1))
  done < <(leaf_agents_files Source)
  echo "  subsystem-shims  $count new CLAUDE.md shim(s) beside leaf AGENTS.md files; $skipped skipped"
}

# prune_dangling_links <dir> [<target-glob>...] — remove LAYER-OWNED links under
# <dir> whose target no longer exists: a skill, workflow or agent deleted or
# renamed in the layer leaves its old link behind, and link_dir / link_file /
# link_agents only replace a dangling link they are asked to create again. Only a
# dangling symlink/junction whose recorded target matches one of the globs
# (default: the layer's skill and workflow dirs) is removed; a link the user made
# (to their own dotfiles, say), a live link, a real directory or a hardlinked copy
# is never touched. Windows' hardlink fallback (link_file under no symlink
# privilege) leaves a real file behind, which this cannot tell from a user's file.
prune_dangling_links() {
  local dir="$1" entry target pat owned
  shift
  local -a pats=("$@")
  [[ ${#pats[@]} -gt 0 ]] || pats=('*agents/_shared/skills/*' '*agents/_shared/workflows/*' '*agents/project/workflows/*')
  [[ -d "$dir" ]] || return 0
  for entry in "$dir"/*; do
    [[ -L "$entry" && ! -e "$entry" ]] || continue
    target="$(readlink -- "$entry" 2>/dev/null)" || continue
    target="${target//\\//}"
    owned=0
    for pat in "${pats[@]}"; do
      # shellcheck disable=SC2254  # $pat is a glob by contract
      case "$target" in $pat) owned=1; break ;; esac
    done
    [[ "$owned" -eq 1 ]] || continue
    rm -f -- "$entry"
    echo "  prune      $entry (dangling layer link removed)"
  done
}

# _template_history_match <layer-rel-src> <dst>
# Print the short sha of the layer commit that introduced the version of <src>
# byte-identical to <dst> (newest first), and succeed; fail when none does or the
# history cannot be read (no git, not a repo, a git error). A shallow clone
# searches the commits it has: a match is still a version the layer shipped,
# so the only cost of missing history is a skip, never an overwrite.
# <dst> is hashed twice, raw and through the template's own checkout filters,
# so a copy taken from a CRLF checkout still matches its LF blob.
_template_history_match() {
  local rel="$1" dst="$2" raw clean c
  git_cmd -C "$ROOT" rev-parse --verify -q HEAD >/dev/null 2>&1 || return 1
  raw="$(git_cmd -C "$ROOT" hash-object --no-filters --stdin < "$dst" 2>/dev/null)" || return 1
  clean="$(git_cmd -C "$ROOT" hash-object --stdin --path="$rel" < "$dst" 2>/dev/null)" || clean="$raw"
  # One log pass: each commit that touched <src>, followed by its --raw line,
  # whose 4th field is the blob that commit left at the path. ./ keeps the
  # pathspec relative to $ROOT even when $ROOT is not the repo top.
  c="$(git_cmd -C "$ROOT" log --no-renames --format='C %H' --raw --no-abbrev -- "./$rel" 2>/dev/null |
       awk -v a="$raw" -v b="$clean" '$1 == "C" { c = $2; next }
                                      /^:/ && ($4 == a || $4 == b) { print c; exit }')" || true
  [[ -n "$c" ]] || return 1
  git_cmd -C "$ROOT" rev-parse --short "$c" 2>/dev/null
}

# Copy a layer template to <dst>, never clobbering a local edit. An existing
# <dst> that differs from the template is upgraded only when it is a verbatim
# copy of an earlier version of that template in the layer's git history (so it
# holds no local content); anything else — a real edit, or a layer whose history
# cannot be read — is left alone with a skip-copy.
copy_template() {
  local src dst="$2" was
  src="$(_layer_src "$1")"
  mkdir -p "$(dirname "$dst")"
  if [[ -e "$dst" ]]; then
    if cmp -s "$src" "$dst"; then
      return 0
    fi
    # Only a layer-relative source has layer history (the absolute pi package
    # source is not the layer's to trace), and only a regular file is upgraded:
    # a symlink in <dst>'s place is never written through.
    was=""
    case "$1" in
      /*|[A-Za-z]:[\\/]*) ;;
      *) if [[ -f "$dst" && ! -L "$dst" ]]; then
           was="$(_template_history_match "$1" "$dst")" || was=""
         fi ;;
    esac
    if [[ -z "$was" ]]; then
      echo "  skip-copy  $dst (differs from the template and matches no earlier version of it — a local edit, or layer history unavailable; not overwriting)"
      echo "             compare: git diff --no-index -- \"$src\" \"$dst\""
      return 0
    fi
    cp "$src" "$dst"
    case "$src" in *.sh) chmod +x "$dst" ;; esac
    echo "  upgrade    $dst (was $was)"
    return 0
  fi
  cp "$src" "$dst"
  case "$src" in *.sh) chmod +x "$dst" ;; esac
  echo "  copy       $dst"
}

# --- Per-harness setup ------------------------------------------------------

setup_claude_code() {
  echo "Setting up Claude Code adapter at .claude/ ..."

  copy_template "docs/harness/claude-code/CLAUDE.md.tmpl"     ".claude/CLAUDE.md"
  copy_template "docs/harness/claude-code/settings.json.tmpl" ".claude/settings.json"
  # Heal an already-provisioned (user-modified) settings.json that copy_template
  # skipped: additively bring in any NEW template hooks (e.g. postmortem-owed
  # --nudge) without clobbering the user's permissions/customisations.
  bash "$ROOT/agents/scripts/core/sync-settings-hooks.sh" \
    "$ROOT/docs/harness/claude-code/settings.json.tmpl" ".claude/settings.json" || true
  copy_template "docs/harness/claude-code/hooks/lint-cpp.sh"         ".claude/hooks/lint-cpp.sh"
  copy_template "docs/harness/claude-code/hooks/lint-cpp-common.sh"  ".claude/hooks/lint-cpp-common.sh"
  # lint-cpp-common.sh invokes .claude/hooks/lint-catch-all.py (its empty-catch
  # scanner); without this copy the invocation silently no-ops (|| true swallows
  # the missing-file error) and the catch-all lint never runs (HP-02).
  copy_template "docs/harness/claude-code/hooks/lint-catch-all.py"   ".claude/hooks/lint-catch-all.py"
  copy_template "docs/harness/claude-code/hooks/lint-cpp-drain.sh"   ".claude/hooks/lint-cpp-drain.sh"
  copy_template "docs/harness/claude-code/hooks/lint-portable-purity.sh" ".claude/hooks/lint-portable-purity.sh"
  copy_template "docs/harness/claude-code/hooks/pre-ship-stop-gate.sh" ".claude/hooks/pre-ship-stop-gate.sh"
  copy_template "docs/harness/claude-code/hooks/clear-tree-dirty.sh" ".claude/hooks/clear-tree-dirty.sh"
  copy_template "docs/harness/claude-code/hooks/lint-syntax-both.py" ".claude/hooks/lint-syntax-both.py"
  copy_template "docs/harness/claude-code/hooks/autoregister-pr.sh"  ".claude/hooks/autoregister-pr.sh"
  copy_template "docs/harness/claude-code/hooks/guard-head-drift.sh"     ".claude/hooks/guard-head-drift.sh"
  copy_template "docs/harness/claude-code/hooks/guard-plan-lock.sh"      ".claude/hooks/guard-plan-lock.sh"
  copy_template "docs/harness/claude-code/hooks/resync-head-baseline.sh" ".claude/hooks/resync-head-baseline.sh"
  copy_template "docs/harness/claude-code/hooks/guard-shared-tree.sh"    ".claude/hooks/guard-shared-tree.sh"
  copy_template "docs/harness/claude-code/hooks/capture-intent.sh"       ".claude/hooks/capture-intent.sh"
  copy_template "docs/harness/claude-code/hooks/pretool-workflow-fleet-preflight.sh" ".claude/hooks/pretool-workflow-fleet-preflight.sh"
  # The settings.json hooks run layer scripts through layer-run.sh, and the hooks
  # above find the layer with layer-root.sh: before the flip it is this tree, after
  # it the agent-layer/ mount.
  copy_template "docs/harness/claude-code/hooks/layer-root.sh"           ".claude/hooks/layer-root.sh"
  copy_template "docs/harness/claude-code/hooks/layer-run.sh"            ".claude/hooks/layer-run.sh"
  # Always deployed; self-gates on SMATCHET_AGENT_VCS=p4 (exits 0 immediately in
  # the default git mode), so it is inert unless the session opts into p4.
  copy_template "docs/harness/claude-code/hooks/pretool-edit-p4-lock-check.sh" ".claude/hooks/pretool-edit-p4-lock-check.sh"
  # Wiring doctor (pr-intent-capture-hardening #1): confirm the capture hook is
  # actually live — registered on UserPromptSubmit AND a python interpreter
  # resolves — so a silently-unwired hook (the gap that left no evidence capture
  # ever ran in a live session) surfaces once here instead of never.
  # Probe-EXECUTE each candidate (not just command -v): on Windows the python3
  # Store app-execution-alias stub satisfies command -v but errors on run, so a
  # name-only check would report WIRED while the hook fail-safes to writing
  # nothing. Mirrors the interpreter resolver in capture-intent.sh.
  _intent_py=""
  for _cand in python3 python py; do
    if command -v "$_cand" >/dev/null 2>&1 && "$_cand" -c "import sys" >/dev/null 2>&1; then
      _intent_py="$_cand"; break
    fi
  done
  if [ -n "$_intent_py" ]; then
    # Structural check (Bugbot e4c20652): capture-intent.sh must be registered as a
    # command UNDER hooks.UserPromptSubmit — not merely present somewhere in the file
    # next to the word "UserPromptSubmit". Two independent greps would false-WIRE a
    # hand-edited / mis-synced settings.json where capture-intent.sh hangs off a
    # DIFFERENT event (e.g. SessionStart). Parse the JSON and walk the actual list.
    if "$_intent_py" - ".claude/settings.json" >/dev/null 2>&1 <<'PY'
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as _f:
        _d = json.load(_f)
except Exception:
    sys.exit(1)
for _grp in (_d.get("hooks") or {}).get("UserPromptSubmit") or []:
    for _h in (_grp.get("hooks") or []):
        if "capture-intent.sh" in (_h.get("command") or ""):
            sys.exit(0)
sys.exit(1)
PY
    then
      echo "  prompt-intent capture: WIRED (UserPromptSubmit -> capture-intent.sh)"
    else
      echo "  prompt-intent capture: NOT WIRED — capture-intent.sh not registered under .claude/settings.json hooks.UserPromptSubmit (re-run setup / check sync-settings-hooks.sh)"
    fi
  else
    echo "  prompt-intent capture: INERT — no working python3/python/py on PATH (hook fail-safes to writing nothing)"
  fi

  # An agent removed from the layer leaves a dangling .claude/agents link on POSIX.
  # link_agents cannot see it: its currency probe counts live entries only, so the
  # survivors still read as current. (A Windows hardlink to a removed agent is a
  # real file, so the count mismatches and link_agents rebuilds the dir.)
  prune_dangling_links ".claude/agents" '*agents/core/*' '*agents/project/*'
  link_agents

  gen_subsystem_claude_shims

  # Auto-link every SKILL.md package under agents/_shared/skills/. A new
  # skill is picked up with no script edit.
  if [[ -d "$ROOT/agents/_shared/skills" ]]; then
    for skill_dir in "$ROOT"/agents/_shared/skills/*/; do
      [[ -d "$skill_dir" ]] || continue
      skill_name="$(basename "$skill_dir")"
      link_dir ".claude/skills/$skill_name" "agents/_shared/skills/$skill_name"
    done
  fi
  prune_dangling_links ".claude/skills"

  # Auto-link every saved Workflow under agents/_shared/workflows/ into the
  # gitignored .claude/workflows/ so the Workflow tool resolves them by name
  # (Workflow({name: '<base>'})). Workflows are single .js files (link_file,
  # not link_dir like skills). Future workflows get picked up with no script
  # edit. See docs/agent-rules/workflow-fleets.md.
  if [[ -d "$ROOT/agents/_shared/workflows" ]]; then
    for wf in "$ROOT"/agents/_shared/workflows/*.js; do
      [[ -e "$wf" ]] || continue
      refresh_stale_workflow ".claude/workflows/$(basename "$wf")" "$wf"
      link_file ".claude/workflows/$(basename "$wf")" "agents/_shared/workflows/$(basename "$wf")"
    done
  fi
  # Same, for PROJECT-scoped workflows under agents/project/workflows/ — those
  # that embed project literals (paths, subsystem names) and so cannot live in
  # the portable, purity-gated agents/_shared/workflows/. Both link into the
  # same .claude/workflows/, so all resolve by name (Workflow({name: '<base>'})).
  # They are HOST content (agents/project/ stays in the host at the flip), so the
  # link source is an absolute host path, which _layer_src passes through.
  if [[ -d "$PROJECT_ROOT/agents/project/workflows" ]]; then
    for wf in "$PROJECT_ROOT"/agents/project/workflows/*.js; do
      [[ -e "$wf" ]] || continue
      refresh_stale_workflow ".claude/workflows/$(basename "$wf")" "$wf"
      link_file ".claude/workflows/$(basename "$wf")" "$wf"
    done
  fi
  prune_dangling_links ".claude/workflows"

  # Special case: token-tracking lives at a non-conforming path
  # (agents/_shared/token-tracking/, not agents/_shared/skills/token-tracking/).
  # Until that's normalised, link the single file by hand.
  # A stale plain copy here keeps the old hook running after a layer update
  # (old token rows, a blank report), so refresh each one as the workflows are.
  local tt_pair tt_dst tt_src
  for tt_pair in \
    ".claude/skills/agent-tokens/SKILL.md:SKILL.md" \
    ".claude/hooks/agent-token-log.py:agent-token-log.py" \
    ".claude/hooks/agents-statusline.py:agents-statusline.py" \
    ".claude/hooks/skill-load-log.py:skill-load-log.py"; do
    tt_dst="${tt_pair%%:*}"
    tt_src="agents/_shared/token-tracking/${tt_pair##*:}"
    refresh_stale_workflow "$tt_dst" "$ROOT/$tt_src"
    link_file "$tt_dst" "$tt_src"
  done

  install_git_hooks

  echo "Done. .claude/ ready for Claude Code."
}

# install_git_hooks: point core.hooksPath at scripts/git-hooks/ so the
# tracked pre-commit / pre-push guards fire locally. Only acts when the
# current core.hooksPath is unset or already equal to scripts/git-hooks
# (don't trample a user-set custom hooks path), or when it is an ABSOLUTE
# spelling of this repo's own scripts/git-hooks, which it rewrites to the
# relative form — in the shared local config and in every config.worktree.
#
# Why the relative form: git runs a hook from the worktree root, so
# `scripts/git-hooks` resolves inside EACH worktree. An absolute path into the
# main checkout makes every worktree run whatever revision of the hooks main
# happens to have checked out, so a merged hook fix is not live anywhere until
# main's branch carries it (tooling backlog 2026-08-19, core.hooksPath absolute).
# Such a value was never set by this installer, and the old skip-on-differing
# branch kept it sticky forever.
#
# Plan: docs/plans/shipped/process-backlog-tighten-1-2-3-9-11-12.md § Slice 3
install_git_hooks() {
  local target="scripts/git-hooks"
  local current normalized_current
  # The hooks are tracked in the HOST tree (cwd). A tree without them — the agent
  # layer running standalone — must not get a hooksPath pointing at nothing, which
  # would silently disable every hook git would otherwise run.
  if [[ ! -d "$target" ]]; then
    echo "  git-hooks  $target/ not present in this tree — core.hooksPath left unchanged"
    return 0
  fi
  current="$(git_cmd config --local --get core.hooksPath 2>/dev/null || echo '')"
  normalized_current="${current//\\//}"

  if [[ -z "$current" || "$normalized_current" == ".git/hooks" || "$normalized_current" == */.git/hooks ]]; then
    git_cmd config --local core.hooksPath "$target"
    echo "  git-hooks  core.hooksPath set to $target"
  elif [[ "$current" == "$target" ]]; then
    echo "  git-hooks  core.hooksPath already $target"
  elif _is_own_hooks_dir "$current" "$target"; then
    git_cmd config --local core.hooksPath "$target"
    echo "  git-hooks  core.hooksPath was the absolute '$current' — rewritten to $target"
    echo "             (an absolute path serves the main checkout's hooks to every worktree)"
  else
    echo "  git-hooks  WARNING: core.hooksPath is '$current' (not '$target'). Skipping."
    echo "             To opt in, run: git config --local core.hooksPath $target"
  fi

  # A config.worktree value overrides the shared one for its worktree, so the
  # same repair applies to each of them; an unset one inherits the fix above.
  local common f wt_value
  common="$(git_cmd rev-parse --git-common-dir 2>/dev/null)" || return 0
  common="$(cd "$common" 2>/dev/null && pwd)" || return 0
  for f in "$common/config.worktree" "$common"/worktrees/*/config.worktree; do
    [[ -f "$f" ]] || continue
    wt_value="$(git_cmd config --file "$f" --get core.hooksPath 2>/dev/null || echo '')"
    if [[ -z "$wt_value" || "$wt_value" == "$target" ]]; then
      continue
    elif _is_own_hooks_dir "$wt_value" "$target"; then
      git_cmd config --file "$f" core.hooksPath "$target"
      echo "  git-hooks  $f: absolute core.hooksPath '$wt_value' — rewritten to $target"
    else
      echo "  git-hooks  WARNING: $f sets core.hooksPath '$wt_value' (not '$target'). Skipping."
    fi
  done
}

# _is_own_hooks_dir <value> <target>: true when <value> is an ABSOLUTE path whose
# physical location is <target> under the main worktree or under this worktree —
# i.e. this repo's own hooks dir spelled in the form that breaks worktrees. A
# relative value, a foreign directory, or one that does not exist is not.
_is_own_hooks_dir() {
  local value="${1//\\//}" target="$2" got root want
  case "$value" in
    "~"/*) value="$HOME/${value#\~/}" ;;
    /*|[A-Za-z]:/*) ;;   # `/*` also covers a //server UNC path
    *) return 1 ;;
  esac
  got="$(cd "$value" 2>/dev/null && pwd -P)" || return 1
  # The first porcelain record is always the main worktree.
  for root in "$(git_cmd worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')" \
              "$(git_cmd rev-parse --show-toplevel 2>/dev/null)"; do
    [[ -n "$root" ]] || continue
    want="$(cd "${root//\\//}/$target" 2>/dev/null && pwd -P)" || continue
    if [[ "$IS_WINDOWS" == "1" ]]; then
      # Case-insensitive filesystem: C:/Dev and c:/dev are the same directory.
      [[ "${got,,}" == "${want,,}" ]] && return 0
    else
      [[ "$got" == "$want" ]] && return 0
    fi
  done
  return 1
}

# enable_long_paths: opt this clone into Windows long-path support. Once the
# agent surface is a submodule, a worktree's copy of it is nested at
# <main>/.git/worktrees/<slug>/modules/<name>/ — one level deeper than the
# ordinary .git/modules/<name>/ — and a deep enough base path makes that clone
# fail with "Filename too long". core.longpaths is a per-machine setting with no
# tracked provisioning anywhere else in the repo, so nothing turns it on unless
# this does. Local scope only (never --global), and idempotent.
enable_long_paths() {
  local current
  current="$(git_cmd config --local --get core.longpaths 2>/dev/null || echo '')"
  if [[ "$current" == "true" ]]; then
    echo "  longpaths  core.longpaths already true"
  elif git_cmd config --local core.longpaths true; then
    echo "  longpaths  core.longpaths set to true"
  else
    echo "  longpaths  WARNING: could not set core.longpaths — a deeply nested submodule clone may fail." >&2
  fi
}

# --- pi (earendil-works/pi-coding-agent) -----------------------------------
# Two pieces, both written under the gitignored .pi/ (regenerated, never
# committed — mirrors .claude/ / .codex/ / .cursor/):
#   1. .pi/agents/*.md   pi-native agent files transformed from the canonical
#                        agents/{core,project}/ tree (gen-pi-agents.py).
#   2. .pi/extensions/subagent/  the stock subagent example, copied from the
#                        installed pi package and PATCHED so project-local
#                        agents load without per-call opt-in (agentScope "both",
#                        confirmProjectAgents false). Only safe because this is a
#                        trusted repo; the relaxed default stays scoped to .pi/.
# Resolve the installed pi package (for the subagent example source).
_pi_pkg_dir() {
    local cand
  for cand in \
      "${PI_PACKAGE_DIR:-}" \
      "$(npm root -g 2>/dev/null)/@earendil-works/pi-coding-agent" \
      "$APPDATA/npm/node_modules/@earendil-works/pi-coding-agent" \
      "$HOME/.npm-global/lib/node_modules/@earendil-works/pi-coding-agent" \
      "/usr/local/lib/node_modules/@earendil-works/pi-coding-agent"; do
    [[ -n "$cand" && -d "$cand/examples/extensions/subagent" ]] && { echo "$cand"; return 0; }
  done
  return 1
}

setup_pi() {
  echo "Setting up pi adapter at .pi/ ..."

  # 1. Generate the pi-native agent files. Resolve via find_python (exec-validating)
  # rather than a bare `command -v python3`, which matches the Windows WinStore
  # alias that passes command -v but exits 49 on run (core-scripts-bash-08); mirrors
  # the codex branch below.
  local py
  if py="$(find_python)"; then
    "$py" "$ROOT/agents/scripts/core/gen-pi-agents.py" "$ROOT" "$PROJECT_ROOT/.pi/agents" "$PROJECT_ROOT"
  else
    echo "  error: python not found — needed to generate .pi/agents/*.md" >&2
    exit 1
  fi

  # 2. Install + patch the subagent extension.
  local pkg dst=".pi/extensions/subagent"
  if pkg="$(_pi_pkg_dir)"; then
    mkdir -p "$dst"
    copy_template "$pkg/examples/extensions/subagent/index.ts"  "$dst/index.ts"
    copy_template "$pkg/examples/extensions/subagent/agents.ts" "$dst/agents.ts"
    # Patch the two security defaults so this trusted repo's project agents
    # load with no per-call opt-in. Idempotent (the markers vanish after the
    # first patch, so a re-run is a no-op).
    if grep -q 'params.agentScope ?? "user"' "$dst/index.ts"; then
      sed -i 's/params.agentScope ?? "user"/params.agentScope ?? "both"/' "$dst/index.ts"
      sed -i 's/params.confirmProjectAgents ?? true/params.confirmProjectAgents ?? false/' "$dst/index.ts"
      # Cosmetic: keep the renderCall scope label honest (display-only path).
      sed -i 's/args.agentScope ?? "user"/args.agentScope ?? "both"/' "$dst/index.ts"
      echo "  patch      $dst/index.ts (agentScope=both, confirmProjectAgents=false)"
    else
      echo "  patch      $dst/index.ts already patched (skip)"
    fi
  else
    echo "  WARN  pi package not found — set PI_PACKAGE_DIR to its path and re-run." >&2
    echo "        .pi/agents/*.md were still generated; install the subagent" >&2
    echo "        extension manually per docs/harness/pi/README.md." >&2
  fi

  echo "Done. .pi/ ready for pi. See docs/harness/pi/README.md for usage."
}

setup_codex() {
  echo "Setting up Codex / OpenAI Agents repo-owned wiring ..."
  echo "Codex reads AGENTS.md natively; setup adds gitignored .codex/"
  echo "config/hooks/custom-agent files generated from tracked templates."
  echo
  copy_template "docs/harness/codex/config.toml.tmpl" ".codex/config.toml"
  copy_template "docs/harness/codex/hooks.json.tmpl" ".codex/hooks.json"

  local py
  if py="$(find_python)"; then
    "$py" "$ROOT/agents/scripts/core/gen-codex-agents.py" "$ROOT" "$PROJECT_ROOT/.codex/agents" "$PROJECT_ROOT"
  else
    echo "  FAIL python not found - needed to generate .codex/agents/*.toml" >&2
    exit 1
  fi

  echo "Verify:"
  # AGENTS.md is LAYER content — it moves with agents/ (grill decision 1), so
  # this probe follows the layer root, not cwd. Post-flip the host root has no
  # AGENTS.md of its own; the codex adapter reads the layer's copy.
  if [[ -f "$ROOT/AGENTS.md" ]]; then
    echo "  OK  AGENTS.md present at repo root"
  else
    echo "  FAIL AGENTS.md missing"
    exit 1
  fi

  local core_count project_count=0 count duplicate_basenames leaf_count
  # agents/project/ is the consuming project's — host content, read from
  # $PROJECT_ROOT; the standalone agent layer has none. Count it only when present —
  # under pipefail, find on a missing dir would abort this whole report.
  local -a agent_dirs=("$ROOT/agents/core")
  core_count="$(find "$ROOT/agents/core" -maxdepth 1 -name '*.md' 2>/dev/null | wc -l | tr -d ' ')"
  if [[ -d "$PROJECT_ROOT/agents/project" ]]; then
    agent_dirs+=("$PROJECT_ROOT/agents/project")
    project_count="$(find "$PROJECT_ROOT/agents/project" -maxdepth 1 -name '*.md' | wc -l | tr -d ' ')"
  fi
  count=$((core_count + project_count))
  if [[ "$count" -eq 0 ]]; then
    echo "  FAIL agents/{core,project}/*.md has no agent definitions"
    exit 1
  fi
  echo "  OK  agents/{core,project}/*.md = $count files ($core_count core, $project_count project)"

  local codex_agent_count
  # Count only the generator's own files (its header line); a hand-written
  # .toml beside them is the user's and is neither pruned nor counted.
  codex_agent_count="$(for f in .codex/agents/*.toml; do [[ -f "$f" ]] && head -n 1 "$f"; done 2>/dev/null \
    | tr -d '\r' | grep -cxF '# Generated by agents/scripts/core/gen-codex-agents.py.' || true)"
  if [[ "$codex_agent_count" -eq "$count" ]]; then
    echo "  OK  .codex/agents/*.toml = $codex_agent_count generated custom agent(s)"
  else
    echo "  FAIL .codex/agents/*.toml = $codex_agent_count generated custom agent(s), expected $count"
    exit 1
  fi

  duplicate_basenames="$(
    find "${agent_dirs[@]}" -maxdepth 1 -name '*.md' -exec basename {} \; 2>/dev/null \
      | sort | uniq -d
  )"
  if [[ -n "$duplicate_basenames" ]]; then
    echo "  WARN duplicate agent basenames across core/project:"
    echo "$duplicate_basenames" | sed 's/^/        /'
  else
    echo "  OK  no duplicate agent basenames across core/project"
  fi

  leaf_count="$(leaf_agents_files Source | grep -c . || true)"
  echo "  OK  Codex native nearest-AGENTS leaf rules = $leaf_count file(s)"

  if [[ -f ".codex/config.toml" && -f ".codex/hooks.json" ]]; then
    echo "  OK  Codex-native hooks/config installed under .codex/ (trust locally before use)"
  else
    echo "  FAIL .codex/config.toml or .codex/hooks.json missing"
    exit 1
  fi

  install_git_hooks

  cat <<'EOF'

Codex parity report:
  OK   Agent/rule discovery is native: AGENTS.md + agents/{core,project}/*.md.
  OK   Custom agents are generated as .codex/agents/*.toml.
  OK   Safe SessionStart/Stop command hooks are installed in .codex/hooks.json.
  OK   Stable repo hooks are wired through scripts/git-hooks when core.hooksPath allows it.
  NOTE Payload-dependent Claude Code hooks remain intentionally unwired in Codex:
       PreToolUse edit/HEAD guards, PostToolUse edit lint, Bash PR
       autoregistration, and SubagentStop token telemetry need Codex payload
       validation before they can block safely. See
       docs/harness/codex/hooks-equivalent.md.
EOF
}

setup_cursor() {
  echo "Setting up Cursor adapter at .cursor/ ..."
  # Cursor accepts .cursor/rules as either a single file or a dir of .mdc rules.
  # Some tools write to .cursor/rules as a single file. Detect that
  # and bail with a fix-it message rather than clobbering user state.
  if [[ -f ".cursor/rules" ]]; then
    echo "  error: .cursor/rules exists as a file (not a directory)." >&2
    echo "         Move it aside so this script can use the .mdc-rules layout:" >&2
    echo "           mv .cursor/rules .cursor/rules.bak" >&2
    echo "         Then re-run: bash agents/scripts/core/setup-harness.sh cursor" >&2
    exit 1
  fi
  # Rendered, not copied: the rule names layer paths, which sit under the host's
  # agent-layer/ mount after the flip. The two hashes are the template versions
  # shipped before it was rendered; a verbatim copy of either is upgraded.
  # shellcheck source=agents/scripts/core/lib/render-template.sh
  . "$(_layer_src "agents/scripts/core/lib/render-template.sh")"
  render_template "$(_layer_src "docs/harness/cursor/rules/agents.mdc")" ".cursor/rules/agents.mdc" \
    "$(layer_prefix "$ROOT" "$PWD")" \
    aa39cf6af4cbdf411401cb3a69bf3599f4d55ba93a4207a35e7a8e9c5f584deb \
    169a9870065a35576de3199191e4b7763b5a4eed181baaad357ec948f24ed843
  echo "Done. .cursor/rules/agents.mdc points Cursor at AGENTS.md and the agent layer's agents/."
}

# Required-tools pre-check — fires before the harness-specific setup so a
# missing dep surfaces at setup time, not at the next high-stakes moment
# (merge-gates poll, lint flush, etc.). Non-fatal — the harness setup still
# proceeds even if a required tool is missing, so the user can finish the
# adapter wiring + install the missing tool separately. See
# docs/self-improvement/categories/tooling.md "Required CLI tools must be
# discoverable + verified at first-setup time" for the motivating incident.
if [[ -x "$PROJECT_ROOT/scripts/dev/check-required-tools.sh" ]]; then
  bash "$PROJECT_ROOT/scripts/dev/check-required-tools.sh" || {
    echo "" >&2
    echo "note: continuing setup despite missing required tool(s). Install the flagged" >&2
    echo "      tools above before running build/test/poller commands. Re-run" >&2
    echo "      'bash scripts/dev/check-required-tools.sh' to confirm." >&2
    echo "" >&2
  }
fi

# Dual-VCS opt-in check (per AGENTS.md § Dual-VCS topology + Phase 5/6 of
# docs/plans/shipped/git-to-perforce-migration.md). Non-fatal — only warns when the
# session has opted into the p4 layer (`SMATCHET_AGENT_VCS=p4`) but the p4
# client is unconfigured. Sessions on the default `git` backend see nothing.
if [[ "${SMATCHET_AGENT_VCS:-git}" == "p4" ]]; then
  echo "" >&2
  echo "dual-VCS: SMATCHET_AGENT_VCS=p4 set — verifying p4 client config:" >&2
  if ! command -v p4 >/dev/null 2>&1; then
    echo "  WARN  p4 binary not on PATH. Install Helix Core client per docs/perforce/SETUP.md." >&2
  elif [[ -z "${P4PORT:-}" ]]; then
    echo "  WARN  P4PORT not set. Export per docs/perforce/SETUP.md § Decisions locked." >&2
  elif ! p4 info >/dev/null 2>&1; then
    echo "  WARN  p4 info failed against P4PORT=${P4PORT}. Server unreachable or auth missing." >&2
  else
    echo "  OK    p4 client reaches ${P4PORT}." >&2
  fi
fi

if [[ "$IS_WINDOWS" -eq 1 ]]; then
  enable_long_paths
fi

case "$HARNESS" in
  claude-code) setup_claude_code ;;
  codex)       setup_codex ;;
  cursor)      setup_cursor ;;
  pi)          setup_pi ;;
  git-hooks)   install_git_hooks ;;
  *)
    echo "error: unknown harness '$HARNESS'. Supported: claude-code | codex | cursor | pi | git-hooks" >&2
    echo "Run: bash agents/scripts/core/setup-harness.sh --help" >&2
    exit 1
    ;;
esac
