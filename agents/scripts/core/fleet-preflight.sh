#!/usr/bin/env bash
# fleet-preflight.sh — mechanical pre-launch validation of a Workflow fleet
# against docs/agent-rules/workflow-fleets.md § Pre-launch checklist. Every check
# below maps 1:1 to a now-written rule whose violation killed a real fleet during
# the 2026-06-10/11 audit-fleet debacle (failure inventory in that doc).
#
# Usage:
#   fleet-preflight.sh <workflow-script> [fleet-dir] [--strict]
#   fleet-preflight.sh --selftest
#
#   <workflow-script>  the JS passed to the Workflow tool (the agent() fan-out).
#   [fleet-dir]        optional staged input/output dir (build/<slug>/); when
#                      given, every file under it is size-checked.
#   --strict           exit non-zero if any WARN fired (gate mode). Default:
#                      advisory (exit 0 regardless). Per workflow-fleets.md
#                      § Pre-launch checklist this is now a MANDATORY pre-launch
#                      MUST for any fan-out above the documented agent-count
#                      threshold — a hard violation (e.g. an unpinned fan-out
#                      agent() — failure 2) makes --strict exit 1 and blocks the
#                      launch.
#   --selftest         run inline fixtures; assert a violating script exits
#                      non-zero under --strict and a clean script exits 0.
#
# Checks (each cites the rule-doc section it enforces):
#   1. model-pin       (§ Model pinning)        every agent() call carries model:
#                                               (a review/judge/plan/synthesis call: opus + effort high)
#   2. input-size      (§ Input-size pre-flight) every staged file ≤ 1/3 window
#   3. out-of-workspace(§ In-workspace staging)  no ~/.claude / %TEMP% / abs paths
#   4. checkpoint-step (§ Checkpoint contract)   prompts write to a repo file
#   5. concurrency     (§ Concurrency)           reminder when siblings are live
#   6. fanout-width    (§ Two fan-out mechanisms) parallel/pipeline width ≤ slots
#   7. read-discipline (§ Per-agent scoping)      broad-scope prompt needs a windowed-read directive
#   8. path-hygiene    (§ Semantic-search exceptions) no bare-basename source file in a prompt
#
# Advisory by default (WARN lines, exit 0) so it can run on every launch without
# blocking; --strict promotes it to a gate once the WARN rate is calibrated.
#
# Test seams (production leaves all unset → identical behaviour):
#   PREFLIGHT_WINDOW_TOKENS    context-window token budget (default 200000); the
#                              1/3 byte cap = WINDOW_TOKENS/3*4 (~4 bytes/token).
#   PREFLIGHT_ACTIVE_SESSIONS  live-session registry dir (default .claude/.active-sessions).
#   PREFLIGHT_CONCURRENCY_CAP  the ≤N reminder threshold (default 5).
#   PREFLIGHT_SLOTS            in-process Workflow slot count for check 6
#                              (default min(16, nproc-2)).

set -euo pipefail
# Host content (.claude/.active-sessions, the caller's workflow paths) is read from PROJECT_ROOT: scripts/dev/project-config.sh resolves it to
# the superproject once this script lives in the agent-layer/ submodule, and to this
# checkout before the flip. A climb from this script's own path would land in the
# layer after the flip.
_ffp_self="$(cd "$(dirname "$0")" && pwd)"
if [ -f "$_ffp_self/../../../scripts/dev/project-config.sh" ]; then
    # shellcheck source=scripts/dev/project-config.sh
    PC_ROOTS_ONLY=1 . "$_ffp_self/../../../scripts/dev/project-config.sh" || true
else
    unset PROJECT_ROOT AGENT_LAYER_ROOT  # no config beside this script (a fixture copy): its own tree, never an inherited root
fi
cd "${PROJECT_ROOT:-$_ffp_self/../../..}"

usage() { echo "usage: fleet-preflight.sh <workflow-script> [fleet-dir] [--strict] | --selftest" >&2; }

# --- selftest ----------------------------------------------------------------
# Proves the gate's contract from inline fixtures: the canonical hard violation
# (a multi-agent fan-out with no model: pin — failure 2) must exit non-zero
# under --strict, and a clean fan-out must exit 0. Synths the fixtures in a
# temp dir and re-invokes this script by its own absolute path (cwd is the host
# root, which after the flip carries no agents/scripts/ of its own).
# selftest: asserts-failure — the violating fixture MUST exit non-zero under
# --strict; if it does not, the gate is inert and the selftest FAILs.
run_selftest() {
    local fail=0 tmp out rc
    tmp="$(mktemp -d)" || { echo "fleet-preflight selftest: mktemp failed" >&2; return 2; }
    trap 'rm -rf "$tmp"' RETURN
    self="$_ffp_self/fleet-preflight.sh"

    # Pin the check-6 slot count so the selftest isolates the model-pin behavior
    # it targets. Without this, check 6 falls back to min(16, nproc-2); on a host
    # with <=3 cores the clean fixture's 2-wide pipeline tops the slot count, adds
    # a fan-out-width WARN, and --strict exits non-zero — failing assert 3 on a
    # small CI runner even though model pinning is correct (Cursor Bugbot, #1354).
    export PREFLIGHT_SLOTS=16

    # Violating fixture: a 3-wide parallel() fan-out, every agent() unpinned.
    cat > "$tmp/violating.js" <<'EOF'
await parallel([
  agent({ prompt: 'read Source/Foo.cpp:10 offset 0 limit 50; write build/x/r.md' }),
  agent({ prompt: 'read Source/Bar.cpp:10 offset 0 limit 50; write build/x/r.md' }),
  agent({ prompt: 'read Source/Baz.cpp:10 offset 0 limit 50; write build/x/r.md' }),
]);
EOF
    # Clean fixture: same fan-out, every agent() carries a model: pin.
    cat > "$tmp/clean.js" <<'EOF'
await pipeline([
  agent({ model: 'sonnet', prompt: 'read Source/Foo.cpp:10 offset 0 limit 50; write build/x/r.md' }),
  agent({ model: 'sonnet', prompt: 'read Source/Bar.cpp:10 offset 0 limit 50; write build/x/r.md' }),
]);
EOF

    # Tier fixture: every call pinned, but the review judge runs on sonnet.
    cat > "$tmp/tier.js" <<'EOF'
await pipeline([
  agent({ model: 'sonnet', prompt: 'read Source/Foo.cpp:10 offset 0 limit 50; write build/x/r.md' }),
  agent({ model: 'sonnet', label: 'judge', prompt: 'read build/x/r.md offset 0 limit 50; write build/x/v.md' }),
]);
EOF
    # Clean review fixture: the review leg pinned opus at high effort.
    cat > "$tmp/review-ok.js" <<'EOF'
await pipeline([
  agent({ model: 'opus', effort: 'high', agentType: 'code-review', prompt: 'read Source/Foo.cpp:10 offset 0 limit 50; write build/x/r.md' }),
  agent({ model: 'sonnet', label: 'locate', prompt: 'read Source/Bar.cpp:10 offset 0 limit 50; write build/x/l.md' }),
]);
EOF

    # Assert 1: violating + --strict → non-zero (the gate's whole point).
    out="$(bash "$self" "$tmp/violating.js" --strict 2>&1)" && rc=0 || rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "FAIL: violating fan-out passed --strict (rc=0) — gate is inert"; fail=1
    fi
    # Assert 2: violating WITHOUT --strict → exit 0 (advisory default holds).
    out="$(bash "$self" "$tmp/violating.js" 2>&1)" && rc=0 || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "FAIL: violating fan-out without --strict exited ${rc}, expected 0 (advisory)"; fail=1
    fi
    # Assert 3: clean + --strict → exit 0 (no false positive blocks a good fleet).
    out="$(bash "$self" "$tmp/clean.js" --strict 2>&1)" && rc=0 || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "FAIL: clean fan-out failed --strict (rc=${rc}) — false positive"
        echo "$out"; fail=1
    fi

    # Assert 4: a review judge on a cheaper model fails --strict.
    out="$(bash "$self" "$tmp/tier.js" --strict 2>&1)" && rc=0 || rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "FAIL: review judge pinned to sonnet passed --strict — tier check inert"; fail=1
    fi
    # Assert 5: an opus/high review leg beside a cheap locator passes --strict.
    out="$(bash "$self" "$tmp/review-ok.js" --strict 2>&1)" && rc=0 || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "FAIL: opus/high review fan-out failed --strict (rc=${rc}) — false positive"
        echo "$out"; fail=1
    fi

    if [ "$fail" = "0" ]; then echo "fleet-preflight --selftest: PASS (5/5)"; return 0; fi
    echo "fleet-preflight --selftest: FAIL"; return 1
}

STRICT=0
posargs=()
for a in "$@"; do
    case "$a" in
        --selftest) run_selftest; exit $? ;;
        --strict)  STRICT=1 ;;
        -h|--help) usage; exit 0 ;;
        *)         posargs+=("$a") ;;
    esac
done

script="${posargs[0]:-}"
fleet_dir="${posargs[1]:-}"

if [ -z "$script" ]; then usage; exit 2; fi
if [ ! -f "$script" ]; then
    echo "fleet-preflight: workflow script not found: $script" >&2
    exit 2
fi

WINDOW_TOKENS="${PREFLIGHT_WINDOW_TOKENS:-200000}"
ACTIVE_SESSIONS="${PREFLIGHT_ACTIVE_SESSIONS:-.claude/.active-sessions}"
CONCURRENCY_CAP="${PREFLIGHT_CONCURRENCY_CAP:-5}"
# tokens→bytes at ~4 B/token, capped at ⅓ window. /3 first is deliberate: a
# slightly-lower (more conservative) byte ceiling, and never overflows.
# shellcheck disable=SC2017
CAP_BYTES=$(( WINDOW_TOKENS / 3 * 4 ))

warn_count=0
warn() { warn_count=$((warn_count + 1)); echo "WARN  $*"; }
note() { echo "note  $*"; }

echo "fleet-preflight: ${script}${fleet_dir:+  fleet-dir=${fleet_dir}}  (cap ${CAP_BYTES}B / ${WINDOW_TOKENS} tok)"

# --- check 1: model-pin (§ Model pinning) ------------------------------------
# Walk every agent( call by paren-depth and flag any whose argument list carries
# no `model:` key. The whole file is slurped into one buffer (line by line, awk-
# portable — no gawk RS slurp dependency) then scanned char-by-char. A match must
# not be preceded by an identifier char, so `subagent(` / `myAgent(` don't trip
# it. Quotes/comments are ignored naively — acceptable for an advisory linter.
# Emits `WARN<TAB>snippet` per unpinned call plus a final `CALLS<TAB>n`.
model_out="$(awk '
    { buf = buf $0 "\n" }
    END {
        n = length(buf); i = 1; calls = 0
        while (i <= n - 5) {
            if (substr(buf, i, 6) == "agent(" \
                && (i == 1 || substr(buf, i - 1, 1) !~ /[A-Za-z0-9_]/)) {
                calls++
                depth = 0; started = 0; callbuf = ""; j = i + 5
                while (j <= n) {
                    ch = substr(buf, j, 1)
                    if (ch == "(") { depth++; started = 1 }
                    else if (ch == ")") { depth-- }
                    callbuf = callbuf ch
                    if (started && depth == 0) break
                    j++
                }
                if (callbuf !~ /model:/) {
                    snip = substr(callbuf, 1, 70); gsub(/\n/, " ", snip)
                    print "WARN\t" snip
                }
                # Planning / review tier (delegation.md § Model tiering): a call
                # that runs a review/plan agent type, or whose label names a
                # review, judge, plan, design or synthesis stage, must pin
                # opus at high effort or above — never a cheaper fan-out tier.
                # Label keywords are whole words (bounded by start, quote, -, _,
                # :, # or space) and case-insensitive, so `Review` / `judge:2`
                # match while `preview-render` / `synthetic-data` do not.
                lc = tolower(callbuf)
                if (callbuf ~ /agentType:[ \t\n]*["\047](code-review|security-review|architect|Plan)["\047]/ \
                    || lc ~ /label:[ \t\n]*["\047`]([^"\047`]*[-_: #])?(review|judge|plan|architect|design|aggregate|synthesis|synthesize|synth)([-_: #][^"\047`]*)?["\047`$]/) {
                    if (callbuf !~ /model:[ \t\n]*["\047]opus/ \
                        || callbuf !~ /effort:[ \t\n]*["\047](high|xhigh|max)["\047]/) {
                        snip = substr(callbuf, 1, 70); gsub(/\n/, " ", snip)
                        print "TIER\t" snip
                    }
                }
            }
            i++
        }
        print "CALLS\t" calls
    }
' "$script")"

agent_calls=0
while IFS=$'\t' read -r tag rest; do
    case "$tag" in
        WARN)  warn "agent() call without model: pin — ${rest}" ;;
        TIER)  warn "review/plan agent() not pinned model: 'opus', effort: 'high' (§ Model pinning) — ${rest}" ;;
        CALLS) agent_calls="$rest" ;;
    esac
done <<< "$model_out"

# --- check 2: input-size (§ Input-size pre-flight) ---------------------------
# Every staged input must be ≤ 1/3 of the agent context window; an oversized Read
# is an unrecoverable mid-run overflow (failure 3). Only runs when a fleet-dir is
# given and exists.
if [ -n "$fleet_dir" ] && [ -d "$fleet_dir" ]; then
    while IFS= read -r f; do
        [ -z "$f" ] && continue
        sz=$(wc -c < "$f" 2>/dev/null || echo 0)
        if [ "$sz" -gt "$CAP_BYTES" ]; then
            warn "input over 1/3-window cap (${sz}B > ${CAP_BYTES}B): ${f}"
        fi
    done < <(find "$fleet_dir" -type f 2>/dev/null || true)
fi

# --- check 3: out-of-workspace paths (§ In-workspace staging) ----------------
# A background agent pointed at ~/.claude session dirs, %TEMP%, /tmp, or any
# absolute out-of-worktree path hits a permission deny-all and dies mid-run
# (failure 4). Flag each offending line in the script.
# Literal regex alternation, not shell text — the ~ and $-prefixes are pattern
# bytes matched against the workflow script, never expanded by this shell.
# shellcheck disable=SC2088,SC2016
oow_re='~/\.claude|\$HOME/\.claude|%TEMP%|\$TEMP|\$env:TEMP|/tmp/|[A-Za-z]:[\\/]Users[\\/][^\\/]+[\\/]\.claude'
while IFS=: read -r lineno text; do
    [ -z "$lineno" ] && continue
    trimmed="${text#"${text%%[![:space:]]*}"}"
    warn "out-of-workspace path (line ${lineno}): ${trimmed:0:70}"
done < <(grep -nE "$oow_re" "$script" 2>/dev/null || true)

# --- check 4: checkpoint-step (§ Checkpoint contract) ------------------------
# The runtime deletes its run dir on kill (failure 5, observed twice). If the
# script spawns agents but never mentions a build/ repo-file path, no agent is
# being told to checkpoint its deliverable to disk → a fleet death loses it all.
if [ "${agent_calls:-0}" -ge 1 ] && ! grep -qE 'build/' "$script"; then
    warn "no agent prompt references a repo-file checkpoint step (build/<slug>/...) — § Checkpoint contract"
fi

# --- check 5: concurrency reminder (§ Concurrency) ---------------------------
# Cannot read the runtime's effective concurrency from the script statically, so
# this is a non-failing reminder (note, not warn): when ≥1 sibling session is
# live, the fan-out must be capped at ≤ CONCURRENCY_CAP. Best-effort; silent when
# the registry dir is absent.
if [ -d "$ACTIVE_SESSIONS" ]; then
    live=$(find "$ACTIVE_SESSIONS" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')
    if [ "${live:-0}" -ge 1 ]; then
        note "${live} sibling session(s) live — cap this fan-out at ≤ ${CONCURRENCY_CAP} concurrent agents (§ Concurrency)"
    fi
fi

# --- check 6: fan-out width vs slot count (§ Two fan-out mechanisms) ----------
# The in-process Workflow tool runs min(16, cores-2) agent() calls at once; a
# parallel()/pipeline() whose fan-out WIDTH (items in one call) tops that queues
# the tail, which reads as a stall in /workflows though nothing failed. Fires
# only for scripts that call parallel()/pipeline(), and measures what those calls
# are given: an array literal, or a named array followed through .map() and the
# like to its literal. Other lists in the script (a schema's `required`, a list of
# allowed values) are not fan-out. A width the text does not settle (.slice() waves,
# .filter(), computed lists) is a note, not a guess. PREFLIGHT_SLOTS overrides the
# count for deterministic tests.
if grep -qE '(parallel|pipeline)[[:space:]]*\(' "$script"; then
    if [ -n "${PREFLIGHT_SLOTS:-}" ]; then
        slots="$PREFLIGHT_SLOTS"
    else
        cores=$(nproc 2>/dev/null || echo 4)
        slots=$(( cores - 2 )); [ "$slots" -lt 1 ] && slots=1
        [ "$slots" -gt 16 ] && slots=16
    fi
    # Prints "<widest settled fan-out> <number of calls whose width is not settled>".
    # Element count = commas at the array's own bracket depth + 1 (a trailing comma
    # does not add an element); `...NAME` counts as that array. Whole-line comments are
    # skipped; quotes and trailing comments are read naively, per this file's policy.
    widths="$(awk '
        function skip_ws(p) { while (p <= n && substr(buf, p, 1) ~ /[ \t\r\n]/) p++; return p }
        # Elements of the array literal whose "[" is at p, -1 when a spread is not settled. Sets lit_end.
        function count_literal(p,    d, c, w, saw, q, sub_w, bad) {
            d = 1; w = 0; saw = 0; bad = 0
            for (q = p + 1; q <= n; q++) {
                c = substr(buf, q, 1)
                if (c ~ /[ \t\r\n]/) continue
                if (d == 1 && !saw && substr(buf, q, 3) == "...") {
                    sub_w = width_of(q + 3)
                    if (sub_w < 0) bad = 1; else w += sub_w - 1
                    saw = 1; q += 2; continue
                }
                if (c ~ /[([{]/) { d++; saw = 1 }
                else if (c ~ /[]})]/) { d--; if (d == 0) break; saw = 1 }
                else if (c == "," && d == 1) { if (saw) w++; saw = 0 }
                else saw = 1
            }
            lit_end = q + 1
            return bad ? -1 : w + saw
        }
        # Position of the initialiser of NAME, or 0 when the script does not settle its value: no
        # declaration, a second assignment or declaration, an element or .push()-like change, or a parameter of that name.
        function find_init(name,    p, k, at, before, after, init, rem, q, len) {
            p = 1; init = 0; len = length(name)
            while ((k = index(substr(buf, p), name)) > 0) {
                at = p + k - 1; p = at + len
                if (at > 1 && substr(buf, at - 1, 1) ~ /[A-Za-z0-9_$]/ || substr(buf, p, 1) ~ /[A-Za-z0-9_$]/) continue
                if (at > 1 && substr(buf, at - 1, 1) == "." && substr(buf, at - 3, 3) != "...") continue # a property
                q = skip_ws(p); after = substr(buf, q, 200)
                if (after ~ /^=>/ || after ~ /^\.(push|unshift|splice|pop|shift|length[ \t\r\n]*=[^=])/) return 0
                if (after ~ /^\[[^]]*\][ \t\r\n]*=[^=>]/) return 0
                if (after !~ /^(=[^=>]|(of|in)[ \t\r\n])/) continue
                before = at > 1 ? substr(buf, at > 24 ? at - 24 : 1, at > 24 ? 24 : at - 1) : ""
                if (init || before !~ /(^|[^A-Za-z0-9_$])(const|let|var)[ \t\r\n]+$/ || after !~ /^=/) return 0
                init = q + 1
            }
            if (init && is_parameter(name)) return 0
            return init
        }
        # Whether a function in the script has a parameter called NAME.
        function is_parameter(name,    rem, list, before, k, c) {
            rem = buf
            while (match(rem, /\([^()]*\)[ \t\r\n]*(=>|\{)/)) {
                list = substr(rem, RSTART + 1, RLENGTH - 1)
                before = RSTART > 1 ? substr(rem, RSTART > 12 ? RSTART - 12 : 1, RSTART > 12 ? 12 : RSTART - 1) : ""
                rem = substr(rem, RSTART + RLENGTH)
                if (before ~ /(^|[^A-Za-z0-9_$])(if|for|while|switch|catch|await)[ \t\r\n]*$/) continue
                while ((k = index(list, name)) > 0) {
                    c = k > 1 ? substr(list, k - 1, 1) : ""
                    if (c !~ /[A-Za-z0-9_$.]/ && substr(list, k + length(name), 1) !~ /[A-Za-z0-9_$]/) return 1
                    list = substr(list, k + length(name))
                }
            }
            return 0
        }
        # Width of the array expression at p, or -1 when the text does not settle it.
        function width_of(p,    w, name, q, tail) {
            p = skip_ws(p)
            if (substr(buf, p, 1) == "[") { w = count_literal(p); q = lit_end }
            else if (match(substr(buf, p, 200), /^[A-Za-z_$][A-Za-z0-9_$]*/)) {
                name = substr(buf, p, RLENGTH); q = p + RLENGTH
                if (!(name in widths)) {
                    widths[name] = -1 # the answer while it is being read: a list defined through itself
                    w = find_init(name)
                    widths[name] = w ? width_of(w) : -1
                }
                w = widths[name]
            } else return -1
            if (w < 0) return -1
            # A one-to-one method keeps the width; any other call or index does not.
            tail = substr(buf, skip_ws(q), 40)
            if (tail ~ /^\.(map|sort|reverse|entries)[ \t\r\n]*\(/) return rest_of_chain(skip_ws(q), w)
            return (tail ~ /^[.[(+?]/) ? -1 : w
        }
        # After a one-to-one call at p: the width stands unless a later method can change it.
        function rest_of_chain(p, w,    d, c) {
            while (substr(buf, p, 1) != "(") p++
            d = 0
            for (; p <= n; p++) {
                c = substr(buf, p, 1)
                if (c ~ /[([{]/) d++
                else if (c ~ /[]})]/) { d--; if (d == 0) break }
            }
            p = skip_ws(p + 1)
            if (substr(buf, p, 40) ~ /^\.(map|sort|reverse|entries)[ \t\r\n]*\(/) return rest_of_chain(p, w)
            return (substr(buf, p, 1) ~ /[.[]/) ? -1 : w
        }
        {
            # Drop leading /* ... */ comments, then a line that is only a comment.
            while (match($0, /^[ \t]*\/\*[^*]*\*+([^\/*][^*]*\*+)*\//)) $0 = substr($0, RSTART + RLENGTH)
            if ($0 ~ /^[ \t]*(\/\/|\/?\*)/) next
        }
        { buf = buf $0 "\n" }
        END {
            n = length(buf); maxw = 0; unsettled = 0; p = 1
            while (match(rem = substr(buf, p), /(parallel|pipeline)[ \t\r\n]*\(/)) {
                at = p + RSTART - 1; p = at + RLENGTH
                if (at > 1 && substr(buf, at - 1, 1) ~ /[A-Za-z0-9_$]/) continue
                if (substr(buf, skip_ws(p), 1) == ")") continue # prose: "parallel()"
                w = width_of(p)
                if (w <= 0) unsettled++ # nobody fans out an empty list: it is filled in a way not seen here
                else if (w > maxw) maxw = w
            }
            print maxw, unsettled
        }
    ' "$script")"
    read -r width unsettled <<<"$widths"
    if [ "${unsettled:-0}" -gt 0 ]; then
        note "width of ${unsettled} parallel()/pipeline() call(s) cannot be read from the script — keep each at ≤ ${slots} item(s) (§ Two fan-out mechanisms)"
    fi
    if [ "${width:-0}" -gt "$slots" ]; then
        warn "fan-out width ${width} > local slot count ${slots} (min(16,cores-2)) — tail queues & reads as a stall; merge clusters or wave the fan-out (§ Two fan-out mechanisms)"
    elif [ "${width:-0}" -gt 0 ] || [ "${unsettled:-0}" -eq 0 ]; then
        note "fan-out width ${width:-0} ≤ ${slots} slot(s) (min(16,cores-2))"
    fi
fi

# --- checks 7-8: per-agent prompt read-discipline + path hygiene -------------
# Walk every agent() call (same paren-depth scan as check 1) and emit its full
# argument buffer once; shell-side, two prompt-SHAPE checks the static gate can
# see run per call. These are the runtime-killers the input-size byte cap (check
# 2) is blind to — a prompt that *tells* the agent to read broadly:
#   7. read-discipline (§ Per-agent scoping, failure 6): a prompt naming a broad
#      dir / glob scope with NO windowed-read directive lets the agent Read files
#      whole → transcript bloat → mid-run auto-compaction (the survey-fleet death).
#   8. path-hygiene (§ Semantic-search exceptions): a *.cpp/*.h/... token with no
#      '/' is a bare basename → "File does not exist" + a wasted recovery turn
#      that compounds compaction pressure (7 such errors in run wf_62807bcd-dc8).
calls_out="$(awk '
    { buf = buf $0 "\n" }
    END {
        n = length(buf); i = 1
        while (i <= n - 5) {
            if (substr(buf, i, 6) == "agent(" \
                && (i == 1 || substr(buf, i - 1, 1) !~ /[A-Za-z0-9_]/)) {
                depth = 0; started = 0; callbuf = ""; j = i + 5
                while (j <= n) {
                    ch = substr(buf, j, 1)
                    if (ch == "(") { depth++; started = 1 }
                    else if (ch == ")") { depth-- }
                    callbuf = callbuf ch
                    if (started && depth == 0) break
                    j++
                }
                gsub(/\n/, " ", callbuf)
                print "CALL\t" callbuf
            }
            i++
        }
    }
' "$script")"

# A prompt has "broad scope" when it points an agent at a directory / glob / the
# whole tree; it is DISCIPLINED when it also carries a windowed-read directive
# (offset/limit, "window", "never read whole", a file:line target, a tool-call
# budget, Grep-only, or the scope-refusing cavecrew-investigator agentType).
broad_re='Source/|tests/|docs/|\*\*|all files|every file|entire (repo|codebase|tree|directory)|across the (repo|codebase|tree)|examine all|whole (repo|tree|directory)'
windowed_re='offset|limit|window|never read|cavecrew-investigator|targeted read|stay under|tool call|grep|file:line|:[0-9]+|repo-relative'
# A bare source basename: a *.cpp/.hpp/.cc/.cxx/.hh/.h token NOT preceded by '/'
# (a path like Source/Foo.cpp has the '/' and is fine).
basename_re='(^|[^/A-Za-z0-9_.])[A-Za-z0-9_]+\.(cpp|hpp|cxx|cc|hh|h)([^A-Za-z0-9]|$)'
while IFS=$'\t' read -r tag callbuf; do
    [ "$tag" = CALL ] || continue
    [ -z "$callbuf" ] && continue
    snip="${callbuf:0:70}"
    if printf '%s' "$callbuf" | grep -qiE "$broad_re" \
       && ! printf '%s' "$callbuf" | grep -qiE "$windowed_re"; then
        warn "agent() names a broad scope with no windowed-read directive — the agent may Read files whole and auto-compact (§ Per-agent scoping): ${snip}"
    fi
    if printf '%s' "$callbuf" | grep -qE "$basename_re"; then
        warn "agent() prompt references a bare source basename (no path) — likely File-not-found + a wasted turn (§ Semantic-search exceptions): ${snip}"
    fi
done <<< "$calls_out"

# --- verdict -----------------------------------------------------------------
# Under --strict any WARN is a hard violation that exits non-zero and BLOCKS the
# launch (workflow-fleets.md § Pre-launch checklist makes --strict a MANDATORY
# pre-launch MUST above the documented fan-out threshold). The canonical hard
# violation — an unpinned multi-agent fan-out (check 1, failure 2) — is exercised
# by --selftest. Advisory default still exits 0.
echo "fleet-preflight: ${warn_count} warning(s) over ${agent_calls:-0} agent() call(s)."
if [ "$STRICT" -eq 1 ] && [ "$warn_count" -gt 0 ]; then
    echo "fleet-preflight: --strict — ${warn_count} hard violation(s); blocking launch." >&2
    exit 1
fi
exit 0
