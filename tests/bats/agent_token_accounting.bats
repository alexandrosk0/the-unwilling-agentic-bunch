#!/usr/bin/env bats
# Token accounting: agent-token-log.py (SubagentStop hook) and its readers,
# agent-tokens-report.py and cost-ceiling-check.py. Fixtures use the shapes of a
# real subagent transcript: one content block per line, the message id and usage
# repeated on each.

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    HOOK="$ROOT/agents/_shared/token-tracking/agent-token-log.py"
    REPORT="$ROOT/agents/scripts/core/agent-tokens-report.py"
    CEILING="$ROOT/agents/scripts/core/cost-ceiling-check.py"
    PY=""
    for c in python3 python py; do
        if command -v "$c" >/dev/null 2>&1 && "$c" -c "" >/dev/null 2>&1; then PY="$c"; break; fi
    done
    [ -n "$PY" ] || skip "no working python"
    cd "$BATS_TEST_TMPDIR" || return 1
    export CLAUDE_PROJECT_DIR=.
    export PYTHONIOENCODING=utf-8
    LOG=.claude/.agent-tokens.jsonl
}

# line <file> <msg-id> <model> <in> <out> <block-json>
line() {
    printf '{"isSidechain":true,"message":{"role":"assistant","id":"%s","model":"%s","usage":{"input_tokens":%s,"output_tokens":%s,"cache_creation_input_tokens":100,"cache_read_input_tokens":1000},"content":[%s]}}\n' \
        "$2" "$3" "$4" "$5" "$6" >>"$1"
}

tool() { printf '{"type":"tool_use","id":"%s","name":"%s","input":{}}' "$1" "$2"; }

stop() { # stop <agent-transcript>
    printf '{"session_id":"s1","transcript_path":"parent.jsonl","agent_id":"a1","agent_type":"code-review","agent_transcript_path":"%s","last_assistant_message":"## Outcome: applied"}' "$1" |
        "$PY" "$HOOK"
}

# field <python-expression over the last row r>
field() {
    "$PY" -c "import json,sys; r=json.loads(open('$LOG',encoding='utf-8').readlines()[-1]); print($1)" | tr -d '\r'
}

fixtures() {
    line parent.jsonl p1 claude-fable-5-2 900000 900000 "$(tool pt Agent)"
    line sub.jsonl m1 claude-opus-5-6 10 5 '{"type":"thinking","thinking":""}'
    line sub.jsonl m1 claude-opus-5-6 10 40 "$(tool t1 Read)"
    line sub.jsonl m1 claude-opus-5-6 10 40 "$(tool t1 Read)"
    line sub.jsonl m2 claude-opus-5-6 20 60 "$(tool t2 Bash)"
}

@test "a subagent row counts only its own transcript, once per message id" {
    fixtures
    stop sub.jsonl
    [ "$(field 'r["in"], r["out"], r["cache_create"], r["cache_read"]')" = "30 100 200 2000" ]
    [ "$(field 'r["agent"], r["model_full"], r["v"], r["outcome"]')" = "code-review claude-opus-5-6 2 applied" ]
    [ "$(field 'sorted(r["tools_used"].items())')" = "[('Bash', 1), ('Read', 1)]" ]
    [ "$(field '"delegation_chain" in r, "long" in r')" = "False False" ]
}

@test "a second stop counts only what was added, including growth of a split message" {
    fixtures
    stop sub.jsonl
    line sub.jsonl m2 claude-opus-5-6 20 70 "$(tool t2 Bash)"
    line sub.jsonl m3 claude-opus-5-6 1 2 "$(tool t3 Grep)"
    stop sub.jsonl
    [ "$(field 'r["in"], r["out"], r["cache_read"]')" = "1 12 1000" ]
    [ "$(field 'list(r["tools_used"])')" = "['Grep']" ]
}

@test "long prompts and 1h cache writes are recorded, also for a message split over two stops" {
    printf '{"message":{"role":"assistant","id":"m1","model":"claude-haiku-5-5","usage":{"input_tokens":1000,"output_tokens":10,"cache_creation_input_tokens":150000,"cache_read_input_tokens":0,"cache_creation":{"ephemeral_1h_input_tokens":2000}},"content":[]}}\n' >sub.jsonl
    stop sub.jsonl
    [ "$(field 'r["cache_create_1h"], r["long"]["cache_create"], r["long"]["out"]')" = "2000 150000 10" ]
    sed 's/"output_tokens":10,/"output_tokens":1000,/' sub.jsonl >more.jsonl
    cat more.jsonl >>sub.jsonl
    stop sub.jsonl
    [ "$(field 'r["out"], r["long"]["out"], r["long"]["cache_create"]')" = "990 990 0" ]
}

@test "a malformed payload or report never fails the hook" {
    line sub.jsonl m1 claude-opus-5-6 1 1 '{"type":"tool_use","id":"h","name":"SubagentHandback","input":"text"}'
    stop sub.jsonl
    [ "$(field 'r["out"]')" = "1" ]
    echo '[1]' | "$PY" "$HOOK"
}

@test "cache writes and reads are priced at their own rates" {
    mkdir -p .claude
    echo '{"v":2,"session":"s1","agent":"a","model":"opus","model_full":"claude-opus-5-6","in":0,"out":0,"cache_create":2000000,"cache_create_1h":1000000,"cache_read":10000000}' >"$LOG"
    run "$PY" "$REPORT" --all
    [[ "$output" == *"\$15.0000"* ]] # 1M 5m write $5 + 1M 1h write $8 + 10M read $2
}

@test "the statusline prices rows with the report's table" {
    mkdir -p .claude agents/scripts/core
    cp "$REPORT" agents/scripts/core/
    echo '{"v":2,"session":"s1","agent":"a","model":"opus","model_full":"claude-opus-5-6","in":1000000,"out":0,"cache_create":0,"cache_read":0}' >"$LOG"
    HOME="$BATS_TEST_TMPDIR" USERPROFILE="$BATS_TEST_TMPDIR" run "$PY" "$ROOT/agents/_shared/token-tracking/agents-statusline.py"
    [[ "$output" == *"total 1.0M"*"\$4.00"* ]]
}

@test "a missing agent_transcript_path writes a zero row, never the parent's usage" {
    fixtures
    printf '{"session_id":"s1","transcript_path":"parent.jsonl","agent_type":"Explore"}' | "$PY" "$HOOK"
    [ "$(field 'r["in"], r["out"], r["cache_read"], r["note"]')" = "0 0 0 no-agent_transcript_path" ]
}

@test "the outcome comes from a SubagentHandback report when there is one" {
    line sub.jsonl m1 claude-haiku-5-5 1 1 '{"type":"tool_use","id":"h","name":"SubagentHandback","input":{"message":"## Outcome: failed"}}'
    stop sub.jsonl
    [ "$(field 'r["outcome"]')" = "failed" ]
}

@test "a log that starts with a pre-v2 row is moved aside once" {
    mkdir -p .claude
    echo '{"session":"s1","agent":"old","in":5000000,"out":5000000}' >"$LOG"
    fixtures
    stop sub.jsonl
    [ "$(wc -l <"$LOG")" -eq 1 ]
    grep -q '"agent":"old"' .claude/.agent-tokens.legacy.jsonl
}

@test "the report prices each version and skips pre-v2 rows" {
    mkdir -p .claude
    {
        echo '{"v":2,"session":"s1","agent":"a","model":"fable","model_full":"claude-fable-5-2","in":1000000,"out":0,"cache_create":0,"cache_read":0}'
        echo '{"v":2,"session":"s1","agent":"b","model":"opus","model_full":"claude-opus-5-6","in":0,"out":1000000,"cache_create":0,"cache_read":0}'
        echo '{"v":2,"session":"s1","agent":"c","model":"haiku","model_full":"claude-haiku-4-5-20251001","in":1000000,"out":0,"cache_create":0,"cache_read":0}'
        echo '{"v":2,"session":"s1","agent":"d","model":"haiku","model_full":"claude-haiku-5-5","in":1000000,"out":0,"cache_create":0,"cache_read":0,"long":{"in":1000000}}'
        echo '{"session":"s1","agent":"old","model":"opus","in":9000000,"out":9000000}'
    } >"$LOG"
    run "$PY" "$REPORT" --all
    [ "$status" -eq 0 ]
    [[ "$output" == *"Skipped 1 pre-v2 rows"* ]]
    [[ "$output" == *"\$ 8.0000"* ]]  # Fable 5.2 input
    [[ "$output" == *"\$20.0000"* ]]  # Opus 5.6 output
    [[ "$output" == *"\$ 1.0000"* ]]  # Haiku 4.5 input
    [[ "$output" == *"\$ 0.5000"* ]]  # Haiku 5.5 long-prompt input
    [[ "$output" == *"\$29.5000"* ]]
}

@test "model ids resolve to a version before the family default" {
    run "$PY" - "$REPORT" <<'EOF2'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("r", sys.argv[1])
r = importlib.util.module_from_spec(spec)
spec.loader.exec_module(r)
for model in ("claude-opus-4-20250514", "us.anthropic.claude-opus-4-1-20250805-v1:0",
              "claude-3-5-haiku-20241022", "claude-fable-5", "claude-fable-5-1[1m]",
              "claude-sonnet-9-9", "opus",
              "claude-fable-5[1m]", "claude-opus-5[1m]", "claude-sonnet-4[1m]"):
    print(r._pricing_key({"model_full": model}))
EOF2
    [ "$(echo "$output" | tr -d '\r' | tr '\n' ' ')" = "opus-4 opus-4-1 haiku-3-5 fable-5 fable-5-1 sonnet-5-6 opus-5-6 fable-5 opus-5 sonnet-4 " ]
}

@test "the ceiling fires on rows the hook wrote" {
    fixtures
    stop sub.jsonl
    echo '{"governance":{"session_token_ceiling":130}}' >cfg.json
    run "$PY" "$CEILING" --session s1 --config cfg.json --jsonl "$LOG" --blocking
    [ "$status" -eq 1 ]
    [[ "$output" == *"ESCALATE"* ]]
    run "$PY" "$CEILING" --session other --config cfg.json --jsonl "$LOG" --blocking
    [ "$status" -eq 0 ]
}
