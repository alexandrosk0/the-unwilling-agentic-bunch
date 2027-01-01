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
MB=Source/Mobile/Android/M.cpp
UT=Source/UnrealPlugins/P/ThirdParty/X/include/T.h

# Empty until set: teardown deletes it, also when setup skips or fails.
REPO_TMP=""

setup() {
    LAYER="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    REPO_TMP="$(mktemp -d)"
    export REPO_TMP
    git init --quiet -b develop "$REPO_TMP"
    git -C "$REPO_TMP" config user.email t@t
    git -C "$REPO_TMP" config user.name t
    mkdir -p "$REPO_TMP/agents/scripts/core/lib" \
        "$REPO_TMP/Source/Mobile/Android" \
        "$REPO_TMP/Source/UnrealPlugins/P/Source/P/Private" \
        "$REPO_TMP/Source/UnrealPlugins/P/ThirdParty/X/include"
    cp "$LAYER/agents/scripts/core/lib/review-ack.sh" "$REPO_TMP/agents/scripts/core/lib/review-ack.sh"
    echo "// base" > "$REPO_TMP/$UP"
    echo "// base" > "$REPO_TMP/$MB"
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

@test "the fingerprint covers the mobile tree" {
    stage_line "$MB"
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

# ---------- the fingerprint also covers the review-enforcement surface ----------

@test "an edit to a gate script, a workflow or the layer pointer changes the fingerprint" {
    stage_line "$UP"
    local before after p
    before="$(staged_fp)"
    for p in scripts/dev/gate.sh scripts/ci/run.sh scripts/publish/approved.json \
             .github/workflows/w.yml agents/scripts/core/g.sh project.config.json; do
        mkdir -p "$(dirname "$REPO_TMP/$p")"
        echo x > "$REPO_TMP/$p"; git -C "$REPO_TMP" add "$p"
        after="$(staged_fp)"
        [ "$after" != "$before" ] || { echo "$p left the fingerprint unchanged"; false; }
        before="$after"
    done
    git -C "$REPO_TMP" update-index --add --cacheinfo "160000,$(git -C "$REPO_TMP" rev-parse HEAD),agent-layer"
    [ "$(staged_fp)" != "$before" ]
}

# branch_fp — the branch-mode fingerprint against the base commit.
branch_fp() {
    (cd "$REPO_TMP" && . agents/scripts/core/lib/review-ack.sh && ra_fingerprint branch base-ref)
}

@test "branch mode: an unstaged gate-script edit changes the fingerprint; committing it does not" {
    git -C "$REPO_TMP" branch base-ref
    stage_line "$UP"
    git -C "$REPO_TMP" commit --quiet -m cpp
    local reviewed edited; reviewed="$(branch_fp)"
    echo "# edit" >> "$REPO_TMP/agents/scripts/core/lib/review-ack.sh"
    edited="$(branch_fp)"
    [ "$edited" != "$reviewed" ]
    git -C "$REPO_TMP" commit --quiet -am edit
    [ "$(branch_fp)" = "$edited" ]
}

@test "branch mode: the layer pointer is the index's, not the mount's checkout" {
    local layer="$REPO_TMP/agent-layer" old new
    git init --quiet "$layer"
    git -C "$layer" -c user.email=t@t -c user.name=t commit --quiet --allow-empty -m one
    old="$(git -C "$layer" rev-parse HEAD)"
    git -C "$layer" -c user.email=t@t -c user.name=t commit --quiet --allow-empty -m two
    new="$(git -C "$layer" rev-parse HEAD)"
    git -C "$REPO_TMP" update-index --add --cacheinfo "160000,$old,agent-layer"
    git -C "$REPO_TMP" commit --quiet -m pin
    git -C "$REPO_TMP" branch base-ref
    local reviewed; reviewed="$(branch_fp)"
    # The mount sits at another commit than the pin: not part of the branch's diff.
    git -C "$layer" checkout --quiet "$old"
    [ "$(branch_fp)" = "$reviewed" ]
    # A committed bump counts even while the mount still holds the old commit.
    git -C "$REPO_TMP" update-index --cacheinfo "160000,$new,agent-layer"
    git -C "$REPO_TMP" commit --quiet -m bump
    [ "$(branch_fp)" != "$reviewed" ]
}

@test "an edit to a doc outside the surface leaves the fingerprint alone" {
    stage_line "$UP"
    local before; before="$(staged_fp)"
    mkdir -p "$REPO_TMP/docs"; echo x > "$REPO_TMP/docs/notes.md"; git -C "$REPO_TMP" add docs
    [ "$(staged_fp)" = "$before" ]
}

@test "a gate-script edit alone is still not substantive" {
    mkdir -p "$REPO_TMP/scripts/dev"; seq 200 > "$REPO_TMP/scripts/dev/gate.sh"; git -C "$REPO_TMP" add scripts
    run bash -c 'cd "$REPO_TMP" && . agents/scripts/core/lib/review-ack.sh && ra_is_substantive staged'
    [ "$status" -eq 1 ]
}

# ---------- criteria_skipped ----------

# skipped <json> — ra_findings_criteria_skipped over that artifact.
skipped() {
    printf '%s\n' "$1" > "$REPO_TMP/.review-findings.json"
    run bash -c 'set -euo pipefail; cd "$REPO_TMP"; . agents/scripts/core/lib/review-ack.sh; ra_findings_criteria_skipped'
}

@test "criteria_skipped: empty list, names, and a missing field are three answers" {
    skipped '{"fingerprint":"x","criteria_skipped":[],"findings":["a"]}'
    [ "$status" -eq 0 ]; [ -z "$output" ]
    skipped '{"criteria_skipped": ["the checklist [host]",
        "leaf AGENTS.md \"Ui\""], "findings":[]}'
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "the checklist [host]" ]
    [ "${#lines[@]}" -eq 2 ]
    skipped '{"findings":["mentions \"criteria_skipped\": [] in prose"]}'
    [ "$status" -eq 1 ]
}

@test "criteria_skipped: a blank name and a repeated key are never read as empty" {
    skipped '{"criteria_skipped":[""]}'
    [ "$output" = "(unnamed criterion)" ]
    skipped '{"criteria_skipped":[],"criteria_skipped":["x"]}'
    [[ "$output" == *"unreadable"* ]]
}

@test "criteria_skipped: a value that is not a list of strings is never read as empty" {
    local v
    for v in null '"none"' '[1]' '["a", 2]' '{}'; do
        skipped "{\"criteria_skipped\": $v}"
        [ "$status" -eq 0 ]
        [[ "$output" == *"unreadable"* ]] || { echo "$v -> '$output'"; false; }
    done
}

@test "record-review-verdict refuses a substantive diff whose review skipped a criterion" {
    local core="$REPO_TMP/agents/scripts/core" fp s
    cp -R "$LAYER/agents/scripts/core/." "$core/"
    git -C "$REPO_TMP" add -A && git -C "$REPO_TMP" commit --quiet -m scripts
    git -C "$REPO_TMP" checkout -q -b feature
    seq 100 | sed 's/.*/int f&();/' >> "$REPO_TMP/$UP"
    git -C "$REPO_TMP" commit --quiet -am edit
    printf '.review-ack\n.review-findings.json\n' >> "$REPO_TMP/.git/info/exclude"
    fp="$(cd "$REPO_TMP" && . agents/scripts/core/lib/review-ack.sh && ra_fingerprint branch develop)"
    printf 'branch\t%s\n' "$fp" > "$REPO_TMP/.review-ack"
    record() {
        printf '{"fingerprint":"%s"%s}\n' "$fp" "$1" > "$REPO_TMP/.review-findings.json"
        run bash -c 'cd "$REPO_TMP" && bash agents/scripts/core/record-review-verdict.sh "0 findings" develop'
    }
    record ',"criteria_skipped":["the review checklist"]'
    [ "$status" -eq 1 ]
    [[ "$output" == *"REFUSED"*"the review checklist"* ]]
    record ',"criteria_skipped":[]'
    [ "$status" -eq 0 ]
    [[ "$output" != *"WARN"* ]]
    record ''
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARN"*"no criteria_skipped list"* ]]
}
