#!/usr/bin/env bash
# agents/scripts/core/autonomy-mode.sh
# ----------------------------------------------------------------------------
# Autonomous mode ("dark factory") — resolver + grant logger.
# Rules: docs/agent-rules/autonomy-mode.md.
#
# Autonomous mode is a human-set, revocable switch. When ON, the per-action
# human approvals the project rules require (override labels, pre-push gate
# override, goldens, ship-loop pauses + sign-offs, SKIP_MERGE_GATES, layer
# merges + pointer bumps, plan-lock overrides, PR comments + issues, acting on a
# coordinator's assignment) are granted automatically — and every such grant is LOGGED to an
# append-only JSONL ledger BEFORE the action is taken, so the trail stays
# auditable. A fixed set of actions is never granted (EXCLUDED_KINDS below).
#
# Resolution (first match wins; anything else → off):
#   1. env <env_prefix>_AUTONOMY, then SMATCHET_AUTONOMY (per-session override)
#   2. project.config.json governance.autonomy     (committed operator default)
#   3. off                                         (fallback; also on any
#                                                   unreadable config or an
#                                                   unknown value)
# Accepted "on" spellings: env on / 1 / true / yes; config only the exact
# string "on" (the schema enum is on|off — a stray `true` or `"yes"` in the
# config is off, not on). Everything else is off.
#
# Usage:
#   autonomy-mode.sh status
#       prints "on" or "off"; exit 0.
#   autonomy-mode.sh grant <kind> <target> <reason>
#       appends one row to the grants ledger.
#       exit 0 logged · 2 usage / unknown kind · 3 mode off · 4 excluded kind
#   autonomy-mode.sh paths
#       prints "config=<path>" and "ledger=<path>" (what status / grant use)
#   autonomy-mode.sh --selftest
#   . autonomy-mode.sh        # source: defines autonomy_mode / autonomy_grant
#
# Env:
#   SMATCHET_AUTONOMY        on/off override (see above)
#   PC_CONFIG_FILE           exact project.config.json to read (tests)
#   AUTONOMY_GRANTS_LEDGER   ledger path (default
#                            $PROJECT_ROOT/docs/self-improvement/autonomy-grants.jsonl)
#   CLAUDE_SESSION_ID        recorded in the row when set
#
# Row schema 1 (one compact JSON object per line):
#   {"ts":"<iso8601Z>","kind":"<kind>","target":"<text>","reason":"<text>",
#    "session":"<id or empty>","branch":"<git branch or empty>",
#    "source":"env"|"config","schema":1}
# `source` says which rung turned the mode on: an `env` grant was enabled by a
# per-session SMATCHET_AUTONOMY, a `config` grant by the committed switch — so
# an audit can tell a session-scoped (possibly self-set) grant from the
# operator default.
# ----------------------------------------------------------------------------

AUTONOMY_GRANT_KINDS="override-label preship-skip golden pause merge-gates-skip layer-merge plan-lock-override pr-comment issue relayed-approval merge"
AUTONOMY_EXCLUDED_KINDS="branch-protection admin-merge-red discard-others-work force-push"

_autonomy_script_dir() { cd "$(dirname "${BASH_SOURCE[0]}")" && pwd; }

# _autonomy_py — first python that actually runs (the Windows Store python3
# stub passes `command -v` but exits 49).
_autonomy_py() {
    local c p
    for c in python3 python py; do
        p="$(command -v "$c" 2>/dev/null)" || continue
        if "$p" -c "" >/dev/null 2>&1; then printf '%s' "$p"; return 0; fi
    done
    return 1
}

# _autonomy_project_root — the tree holding project.config.json and the ledgers.
_autonomy_project_root() {
    local layer_root
    layer_root="$(cd "$(_autonomy_script_dir)/../../.." && pwd)"
    if [ -f "$layer_root/scripts/dev/project-config.sh" ]; then
        # shellcheck disable=SC1091
        ( PC_ROOTS_ONLY=1 . "$layer_root/scripts/dev/project-config.sh" >/dev/null 2>&1 && printf '%s' "${PROJECT_ROOT:-}" )
        return 0
    fi
    printf '%s' "${CLAUDE_PROJECT_DIR:-$layer_root}"
}

# _autonomy_config_file — the same rungs as scripts/dev/project-config.sh:
# PC_CONFIG_FILE (exact file), then SMATCHET_PROJECT_CONFIG (file or
# directory), then <project root>/project.config.json. A caller that selected
# a config must never have the mode read from a different one.
_autonomy_config_file() {
    if [ -n "${PC_CONFIG_FILE:-}" ]; then printf '%s' "$PC_CONFIG_FILE"; return 0; fi
    if [ -n "${SMATCHET_PROJECT_CONFIG:-}" ]; then
        if [ -d "$SMATCHET_PROJECT_CONFIG" ]; then
            printf '%s/project.config.json' "$SMATCHET_PROJECT_CONFIG"
        else
            printf '%s' "$SMATCHET_PROJECT_CONFIG"
        fi
        return 0
    fi
    local root
    root="$(_autonomy_project_root)"
    [ -n "$root" ] || root="${CLAUDE_PROJECT_DIR:-$(pwd)}"
    printf '%s/project.config.json' "$root"
}

_autonomy_ledger_file() {
    if [ -n "${AUTONOMY_GRANTS_LEDGER:-}" ]; then printf '%s' "$AUTONOMY_GRANTS_LEDGER"; return 0; fi
    local root
    root="$(_autonomy_project_root)"
    [ -n "$root" ] || root="${CLAUDE_PROJECT_DIR:-$(pwd)}"
    printf '%s/docs/self-improvement/autonomy-grants.jsonl' "$root"
}

_autonomy_normalise() {
    case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in
        on|1|true|yes) printf 'on' ;;
        *) printf 'off' ;;
    esac
}

# _autonomy_env_prefix — project.env_prefix from the config, else SMATCHET.
_autonomy_env_prefix() {
    local py cfg pfx=""
    cfg="$(_autonomy_config_file)"
    if py="$(_autonomy_py)" && [ -f "$cfg" ]; then
        pfx="$("$py" -c 'import json,re,sys
try:
    p = (json.load(open(sys.argv[1], encoding="utf-8")).get("project") or {}).get("env_prefix") or ""
    print(p if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", p) else "")
except Exception:
    print("")' "$cfg" 2>/dev/null | tr -d '\r\n')"
    fi
    printf '%s' "${pfx:-SMATCHET}"
}

# _autonomy_env_value — the per-session override, or empty when none is set:
# <env_prefix>_AUTONOMY first, then SMATCHET_AUTONOMY (the host's prefix,
# honoured under any prefix so a host-exported override is never ignored).
_autonomy_env_value() {
    local name
    name="$(_autonomy_env_prefix)_AUTONOMY"
    if [ -n "${!name:-}" ]; then printf '%s' "${!name}"; return 0; fi
    printf '%s' "${SMATCHET_AUTONOMY:-}"
}

# autonomy_mode — print "on" or "off".
autonomy_mode() {
    local envv
    envv="$(_autonomy_env_value)"
    if [ -n "$envv" ]; then
        _autonomy_normalise "$envv"
        return 0
    fi
    local py cfg val
    py="$(_autonomy_py)" || { printf 'off'; return 0; }
    cfg="$(_autonomy_config_file)"
    [ -f "$cfg" ] || { printf 'off'; return 0; }
    val="$("$py" -c 'import json,sys
try:
    g = json.load(open(sys.argv[1], encoding="utf-8")).get("governance") or {}
    print("on" if g.get("autonomy") == "on" else "off")
except Exception:
    print("off")' "$cfg" 2>/dev/null | tr -d '\r')"
    [ "$val" = "on" ] && printf 'on' || printf 'off'
}

# autonomy_source — which rung decided: "env" when an override is set
# (<env_prefix>_AUTONOMY or SMATCHET_AUTONOMY), else "config".
autonomy_source() {
    if [ -n "$(_autonomy_env_value)" ]; then printf 'env'; else printf 'config'; fi
}

_autonomy_in_list() {
    # $2 is a space-separated word list; split it on purpose.
    local needle="$1" item list
    read -r -a list <<< "$2"
    for item in "${list[@]}"; do [ "$item" = "$needle" ] && return 0; done
    return 1
}

# autonomy_grant <kind> <target> <reason> — log an auto-granted approval.
autonomy_grant() {
    if [ "$#" -ne 3 ] || [ -z "$1" ] || [ -z "$2" ] || [ -z "$3" ]; then
        echo "autonomy-mode: usage: grant <kind> <target> <reason> (all non-empty)" >&2
        return 2
    fi
    local kind="$1" target="$2" reason="$3"
    if _autonomy_in_list "$kind" "$AUTONOMY_EXCLUDED_KINDS"; then
        echo "autonomy-mode: REFUSED — '$kind' is never auto-granted, even in autonomous mode (docs/agent-rules/autonomy-mode.md § Never granted). Do not do it: park the item, report it, continue with the rest." >&2
        return 4
    fi
    if ! _autonomy_in_list "$kind" "$AUTONOMY_GRANT_KINDS"; then
        echo "autonomy-mode: unknown grant kind '$kind' (known: $AUTONOMY_GRANT_KINDS)" >&2
        return 2
    fi
    if [ "$(autonomy_mode)" != "on" ]; then
        echo "autonomy-mode: REFUSED — autonomous mode is off; '$kind' needs the user's OK." >&2
        return 3
    fi
    local py ledger branch
    py="$(_autonomy_py)" || { echo "autonomy-mode: no working python; cannot write the grant row" >&2; return 2; }
    ledger="$(_autonomy_ledger_file)"
    mkdir -p "$(dirname "$ledger")" 2>/dev/null || true
    branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null | tr -d '\r' || true)"
    "$py" -c 'import json,sys,datetime
row = {
    "ts": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "kind": sys.argv[2], "target": sys.argv[3], "reason": sys.argv[4],
    "session": sys.argv[5], "branch": sys.argv[6], "source": sys.argv[7], "schema": 1,
}
with open(sys.argv[1], "a", encoding="utf-8", newline="\n") as f:
    f.write(json.dumps(row, separators=(",", ":"), ensure_ascii=False) + "\n")' \
        "$ledger" "$kind" "$target" "$reason" "${CLAUDE_SESSION_ID:-}" "${branch:-}" "$(autonomy_source)" || {
        echo "autonomy-mode: failed to append to $ledger" >&2
        return 2
    }
    echo "autonomy-mode: granted $kind — $target (logged to $ledger)" >&2
    return 0
}

_autonomy_selftest() {
    local tmp fails=0 rc
    tmp="$(mktemp -d)"
    printf '{"governance":{"autonomy":"on"}}' > "$tmp/on.json"
    printf '{"governance":{"autonomy":"off"}}' > "$tmp/off.json"
    printf '{"governance":{"autonomy":"maybe"}}' > "$tmp/bad.json"
    printf '{"governance":{"autonomy":true}}' > "$tmp/bool.json"
    printf 'not json' > "$tmp/broken.json"

    [ "$(SMATCHET_AUTONOMY='' PC_CONFIG_FILE="$tmp/on.json" autonomy_mode)" = on ] || { echo "selftest FAIL: config on" >&2; fails=$((fails+1)); }
    [ "$(SMATCHET_AUTONOMY='' PC_CONFIG_FILE="$tmp/bad.json" autonomy_mode)" = off ] || { echo "selftest FAIL: unknown value must be off" >&2; fails=$((fails+1)); }
    [ "$(SMATCHET_AUTONOMY='' PC_CONFIG_FILE="$tmp/bool.json" autonomy_mode)" = off ] || { echo "selftest FAIL: config true (not \"on\") must be off" >&2; fails=$((fails+1)); }
    [ "$(SMATCHET_AUTONOMY='' PC_CONFIG_FILE="$tmp/broken.json" autonomy_mode)" = off ] || { echo "selftest FAIL: broken config must be off" >&2; fails=$((fails+1)); }
    [ "$(SMATCHET_AUTONOMY='' PC_CONFIG_FILE="$tmp/missing.json" autonomy_mode)" = off ] || { echo "selftest FAIL: missing config must be off" >&2; fails=$((fails+1)); }
    [ "$(SMATCHET_AUTONOMY=off PC_CONFIG_FILE="$tmp/on.json" autonomy_mode)" = off ] || { echo "selftest FAIL: env must beat config" >&2; fails=$((fails+1)); }
    [ "$(SMATCHET_AUTONOMY=1 PC_CONFIG_FILE="$tmp/off.json" autonomy_mode)" = on ] || { echo "selftest FAIL: env 1 must be on" >&2; fails=$((fails+1)); }
    printf '{"project":{"env_prefix":"ZZT"},"governance":{"autonomy":"on"}}' > "$tmp/pfx.json"
    [ "$(SMATCHET_AUTONOMY='' ZZT_AUTONOMY=off PC_CONFIG_FILE="$tmp/pfx.json" autonomy_mode)" = off ] || { echo "selftest FAIL: <env_prefix>_AUTONOMY=off must beat config" >&2; fails=$((fails+1)); }

    # selftest: asserts-failure — mode off (exit 3) and an excluded kind (exit 4)
    # must refuse and write nothing.
    SMATCHET_AUTONOMY=off PC_CONFIG_FILE="$tmp/off.json" AUTONOMY_GRANTS_LEDGER="$tmp/l.jsonl" autonomy_grant golden x y 2>/dev/null; rc=$?
    [ "$rc" = 3 ] && [ ! -s "$tmp/l.jsonl" ] || { echo "selftest FAIL: off must refuse (rc=$rc)" >&2; fails=$((fails+1)); }
    SMATCHET_AUTONOMY=on PC_CONFIG_FILE="$tmp/off.json" AUTONOMY_GRANTS_LEDGER="$tmp/l.jsonl" autonomy_grant force-push x y 2>/dev/null; rc=$?
    [ "$rc" = 4 ] || { echo "selftest FAIL: excluded must refuse (rc=$rc)" >&2; fails=$((fails+1)); }
    SMATCHET_AUTONOMY=on PC_CONFIG_FILE="$tmp/off.json" AUTONOMY_GRANTS_LEDGER="$tmp/l.jsonl" autonomy_grant golden "tests/golden/a.png" "ci-native bootstrap" 2>/dev/null; rc=$?
    [ "$rc" = 0 ] && [ "$(wc -l < "$tmp/l.jsonl" | tr -d ' ')" = 1 ] || { echo "selftest FAIL: on must log one row (rc=$rc)" >&2; fails=$((fails+1)); }

    rm -rf "$tmp"
    if [ "$fails" -eq 0 ]; then echo "autonomy-mode selftest: PASS"; return 0; fi
    echo "autonomy-mode selftest: $fails failure(s)" >&2
    return 1
}

# Run as a CLI only when executed, not when sourced.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    set -u
    case "${1:-}" in
        status) autonomy_mode; echo; exit 0 ;;
        paths) printf 'config=%s\nledger=%s\n' "$(_autonomy_config_file)" "$(_autonomy_ledger_file)"; exit 0 ;;
        grant) shift; autonomy_grant "$@"; exit $? ;;
        --selftest) _autonomy_selftest; exit $? ;;
        *) echo "usage: $(basename "$0") status | paths | grant <kind> <target> <reason> | --selftest" >&2; exit 2 ;;
    esac
fi
