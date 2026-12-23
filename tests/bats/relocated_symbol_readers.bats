#!/usr/bin/env bats
# relocated-symbol-readers.py lists the unchanged files that name a script a definition moved out of.

setup() {
    TOOL="$(git rev-parse --show-toplevel)/agents/scripts/core/relocated-symbol-readers.py"
    cd "$BATS_TEST_TMPDIR" || return 1
    git init -q -b develop .
    git config user.email t@t
    git config user.name t
    mkdir -p lib tests docs/adr
    printf '%s\n' 'ALLOWLIST_RE="x"' 'load_all() {' '  LOCAL_ONE=1' '}' 'stay() { :; }' > gates.sh
    echo 'grep ALLOWLIST_RE gates.sh' > tests/guard.bats
    echo 'cp gates.sh "$fixture/"' > tests/fixture.bats
    echo 'bash merge-gates.sh' > tests/other.bats
    echo 'gates.sh holds the list' > docs/adr/1.md
    git add -A
    git commit -qm seed
    git checkout -qb work
}

@test "a moved constant and function name every unchanged reader of the old file" {
    printf '%s\n' 'stay() { :; }' > gates.sh
    printf '%s\n' 'ALLOWLIST_RE="x"' 'load_all() {' '  LOCAL_ONE=1' '}' > lib/common.sh
    git add -A
    git commit -qm split
    run python3 "$TOOL" --base develop
    [ "$status" -eq 0 ]
    [[ "$output" == *"moved out of gates.sh into lib/common.sh: ALLOWLIST_RE, load_all"* ]]
    [[ "$output" == *"tests/guard.bats:1"* ]]
    [[ "$output" == *"tests/fixture.bats:1"* ]]
    # Another file's name, a historical record, and a function-local assignment stay out.
    [[ "$output" != *"tests/other.bats"* ]]
    [[ "$output" != *"docs/adr"* ]]
    [[ "$output" != *"LOCAL_ONE"* ]]
}

@test "a reader updated in the same diff is not listed" {
    printf '%s\n' 'load_all() {' '  LOCAL_ONE=1' '}' 'stay() { :; }' > gates.sh
    echo 'ALLOWLIST_RE="x"' > lib/common.sh
    echo 'grep ALLOWLIST_RE lib/common.sh # not gates.sh' > tests/guard.bats
    git add -A
    git commit -qm split
    run python3 "$TOOL" --base develop
    [ "$status" -eq 0 ]
    [[ "$output" == *"tests/fixture.bats:1"* ]]
    [[ "$output" != *"tests/guard.bats"* ]]
}

@test "an edit in place, or a plain deletion, is not a move" {
    printf '%s\n' 'ALLOWLIST_RE="y"' 'load_all() {' '}' > gates.sh
    git commit -qam edit
    run python3 "$TOOL" --base develop
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "an unknown base is an error, not a clean result" {
    run python3 "$TOOL" --base no-such-ref
    [ "$status" -eq 2 ]
    [[ "$output" == *"relocated-symbol-readers:"* ]]
}

@test "Python importers are readers, an un-added new file counts, and git's prefix config does not hide a move" {
    printf '%s\n' 'def helper():' '    pass' > mod.py
    echo 'from mod import helper' > uses.py
    echo 'import model' > other.py
    git add -A
    git commit -qm python
    git branch -f develop
    git config diff.noprefix true
    git config color.ui always
    git init -q nested
    git -C nested -c user.email=t@t -c user.name=t commit -q --allow-empty -m x
    ln -s nowhere dangling
    : > mod.py
    printf '%s\n' 'def helper():' '    pass' > new_mod.py
    run python3 "$TOOL" --base develop
    [ "$status" -eq 0 ]
    [[ "$output" == *"moved out of mod.py into new_mod.py: helper"* ]]
    [[ "$output" == *"uses.py:1"* ]]
    [[ "$output" != *"other.py"* ]]
}

@test "a name every script defines for itself is not a move" {
    printf '%s\n' 'main() { :; }' > old.sh
    git add -A
    git commit -qm old
    git branch -f develop
    git rm -q old.sh
    printf '%s\n' 'main() { :; }' > unrelated.sh
    echo 'bash old.sh' > tests/caller.bats
    git add -A
    git commit -qm swap
    run python3 "$TOOL" --base develop
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}
