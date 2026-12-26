#!/usr/bin/env bats
# tests/bats/fleet_preflight.bats
# ----------------------------------------------------------------------------
# Bats tests for agents/scripts/core/fleet-preflight.sh — the Workflow-fleet
# pre-launch linter. One assertion family per § of docs/agent-rules/
# workflow-fleets.md § Pre-launch checklist:
#   1. model-pin        — every agent() call must carry a model: key
#   2. input-size       — every staged file ≤ 1/3 context window
#   3. out-of-workspace — no ~/.claude / %TEMP% / abs paths in the script
#   4. checkpoint-step  — prompts must reference a build/ repo-file write
#   5. concurrency      — reminder note when sibling sessions are live
#   6. fanout-width     — parallel()/pipeline() width ≤ min(16,cores-2) slots
#
# Drives everything through the script's env seams (PREFLIGHT_WINDOW_TOKENS /
# PREFLIGHT_ACTIVE_SESSIONS / PREFLIGHT_CONCURRENCY_CAP / PREFLIGHT_SLOTS) and absolute fixture
# paths (the script cd's to repo root, so relative fixture paths would not
# resolve). No gh/git stubs needed — the script is pure static analysis.
#
# Requires: bash, awk, grep, bats.
# ----------------------------------------------------------------------------

# Empty until set: teardown deletes it, also when setup skips or fails.
FP_DATA=""

setup() {
    REPO_ROOT="$(git rev-parse --show-toplevel)"
    export REPO_ROOT
    SCRIPT="$REPO_ROOT/agents/scripts/core/fleet-preflight.sh"
    export SCRIPT

    FP_DATA="$(mktemp -d)"
    export FP_DATA

    # Hermetic concurrency seam: default to an EMPTY registry so the § Concurrency
    # note never fires unless a test opts in (the real .claude/.active-sessions may
    # carry live sessions on the dev box and would pollute unrelated assertions).
    export PREFLIGHT_ACTIVE_SESSIONS="$FP_DATA/no-sessions"
    mkdir -p "$PREFLIGHT_ACTIVE_SESSIONS"
}

teardown() {
    [ -z "${FP_DATA:-}" ] || rm -rf "$FP_DATA"
}

# Write a workflow-script fixture from stdin; echo its absolute path.
fixture() {
    local f="$FP_DATA/wf_${BATS_TEST_NUMBER}.js"
    cat > "$f"
    printf '%s' "$f"
}

# ============================================================================
# Check 1 — model-pin
# ============================================================================

@test "unpinned agent() call warns (advisory, exit 0)" {
    f="$(fixture <<'JS'
const x = await agent('find bugs', {schema: BUGS})
JS
)"
    run bash "$SCRIPT" "$f"
    [ "$status" -eq 0 ]
    [[ "$output" == *"agent() call without model: pin"* ]]
}

@test "pinned agent() call does not warn for model" {
    f="$(fixture <<'JS'
const x = await agent('find bugs', {model: 'sonnet', schema: BUGS})
log('writing to build/x/results')
JS
)"
    run bash "$SCRIPT" "$f"
    [ "$status" -eq 0 ]
    [[ "$output" != *"without model: pin"* ]]
}

@test "mixed pinned + unpinned reports exactly one model warning" {
    f="$(fixture <<'JS'
const a = await agent('one', {model: 'sonnet'})
const b = await agent('two', {schema: S})
log('build/x/results')
JS
)"
    run bash "$SCRIPT" "$f"
    [ "$status" -eq 0 ]
    n=$(printf '%s\n' "$output" | grep -c 'without model: pin')
    [ "$n" -eq 1 ]
    [[ "$output" == *"2 agent() call(s)"* ]]
}

@test "subagent( is not mistaken for an agent( call (word-boundary guard)" {
    f="$(fixture <<'JS'
const helper = subagent('not a real fan-out call', {})
log('build/x/results')
JS
)"
    run bash "$SCRIPT" "$f"
    [ "$status" -eq 0 ]
    [[ "$output" == *"0 agent() call(s)"* ]]
    [[ "$output" != *"without model: pin"* ]]
}

@test "--strict turns a warning into a non-zero exit" {
    f="$(fixture <<'JS'
const x = await agent('unpinned', {schema: BUGS})
JS
)"
    run bash "$SCRIPT" "$f" --strict
    [ "$status" -eq 1 ]
    [[ "$output" == *"without model: pin"* ]]
}

# ============================================================================
# Check 2 — input-size
# ============================================================================

@test "oversized staged input warns against the 1/3-window cap" {
    f="$(fixture <<'JS'
const x = await agent('mine evidence', {model: 'sonnet'})
log('build/salvage/results')
JS
)"
    # Tiny window so a small fixture file blows the 1/3 cap (60/3*4 = 80 bytes).
    export PREFLIGHT_WINDOW_TOKENS=60
    mkdir -p "$FP_DATA/fleet"
    printf 'x%.0s' $(seq 1 200) > "$FP_DATA/fleet/big.md"
    run bash "$SCRIPT" "$f" "$FP_DATA/fleet"
    [ "$status" -eq 0 ]
    [[ "$output" == *"over 1/3-window cap"* ]]
    [[ "$output" == *"big.md"* ]]
}

@test "in-cap staged input does not warn on size" {
    f="$(fixture <<'JS'
const x = await agent('mine evidence', {model: 'sonnet'})
log('build/salvage/results')
JS
)"
    mkdir -p "$FP_DATA/fleet"
    printf 'small\n' > "$FP_DATA/fleet/ok.md"
    run bash "$SCRIPT" "$f" "$FP_DATA/fleet"
    [ "$status" -eq 0 ]
    [[ "$output" != *"over 1/3-window cap"* ]]
}

# ============================================================================
# Check 3 — out-of-workspace paths
# ============================================================================

@test "a ~/.claude session path in the script warns" {
    f="$(fixture <<'JS'
const data = read('~/.claude/projects/foo/transcript.jsonl')
const x = await agent('mine', {model: 'sonnet'})
log('build/x/results')
JS
)"
    run bash "$SCRIPT" "$f"
    [ "$status" -eq 0 ]
    [[ "$output" == *"out-of-workspace path"* ]]
}

@test "a %TEMP% path in the script warns" {
    f="$(fixture <<'JS'
const p = '%TEMP%\\scratch'
const x = await agent('mine', {model: 'sonnet'})
log('build/x/results')
JS
)"
    run bash "$SCRIPT" "$f"
    [[ "$output" == *"out-of-workspace path"* ]]
}

@test "an in-workspace build/ path does not warn" {
    f="$(fixture <<'JS'
const out = 'build/salvage/results/agent.md'
const x = await agent('mine', {model: 'sonnet'})
JS
)"
    run bash "$SCRIPT" "$f"
    [[ "$output" != *"out-of-workspace path"* ]]
}

# ============================================================================
# Check 4 — checkpoint-step
# ============================================================================

@test "agent() present but no build/ reference warns on the checkpoint contract" {
    f="$(fixture <<'JS'
const x = await agent('mine evidence', {model: 'sonnet'})
return x
JS
)"
    run bash "$SCRIPT" "$f"
    [ "$status" -eq 0 ]
    [[ "$output" == *"no agent prompt references a repo-file checkpoint step"* ]]
}

@test "a build/ reference satisfies the checkpoint contract check" {
    f="$(fixture <<'JS'
const x = await agent('mine; write result to build/x/results/me.md', {model: 'sonnet'})
JS
)"
    run bash "$SCRIPT" "$f"
    [[ "$output" != *"checkpoint step"* ]]
}

@test "a script with no agent() calls skips the checkpoint check" {
    f="$(fixture <<'JS'
log('this workflow spawns nothing yet')
JS
)"
    run bash "$SCRIPT" "$f"
    [ "$status" -eq 0 ]
    [[ "$output" == *"0 agent() call(s)"* ]]
    [[ "$output" != *"checkpoint step"* ]]
}

# ============================================================================
# Check 5 — concurrency reminder
# ============================================================================

@test "live sibling sessions emit a concurrency reminder note (non-failing)" {
    f="$(fixture <<'JS'
const x = await agent('mine', {model: 'sonnet'})
log('build/x/results')
JS
)"
    : > "$PREFLIGHT_ACTIVE_SESSIONS/sess-aaaa"
    export PREFLIGHT_CONCURRENCY_CAP=5
    run bash "$SCRIPT" "$f" --strict
    # A note must NOT trip --strict (it is informational, not a WARN).
    [ "$status" -eq 0 ]
    [[ "$output" == *"sibling session(s) live"* ]]
    [[ "$output" == *"≤ 5"* ]]
}

# ============================================================================
# Check 6 — fan-out width vs slot count
# ============================================================================

@test "fan-out width over the slot count warns (pipeline, advisory exit 0)" {
    f="$(fixture <<'JS'
const CLUSTERS = [
  {k: 'a', model: 'sonnet'},
  {k: 'b', model: 'sonnet'},
  {k: 'c', model: 'sonnet'},
  {k: 'd', model: 'sonnet'},
  {k: 'e', model: 'sonnet'},
]
await pipeline(CLUSTERS, c => agent(c.k, {model: 'sonnet'}))
log('build/x/results')
JS
)"
    export PREFLIGHT_SLOTS=2
    run bash "$SCRIPT" "$f"
    [ "$status" -eq 0 ]
    [[ "$output" == *"fan-out width 5 > local slot count 2"* ]]
}

@test "fan-out width within the slot count emits a note, not a warning" {
    f="$(fixture <<'JS'
await parallel([
  () => agent('one', {model: 'sonnet'}),
  () => agent('two', {model: 'sonnet'}),
])
log('build/x/results')
JS
)"
    export PREFLIGHT_SLOTS=12
    run bash "$SCRIPT" "$f"
    [ "$status" -eq 0 ]
    [[ "$output" == *"fan-out width 2 ≤ 12 slot(s)"* ]]
    [[ "$output" != *"fan-out width 2 >"* ]]
}

@test "a wide array with no parallel/pipeline does not trigger check 6" {
    f="$(fixture <<'JS'
const DATA = [1,2,3,4,5,6,7,8,9,10,11,12,13,14,15]
const x = await agent('mine', {model: 'sonnet'})
log('build/x/results')
JS
)"
    export PREFLIGHT_SLOTS=2
    run bash "$SCRIPT" "$f"
    [ "$status" -eq 0 ]
    [[ "$output" != *"fan-out width"* ]]
}

@test "--strict promotes an over-width fan-out to a non-zero exit" {
    f="$(fixture <<'JS'
const CLUSTERS = [
  {k: 'a', model: 'sonnet'},
  {k: 'b', model: 'sonnet'},
  {k: 'c', model: 'sonnet'},
]
await pipeline(CLUSTERS, c => agent(c.k, {model: 'sonnet'}))
log('build/x/results')
JS
)"
    export PREFLIGHT_SLOTS=1
    run bash "$SCRIPT" "$f" --strict
    [ "$status" -eq 1 ]
    [[ "$output" == *"fan-out width 3 > local slot count 1"* ]]
}

# Runs check 6 with 3 slots over the script on stdin.
width_of_script() {
    f="$(fixture)"
    PREFLIGHT_SLOTS=3 run bash "$SCRIPT" "$f" --strict
    echo "$output"
}

@test "a long list that is not fanned out does not raise the width (schema required)" {
    width_of_script <<'JS'
const SCHEMA = {type: 'object', required: ['a', 'b', 'c', 'd', 'e'], properties: {s: {enum: ['1', '2', '3', '4']}}}
const ITEMS = ['x', 'y']
// parallel() takes functions; pipeline (items, stage) takes a list
await pipeline(ITEMS, i => agent(i, {model: 'sonnet', schema: SCHEMA}))
log('build/x/results')
JS
    [ "$status" -eq 0 ]
    [[ "$output" == *"fan-out width 2 ≤ 3 slot(s)"* ]]
    [ "$(grep -c 'cannot be read' <<<"$output")" -eq 0 ]
}

@test "a long list reached through .map() in parallel() still warns" {
    width_of_script <<'JS'
const ITEMS = ['v', 'w', 'x', 'y',]
await parallel(ITEMS.map(i => () => agent(i, {model: 'sonnet'})))
log('build/x/results')
JS
    [ "$status" -eq 1 ]
    [[ "$output" == *"fan-out width 4 > local slot count 3"* ]]
}

@test "a spread array and a renamed list count with their own length" {
    width_of_script <<'JS'
const A = ['1', '2', '3']
const JOBS = [...A, 'last']
const WORK = JOBS.map(j => ({j}))
await pipeline(WORK, w => agent(w.j, {model: 'sonnet'}))
log('build/x/results')
JS
    [ "$status" -eq 1 ]
    [[ "$output" == *"fan-out width 4 > local slot count 3"* ]]
}

@test "the widest of several calls decides" {
    width_of_script <<'JS'
await parallel([() => agent('one', {model: 'sonnet'})])
await pipeline(['a', 'b', 'c', 'd', 'e'], i => agent(i, {model: 'sonnet'}))
log('build/x/results')
JS
    [ "$status" -eq 1 ]
    [[ "$output" == *"fan-out width 5 > local slot count 3"* ]]
}

@test "a width the script does not settle is a note, not a warning" {
    width_of_script <<'JS'
const ITEMS = ['v', 'w', 'x', 'y', 'z']
for (let i = 0; i < ITEMS.length; i += 2) {
  await parallel(ITEMS.slice(i, i + 2).map(x => () => agent(x, {model: 'sonnet'})))
}
await pipeline(args.files, x => agent(x, {model: 'sonnet'}))
await pipeline(ITEMS.map(x => x).filter(Boolean), x => agent(x, {model: 'sonnet'}))
log('build/x/results')
JS
    [ "$status" -eq 0 ]
    [[ "$output" == *"width of 3 parallel()/pipeline() call(s) cannot be read"* ]]
    [ "$(grep -c 'fan-out width 0' <<<"$output")" -eq 0 ]
}

@test "a list filled by push is not read as empty" {
    width_of_script <<'JS'
const F = ['a', 'b', 'c', 'd', 'e', 'f']
const jobs = []
for (const f of F) jobs.push(() => agent(f, {model: 'sonnet'}))
await parallel(jobs)
log('build/x/results')
JS
    [ "$status" -eq 0 ]
    [[ "$output" == *"width of 1 parallel()/pipeline() call(s) cannot be read"* ]]
    [ "$(grep -c 'fan-out width' <<<"$output")" -eq 0 ]
}

@test "a reassigned list is not read by its first value" {
    width_of_script <<'JS'
let I = ['a']
I = ['a', 'b', 'c', 'd', 'e', 'f']
await pipeline(I, i => agent(i, {model: 'sonnet'}))
log('build/x/results')
JS
    [ "$status" -eq 0 ]
    [[ "$output" == *"width of 1 parallel()/pipeline() call(s) cannot be read"* ]]
    [ "$(grep -c 'fan-out width' <<<"$output")" -eq 0 ]
}

@test "an index-assigned list is not read by its literal" {
    width_of_script <<'JS'
const I = ['a']
I[5] = 'f'
await pipeline(I, i => agent(i, {model: 'sonnet'}))
log('build/x/results')
JS
    [ "$status" -eq 0 ]
    [[ "$output" == *"width of 1 parallel()/pipeline() call(s) cannot be read"* ]]
    [ "$(grep -c 'fan-out width' <<<"$output")" -eq 0 ]
}

@test "a list declared twice is not read by its first declaration" {
    width_of_script <<'JS'
function g() { const I = ['a']; return I }
const I = ['a', 'b', 'c', 'd', 'e', 'f']
await pipeline(I, i => agent(i, {model: 'sonnet'}))
log('build/x/results')
JS
    [ "$status" -eq 0 ]
    [[ "$output" == *"width of 1 parallel()/pipeline() call(s) cannot be read"* ]]
    [ "$(grep -c 'fan-out width' <<<"$output")" -eq 0 ]
}

@test "a parameter hides a list of the same name" {
    width_of_script <<'JS'
const I = ['a']
async function run(I) { await pipeline(I, i => agent(i, {model: 'sonnet'})) }
await run(['a', 'b', 'c', 'd', 'e', 'f'])
log('build/x/results')
JS
    [ "$status" -eq 0 ]
    [[ "$output" == *"width of 1 parallel()/pipeline() call(s) cannot be read"* ]]
    [ "$(grep -c 'fan-out width' <<<"$output")" -eq 0 ]
}

@test "a list filled by a helper is not read as empty" {
    width_of_script <<'JS'
const I = []
fill(I)
await pipeline(I, i => agent(i, {model: 'sonnet'}))
log('build/x/results')
JS
    [ "$status" -eq 0 ]
    [[ "$output" == *"width of 1 parallel()/pipeline() call(s) cannot be read"* ]]
    [ "$(grep -c 'fan-out width' <<<"$output")" -eq 0 ]
}

@test "a loop variable hides a list of the same name" {
    width_of_script <<'JS'
const I = ['a']
for (const I of args.waves) { await pipeline(I, i => agent(i, {model: 'sonnet'})) }
log('build/x/results')
JS
    [ "$status" -eq 0 ]
    [[ "$output" == *"width of 1 parallel()/pipeline() call(s) cannot be read"* ]]
    [ "$(grep -c 'fan-out width' <<<"$output")" -eq 0 ]
}

@test "a spread of an unknown list leaves the width open" {
    width_of_script <<'JS'
await pipeline([...args.files, 'x'], i => agent(i, {model: 'sonnet'}))
log('build/x/results')
JS
    [ "$status" -eq 0 ]
    [[ "$output" == *"width of 1 parallel()/pipeline() call(s) cannot be read"* ]]
    [ "$(grep -c 'fan-out width' <<<"$output")" -eq 0 ]
}

@test "a list spread into itself ends" {
    width_of_script <<'JS'
const A = [...A, ...A]
await pipeline(A, i => agent(i, {model: 'sonnet'}))
log('build/x/results')
JS
    [ "$status" -eq 0 ]
    [[ "$output" == *"width of 1 parallel()/pipeline() call(s) cannot be read"* ]]
    [ "$(grep -c 'fan-out width' <<<"$output")" -eq 0 ]
}

@test "a list read elsewhere, by index or in a loop, keeps its width" {
    width_of_script <<'JS'
const $I = ['a', 'b', 'c', 'd', 'e', 'f']
if ($I.length === 0) { log($I[0]) }
for (const x of $I) { log(x) }
await pipeline($I, i => agent(i, {model: 'sonnet'}))
log('build/x/results')
JS
    [ "$status" -eq 1 ]
    [[ "$output" == *"fan-out width 6 > local slot count 3"* ]]
}

@test "a comment before the call or an element does not hide it" {
    width_of_script <<'JS'
/* go */ await parallel([
  /* 1 */ () => agent('a', {model: 'sonnet'}),
  /* 2 */ () => agent('b', {model: 'sonnet'}),
  /* 3 */ () => agent('c', {model: 'sonnet'}),
  /* 4 */ () => agent('d', {model: 'sonnet'}),
  /* 5 */ () => agent('e', {model: 'sonnet'}),
  () => agent('f', {model: 'sonnet'}),
])
log('build/x/results')
JS
    [ "$status" -eq 1 ]
    [[ "$output" == *"fan-out width 6 > local slot count 3"* ]]
}

@test "a function whose name ends in parallel is not a fan-out call" {
    width_of_script <<'JS'
const r = runparallel(['a', 'b', 'c', 'd', 'e', 'f'])
await parallel([() => agent('a', {model: 'sonnet'})]) // parallel() ends the stage
log('build/x/results')
JS
    [ "$status" -eq 0 ]
    [[ "$output" == *"fan-out width 1 ≤ 3 slot(s)"* ]]
    [ "$(grep -c 'cannot be read' <<<"$output")" -eq 0 ]
}

@test "an awk failure in the width check fails the run" {
    mkdir -p "$FP_DATA/bin"
    # Fails only for the width program; the other checks get the real awk.
    cat > "$FP_DATA/bin/awk" <<EOF
#!/usr/bin/env bash
case "\$1" in *width_of*) exit 2 ;; esac
exec "$(command -v awk)" "\$@"
EOF
    chmod +x "$FP_DATA/bin/awk"
    PATH="$FP_DATA/bin:$PATH" width_of_script <<'JS'
await pipeline(['a'], i => agent(i, {model: 'sonnet'}))
log('build/x/results')
JS
    [ "$status" -ne 0 ]
}

# ============================================================================
# Check 7 — read-discipline (broad scope needs a windowed-read directive)
# ============================================================================

@test "broad-scope prompt with no windowed-read directive warns (read-discipline)" {
    f="$(fixture <<'JS'
const x = await agent('Examine all files in Source/Core/src/Ui/ and summarize', {model: 'sonnet'})
log('build/x/results')
JS
)"
    run bash "$SCRIPT" "$f"
    [ "$status" -eq 0 ]
    [[ "$output" == *"broad scope with no windowed-read directive"* ]]
}

@test "broad-scope prompt WITH a windowed-read directive does not warn" {
    f="$(fixture <<'JS'
const x = await agent('Examine Source/Core/src/Ui/ — Grep + offset/limit windowed reads, stay under 40 tool calls', {model: 'sonnet'})
log('build/x/results')
JS
)"
    run bash "$SCRIPT" "$f"
    [ "$status" -eq 0 ]
    [[ "$output" != *"broad scope with no windowed-read directive"* ]]
}

# ============================================================================
# Check 8 — path-hygiene (no bare-basename source file in a prompt)
# ============================================================================

@test "a bare source basename in a prompt warns (path-hygiene)" {
    f="$(fixture <<'JS'
const x = await agent('Read AiErrorRedact.cpp and explain the redaction path', {model: 'sonnet'})
log('build/x/results')
JS
)"
    run bash "$SCRIPT" "$f"
    [ "$status" -eq 0 ]
    [[ "$output" == *"bare source basename"* ]]
}

@test "a path-prefixed source file does not trip path-hygiene" {
    f="$(fixture <<'JS'
const x = await agent('Read Source/Core/src/Tracker/AiErrorRedact.cpp:42 and explain', {model: 'sonnet'})
log('build/x/results')
JS
)"
    run bash "$SCRIPT" "$f"
    [ "$status" -eq 0 ]
    [[ "$output" != *"bare source basename"* ]]
}

# ============================================================================
# Argument handling
# ============================================================================

@test "no workflow-script argument is a usage error (exit 2)" {
    run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [[ "$output" == *"usage:"* ]]
}

@test "a missing workflow-script file is an error (exit 2)" {
    run bash "$SCRIPT" "$FP_DATA/does-not-exist.js"
    [ "$status" -eq 2 ]
    [[ "$output" == *"not found"* ]]
}
