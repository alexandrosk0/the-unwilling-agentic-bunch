#!/usr/bin/env bats
# tests/bats/shell_lint.bats
# ----------------------------------------------------------------------------
# Bats coverage for agents/scripts/core/test-shell-lint.sh.
#
# Plan: docs/design/shell-script-self-review-lint.md. Closes
# docs/self-improvement/categories/process.md 2026-05-28 P1 entry
# "Implementer-side self-review didn't catch real shell-script bugs".
#
# One fixture per rule plus one all-good. Each test asserts the lint fires the
# expected rule id (or doesn't fire at all on known-good). Rule 6 (pipefail
# and head) adds a flagged + two negative fixtures.
#
# Requires: bash, bats, shellcheck (`npm install -g shellcheck`).
# ----------------------------------------------------------------------------

setup() {
    REPO_ROOT="$(git rev-parse --show-toplevel)"
    export REPO_ROOT
    export LINT="$REPO_ROOT/agents/scripts/core/test-shell-lint.sh"
    export FIXTURE_DIR="$REPO_ROOT/tests/fixtures/shell_lint"
}

# ---------- env-gate + missing-binary fallbacks ----------

@test "SMATCHET_SKIP_SHELL_LINT=1 bypasses all checks and exits 0" {
    SMATCHET_SKIP_SHELL_LINT=1 run bash "$LINT" --target "$FIXTURE_DIR/known-bad-1-deps.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Passed: 0  Failed: 0"* ]]
    [[ "$output" == *"SMATCHET_SKIP_SHELL_LINT=1"* ]]
}

@test "shellcheck not on PATH -> warn + exit 0 (matches cppcheck/clang-tidy fallback)" {
    # PATH stripped so `command -v shellcheck` returns non-zero. If /usr/bin
    # still has shellcheck (some Linux distros), skip rather than vacuously
    # pass — the assertion only carries weight when the fallback actually fires.
    PATH=/usr/bin:/bin run bash "$LINT" --target "$FIXTURE_DIR/known-bad-1-deps.sh"
    if [[ "$output" != *"shellcheck not on PATH"* ]]; then
        skip "shellcheck reachable via /usr/bin:/bin — fallback path not exercised on this host"
    fi
    [ "$status" -eq 0 ]
    [[ "$output" == *"Passed: 0  Failed: 0"* ]]
}

# ---------- rule 1: dependency preflight ----------

@test "rule 1 (deps): fires on python use without command -v preflight" {
    run bash "$LINT" --target "$FIXTURE_DIR/known-bad-1-deps.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"SHELL_LINT_DEPS"* ]]
    [[ "$output" == *"python"* ]]
    [[ "$output" == *"Passed: 0  Failed: 1"* ]]
}

@test "rule 1 (deps): many-line unguarded use does not SIGPIPE the gate (exit 141 regression)" {
    # The deps rule's first-line extraction used to be `printf … | head -1`;
    # with a large $real_use (a tool on many lines) head closed the pipe early,
    # SIGPIPE'd printf, and under `set -euo pipefail` the plain assignment
    # returned 141 → the whole gate aborted with exit 141 (CI-only; msys bash
    # ignores SIGPIPE so it passed locally). Force the default SIGPIPE
    # disposition so this reproduces off-msys, and assert a clean finding, not a
    # crash.
    run bash -c "trap - PIPE; exec bash '$LINT' --target '$FIXTURE_DIR/known-bad-1-deps-manylines.sh'"
    [ "$status" -eq 1 ]   # a finding, NEVER 141
    [[ "$output" == *"SHELL_LINT_DEPS"* ]]
    [[ "$output" == *"jq"* ]]
    [[ "$output" == *"Passed: 0  Failed: 1"* ]]
}

@test "rule 5 (flag-parity): long ;;-free case body does not SIGPIPE the gate (exit 141 regression)" {
    # The flag-parity rule scanned a case-branch body with
    # `awk … "$script" | head -10`. awk STREAMS the whole file from the flag
    # line until the first `;;`; a branch whose body runs >10 lines (here >64KB,
    # no early `;;`) keeps awk writing after head closes the pipe → awk SIGPIPE →
    # 141 → set -e aborts the gate. This is the SECOND exit-141 trigger (#995
    # fixed only the deps-rule pipe). Force the default SIGPIPE disposition so it
    # reproduces off-msys, and assert a clean finding, not a crash.
    run bash -c "trap - PIPE; exec bash '$LINT' --target '$FIXTURE_DIR/known-bad-5-parity-manylines.sh'"
    [ "$status" -eq 1 ]   # a finding, NEVER 141
    [[ "$output" == *"SHELL_LINT_FLAG_PARITY"* ]]
    [[ "$output" == *"bigflag"* ]]
    [[ "$output" == *"Passed: 0  Failed: 1"* ]]
}

@test "rule 1 (deps): does NOT fire on graceful '|| fallback' / if-while-condition shapes" {
    # Relaxation lock-in (follow-up to PR #624): tools used with same-line
    # `|| <fallback>` or as an if/while/until condition self-handle a missing
    # tool, so no `command -v` preflight is required and the rule must stay
    # silent. A regression here would re-introduce the 6 false positives that
    # blocked expanding the gate to agents/scripts/.
    run bash "$LINT" --target "$FIXTURE_DIR/known-good-1-deps-graceful.sh"
    [ "$status" -eq 0 ]
    [[ "$output" != *"SHELL_LINT_DEPS"* ]]
    [[ "$output" == *"Passed: 1  Failed: 0"* ]]
}

# ---------- rule 2: shellcheck clean ----------

@test "rule 2 (shellcheck): fires on SC2086 unquoted expansion" {
    run bash "$LINT" --target "$FIXTURE_DIR/known-bad-2-shellcheck.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"SHELL_LINT_SHELLCHECK"* ]]
}

# ---------- rule 3: curl -f ----------

@test "rule 3 (curl -f): fires on curl invocation without -f / --fail" {
    run bash "$LINT" --target "$FIXTURE_DIR/known-bad-3-curl-fail.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"SHELL_LINT_CURL_FAIL"* ]]
}

# ---------- rule 4: sha256 verify ----------

@test "rule 4 (sha256): fires on curl writing to file without sha256 follow-up" {
    run bash "$LINT" --target "$FIXTURE_DIR/known-bad-4-no-sha.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"SHELL_LINT_SHA256"* ]]
}

# ---------- rule 5: flag parity ----------

@test "rule 5 (flag parity): fires on --threshold) with shift 2 but no --threshold=*)" {
    run bash "$LINT" --target "$FIXTURE_DIR/known-bad-5-flag-parity.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"SHELL_LINT_FLAG_PARITY"* ]]
    [[ "$output" == *"--threshold"* ]]
}

# ---------- rule 6: pipefail and | head ----------

@test "rule 6 (pipefail-head): fires on x=\$(cmd | head -5) under pipefail" {
    run bash "$LINT" --target "$FIXTURE_DIR/known-bad-6-pipefail-head.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"SHELL_LINT_PIPEFAIL_HEAD"* ]]
    [[ "$output" == *"Passed: 0  Failed: 1"* ]]
}

@test "rule 6 (pipefail-head): a fixture given by a relative path is still read" {
    cd "$REPO_ROOT"
    run bash "$LINT" --target tests/fixtures/shell_lint/known-bad-6-pipefail-head.sh
    [ "$status" -eq 1 ]
    [[ "$output" == *"SHELL_LINT_PIPEFAIL_HEAD"* ]]
}

@test "rule 6 (pipefail-head): does NOT fire when mitigated with '|| true'" {
    run bash "$LINT" --target "$FIXTURE_DIR/known-good-6-pipefail-head-mitigated.sh"
    [ "$status" -eq 0 ]
    [[ "$output" != *"SHELL_LINT_PIPEFAIL_HEAD"* ]]
    [[ "$output" == *"Passed: 1  Failed: 0"* ]]
}

@test "rule 6 (pipefail-head): does NOT fire when the script does not set pipefail" {
    run bash "$LINT" --target "$FIXTURE_DIR/known-good-6-no-pipefail-head.sh"
    [ "$status" -eq 0 ]
    [[ "$output" != *"SHELL_LINT_PIPEFAIL_HEAD"* ]]
    [[ "$output" == *"Passed: 1  Failed: 0"* ]]
}

# ---------- rule 8: producer | early-break reader (SIGPIPE-141 class) ----------

@test "rule 8 (early-break-pipe): fires on producer | early-break-reader-fn under pipefail" {
    run bash "$LINT" --target "$FIXTURE_DIR/known-bad-8-early-break-pipe.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"SHELL_LINT_EARLY_BREAK_PIPE"* ]]
    [[ "$output" == *"Passed: 0  Failed: 1"* ]]
}

@test "rule 8 (early-break-pipe): silent on full-drain reader + temp-file-fed early-break reader" {
    run bash "$LINT" --target "$FIXTURE_DIR/known-good-8-early-break-pipe.sh"
    [ "$status" -eq 0 ]
    [[ "$output" != *"SHELL_LINT_EARLY_BREAK_PIPE"* ]]
    [[ "$output" == *"Passed: 1  Failed: 0"* ]]
}

# ---------- rule 7: NUL-byte guard ----------

@test "rule 7 (nul-byte): fires on a script containing an embedded NUL byte" {
    # Synthesize the NUL-bearing script at runtime (printf '\0') so the repo never
    # commits a binary fixture. A NUL truncates the script at execution under bash;
    # the guard must flag it as corruption.
    tmp="$(mktemp -d)"
    bad="$tmp/known-bad-7-nul.sh"
    printf '#!/usr/bin/env bash\necho before\0echo after\n' > "$bad"
    run bash "$LINT" --target "$bad"
    rm -rf "$tmp"
    [ "$status" -eq 1 ]
    [[ "$output" == *"SHELL_LINT_NUL_BYTE"* ]]
    [[ "$output" == *"Passed: 0  Failed: 1"* ]]
}

@test "rule 7 (nul-byte): does NOT fire on a clean ASCII script" {
    tmp="$(mktemp -d)"
    good="$tmp/known-good-7-clean.sh"
    printf '#!/usr/bin/env bash\nset -euo pipefail\necho ok\n' > "$good"
    run bash "$LINT" --target "$good"
    rm -rf "$tmp"
    [ "$status" -eq 0 ]
    [[ "$output" != *"SHELL_LINT_NUL_BYTE"* ]]
    [[ "$output" == *"Passed: 1  Failed: 0"* ]]
}

# ---------- rule 9: resolve-only python-interpreter picker ----------

@test "rule 9 (py-probe): fires on the unvalidated loop and EVERY literal probe shape" {
    run bash "$LINT" --target "$FIXTURE_DIR/known-bad-9-py-probe.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"SHELL_LINT_PY_PROBE"* ]]
    # All the sites must be reported, not just whichever runs first: the
    # unvalidated loop probe (shape a, line 14), the if/elif literal chain
    # (lines 20 and 22), the single-candidate hard-require guard (line 28),
    # the exec-VALIDATED literal chain (line 30) — validation does not excuse
    # a literal probe from routing through lib/resolve-py.sh — and the
    # SINGLE-QUOTED literal probe (line 34; CR #2019: `command -v 'python3'`
    # must not slip past the quote handling).
    [[ "$output" == *"known-bad-9-py-probe.sh:14: SHELL_LINT_PY_PROBE"* ]]
    [[ "$output" == *"known-bad-9-py-probe.sh:20: SHELL_LINT_PY_PROBE"* ]]
    [[ "$output" == *"known-bad-9-py-probe.sh:22: SHELL_LINT_PY_PROBE"* ]]
    [[ "$output" == *"known-bad-9-py-probe.sh:28: SHELL_LINT_PY_PROBE"* ]]
    [[ "$output" == *"known-bad-9-py-probe.sh:30: SHELL_LINT_PY_PROBE"* ]]
    [[ "$output" == *"known-bad-9-py-probe.sh:34: SHELL_LINT_PY_PROBE"* ]]
    [[ "$output" == *"Passed: 0  Failed: 1"* ]]
}

@test "rule 9 (py-probe): does NOT fire on the exec-validated variable loop nor the blessed lib usage" {
    run bash "$LINT" --target "$FIXTURE_DIR/known-good-9-py-probe.sh"
    [ "$status" -eq 0 ]
    [[ "$output" != *"SHELL_LINT_PY_PROBE"* ]]
    [[ "$output" == *"Passed: 1  Failed: 0"* ]]
}

@test "rule 9 (py-probe): does NOT fire on lib/resolve-py.sh itself (the blessed home)" {
    run bash "$LINT" --target "$REPO_ROOT/agents/scripts/core/lib/resolve-py.sh"
    [ "$status" -eq 0 ]
    [[ "$output" != *"SHELL_LINT_PY_PROBE"* ]]
}

@test "rule 9 (py-probe): does NOT fire on the canonical in-tree resolver" {
    # assert-code-unchanged.sh validates a DIFFERENT variable than it probes
    # (`_p="$(command -v "$_c")"` … `"$_p" -c ""`). Anchoring the exec-check
    # search to the loop variable would false-positive on the very shape the
    # rule tells everyone to adopt.
    run bash "$LINT" --target "$REPO_ROOT/agents/scripts/core/assert-code-unchanged.sh"
    [ "$status" -eq 0 ]
    [[ "$output" != *"SHELL_LINT_PY_PROBE"* ]]
}

# ---------- rule 10: recursive delete of the environment's own directories ----------

# The fixtures are written here with @ for the dollar sign and ^ for the tilde: spelled out, this suite would
# be a finding itself. Nothing below ever runs them.
wipe_fixture() { # <file> <lines...>
    local file="$1"; shift
    mkdir -p "$(dirname "$file")"
    printf '%s\n' "$@" | tr '@^' '$~' > "$file"
}

@test "rule 10 (env-dir delete): fires on every spelling" {
    local line n=0
    while IFS= read -r line; do
        n=$((n + 1))
        wipe_fixture "$BATS_TEST_TMPDIR/bad-$n.bats" "$line"
        echo "spelling: $line"
        run bash "$LINT" --target "$BATS_TEST_TMPDIR/bad-$n.bats"
        echo "$output"
        [ "$status" -eq 1 ]
        [[ "$output" == *"bad-$n.bats:1: SHELL_LINT_ENV_DIR_DELETE"* ]]
        [[ "$output" == *"Passed: 0  Failed: 1"* ]]
    done <<'EOF'
    rm -rf "@TMP"
rm -rf @TEMP
rm -fr "@{TMPDIR}"
rm -r -f "@HOME"
rm --recursive --force "@{HOME}"
rm -Rf "@{TMP:-}"
rm -rf "@{TMP:-/tmp/x}"
rm -rf "@{SANDBOX:-@TMP}"
rm -rf "@{SANDBOX:-@{TMPDIR}}"
rm -rf "@TMP"/*
rm -rf "@TMP/"
rm -rf -- "@TMP" other
rm "@TMP" -rf
rm -rf "@BATS_TMPDIR"
rm -rf "@{SANDBOX:-@{TMPDIR:-/tmp}}"
rm -rf ^
rm -rf ^/
teardown() { rm -rf "@TMP"; }
[ -n "@{TMP:-}" ] && rm -rf "@TMP"
trap 'rm -rf "@TMP"' EXIT
trap "rm -rf \"\@TMP\"" EXIT
( cd / && /bin/rm -rf @TMP )
EOF
    [ "$n" -eq 22 ]
}

@test "rule 10 (env-dir delete): reads a continued command and CRLF, and names the first line" {
    wipe_fixture "$BATS_TEST_TMPDIR/split.bats" 'true' 'rm -rf \' '    "@TMP"'
    run bash "$LINT" --target "$BATS_TEST_TMPDIR/split.bats"
    [ "$status" -eq 1 ]
    [[ "$output" == *"split.bats:2: SHELL_LINT_ENV_DIR_DELETE"* ]]
    wipe_fixture "$BATS_TEST_TMPDIR/crlf.bats" $'rm -rf "@TMP"\r'
    run bash "$LINT" --target "$BATS_TEST_TMPDIR/crlf.bats"
    [ "$status" -eq 1 ]
}

@test "rule 10 (env-dir delete): does NOT fire on own names, named paths below, plain rm or comments" {
    wipe_fixture "$BATS_TEST_TMPDIR/good.bats" \
        'rm -rf "@SANDBOX"' 'rm -rf "@{SANDBOX:-}"' 'rm -rf "@TMPD" "@MY_TMP" "@TMP_DIR"' \
        'rm -rf "@BATS_TEST_TMPDIR/x"' 'rm -rf "@HOME/.cache/smatchet"' 'rm -rf "@TMP.d"' \
        'rm -f "@TMP"' 'mkdir -p "@TMP"; rm -rf build' '  # rm -rf "@TMP"' \
        'confirm -rf "@TMP"' 'rm -rf build && ls "@HOME"' \
        'rm -rf "@{TMPDIR:-@{TMP:-/tmp}}/smatchet-x"' 'rm -rf ~/.cache/x' 'rm -rf build~'
    run bash "$LINT" --target "$BATS_TEST_TMPDIR/good.bats"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Passed: 1  Failed: 0"* ]]
}

@test "rule 10 (env-dir delete): default run covers bats suites and hooks, also without shellcheck" {
    local tree="$BATS_TEST_TMPDIR/tree" file tool
    mkdir -p "$tree/agents/scripts/core" "$BATS_TEST_TMPDIR/bin"
    cp "$LINT" "$tree/agents/scripts/core/"
    git init -q "$tree"
    for tool in bash awk git find sort dirname; do ln -s "$(command -v "$tool")" "$BATS_TEST_TMPDIR/bin/$tool"; done
    # Outside every root rules 1-9 read, tracked or not.
    # The accented name is one git quotes by default; two hits in a file count once.
    for file in tests/bats/a.bats scripts/git-hooks/pre-push tools/deep/b.sh tests/bats/café.bats; do
        wipe_fixture "$tree/$file" 'rm -rf "@TMP"' 'rm -rf "@TMP"'
    done
    git -C "$tree" add tests
    run bash "$tree/agents/scripts/core/test-shell-lint.sh"
    echo "$output"
    [ "$status" -eq 1 ]
    for file in tests/bats/a.bats scripts/git-hooks/pre-push tools/deep/b.sh tests/bats/café.bats; do
        [[ "$output" == *"$file:1: SHELL_LINT_ENV_DIR_DELETE"* ]]
    done
    [[ "$output" == *"Failed: 4"* ]]
    PATH="$BATS_TEST_TMPDIR/bin" run bash "$tree/agents/scripts/core/test-shell-lint.sh"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"shellcheck not on PATH"* ]]
    [[ "$output" == *"Passed: 0  Failed: 4"* ]]
}

@test "rule 10 (env-dir delete): a tree git cannot list fails instead of passing empty" {
    mkdir -p "$BATS_TEST_TMPDIR/plain/agents/scripts/core"
    cp "$LINT" "$BATS_TEST_TMPDIR/plain/agents/scripts/core/"
    GIT_CEILING_DIRECTORIES="$BATS_TEST_TMPDIR" run bash "$BATS_TEST_TMPDIR/plain/agents/scripts/core/test-shell-lint.sh"
    [ "$status" -ne 0 ]
}

# ---------- rule 11: a bats teardown that turns a skip into a failure, or deletes an inherited path ----------

suite() { # <file> <lines...>
    local file="$1"; shift
    mkdir -p "$(dirname "$file")"
    printf '%s\n' "$@" > "$file"
}

@test "rule 11 (teardown status): fires when the last command is a bare test && command" {
    local line n=0 f="$BATS_TEST_TMPDIR/status.bats"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        suite "$f" 'WORK=""' 'teardown() {' '    true' "$line" '    # a comment is not a command' '' '}'
        run bash "$LINT" --target "$f"
        echo "[$line] -> $output"
        [ "$status" -eq 1 ]
        [[ "$output" == *"status.bats:4: SHELL_LINT_TEARDOWN_STATUS"* ]]
        [[ "$output" == *"Passed: 0  Failed: 1"* ]]
        n=$((n + 1))
    done <<'EOF'
    [ -n "$WORK" ] && rm -rf "$WORK"
    [[ -n "$WORK" ]] && rm -rf "$WORK"
    test -n "$WORK" && rm -rf "$WORK"
    [ -n "$WORK" ] && kill "$WORK" 2>/dev/null
    [ "$WORK" != ";" ] && rm -rf "$WORK"
    [ -n "$WORK" ] && rm -rf "$WORK" # don't; see above
    [ -n "$WORK" ] && { rm -rf "$WORK"; WORK=""; }
EOF
    [ "$n" -eq 7 ]
}

@test "rule 11 (teardown status): reads one-line, teardown_file, continued and CRLF forms" {
    local f="$BATS_TEST_TMPDIR/forms.bats"
    suite "$f" 'WORK=""' 'teardown() { [ -n "$WORK" ] && rm -rf "$WORK"; }'
    run bash "$LINT" --target "$f"
    [[ "$output" == *"forms.bats:2: SHELL_LINT_TEARDOWN_STATUS"* ]]
    suite "$f" 'WORK=""' 'teardown_file() {' '    [ -n "$WORK" ] && \' '        rm -rf "$WORK"' '}'
    run bash "$LINT" --target "$f"
    [[ "$output" == *"forms.bats:3: SHELL_LINT_TEARDOWN_STATUS"* ]]
    suite "$f" 'WORK=""' 'teardown() { rm -f x; [ -n "$WORK" ] && rm -rf "$WORK"; } # clean up'
    run bash "$LINT" --target "$f"
    [[ "$output" == *"forms.bats:2: SHELL_LINT_TEARDOWN_STATUS"* ]]
    suite "$f" $'WORK=""\r' $'teardown() {\r' $'    [ -n "$WORK" ] && rm -rf "$WORK"\r' $'}\r'
    run bash "$LINT" --target "$f"
    [[ "$output" == *"forms.bats:3: SHELL_LINT_TEARDOWN_STATUS"* ]]
}

@test "rule 11 (teardown status): does NOT fire on safe endings or outside teardown" {
    local line n=0 f="$BATS_TEST_TMPDIR/safe.bats"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        suite "$f" 'WORK=""' 'setup() {' '    [ -n "$WORK" ] && true' '}' 'teardown() {' "$line" '}' \
            'helper() {' '    [ -n "$WORK" ] && true' '}'
        run bash "$LINT" --target "$f"
        echo "[$line] -> $output"
        [ "$status" -eq 0 ]
        n=$((n + 1))
    done <<'EOF'
    [ -z "$WORK" ] || rm -rf "$WORK"
    if [ -n "$WORK" ]; then rm -rf "$WORK"; fi
    [ -n "$WORK" ] && rm -rf "$WORK" || true
    [ -n "$WORK" ] && rm -rf "$WORK"; return 0
    [ -n "$WORK" ] && { rm -rf "$WORK"; WORK=""; } || true
    rm -rf "$WORK" "a # b"; [ -z "x # [ y ] && z" ] || true
    rm -rf "$WORK"
EOF
    [ "$n" -eq 7 ]
    suite "$f" 'WORK=""' 'teardown() {' '    [ -n "$WORK" ] && rm -rf "$WORK"' '    return 0' '}'
    run bash "$LINT" --target "$f"
    [ "$status" -eq 0 ]
}

@test "rule 11 (teardown unset): fires on a variable a skipped or failed test never set" {
    local f="$BATS_TEST_TMPDIR/unset.bats" down='teardown() { rm -rf "${WORK:-}" "$SANDBOX"; }'
    # After a skip, only inside a test, only as fixture text, and from its own inherited value.
    suite "$f" 'SANDBOX=""' 'setup() {' '    command -v jq || skip "no jq"' '    WORK="$(mktemp -d)"' '}' "$down"
    run bash "$LINT" --target "$f"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"unset.bats:6: SHELL_LINT_TEARDOWN_UNSET: teardown deletes WORK, "* ]]
    suite "$f" 'SANDBOX=""' "$down" '@test "a" {' '    WORK="$(mktemp -d)"' '}'
    run bash "$LINT" --target "$f"
    [[ "$output" == *"unset.bats:2: SHELL_LINT_TEARDOWN_UNSET"* ]]
    suite "$f" 'SANDBOX=""' "$down" 'cat > x <<EOF' 'WORK=""' 'EOF'
    run bash "$LINT" --target "$f"
    [[ "$output" == *"unset.bats:2: SHELL_LINT_TEARDOWN_UNSET"* ]]
    suite "$f" 'SANDBOX=""' 'WORK="${WORK:-}"' "$down"
    run bash "$LINT" --target "$f"
    [[ "$output" == *"unset.bats:3: SHELL_LINT_TEARDOWN_UNSET"* ]]
    # Reset only after the delete, and set only in a one-line test or helper.
    suite "$f" 'SANDBOX=""' 'teardown() {' '    rm -rf "$WORK"; WORK=""' '    WORK=""' '}'
    run bash "$LINT" --target "$f"
    [[ "$output" == *"unset.bats:3: SHELL_LINT_TEARDOWN_UNSET"* ]]
    suite "$f" 'SANDBOX=""' '@test "a" { true; WORK="$(mktemp -d)"; }' 'mk() { local d; WORK="$(mktemp -d)"; }' "$down"
    run bash "$LINT" --target "$f"
    [[ "$output" == *"unset.bats:4: SHELL_LINT_TEARDOWN_UNSET"* ]]
    # A one-line helper with something after its brace does not swallow the teardown.
    suite "$f" 'SANDBOX=""' 'mk() { true; } 2>/dev/null' 'teardown() {' '    rm -rf "$WORK"' '}'
    run bash "$LINT" --target "$f"
    [[ "$output" == *"unset.bats:4: SHELL_LINT_TEARDOWN_UNSET"* ]]
    # Every name is reported.
    suite "$f" "$down"
    run bash "$LINT" --target "$f"
    [[ "$output" == *"teardown deletes WORK SANDBOX, "* ]]
}

@test "rule 11 (teardown unset): does NOT fire on a variable that always has the suite's own value" {
    local f="$BATS_TEST_TMPDIR/set.bats"
    suite "$f" 'WORK=""' 'export OUT=""' 'setup() {' '    # skip nothing here' '    unset GIT_DIR; FIX="$BATS_TEST_TMPDIR/f"' \
        '    export LOG="$(date)"' '    SANDBOX="$(mktemp -d)"' '    command -v jq || skip "no jq"' '}' \
        'teardown() {' '    local dir="$SANDBOX/x"' \
        '    rm -rf "$WORK" "$OUT" "$SANDBOX" "$FIX" "$LOG" "$dir" "$BATS_TEST_TMPDIR/y"' '    rm -f "$OTHER"' '}'
    run bash "$LINT" --target "$f"
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "rule 11 (teardown unset): fires when a command before the assignment can fail" {
    local first n=0 f="$BATS_TEST_TMPDIR/failed.bats"
    while IFS= read -r first; do
        suite "$f" 'setup() {' "$first" '    WORK="$(mktemp -d)"' '}' 'teardown() {' '    rm -rf "$WORK"' '}'
        run bash "$LINT" --target "$f"
        echo "[$first] -> $output"
        [ "$status" -eq 1 ]
        [[ "$output" == *"failed.bats:6: SHELL_LINT_TEARDOWN_UNSET"* ]]
        n=$((n + 1))
    done <<'EOF'
    ROOT="$(git rev-parse --show-toplevel)"
    ROOT=`git rev-parse --show-toplevel`
    cd "$HOME"
    LC_ALL=C git init -q
    A=1 && false
    export A=1 && cd "$HOME"
    A="${NOPE:?need}"
    if false; then return 1; fi
EOF
    [ "$n" -eq 8 ]
    # Neither gives teardown a value: local ends with setup, W=x cmd is for cmd only.
    for first in 'local WORK="$(mktemp -d)"' 'WORK=x true'; do
        suite "$f" 'setup() {' "    $first" '}' 'teardown() {' '    rm -rf "$WORK"' '}'
        run bash "$LINT" --target "$f"
        echo "[$first] -> $output"
        [[ "$output" == *"failed.bats:5: SHELL_LINT_TEARDOWN_UNSET"* ]]
    done
}

@test "rule 11 (teardown unset): reads setup_file, one-line setup and several assignments on a line" {
    local f="$BATS_TEST_TMPDIR/one.bats"
    suite "$f" 'setup_file() {' '    export OUT="$(mktemp -d)"' '}' 'setup() { NOTE="skip; nothing"; WORK="$(mktemp -d)"; }' \
        'A=""; B=""' 'teardown() {' '    local c="$A" d="$B"' '    E="$WORK/e"' '    rm -rf "$A" "$B" "$c" "$d" "$E" "$WORK"' '}' \
        'teardown_file() { rm -rf "$OUT"; }'
    run bash "$LINT" --target "$f"
    echo "$output"
    [ "$status" -eq 0 ]
    suite "$f" 'setup() { command -v jq || skip "no jq"; WORK="$(mktemp -d)"; }' 'teardown() { rm -rf "$WORK"; }'
    run bash "$LINT" --target "$f"
    [[ "$output" == *"one.bats:2: SHELL_LINT_TEARDOWN_UNSET"* ]]
}

@test "rule 11: heredoc-looking text does not hide the teardown after it" {
    local f="$BATS_TEST_TMPDIR/text.bats"
    suite "$f" '@test "a" {' "    run hook 'cat <<EOF'" '}' 'teardown() {' '    rm -rf "$WORK"' '}'
    run bash "$LINT" --target "$f"
    echo "$output"
    [[ "$output" == *"text.bats:5: SHELL_LINT_TEARDOWN_UNSET"* ]]
}

@test "rule 11: default run reads every suite on its own, also without shellcheck" {
    local tree="$BATS_TEST_TMPDIR/tree11" tool
    mkdir -p "$tree/agents/scripts/core" "$BATS_TEST_TMPDIR/bin11"
    cp "$LINT" "$tree/agents/scripts/core/"
    git init -q "$tree"
    for tool in bash awk git find sort dirname; do ln -s "$(command -v "$tool")" "$BATS_TEST_TMPDIR/bin11/$tool"; done
    # a.bats ends inside a block and starts WORK; neither may reach b.bats or c.bats.
    suite "$tree/tests/bats/a.bats" 'WORK=""' '@test "a" {' '    true' '  }'
    suite "$tree/tests/bats/b.bats" 'teardown() {' '    [ -n "$WORK" ] && rm -rf "$WORK"' '}'
    suite "$tree/tests/bats/c.bats" 'WORK=""' 'teardown() {' '    rm -rf "$WORK"' '}'
    # Not a suite: a shell script may name a function teardown.
    suite "$tree/tools/d.sh" 'teardown() {' '    [ -n "$WORK" ] && rm -rf "$WORK"' '}'
    PATH="$BATS_TEST_TMPDIR/bin11" run bash "$tree/agents/scripts/core/test-shell-lint.sh"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"b.bats:2: SHELL_LINT_TEARDOWN_STATUS"* ]]
    [[ "$output" == *"b.bats:2: SHELL_LINT_TEARDOWN_UNSET"* ]]
    [[ "$output" != *"a.bats"* && "$output" != *"c.bats"* && "$output" != *"d.sh"* ]]
    [[ "$output" == *"Passed: 0  Failed: 1"* ]]
}

# ---------- rules 6 and 12: a pipeline stage that stops reading early, under pipefail ----------

@test "rule 12 premise: under pipefail a real match behind | grep -q fails, a here-string does not" {
    run bash -c 'trap - PIPE; set -o pipefail; seq 1 200000 | grep -q "^1$"'
    [ "$status" -ne 0 ]
    run bash -c 'trap - PIPE; set -o pipefail; grep -q "^1$" <<<"$(seq 1 200000)"'
    [ "$status" -eq 0 ]
}

@test "rule 12 (grep -q): fires on every spelling" {
    local line n=0 f="$BATS_TEST_TMPDIR/quiet.sh"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        suite "$f" 'set -euo pipefail' "$line"
        run bash "$LINT" --target "$f"
        echo "[$line] -> $output"
        [ "$status" -eq 1 ]
        [[ "$output" == *"quiet.sh:2: SHELL_LINT_PIPEFAIL_GREP_Q"* ]]
        n=$((n + 1))
    done <<'LINES'
if echo "$hay" | grep -qF "$needle"; then ok; fi
if printf '%s\n' "$hay" | grep -q "$needle"; then ok; fi
printf '%s' "$hay"|grep -Eiq x && ok
! some_command 2>/dev/null | grep --quiet x || bad
some_command | sort | LC_ALL=C grep -E -q x
some_command | egrep -q x
some_command | command grep -m1 x
some_command |& grep -q x
x="$(if some_command | grep -q x; then echo yes; fi)"
echo "$hay" | grep -q x || fallback
{ echo "a # b"; } | grep -q x # a comment
some_command | /usr/bin/grep -q x
some_command | { grep -q x; }
some_command | env grep -q x
some_command | grep 2>&1 -q x
some_command | env LC_ALL=C grep -q x
some_command | \grep -q x
some_command | sudo grep -q x
case "$1" in -a) if some_command | grep -q x; then ok; fi ;; esac
case "$1" in (a|b) some_command | grep -q x ;; esac
x="$(case "$1" in a|b) some_command | grep -q x ;; esac)"
[[ $(some_command $(other) | grep -m1 x) == x ]]
LINES
    [ "$n" -eq 22 ]
}

@test "rule 12 (grep -q): reads a continued command and names its first line" {
    local f="$BATS_TEST_TMPDIR/continued.sh"
    suite "$f" 'set -uo pipefail' 'if [ -n "$a" ] \' '    && some_command \' '    | grep -q x; then ok; fi' \
        'other_command |' '    grep -q y'
    run bash "$LINT" --target "$f"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"continued.sh:2: SHELL_LINT_PIPEFAIL_GREP_Q"* ]]
    [[ "$output" == *"continued.sh:5: SHELL_LINT_PIPEFAIL_GREP_Q"* ]]
}

@test "rule 12 (grep -q): code after quotes, heredocs and arithmetic shifts is still read" {
    local f="$BATS_TEST_TMPDIR/after.sh"
    suite "$f" 'set -euo pipefail' "awk '" '  /"/ { print }' "' x" 'cat <<EOF' "don't" 'EOF' 'n=$((1 << n))' \
        'v="${v:-it"s"}"' "q=\$'it\\'s'" 'w="${w#\'"'"'}"' 'some_command | grep -q x'
    run bash "$LINT" --target "$f"
    echo "$output"
    [[ "$output" == *"after.sh:12: SHELL_LINT_PIPEFAIL_GREP_Q"* ]]
    [[ "$output" != *"SHELL_LINT_UNREAD"* ]]
}

@test "rule 12 (grep -q): does NOT fire on the safe forms, on text, or before || true" {
    local f="$BATS_TEST_TMPDIR/safe.sh"
    suite "$f" 'set -euo pipefail' \
        'if grep -qF -- "$needle" <<<"$hay"; then ok; fi' \
        'if [ -n "$(some_command | grep x)" ]; then ok; fi' \
        'some_command | grep -c x' \
        'some_command | grep -q x || true' \
        'grep -q x "$file" || grep -q y "$file"' \
        '# some_command | grep -q x' \
        "printf '%s\\n' 'a | grep -q x' > stub" \
        'echo "write a | grep -q x"' \
        'cat > stub <<EOF' 'a | grep -q x' 'EOF' "cat > stub <<'END-OF'" 'a | grep -q x' 'END-OF' \
        'case "$1" in cat|head) ok ;; tail|head|sort) ok ;; (cat|head) ok ;; esac' \
        'if [[ $x =~ ^[[:space:]]*(tail|head)$ ]]; then ok; fi' 'x="$(case "$1" in cat|head) ok ;; esac)"' 'for x in case esac in; do ok; done' 'case=1' 'n=$(( (1 << n) + 1 ))' \
        'some_command | grep -c -- -q'
    run bash "$LINT" --target "$f"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Passed: 1  Failed: 0"* ]]
}

@test "rule 6 (pipefail-head): fires in a quoted, continued and mid-pipeline form, and on a plain command" {
    local f="$BATS_TEST_TMPDIR/head.sh"
    suite "$f" 'set -euo pipefail' 'x="$(some_command | head -1)"' 'y="$(some_command | head -n 1 | tr -d a)"' \
        'z="$(some_command \' '    | head)"' 'some_command | head -5 >&2' 'v="$(some_command | head -1 || true)"' \
        'head -1 "$file"'
    run bash "$LINT" --target "$f"
    echo "$output"
    [ "$status" -eq 1 ]
    local line
    for line in 2 3 4 6; do [[ "$output" == *"head.sh:$line: SHELL_LINT_PIPEFAIL_HEAD"* ]]; done
    [ "$(grep -c SHELL_LINT_PIPEFAIL_HEAD <<<"$output")" -eq 4 ]
}

@test "rule 6 (pipefail-head): a later || that does not read the pipeline is no guard" {
    local line n=0 f="$BATS_TEST_TMPDIR/later.sh"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        suite "$f" 'set -euo pipefail' "$line"
        run bash "$LINT" --target "$f"
        echo "[$line] -> $output"
        [ "$status" -eq 1 ]
        [[ "$output" == *"later.sh:2: SHELL_LINT_PIPEFAIL_HEAD"* ]]
        n=$((n + 1))
    done <<'LINES'
x=$(some_command | head -1); [ -n "$x" ] || exit 1
x=$(some_command | head -1) && ok || bad
if x=$(some_command | head -1); then ok; else bad || worse; fi
x=$(some_command | head -1) || exit 1
x=$(some_command | head -1) || { echo none; exit 3; }
x=$(some_command | head -1 || die none)
x=$(some_command | head -1) || x=""
x=$(some_command | head -1 || echo none)
case "$1" in -a) x="$(some_command | head -1)" ;; esac
x=$(case q in q) some_command ;; esac | head -1)
  local x=$(some_command | sort | head -n 1)
export X=$(some_command | head -c 10)
x=$(a "$(b)" | head)
LINES
    [ "$n" -eq 13 ]
    suite "$f" 'set -euo pipefail' 'x="$(some_command | head -1)" || true' 'some_command | head -1 | sort 2>&1 || true' \
        'some_command | head -1 &>/dev/null || :'
    run bash "$LINT" --target "$f"
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "rules 6 and 12: reads the arms of a case and a substitution spread over lines" {
    local f="$BATS_TEST_TMPDIR/arms.sh"
    suite "$f" 'set -euo pipefail' 'case "$1" in' '    a|head)' '        some_command | grep -q x ;;' '    -b|\' '    head) x="$(some_command | head -1)" ;;' \
        '    @(c|head)|"d") ok ;;' 'esac' 'y="$(' '    some_command | head -1' ')"' 'z="$(some_command \' '    | sort' '  other | head -1)"' \
        'some_command | {' '    grep -q x' '}'
    run bash "$LINT" --target "$f"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"arms.sh:4: SHELL_LINT_PIPEFAIL_GREP_Q"* && "$output" == *"arms.sh:15: SHELL_LINT_PIPEFAIL_GREP_Q"* ]]
    [[ "$output" == *"arms.sh:5: SHELL_LINT_PIPEFAIL_HEAD"* && "$output" == *"arms.sh:10: SHELL_LINT_PIPEFAIL_HEAD"* ]]
    [[ "$output" == *"arms.sh:14: SHELL_LINT_PIPEFAIL_HEAD"* ]]
    [ "$(grep -c SHELL_LINT_ <<<"$output")" -eq 5 ]
}

@test "rules 6 and 12: reads the line after a heredoc start that a backslash continues" {
    local f="$BATS_TEST_TMPDIR/heredoc.sh"
    suite "$f" 'set -euo pipefail' 'cat <<EOF \' '    | grep -q x' 'text' 'EOF'
    run bash "$LINT" --target "$f"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"heredoc.sh:2: SHELL_LINT_PIPEFAIL_GREP_Q"* ]]
}

@test "rules 6 and 12: only under pipefail, which a sourced library takes from its caller" {
    local dir="$BATS_TEST_TMPDIR/pf"
    suite "$dir/plain.sh" 'set -eu' 'some_command | grep -q x'
    run bash "$LINT" --target "$dir/plain.sh"
    [ "$status" -eq 0 ]
    suite "$dir/lib/plain.sh" 'some_command | grep -q x'
    run bash "$LINT" --target "$dir/lib/plain.sh"
    [[ "$output" == *"lib/plain.sh:1: SHELL_LINT_PIPEFAIL_GREP_Q"* ]]
    suite "$dir/long.sh" 'set +e -u -o pipefail' 'some_command | grep -q x'
    run bash "$LINT" --target "$dir/long.sh"
    [[ "$output" == *"long.sh:2: SHELL_LINT_PIPEFAIL_GREP_Q"* ]]
    local header
    for header in 'set -Eeuo pipefail' 'set -eEuo pipefail' 'shopt -so pipefail' '#!/bin/bash -euo pipefail'; do
        suite "$dir/header.sh" "$header" 'some_command | grep -q x'
        run bash "$LINT" --target "$dir/header.sh"
        echo "[$header] -> $output"
        [[ "$output" == *"header.sh:2: SHELL_LINT_PIPEFAIL_GREP_Q"* ]]
    done
    suite "$dir/a.bats" '@test "a" {' '    some_command | grep -q x' '}'
    run bash "$LINT" --target "$dir/a.bats"
    [ "$status" -eq 0 ]
    suite "$dir/b.bats" 'set -o pipefail' '@test "a" {' '    some_command | grep -q x' '}'
    run bash "$LINT" --target "$dir/b.bats"
    [[ "$output" == *"b.bats:3: SHELL_LINT_PIPEFAIL_GREP_Q"* ]]
}

@test "rules 6 and 12: text the lint cannot follow is a finding, not a silent pass" {
    local f="$BATS_TEST_TMPDIR/lost.sh"
    suite "$f" 'set -euo pipefail' 'cat <<EOF' 'some_command | grep -q x'
    run bash "$LINT" --target "$f"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"lost.sh:2: SHELL_LINT_UNREAD"* ]]
    suite "$f" 'set -euo pipefail' 'case x in' 'a) ok ;;'
    run bash "$LINT" --target "$f"
    [ "$status" -eq 1 ]
    [[ "$output" == *"SHELL_LINT_UNREAD"* ]]
    suite "$f" 'set -euo pipefail' 'if [[ -n $a &&' 'ok' 'some_command | grep -q x'
    run bash "$LINT" --target "$f"
    [ "$status" -eq 1 ]
    [[ "$output" == *"SHELL_LINT_UNREAD"* ]]
}

@test "rule 12 (grep -q): a [[ ]] or a nested heredoc does not hide what follows" {
    local line n=0 f="$BATS_TEST_TMPDIR/hide.sh"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        suite "$f" 'set -euo pipefail' "$line" 'some_command | grep -q x'
        run bash "$LINT" --target "$f"
        echo "[$line] -> $output"
        [[ "$output" == *"hide.sh:3: SHELL_LINT_PIPEFAIL_GREP_Q"* ]]
        [[ "$output" != *"SHELL_LINT_UNREAD"* ]]
        n=$((n + 1))
    done <<'LINES'
[[ ( -n $a || -n $b )]] || c
echo [[ a
[[ a == b ]]
if [[ $a =~ [[:space:]] ]]; then b; fi
LINES
    [ "$n" -eq 4 ]
    suite "$f" 'set -euo pipefail' '( ( cat <<E' '[[ x' 'E' 'some_command | grep -q x' ') )'
    run bash "$LINT" --target "$f"
    echo "$output"
    [[ "$output" == *"hide.sh:5: SHELL_LINT_PIPEFAIL_GREP_Q"* ]]
}

@test "rule 12 (grep -q): a planted pipe at the end of every real script is found" {
    # A lexer that loses its place goes quiet. Real scripts hold every quote, heredoc and
    # case shape in use, so a pipe added after the last line of each must be reported.
    local dir="$BATS_TEST_TMPDIR/planted" file n=0
    mkdir -p "$dir"
    sed -n '/^scan_early_close() {$/,/^}$/p' "$LINT" > "$dir/scan.bash"
    # shellcheck disable=SC1091
    . "$dir/scan.bash"
    while IFS= read -r file; do
        n=$((n + 1))
        { echo 'set -o pipefail'; cat "$REPO_ROOT/$file"; printf '\n%s\n' 'some_command | grep -q planted'; } > "$dir/$n.sh"
        wc -l < "$dir/$n.sh" | tr -d ' ' | sed "s|\$|:$dir/$n.sh:QUIET|" >> "$dir/want"
    done < <(git -C "$REPO_ROOT" ls-files -- 'agents/*.sh' 'docs/*.sh' 'scripts/*.sh')
    [ "$n" -gt 200 ]
    scan_early_close "$dir"/*.sh | sort > "$dir/got"
    # A script without pipefail may have pipes of its own; what counts is that none is missing.
    sort "$dir/want" | comm -23 - "$dir/got" > "$dir/missing"
    cat "$dir/missing"
    [ ! -s "$dir/missing" ]
    run grep LOST "$dir/got"
    [ "$status" -eq 1 ]
}

@test "rules 6 and 12: default run reads every script outside the fixtures, also without shellcheck" {
    local tree="$BATS_TEST_TMPDIR/tree12" tool file
    mkdir -p "$tree/agents/scripts/core" "$BATS_TEST_TMPDIR/bin12"
    cp "$LINT" "$tree/agents/scripts/core/"
    git init -q "$tree"
    for tool in bash awk git find sort dirname; do ln -s "$(command -v "$tool")" "$BATS_TEST_TMPDIR/bin12/$tool"; done
    for file in tools/deep/b.sh scripts/git-hooks/pre-push tests/fixtures/planted.sh; do
        suite "$tree/$file" 'set -euo pipefail' '. "$here/shared.sh"' 'some_command | grep -q x'
    done
    suite "$tree/scripts/git-hooks/commit-msg" 'set -euo pipefail' '# shellcheck source=tools/by-name.sh' '. "$LIB"'
    suite "$tree/tools/by-name.sh" '. "$here/nested.sh"' 'ok'
    suite "$tree/tools/nested.sh" 'some_command | grep -q x'
    # Neither sets pipefail; only the first one is sourced by a script that does.
    suite "$tree/tools/shared.sh" 'some_command | grep -q x'
    suite "$tree/tools/alone.sh" 'some_command | grep -q x'
    PATH="$BATS_TEST_TMPDIR/bin12" run bash "$tree/agents/scripts/core/test-shell-lint.sh"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"tools/deep/b.sh:3: SHELL_LINT_PIPEFAIL_GREP_Q"* ]]
    [[ "$output" == *"scripts/git-hooks/pre-push:3: SHELL_LINT_PIPEFAIL_GREP_Q"* ]]
    [[ "$output" == *"tools/shared.sh:1: SHELL_LINT_PIPEFAIL_GREP_Q"* ]]
    [[ "$output" == *"tools/nested.sh:1: SHELL_LINT_PIPEFAIL_GREP_Q"* ]]
    [[ "$output" != *"planted.sh"* && "$output" != *"alone.sh"* ]]
}

# ---------- known-good: all rules clean ----------

@test "known-good fixture passes all 12 rules" {
    run bash "$LINT" --target "$FIXTURE_DIR/known-good.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Passed: 1  Failed: 0"* ]]
}

# ---------- self-lint: the lint script lints itself ----------

@test "test-shell-lint.sh lints itself clean (eat your own dogfood)" {
    run bash "$LINT" --target "$LINT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Passed: 1  Failed: 0"* ]]
}

# ---------- scope coverage: --list-targets includes the new dirs ----------

@test "default target set covers scripts/mobile (recursive) and docs/harness hooks" {
    # Guards the scope extension: a regression that reverts the target
    # derivation back to the flat maxdepth-1 set would silently drop the
    # mobile build helpers (nested under openssl/) and the per-harness guard
    # scripts from the required Shell-lint gate. Path-prefix asserts (not exact
    # filenames) so individual script renames don't break this.
    run bash "$LINT" --list-targets
    [ "$status" -eq 0 ]
    [[ "$output" == *"docs/harness/"*"/hooks/"* ]]
    # scripts/mobile/ is the consuming product's; the standalone agent layer has
    # none. Keyed on Source/, not on scripts/mobile itself, so a host-side move of
    # the mobile helpers out of the lint scope still fails here.
    if [ -d "$REPO_ROOT/Source" ]; then
        [[ "$output" == *"scripts/mobile/"* ]]
    fi
}

@test "default target set covers agents/scripts/core/lib (sourced libraries)" {
    # ci-check-resolve.sh (the shared name->workflow resolution map) lives one
    # level down in lib/; a regression reverting to the flat maxdepth-1 set would
    # silently drop it from the required Shell-lint gate.
    run bash "$LINT" --list-targets
    [ "$status" -eq 0 ]
    [[ "$output" == *"agents/scripts/core/lib/"* ]]
}

@test "default target set covers agents/scripts/project/lint-rules.d (sourced rule modules)" {
    # test-lint-rules.sh sources its per-rule-family modules from lint-rules.d/;
    # a regression reverting to the flat maxdepth-1 set would silently drop the
    # strict-zone rule scanners from the required Shell-lint gate.
    run bash "$LINT" --list-targets
    [ "$status" -eq 0 ]
    [[ "$output" == *"agents/scripts/project/lint-rules.d/"* ]]
}
