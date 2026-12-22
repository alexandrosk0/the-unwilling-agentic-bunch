#!/usr/bin/env bats
# Coverage for agents/scripts/core/bats_inert_audit.py and its gate wrapper.

setup() {
    CORE="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)/agents/scripts/core"
    # shellcheck source=agents/scripts/core/lib/resolve-py.sh
    . "$CORE/lib/resolve-py.sh"
    PY="$(resolve_py)" || skip "no working python interpreter"
    F="$BATS_TEST_TMPDIR/x.bats"
}

# _case <body lines> — one @test named "t" holding stdin as its body.
_case() {
    { echo '@test "t" {'; cat; echo '}'; } > "$F"
    run "$PY" "$CORE/bats_inert_audit.py" "$F"
}

# _file — write stdin to $F, `TEST` at a line start standing for `@test`: bats
# rewrites a literal `@test` line of this file even inside a heredoc.
_file() { sed 's/^TEST /@test /' > "$F"; }

@test "a leading ! that is not the last command is flagged, with its line" {
    _case <<'B'
    ! grep -q x file
    rm -f file
B
    [ "$status" -eq 1 ]
    [[ "$output" == *"x.bats:2: a leading \`!\`"* ]]
}

@test "a [ ] && [ ] chain that is not the last command is flagged, over a line break too" {
    _case <<'B'
    [ "$status" -eq 0 ] && [ -z "$output" ]
    [[ "$a" == "x && y" ]] &&
        [[ "$b" == z ]]
    true
B
    [ "$status" -eq 1 ]
    [[ "$output" == *"x.bats:2: only the last test"* ]]
    [[ "$output" == *"x.bats:3: only the last test"* ]]
}

@test "the working forms are not flagged" {
    _case <<'B'
    run ! grep -q x file
    ! grep -q x file || false
    [ "$a" = 1 ] && [ "$b" = 2 ] || false
    { ! grep -q x file; } || false
    { [ "$a" = 1 ] && [ "$b" = 2 ]; } || false
    chk() {
        ! grep -q "$1" file
    }
    chk y
    [ "$a" = 1 ]
    [ "$b" = 2 ]
    [ -f file ] && rm -f file
    if [ -f a ] && [ -f b ]; then echo x; fi
    ! grep -q last file
B
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "text inside a heredoc, a multi-line quote or a helper is not a statement of the test" {
    _file <<'OUTER'
helper() {
    ! grep -q x file
    true
}
TEST "t" {
    cat > s.sh <<'B'
! grep -q x file
}
B
    printf '%s' '
! grep -q x file
'
    true
}
OUTER
    run "$PY" "$CORE/bats_inert_audit.py" "$F"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "the last command of a test is still found after a heredoc that holds a brace" {
    _file <<'OUTER'
TEST "t" {
    cat > s.sh <<-B
	}
	B
    ! grep -q x file
    true
}
OUTER
    run "$PY" "$CORE/bats_inert_audit.py" "$F"
    [ "$status" -eq 1 ]
    [[ "$output" == *"x.bats:5:"* ]]
}

@test "the premise holds: bats passes a mid-test ! that should fail" {
    printf '@test "t" {\n    ! true\n    true\n}\n' > "$F"
    run bats "$F"
    [ "$status" -eq 0 ]
}

@test "the gate reads changed files by default and every file with --all" {
    W="$BATS_TEST_TMPDIR/repo"
    mkdir -p "$W/tests/bats"
    git -C "$W" init -q -b develop
    printf '@test "old" {\n    ! true\n    true\n}\n' > "$W/tests/bats/old.bats"
    git -C "$W" add -A
    git -C "$W" -c user.email=t@t -c user.name=t commit -qm seed
    gate() { SMATCHET_PROJECT_ROOT_OVERRIDE=1 PROJECT_ROOT="$W" BATS_INERT_BASE=HEAD bash "$CORE/test-bats-inert.sh" "$@"; }
    run gate
    [ "$status" -eq 0 ]
    [[ "$output" == *"no changed bats file"* ]]
    run gate --all
    [ "$status" -eq 1 ]
    [[ "$output" == *"tests/bats/old.bats:2:"* ]]
    printf '@test "new" {\n    ! true\n    true\n}\n' > "$W/tests/bats/new.bats"
    run gate
    [ "$status" -eq 1 ]
    [[ "$output" == *"tests/bats/new.bats:2:"* ]]
    [[ "$output" != *"old.bats"* ]]
}

@test "this repo's own suites hold no inert assertion" {
    cd "$CORE/../../.."
    run "$PY" "$CORE/bats_inert_audit.py" tests/bats/*.bats
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "a test after awkward quoting is still read" {
    _file <<'OUTER'
TEST "ansi quote" {
    x=$'it\'s'
}
TEST "nested quotes" {
    x="$(printf '%s' "a \"b' }" "$(echo "c")")"
    y="$(cat <<B
it's
B
)"
}
TEST "shift, not a heredoc" {
    x=$((1 << n)); (( x << 2 ))
}
TEST "t" {
    ! grep -q x file
    true
}
OUTER
    run "$PY" "$CORE/bats_inert_audit.py" "$F"
    [ "$status" -eq 1 ]
    [ "${#lines[@]}" -eq 1 ]
    [[ "$output" == *"x.bats:15: a leading"* ]]
}

@test "a body whose quoting never closes is reported, and the next test is still read" {
    _file <<'OUTER'
TEST "unclosed" {
    x='
}
TEST "t" {
    ! grep -q x file
    true
}
OUTER
    run "$PY" "$CORE/bats_inert_audit.py" "$F"
    [ "$status" -eq 1 ]
    [[ "${lines[0]}" == *"x.bats:4: cannot follow the quoting"* ]]
    [[ "${lines[1]}" == *"x.bats:5: a leading"* ]]
}

@test "an assertion in a loop is flagged even when the loop ends the test" {
    _case <<'B'
    for f in a b; do ! grep -q x "$f"; done
B
    [ "$status" -eq 1 ]
    _case <<'B'
    for f in a b; do
        [ -f "$f" ] && [ -s "$f" ]
    done
B
    [ "$status" -eq 1 ]
    [[ "$output" == *"x.bats:3: only the last test"* ]]
    _case <<'B'
    if [ -f a ]; then ! grep -q x a; fi
B
    [ "$status" -eq 0 ]
}
