#!/usr/bin/env bats
# open_pr_overlap.bats — agents/scripts/core/open-pr-overlap.sh, the WARN a plan-lock
# claim prints for open PRs that already edit the claimed files. `gh` is a stub that
# serves $D/prs and $D/files_<n>, already in the shape the script's --jq yields.

# Empty until set: teardown deletes it, also when setup skips or fails.
D=""

setup() {
    CORE="$(cd "$BATS_TEST_DIRNAME/../../agents/scripts/core" && pwd)"
    D="$(mktemp -d)"
    export D CORE
    mkdir -p "$D/bin"
    cat > "$D/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$2" >> "$D/gh.log"
case "$2" in
    repos/o/r/pulls/*/files*page=1) n="${2#repos/o/r/pulls/}"; head -n 100 "$D/files_${n%%/*}" ;;
    repos/o/r/pulls/*/files*page=2) n="${2#repos/o/r/pulls/}"; tail -n +101 "$D/files_${n%%/*}" ;;
    repos/o/r/pulls\?*) cat "$D/prs" ;;
    *) exit 1 ;;
esac
STUB
    chmod +x "$D/bin/gh"
    export PATH="$D/bin:$PATH"
    printf 'Source/a.cpp\nSource/dir/\n' > "$D/ws"
    unset LOCK_PR_OVERLAP LOCK_PR_OVERLAP_MAX LOCK_PR_OVERLAP_SECS
}

teardown() { rm -rf "$D"; }

overlap() { run bash "$CORE/open-pr-overlap.sh" "$D/ws" mine "${1:-https://github.com/o/r.git}"; }

@test "an open PR editing a claimed file or directory is named with its overlapping paths" {
    printf '7|o/r|feat/x\n8|o/r|feat/y\n' > "$D/prs"
    printf 'Source/a.cpp\nSource/dir/b.cpp\nother.md\n' > "$D/files_7"
    printf 'Source/a.cpp.bak\nSource/dirty.cpp\n' > "$D/files_8"
    overlap
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARN: open PR #7 (feat/x)"*"Source/a.cpp"*"Source/dir/b.cpp"* ]]
    [[ "$output" != *"other.md"* ]]
    [[ "$output" != *"#8"* ]]
}

@test "a disjoint PR, and the claiming branch's own PR, print nothing" {
    printf '7|o/r|feat/x\n9|O/R|mine\n' > "$D/prs"
    echo other.md > "$D/files_7"
    echo Source/a.cpp > "$D/files_9"
    overlap
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "a fork's PR from a same-named branch is still named" {
    echo '9|fork/r|mine' > "$D/prs"
    echo Source/a.cpp > "$D/files_9"
    overlap
    [[ "$output" == *"PR #9 (mine)"* ]]
}

@test "every remote URL form resolves; a non-GitHub remote says not checked" {
    : > "$D/prs"
    for u in https://github.com/o/r https://x:y@github.com/o/r.git git@github.com:o/r.git ssh://git@github.com/o/r.git; do
        overlap "$u"
        [ -z "$output" ] || { echo "$u: $output"; false; }
    done
    [ "$(wc -l < "$D/gh.log")" -eq 4 ]
    overlap /srv/bare.git
    [ "$status" -eq 0 ]
    [[ "$output" == *"not checked"* ]]
}

@test "a failed lookup says so and exits 0; LOCK_PR_OVERLAP=off makes no request" {
    overlap                                   # no $D/prs: the stub's cat fails
    [ "$status" -eq 0 ]
    [[ "$output" == *"not checked for overlap"* ]]
    echo '7|o/r|feat/x' > "$D/prs"            # listed, but its file list fails
    overlap
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #7 not fully checked"* ]]
    rm "$D/gh.log"
    LOCK_PR_OVERLAP=off overlap
    [ -z "$output" ]
    [ ! -e "$D/gh.log" ]
}

@test "a file past the PR's first hundred, and the old name of a renamed one, are matched" {
    printf '7|o/r|feat/x\n8|o/r|feat/y\n' > "$D/prs"
    { seq 100; echo Source/a.cpp; } > "$D/files_7"
    printf 'moved.cpp\tSource/dir/old.cpp\n' > "$D/files_8"
    printf 'Source\\a.cpp  \r\n./Source/dir/\n' > "$D/ws"
    overlap
    [[ "$output" == *"PR #7"*"Source/a.cpp"*"PR #8"*"Source/dir/old.cpp"* ]]
}

@test "a stalled request ends at the time budget and says so" {
    command -v timeout >/dev/null 2>&1 || skip "no timeout"
    printf '#!/usr/bin/env bash\nexec sleep 60\n' > "$D/bin/gh"
    LOCK_PR_OVERLAP_SECS=1 overlap
    [ "$status" -eq 0 ]
    [[ "$output" == *"not checked for overlap"* ]]
    [ "$SECONDS" -lt 30 ]
}

@test "LOCK_PR_OVERLAP_MAX bounds the requests and says so" {
    printf '7|o/r|a\n8|o/r|b\n' > "$D/prs"
    echo x > "$D/files_7"
    LOCK_PR_OVERLAP_MAX=1 overlap
    [[ "$output" == *"newest 1 open PRs only"* ]]
    [ "$(wc -l < "$D/gh.log")" -eq 2 ]
}

@test "lock-claim.sh runs it after a claim and still succeeds" {
    git init -q --bare "$D/bare.git"
    git init -q "$D/clone"
    git -C "$D/clone" config user.email t@t
    git -C "$D/clone" config user.name t
    # GitHub URL for the lookup, the local bare repository for the push.
    git -C "$D/clone" remote add origin https://github.com/o/r.git
    git -C "$D/clone" config "url.$D/bare.git.insteadOf" https://github.com/o/r.git
    echo '7|o/r|feat/x' > "$D/prs"
    echo Source/a.cpp > "$D/files_7"
    cd "$D/clone"
    SMATCHET_LOCK_BACKEND=git-ref SMATCHET_LOCK_BYPASS_REPO_CHECK=1 LOCK_BRANCH=mine run bash "$CORE/lock-claim.sh" my-slug "$D/ws"
    [ "$status" -eq 0 ]
    [[ "$output" == *"claimed at"*"WARN: open PR #7"* ]]
}
