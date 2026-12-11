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

setup() {
    REPO_ROOT="$(git rev-parse --show-toplevel)"
    export REPO_ROOT
    AM="$REPO_ROOT/agents/scripts/core/autonomy-mode.sh"
    export AM
    TMP="$(mktemp -d)"
    export TMP
    printf '{"governance":{"autonomy":"on"}}'    > "$TMP/on.json"
    printf '{"governance":{"autonomy":"off"}}'   > "$TMP/off.json"
    printf '{"governance":{"autonomy":"maybe"}}' > "$TMP/bad.json"
    printf '{"governance":{}}'                   > "$TMP/absent.json"
    printf 'not json'                            > "$TMP/broken.json"
    export AUTONOMY_GRANTS_LEDGER="$TMP/grants.jsonl"
    unset SMATCHET_AUTONOMY
}

teardown() {
    rm -rf "$TMP"
}

# ---------- resolution ----------

@test "status: config on → on" {
    PC_CONFIG_FILE="$TMP/on.json" run bash "$AM" status
    [ "$status" -eq 0 ]
    [ "$output" = "on" ]
}

@test "status: key absent → off (the default)" {
    PC_CONFIG_FILE="$TMP/absent.json" run bash "$AM" status
    [ "$output" = "off" ]
}

@test "status: unknown value, broken JSON, missing file → off (fail safe)" {
    PC_CONFIG_FILE="$TMP/bad.json" run bash "$AM" status
    [ "$output" = "off" ]
    PC_CONFIG_FILE="$TMP/broken.json" run bash "$AM" status
    [ "$output" = "off" ]
    PC_CONFIG_FILE="$TMP/nope.json" run bash "$AM" status
    [ "$output" = "off" ]
}

@test "status: env SMATCHET_AUTONOMY beats config both ways" {
    SMATCHET_AUTONOMY=off PC_CONFIG_FILE="$TMP/on.json" run bash "$AM" status
    [ "$output" = "off" ]
    SMATCHET_AUTONOMY=on PC_CONFIG_FILE="$TMP/off.json" run bash "$AM" status
    [ "$output" = "on" ]
    SMATCHET_AUTONOMY=TRUE PC_CONFIG_FILE="$TMP/off.json" run bash "$AM" status
    [ "$output" = "on" ]
    SMATCHET_AUTONOMY=garbage PC_CONFIG_FILE="$TMP/on.json" run bash "$AM" status
    [ "$output" = "off" ]
}

# ---------- grant ----------

@test "grant: refused with exit 3 when the mode is off, no row written" {
    PC_CONFIG_FILE="$TMP/off.json" run bash "$AM" grant golden tests/golden/a.png "ci bootstrap"
    [ "$status" -eq 3 ]
    [[ "$output" == *"needs the user's OK"* ]]
    [ ! -s "$AUTONOMY_GRANTS_LEDGER" ]
}

@test "grant: on → exit 0 and one schema-1 JSON row with the fields" {
    CLAUDE_SESSION_ID=sess-1 PC_CONFIG_FILE="$TMP/on.json" \
        run bash "$AM" grant override-label "PR #12 cr-out-of-band" "CodeRabbit rate-limited"
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$AUTONOMY_GRANTS_LEDGER" | tr -d ' ')" = "1" ]
    [ "$(jq -r '.kind' "$AUTONOMY_GRANTS_LEDGER")" = "override-label" ]
    [ "$(jq -r '.target' "$AUTONOMY_GRANTS_LEDGER")" = "PR #12 cr-out-of-band" ]
    [ "$(jq -r '.reason' "$AUTONOMY_GRANTS_LEDGER")" = "CodeRabbit rate-limited" ]
    [ "$(jq -r '.session' "$AUTONOMY_GRANTS_LEDGER")" = "sess-1" ]
    [ "$(jq -r '.schema' "$AUTONOMY_GRANTS_LEDGER")" = "1" ]
    [[ "$(jq -r '.ts' "$AUTONOMY_GRANTS_LEDGER")" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]]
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

# ---------- SessionStart banner ----------

_run_banner() {
    mkdir -p "$TMP/proj"
    cp "$1" "$TMP/proj/project.config.json"
    CLAUDE_PROJECT_DIR="$TMP/proj" CLAUDE_SESSION_ID=bats \
        bash "$REPO_ROOT/agents/scripts/core/clear-session-context.sh" < /dev/null >/dev/null 2>&1 || true
}

@test "banner: autonomy on prints the autonomy banner" {
    _run_banner "$TMP/on.json"
    grep -q '^## === autonomy: on ===' "$TMP/proj/.session-context.md"
    grep -q 'autonomy-mode.sh grant' "$TMP/proj/.session-context.md"
}

@test "banner: autonomy off (default) prints nothing about autonomy" {
    _run_banner "$TMP/absent.json"
    [ -f "$TMP/proj/.session-context.md" ]
    ! grep -q 'autonomy: on' "$TMP/proj/.session-context.md"
}

# ---------- merge ledger ----------

@test "merge-snapshot-append: SNAPSHOT_APPROVAL adds approval, schema unchanged; absent otherwise" {
    export MERGE_SNAPSHOT_LEDGER="$TMP/snap.jsonl" SNAPSHOT_REQUIRED_CONTEXTS=""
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
    mkdir -p "$TMP/bin"
    cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "pr" ] && [ "$2" = "merge" ]; then printf '%s\n' "$*" >> "$TMP/merge-fired"; exit 0; fi
if [ "$1" = "api" ]; then
    case "$2" in
        repos/*/pulls/*)
            echo '{"state":"closed","merged":true,"merge_commit_sha":"amc1","merged_at":"2026-12-11T10:00:00Z","head":{"sha":"headsha0"}}'
            exit 0 ;;
    esac
fi
exit 0
STUB
    chmod +x "$TMP/bin/gh"
    export PATH="$TMP/bin:$PATH"
    export SAFE_MERGE_TEST_MODE=1 SAFE_MERGE_SNAPSHOT_WAIT_SECONDS=0 SAFE_MERGE_LABELS="" SAFE_MERGE_DIFF_PATHS=""
    export SAFE_MERGE_OBLIGATION_DIR="$TMP/oblig" MERGE_SNAPSHOT_LEDGER="$TMP/snap.jsonl"
}

@test "safe-merge: autonomy on records approval=autonomous on the merge row" {
    _stub_gh
    export SMATCHET_AUTONOMY=on SAFE_MERGE_STUB_GATE=PASS
    export SAFE_MERGE_STUB_GATE_OUT=$'GATE_SNAPSHOT cr_override=0 downgraded=\nGATES_PASSED'
    run bash "$REPO_ROOT/agents/scripts/core/safe-merge.sh" 2001
    [ "$status" -eq 0 ]
    [ "$(jq -r '.approval' "$MERGE_SNAPSHOT_LEDGER")" = "autonomous" ]
    [ ! -s "$AUTONOMY_GRANTS_LEDGER" ]   # a gated pass is not a skip: no grant row
}

@test "safe-merge: autonomy off leaves the merge row without approval" {
    _stub_gh
    export SMATCHET_AUTONOMY=off SAFE_MERGE_STUB_GATE=PASS
    export SAFE_MERGE_STUB_GATE_OUT=$'GATE_SNAPSHOT cr_override=0 downgraded=\nGATES_PASSED'
    run bash "$REPO_ROOT/agents/scripts/core/safe-merge.sh" 2002
    [ "$status" -eq 0 ]
    [ "$(jq -r 'has("approval")' "$MERGE_SNAPSHOT_LEDGER")" = "false" ]
}

@test "safe-merge: a skipped poll under autonomy logs a merge-gates-skip grant before arming" {
    _stub_gh
    export SMATCHET_AUTONOMY=on SAFE_MERGE_STUB_GATE=PASS
    export SAFE_MERGE_STUB_GATE_OUT="GATES_SKIPPED (SKIP_MERGE_GATES=true)"
    run bash "$REPO_ROOT/agents/scripts/core/safe-merge.sh" 2003
    [ "$status" -eq 0 ]
    [ "$(jq -r '.kind' "$AUTONOMY_GRANTS_LEDGER")" = "merge-gates-skip" ]
    [ "$(jq -r '.target' "$AUTONOMY_GRANTS_LEDGER")" = "PR #2003" ]
    [ "$(jq -r '.gates' "$MERGE_SNAPSHOT_LEDGER")" = "GATES_SKIPPED" ]
    [ "$(jq -r '.approval' "$MERGE_SNAPSHOT_LEDGER")" = "autonomous" ]
}

@test "safe-merge: an unwritable grants ledger refuses the autonomous skip (nothing armed)" {
    _stub_gh
    export SMATCHET_AUTONOMY=on SAFE_MERGE_STUB_GATE=PASS
    export SAFE_MERGE_STUB_GATE_OUT="GATES_SKIPPED (SKIP_MERGE_GATES=true)"
    mkdir -p "$TMP/ro-dir"
    export AUTONOMY_GRANTS_LEDGER="$TMP/ro-dir"   # a directory: the append fails
    run bash "$REPO_ROOT/agents/scripts/core/safe-merge.sh" 2004
    [ "$status" -eq 1 ]
    [[ "$output" == *"could not log the autonomous merge-gates-skip grant"* ]]
    [ ! -f "$TMP/merge-fired" ]
}
