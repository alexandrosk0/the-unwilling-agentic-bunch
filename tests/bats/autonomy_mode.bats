#!/usr/bin/env bats
# tests/bats/autonomy_mode.bats
# ----------------------------------------------------------------------------
# Bats tests for autonomous mode (docs/agent-rules/autonomy-mode.md):
#   * agents/scripts/core/autonomy-mode.sh — env > config > off resolution,
#     the grant logger's refusals (mode off / excluded kind / unknown kind) and
#     its ledger row;
#   * clear-session-context.sh — the `## === autonomy: on ===` banner;
#   * merge-snapshot-append.sh — the optional `approval` field;
#   * safe-merge.sh — `approval: autonomous` on the merge row and the logged
#     merge-gates-skip grant.
#
# Requires: bash, python, jq (on PATH), bats.
# ----------------------------------------------------------------------------

# Empty until setup makes it: teardown also runs when setup skips or fails before that.
SANDBOX=""

setup() {
    REPO_ROOT="$(git rev-parse --show-toplevel)"
    export REPO_ROOT
    AM="$REPO_ROOT/agents/scripts/core/autonomy-mode.sh"
    export AM
    SANDBOX="$(mktemp -d)"
    export SANDBOX
    printf '{"governance":{"autonomy":"on"}}'    > "$SANDBOX/on.json"
    printf '{"governance":{"autonomy":"off"}}'   > "$SANDBOX/off.json"
    printf '{"governance":{"autonomy":"maybe"}}' > "$SANDBOX/bad.json"
    printf '{"governance":{}}'                   > "$SANDBOX/absent.json"
    printf 'not json'                            > "$SANDBOX/broken.json"
    export AUTONOMY_GRANTS_LEDGER="$SANDBOX/grants.jsonl"
    # A leaked knob from the caller's shell must not decide any assertion here.
    unset SMATCHET_AUTONOMY AGENTLAYER_AUTONOMY SKIP_MERGE_GATES SNAPSHOT_APPROVAL PC_CONFIG_FILE SMATCHET_PROJECT_CONFIG
    # The banner hook calls real `p4 info` under the p4 VCS; keep it hermetic.
    export SMATCHET_AGENT_VCS=git
}

teardown() {
    rm -rf "$SANDBOX"
}

# ---------- resolution ----------

@test "status: config on -> on" {
    PC_CONFIG_FILE="$SANDBOX/on.json" run bash "$AM" status
    [ "$status" -eq 0 ]
    [ "$output" = "on" ]
}

@test "status: key absent -> off (the default)" {
    PC_CONFIG_FILE="$SANDBOX/absent.json" run bash "$AM" status
    [ "$output" = "off" ]
}

@test "status: unknown value, broken JSON, missing file -> off (fail safe)" {
    PC_CONFIG_FILE="$SANDBOX/bad.json" run bash "$AM" status
    [ "$output" = "off" ]
    PC_CONFIG_FILE="$SANDBOX/broken.json" run bash "$AM" status
    [ "$output" = "off" ]
    PC_CONFIG_FILE="$SANDBOX/nope.json" run bash "$AM" status
    [ "$output" = "off" ]
}

@test "status: env SMATCHET_AUTONOMY beats config both ways" {
    SMATCHET_AUTONOMY=off PC_CONFIG_FILE="$SANDBOX/on.json" run bash "$AM" status
    [ "$output" = "off" ]
    SMATCHET_AUTONOMY=on PC_CONFIG_FILE="$SANDBOX/off.json" run bash "$AM" status
    [ "$output" = "on" ]
    SMATCHET_AUTONOMY=TRUE PC_CONFIG_FILE="$SANDBOX/off.json" run bash "$AM" status
    [ "$output" = "on" ]
    SMATCHET_AUTONOMY=garbage PC_CONFIG_FILE="$SANDBOX/on.json" run bash "$AM" status
    [ "$output" = "off" ]
}

# ---------- grant ----------

@test "grant: refused with exit 3 when the mode is off, no row written" {
    PC_CONFIG_FILE="$SANDBOX/off.json" run bash "$AM" grant golden tests/golden/a.png "ci bootstrap"
    [ "$status" -eq 3 ]
    [[ "$output" == *"needs the user's OK"* ]]
    [ ! -s "$AUTONOMY_GRANTS_LEDGER" ]
}

@test "grant: on -> exit 0 and one schema-1 JSON row with the fields" {
    CLAUDE_SESSION_ID=sess-1 PC_CONFIG_FILE="$SANDBOX/on.json" \
        run bash "$AM" grant override-label "PR #12 cr-out-of-band" "CodeRabbit rate-limited"
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$AUTONOMY_GRANTS_LEDGER" | tr -d ' ')" = "1" ]
    [ "$(jq -r '.kind' "$AUTONOMY_GRANTS_LEDGER")" = "override-label" ]
    [ "$(jq -r '.target' "$AUTONOMY_GRANTS_LEDGER")" = "PR #12 cr-out-of-band" ]
    [ "$(jq -r '.reason' "$AUTONOMY_GRANTS_LEDGER")" = "CodeRabbit rate-limited" ]
    [ "$(jq -r '.session' "$AUTONOMY_GRANTS_LEDGER")" = "sess-1" ]
    [ "$(jq -r '.schema' "$AUTONOMY_GRANTS_LEDGER")" = "1" ]
    [ "$(jq -r '.source' "$AUTONOMY_GRANTS_LEDGER")" = "config" ]
    [[ "$(jq -r '.ts' "$AUTONOMY_GRANTS_LEDGER")" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]]
}

@test "grant: an env-enabled grant records source=env" {
    SMATCHET_AUTONOMY=on PC_CONFIG_FILE="$SANDBOX/off.json" run bash "$AM" grant pr-comment "PR #3" "reply"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.source' "$AUTONOMY_GRANTS_LEDGER")" = "env" ]
}

@test "status: a config value other than the exact string \"on\" is off (true, \"yes\", \"1\")" {
    printf '{"governance":{"autonomy":true}}'  > "$SANDBOX/c1.json"
    printf '{"governance":{"autonomy":"yes"}}' > "$SANDBOX/c2.json"
    printf '{"governance":{"autonomy":"1"}}'   > "$SANDBOX/c3.json"
    for c in c1 c2 c3; do
        PC_CONFIG_FILE="$SANDBOX/$c.json" run bash "$AM" status
        [ "$output" = "off" ]
    done
}

@test "paths: default config + ledger resolve under the project root (no overrides)" {
    unset AUTONOMY_GRANTS_LEDGER
    root="$(PC_ROOTS_ONLY=1 bash -c '. "$1/scripts/dev/project-config.sh" >/dev/null 2>&1; printf %s "$PROJECT_ROOT"' _ "$REPO_ROOT")"
    [ -n "$root" ]
    run bash "$AM" paths
    [ "$status" -eq 0 ]
    [[ "$output" == *"config=$root/project.config.json"* ]]
    [[ "$output" == *"ledger=$root/docs/self-improvement/autonomy-grants.jsonl"* ]]
    # The real committed config resolves without error to a plain on/off.
    run bash "$AM" status
    [[ "$output" == "on" || "$output" == "off" ]]
}

@test "grant: every grantable kind is accepted when on" {
    for k in override-label preship-skip golden pause merge-gates-skip layer-merge plan-lock-override pr-comment issue relayed-approval merge; do
        SMATCHET_AUTONOMY=on run bash "$AM" grant "$k" t r
        [ "$status" -eq 0 ]
    done
    [ "$(wc -l < "$AUTONOMY_GRANTS_LEDGER" | tr -d ' ')" = "11" ]
}

@test "grant: excluded kinds are refused with exit 4 even when on" {
    for k in branch-protection admin-merge-red discard-others-work force-push; do
        SMATCHET_AUTONOMY=on run bash "$AM" grant "$k" t r
        [ "$status" -eq 4 ]
        [[ "$output" == *"never auto-granted"* ]]
    done
    [ ! -s "$AUTONOMY_GRANTS_LEDGER" ]
}

@test "grant: unknown kind and missing args are usage errors (exit 2)" {
    SMATCHET_AUTONOMY=on run bash "$AM" grant made-up t r
    [ "$status" -eq 2 ]
    SMATCHET_AUTONOMY=on run bash "$AM" grant golden t
    [ "$status" -eq 2 ]
    SMATCHET_AUTONOMY=on run bash "$AM" grant golden t ""
    [ "$status" -eq 2 ]
    [ ! -s "$AUTONOMY_GRANTS_LEDGER" ]
}

@test "grant: a reason with quotes and unicode stays valid JSON" {
    SMATCHET_AUTONOMY=on run bash "$AM" grant pause "exception 5" 'said "ok" — à la carte'
    [ "$status" -eq 0 ]
    [ "$(jq -r '.reason' "$AUTONOMY_GRANTS_LEDGER")" = 'said "ok" — à la carte' ]
}

@test "--selftest passes" {
    run bash "$AM" --selftest
    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS"* ]]
}

@test "status: <env_prefix>_AUTONOMY override honours the configured prefix" {
    printf '{"project":{"env_prefix":"ZZT"},"governance":{"autonomy":"on"}}' > "$SANDBOX/pfx.json"
    ZZT_AUTONOMY=off PC_CONFIG_FILE="$SANDBOX/pfx.json" run bash "$AM" status
    [ "$output" = "off" ]
    ZZT_AUTONOMY=off AUTONOMY_GRANTS_LEDGER="$SANDBOX/g.jsonl" PC_CONFIG_FILE="$SANDBOX/pfx.json" run bash "$AM" grant golden t r
    [ "$status" -eq 3 ]
    printf '{"project":{"env_prefix":"ZZT"},"governance":{"autonomy":"off"}}' > "$SANDBOX/pfx-off.json"
    ZZT_AUTONOMY=on PC_CONFIG_FILE="$SANDBOX/pfx-off.json" run bash "$AM" grant golden t r
    [ "$status" -eq 0 ]
    [ "$(jq -r '.source' "$AUTONOMY_GRANTS_LEDGER")" = "env" ]
}

# ---------- SessionStart banner ----------

_run_banner() {
    mkdir -p "$SANDBOX/proj"
    cp "$1" "$SANDBOX/proj/project.config.json"
    CLAUDE_PROJECT_DIR="$SANDBOX/proj" CLAUDE_SESSION_ID=bats \
        bash "$REPO_ROOT/agents/scripts/core/clear-session-context.sh" < /dev/null >/dev/null 2>&1 || true
}

@test "banner: autonomy on prints the autonomy banner" {
    _run_banner "$SANDBOX/on.json"
    grep -q '^## === autonomy: on ===' "$SANDBOX/proj/.session-context.md"
    grep -q 'autonomy-mode.sh" grant' "$SANDBOX/proj/.session-context.md"
    # The command names the resolved layer path, not a hard-coded mount.
    run grep -q '__AUTONOMY_SCRIPT__' "$SANDBOX/proj/.session-context.md"
    [ "$status" -ne 0 ]
    local cmd
    cmd="$(grep -oE 'bash "[^"]+/autonomy-mode\.sh" grant' "$SANDBOX/proj/.session-context.md" | head -1 | sed -E 's/^bash "//; s/" grant$//')"
    [ -n "$cmd" ]
    [ -f "$cmd" ]
}

@test "banner: autonomy off (default) prints nothing about autonomy" {
    _run_banner "$SANDBOX/absent.json"
    [ -f "$SANDBOX/proj/.session-context.md" ]
    run grep -q 'autonomy: on' "$SANDBOX/proj/.session-context.md"
    [ "$status" -ne 0 ]
}

# ---------- merge ledger ----------

@test "merge-snapshot-append: SNAPSHOT_APPROVAL adds approval, schema unchanged; absent otherwise" {
    export MERGE_SNAPSHOT_LEDGER="$SANDBOX/snap.jsonl" SNAPSHOT_REQUIRED_CONTEXTS=""
    SNAPSHOT_APPROVAL=autonomous run bash "$REPO_ROOT/agents/scripts/core/merge-snapshot-append.sh" \
        5 mc5 h5 GATES_PASSED "" "" orchestrator
    [ "$status" -eq 0 ]
    run bash "$REPO_ROOT/agents/scripts/core/merge-snapshot-append.sh" \
        6 mc6 h6 GATES_PASSED "" "" orchestrator
    [ "$(jq -rs '.[0].approval' "$MERGE_SNAPSHOT_LEDGER")" = "autonomous" ]
    [ "$(jq -rs '.[0].schema' "$MERGE_SNAPSHOT_LEDGER")" = "2" ]
    [ "$(jq -rs '.[1] | has("approval")' "$MERGE_SNAPSHOT_LEDGER")" = "false" ]
}

# ---------- safe-merge ----------

_stub_gh() {
    mkdir -p "$SANDBOX/bin"
    cat > "$SANDBOX/bin/gh" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "pr" ] && [ "$2" = "merge" ]; then
    printf '%s\n' "$*" >> "$SANDBOX/merge-fired"
    # Order probe: how many grant rows existed when the merge was armed.
    if [ -f "${AUTONOMY_GRANTS_LEDGER:-}" ]; then wc -l < "$AUTONOMY_GRANTS_LEDGER" | tr -d ' ' > "$SANDBOX/grants-at-arm"; else echo 0 > "$SANDBOX/grants-at-arm"; fi
    exit 0
fi
if [ "$1" = "api" ]; then
    case "$2" in
        repos/*/pulls/*)
            echo '{"state":"closed","merged":true,"merge_commit_sha":"amc1","merged_at":"2026-12-11T10:00:00Z","head":{"sha":"headsha0"}}'
            exit 0 ;;
    esac
fi
exit 0
STUB
    chmod +x "$SANDBOX/bin/gh"
    export PATH="$SANDBOX/bin:$PATH"
    export SAFE_MERGE_TEST_MODE=1 SAFE_MERGE_SNAPSHOT_WAIT_SECONDS=0 SAFE_MERGE_LABELS="" SAFE_MERGE_DIFF_PATHS=""
    export SAFE_MERGE_OBLIGATION_DIR="$SANDBOX/oblig" MERGE_SNAPSHOT_LEDGER="$SANDBOX/snap.jsonl"
    # No env_prefix: SMATCHET_AUTONOMY is the only override a caller's shell
    # could leak, and setup() unsets it.
    export PC_CONFIG_FILE="$SANDBOX/absent.json"
}

@test "safe-merge: autonomy on records approval=autonomous on the merge row" {
    _stub_gh
    export SMATCHET_AUTONOMY=on SAFE_MERGE_STUB_GATE=PASS
    export SAFE_MERGE_STUB_GATE_OUT=$'GATE_SNAPSHOT cr_override=0 downgraded=\nGATES_PASSED'
    run bash "$REPO_ROOT/agents/scripts/core/safe-merge.sh" 2001
    [ "$status" -eq 0 ]
    [ "$(jq -r '.approval' "$MERGE_SNAPSHOT_LEDGER")" = "autonomous" ]
    # One `merge` grant, written before the arm; a gated pass is not a skip.
    [ "$(wc -l < "$AUTONOMY_GRANTS_LEDGER" | tr -d ' ')" = "1" ]
    [ "$(jq -r '.kind' "$AUTONOMY_GRANTS_LEDGER")" = "merge" ]
    [ "$(cat "$SANDBOX/grants-at-arm")" = "1" ]
}

@test "safe-merge: autonomy off leaves the merge row without approval" {
    _stub_gh
    export SMATCHET_AUTONOMY=off SAFE_MERGE_STUB_GATE=PASS
    export SAFE_MERGE_STUB_GATE_OUT=$'GATE_SNAPSHOT cr_override=0 downgraded=\nGATES_PASSED'
    run bash "$REPO_ROOT/agents/scripts/core/safe-merge.sh" 2002
    [ "$status" -eq 0 ]
    [ "$(jq -r 'has("approval")' "$MERGE_SNAPSHOT_LEDGER")" = "false" ]
    [ ! -s "$AUTONOMY_GRANTS_LEDGER" ]
}

@test "safe-merge: autonomy off clears a stale SNAPSHOT_APPROVAL export" {
    _stub_gh
    export SMATCHET_AUTONOMY=off SNAPSHOT_APPROVAL=autonomous SAFE_MERGE_STUB_GATE=PASS
    export SAFE_MERGE_STUB_GATE_OUT=$'GATE_SNAPSHOT cr_override=0 downgraded=\nGATES_PASSED'
    run bash "$REPO_ROOT/agents/scripts/core/safe-merge.sh" 2005
    [ "$status" -eq 0 ]
    [ "$(jq -r 'has("approval")' "$MERGE_SNAPSHOT_LEDGER")" = "false" ]
}

@test "safe-merge: a skipped poll under autonomy logs a merge-gates-skip grant before arming" {
    _stub_gh
    export SMATCHET_AUTONOMY=on SAFE_MERGE_STUB_GATE=PASS
    export SAFE_MERGE_STUB_GATE_OUT="GATES_SKIPPED (SKIP_MERGE_GATES=true)"
    run bash "$REPO_ROOT/agents/scripts/core/safe-merge.sh" 2003
    [ "$status" -eq 0 ]
    [ "$(jq -rs 'map(.kind) | join(",")' "$AUTONOMY_GRANTS_LEDGER")" = "merge,merge-gates-skip" ]
    [ "$(jq -rs '.[1].target' "$AUTONOMY_GRANTS_LEDGER")" = "PR #2003" ]
    [ "$(cat "$SANDBOX/grants-at-arm")" = "2" ]   # both rows existed before the arm
    [ "$(jq -r '.gates' "$MERGE_SNAPSHOT_LEDGER")" = "GATES_SKIPPED" ]
    [ "$(jq -r '.approval' "$MERGE_SNAPSHOT_LEDGER")" = "autonomous" ]
}

@test "safe-merge: an unwritable grants ledger refuses the autonomous merge (nothing armed)" {
    _stub_gh
    export SMATCHET_AUTONOMY=on SAFE_MERGE_STUB_GATE=PASS
    export SAFE_MERGE_STUB_GATE_OUT="GATES_SKIPPED (SKIP_MERGE_GATES=true)"
    mkdir -p "$SANDBOX/ro-dir"
    export AUTONOMY_GRANTS_LEDGER="$SANDBOX/ro-dir"   # a directory: the append fails
    run bash "$REPO_ROOT/agents/scripts/core/safe-merge.sh" 2004
    [ "$status" -eq 1 ]
    [[ "$output" == *"could not log the autonomous merge grant"* ]]
    [ ! -f "$SANDBOX/merge-fired" ]
}

@test "safe-merge: an unresolvable autonomous mode refuses the arm" {
    _stub_gh
    mkdir -p "$SANDBOX/sm"
    cp -R "$REPO_ROOT/agents/scripts/core/." "$SANDBOX/sm/"
    printf '#!/usr/bin/env bash\nexit 5\n' > "$SANDBOX/sm/autonomy-mode.sh"
    export SMATCHET_AUTONOMY=on SAFE_MERGE_STUB_GATE=PASS
    export SAFE_MERGE_STUB_GATE_OUT=$'GATE_SNAPSHOT cr_override=0 downgraded=\nGATES_PASSED'
    run bash "$SANDBOX/sm/safe-merge.sh" 2006
    [ "$status" -ne 0 ]
    [[ "$output" == *"could not resolve autonomous mode"* ]]
    [ ! -f "$SANDBOX/merge-fired" ]
}

@test "status: SMATCHET_PROJECT_CONFIG selects the config (file and directory)" {
    SMATCHET_PROJECT_CONFIG="$SANDBOX/off.json" run bash "$AM" status
    [ "$output" = "off" ]
    SMATCHET_PROJECT_CONFIG="$SANDBOX/on.json" run bash "$AM" status
    [ "$output" = "on" ]
    mkdir -p "$SANDBOX/cfgdir"
    cp "$SANDBOX/on.json" "$SANDBOX/cfgdir/project.config.json"
    SMATCHET_PROJECT_CONFIG="$SANDBOX/cfgdir" run bash "$AM" status
    [ "$output" = "on" ]
    # PC_CONFIG_FILE (rung 0) still outranks it.
    PC_CONFIG_FILE="$SANDBOX/off.json" SMATCHET_PROJECT_CONFIG="$SANDBOX/on.json" run bash "$AM" status
    [ "$output" = "off" ]
}

@test "banner: reads the config SMATCHET_PROJECT_CONFIG selects, not the project dir's" {
    mkdir -p "$SANDBOX/proj"
    cp "$SANDBOX/on.json" "$SANDBOX/proj/project.config.json"
    SMATCHET_PROJECT_CONFIG="$SANDBOX/off.json" CLAUDE_PROJECT_DIR="$SANDBOX/proj" CLAUDE_SESSION_ID=bats \
        bash "$REPO_ROOT/agents/scripts/core/clear-session-context.sh" < /dev/null >/dev/null 2>&1 || true
    [ -f "$SANDBOX/proj/.session-context.md" ]
    run grep -q 'autonomy: on' "$SANDBOX/proj/.session-context.md"
    [ "$status" -ne 0 ]
}

# ---------- the banner reaches the session ----------

@test "SessionStart stdout carries the do-not-ask banner when on, nothing when off" {
    mkdir -p "$SANDBOX/proj"
    cp "$SANDBOX/on.json" "$SANDBOX/proj/project.config.json"
    run bash -c 'CLAUDE_SESSION_ID=t CLAUDE_PROJECT_DIR="$SANDBOX/proj" bash "$REPO_ROOT/agents/scripts/core/clear-session-context.sh" </dev/null 2>/dev/null'
    [ "$status" -eq 0 ]
    [[ "$output" == *"=== autonomy: on ==="* ]]
    [[ "$output" == *"DO NOT ASK THE USER"* ]]
    [[ "$output" != *"__AUTONOMY_"* ]]
    cp "$SANDBOX/off.json" "$SANDBOX/proj/project.config.json"
    run bash -c 'CLAUDE_SESSION_ID=t CLAUDE_PROJECT_DIR="$SANDBOX/proj" bash "$REPO_ROOT/agents/scripts/core/clear-session-context.sh" </dev/null 2>/dev/null'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "SessionStart stdout carries the plan limit only when loop_mode is in" {
    mkdir -p "$SANDBOX/proj"
    unset SMATCHET_LOOP_MODE
    for lm in in on; do
        printf '{"governance":{"autonomy":"on","loop_mode":"%s"}}' "$lm" > "$SANDBOX/proj/project.config.json"
        CLAUDE_SESSION_ID=t CLAUDE_PROJECT_DIR="$SANDBOX/proj" bash "$REPO_ROOT/agents/scripts/core/clear-session-context.sh" </dev/null > "$SANDBOX/out.$lm" 2>/dev/null
    done
    grep -q "stay inside the approved plan" "$SANDBOX/out.in"
    run grep -c "stay inside the approved plan" "$SANDBOX/out.on"
    [ "$output" = "0" ]
}
