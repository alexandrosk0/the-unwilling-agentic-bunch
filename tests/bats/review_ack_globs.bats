#!/usr/bin/env bats
# review_ack_globs.bats — the path set RA_CPP_GLOBS (agents/scripts/core/lib/review-ack.sh)
# hands the review fingerprint, checked with the library ALONE.
#
# review_ack_gate.bats covers the same globs end to end, but it copies the host's
# pre-commit hook, so the standalone layer CI skips it (LAYER_HOST_SUT_RE in
# scripts/dev/test-all.sh). This suite copies only the lib, so the glob contract
# is also enforced where the lib itself is edited.
#
# The contract: an Unreal plugin's own <plugin>/Source/** C++ is fingerprinted;
# its <plugin>/ThirdParty/** (packaged copies + vendored headers) is not.

EMPTY_FP=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
UP=Source/UnrealPlugins/P/Source/P/Private/UP.cpp
UT=Source/UnrealPlugins/P/ThirdParty/X/include/T.h

setup() {
    LAYER="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    REPO_TMP="$(mktemp -d)"
    export REPO_TMP
    git init --quiet -b develop "$REPO_TMP"
    git -C "$REPO_TMP" config user.email t@t
    git -C "$REPO_TMP" config user.name t
    mkdir -p "$REPO_TMP/agents/scripts/core/lib" \
        "$REPO_TMP/Source/UnrealPlugins/P/Source/P/Private" \
        "$REPO_TMP/Source/UnrealPlugins/P/ThirdParty/X/include"
    cp "$LAYER/agents/scripts/core/lib/review-ack.sh" "$REPO_TMP/agents/scripts/core/lib/review-ack.sh"
    echo "// base" > "$REPO_TMP/$UP"
    echo "// base" > "$REPO_TMP/$UT"
    git -C "$REPO_TMP" add -A
    git -C "$REPO_TMP" commit --quiet -m base
}

teardown() {
    rm -rf "${REPO_TMP:-}"
}

staged_fp() {
    (cd "$REPO_TMP" && . agents/scripts/core/lib/review-ack.sh && ra_fingerprint staged)
}

stage_line() {  # <path>
    echo "int fn() { return 1; }" >> "$REPO_TMP/$1"
    git -C "$REPO_TMP" add "$1"
}

@test "the fingerprint covers an Unreal plugin's own Source tree" {
    stage_line "$UP"
    run staged_fp
    [ "$status" -eq 0 ]
    [[ "$output" =~ ^[0-9a-f]{64}$ ]]
    [ "$output" != "$EMPTY_FP" ]
}

@test "an Unreal plugin's ThirdParty headers stay out of the fingerprint" {
    stage_line "$UT"
    run staged_fp
    [ "$status" -eq 0 ]
    [ "$output" = "$EMPTY_FP" ]
}
