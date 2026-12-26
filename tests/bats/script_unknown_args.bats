#!/usr/bin/env bats
# script_unknown_args.bats — asking a core script for its usage must never run it.
# sort-applied-md.sh once treated `--help` as a normal run and rewrote applied.md under
# a read-only reviewer. Each script here writes, or changes the remote repository, by default.

# Empty until set: teardown deletes it, also when setup skips or fails.
D=""

setup() {
    CORE="$(cd "$BATS_TEST_DIRNAME/../../agents/scripts/core" && pwd)"
    D="$(mktemp -d)"
    export D
    mkdir -p "$D/bin" "$D/docs/self-improvement/categories"
    # Any gh call is a failure: these scripts would change repository settings.
    printf '#!/usr/bin/env bash\necho "$*" >> "%s/gh.log"\nexit 1\n' "$D" > "$D/bin/gh"
    chmod +x "$D/bin/gh"
    export PATH="$D/bin:$PATH"
    git init -q "$D"
    A="$D/docs/self-improvement/categories/applied.md"
    printf '# Applied\n\n- 2020-01-01 · old\n\n- 2026-01-01 · new\n' > "$A"
    export SMATCHET_APPLIED_MD="$A"
    cd "$D"
}

teardown() { rm -rf "$D"; }

@test "--help prints usage and exits 0; unknown or extra arguments exit 2; nothing runs" {
    local before s
    before="$(git hash-object "$A")"
    for s in sort-applied-md rotate-applied-md setup-branch-protection setup-locks-ruleset lock-staleness-sweep develop-tip-required-green; do
        run bash "$CORE/$s.sh" --help
        [ "$status" -eq 0 ] || { echo "$s --help: rc $status: $output"; false; }
        [[ "$output" == "usage: "*"$s.sh"* ]] || { echo "$s: $output"; false; }
        run bash "$CORE/$s.sh" --chekc
        [ "$status" -eq 2 ] || { echo "$s --chekc: rc $status"; false; }
    done
    run bash "$CORE/sort-applied-md.sh" --check extra
    [ "$status" -eq 2 ]
    # Its write mode is a flag, so the case that matters is a second argument after it.
    run bash "$CORE/develop-tip-required-green.sh" --sweep --help
    [ "$status" -eq 2 ]
    [ "$(git hash-object "$A")" = "$before" ]
    [ -z "$(git status --porcelain | grep -v 'bin/\|docs/' || true)" ]
    [ ! -e "$D/gh.log" ]
}

@test "the documented arguments still work" {
    run bash "$CORE/sort-applied-md.sh" --check
    [ "$status" -eq 1 ]
    run bash "$CORE/sort-applied-md.sh"
    [ "$status" -eq 0 ]
    run bash "$CORE/sort-applied-md.sh" --check
    [ "$status" -eq 0 ]
}
