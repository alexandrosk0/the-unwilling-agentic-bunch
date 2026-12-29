#!/usr/bin/env bats
# tests/bats/develop_tip_required_green.bats
# ----------------------------------------------------------------------------
# agents/scripts/core/develop-tip-required-green.sh: how long a develop red has
# stood, whether a commit can be its cause, and the Issue --sweep keeps for it
# (infra 2026-10-05-runner-image-change-reds-push-only-lane-…). The pure
# not-green detector has its own --selftest; it runs here too.
#
# The replay uses that entry's shape: a push-only lane green on one run, red on
# the next three, with a cancelled and a skipped run in between.
#
# gh is a stub: it logs each call to $GH_LOG and answers `gh api <path>` from
# $FIX/api/<path, with every other character as _>, piped through the call's
# own --jq filter, so the filters are exercised too. A path with no fixture
# fails, like a 404. Page 1 has the fixture of the path without the page; a file
# in $FIX/slow of the same name makes the answer take that many seconds.
#
# selftest: asserts-failure
#
# Requires: bash, jq, bats.
# ----------------------------------------------------------------------------

LANE="Windows-on-ARM native build + ctest (atomics gate, runner-gated)"

# Empty until set: teardown deletes it, also when setup skips.
FIX=""

setup() {
    SCRIPT="$(git rev-parse --show-toplevel)/agents/scripts/core/develop-tip-required-green.sh"
    command -v jq >/dev/null 2>&1 || skip "jq not on PATH"
    FIX="$(mktemp -d "${BATS_TMPDIR:-/tmp}/devtip.XXXXXX")"
    GH_LOG="$FIX/gh.log"
    export FIX GH_LOG REPO=o/r
    unset SMATCHET_DEVTIP_REQUIRED_FIXTURE SMATCHET_DEVTIP_CHECKRUNS_FIXTURE SMATCHET_DEVTIP_DOCS_RE
    unset SMATCHET_DEVTIP_WALK_RUNS SMATCHET_DEVTIP_WALK_CHECKS SMATCHET_DEVTIP_BUDGET_SECS SMATCHET_DEVTIP_ISSUE_RUNS
    unset SMATCHET_DEVTIP_READ_SECS SMATCHET_DEVTIP_REQUEST_SECS SMATCHET_DEVTIP_COMMITS
    mkdir -p "$FIX/bin" "$FIX/api" "$FIX/slow"
    : > "$GH_LOG"
    cat > "$FIX/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
[ "$1" = api ] || exit 1
shift
method=GET path="" filter="."
while [ $# -gt 0 ]; do
    case "$1" in
        -X) method="$2"; shift ;;
        --jq) filter="$2"; shift ;;
        -f) printf '%s\n' "$2" >> "$FIX/fields"; shift ;;
        --paginate) ;;
        *) path="$1" ;;
    esac
    shift
done
if [ "$method" != GET ]; then
    [ ! -e "$FIX/readonly" ] || exit 1
    echo "$method $path" >> "$FIX/writes"
    echo '{"number":77}' | jq -r "$filter"
    exit 0
fi
key="$(printf '%s' "${path%&page=1}" | tr -c 'A-Za-z0-9' '_')"
file="$FIX/api/$key"
[ ! -f "$FIX/slow/$key" ] || sleep "$(cat "$FIX/slow/$key")"
[ -f "$file" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
jq -r "$filter" "$file"
EOF
    chmod +x "$FIX/bin/gh"
    PATH="$FIX/bin:$PATH"
    : > "$FIX/writes"
    : > "$FIX/fields"
}

teardown() {
    [ -n "${FIX:-}" ] && rm -rf "$FIX"
    return 0
}

# _api <path> <json> — the stub's answer for GET <path>.
_api() { printf '%s\n' "$2" > "$FIX/api/$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '_')"; }

# _checks <sha> <name> <conclusion|-> <run-id> — the check runs of one commit (one check).
_checks() {
    _api "repos/o/r/commits/$1/check-runs?per_page=100" "$(jq -n --arg n "$2" --arg c "$3" --arg r "$4" \
        '{check_runs: [{name: $n, status: (if $c == "-" then "in_progress" else "completed" end),
          conclusion: (if $c == "-" then null else $c end), started_at: "2026-10-04T00:00:00Z",
          details_url: "https://github.com/o/r/actions/runs/\($r)/job/\($r)0"}]}')"
}

# _runs <conclusion>... — the lane's develop runs, newest first: run ids 109, 108, ... on commits
# s109, s108, ...; job id = run id with a 0 appended. "-" is a job that has not finished.
_runs() {
    local id=109 c list=()
    for c in "$@"; do
        list+=("{\"id\":$id,\"head_sha\":\"s$id\",\"created_at\":\"2026-10-0$((id - 100))T01:02:03Z\"}")
        _api "repos/o/r/actions/runs/$id/jobs?per_page=100" "$(jq -n --arg n "$LANE" --arg c "$c" --argjson id "$id" \
            '{jobs: [{name: "other", conclusion: "success", id: 1},
                     {name: $n, conclusion: (if $c == "-" then null else $c end), id: ($id * 10)}]}')"
        id=$((id - 1))
    done
    _api "repos/o/r/actions/workflows/5/runs?branch=develop&event=push&per_page=15" \
        "{\"workflow_runs\":[$(IFS=,; echo "${list[*]}")]}"
    _api "repos/o/r/actions/runs/109" '{"workflow_id":5,"event":"push"}'
}

# _tip <conclusion> — develop's tip is s109, with the lane in that state.
_tip() {
    _api "repos/o/r/commits/develop" '{"sha":"s109"}'
    _checks s109 "$LANE" "$1" 109
    _api "repos/o/r/commits/s109/pulls" '[{"number":4242}]'
    _api "repos/o/r/issues?state=open&per_page=100" '[]'
}

_diff() { _api "repos/o/r/compare/$1...$2" "$(jq -n '{files: [$ARGS.positional[] | {filename: .}]}' --args "${@:3}")"; }
_toolset() { _api "repos/o/r/check-runs/$1/annotations" "[{\"title\":\"other\",\"message\":\"x\"},{\"title\":\"msvc-toolset\",\"message\":\"$2\"}]"; }

# _block — a sweep block as it sits inside a JSON string.
_block() { printf '%s' "<!-- develop-tip-sweep: $LANE -->\\n- Latest failing run: https://github.com/o/r/actions/runs/109/job/1090\\n<!-- /develop-tip-sweep -->"; }

# _commits <sha>... — the last develop commits, newest first, for --sweep.
_commits() { _api "repos/o/r/commits?sha=develop&per_page=30" "$(jq -n '[$ARGS.positional[] | {sha: .}]' --args "$@")"; }

@test "the pure detector's selftest passes" {
    run bash "$SCRIPT" --selftest
    [ "$status" -eq 0 ]
}

@test "a green tip is silent and reads no run history" {
    _tip success
    run bash "$SCRIPT" --nudge
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(grep -c 'actions/' "$GH_LOG")" -eq 0 ]
}

@test "a standing red states its age, counting only runs that executed the job" {
    _tip failure
    _runs failure cancelled skipped failure - timed_out success failure
    _diff s103 s104 Source/Core/src/Logger.cpp
    run bash "$SCRIPT" --nudge
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"NOT GREEN [unknown]: $LANE"* ]]
    [[ "$output" == *"red for 3 run(s), since s104 (2026-10-04); last green: s103"* ]]
    # A build input changed and no toolset is known, so no cause is suggested.
    [[ "$output" != *"uspect the runner image"* ]]
}

@test "a toolset change is named even when Source/ changed too (the #2303 shape)" {
    _tip failure
    _runs failure failure success
    _diff s107 s108 Source/Core/src/Logger.cpp
    _toolset 1070 "VCToolsVersion=14.44.35207 cl=19.44.35228 image=win22/20261001.1"
    _toolset 1080 "VCToolsVersion=14.51.36231 cl=19.51.36248 image=win22/20261008.1"
    run bash "$SCRIPT" --nudge
    echo "$output"
    [[ "$output" == *"toolset changed between the last green and the first red run: VCToolsVersion=14.44.35207 cl=19.44.35228 -> VCToolsVersion=14.51.36231 cl=19.51.36248."* ]]
}

@test "an image rollout with the same toolset does not take the blame from a source change" {
    _tip failure
    _runs failure success
    _diff s108 s109 Source/Core/src/Logger.cpp
    _toolset 1080 "VCToolsVersion=14.44 cl=19.44.1 image=win22/20261201.1"
    _toolset 1090 "VCToolsVersion=14.44 cl=19.44.1 image=win22/20261208.1"
    run bash "$SCRIPT" --nudge
    echo "$output"
    [[ "$output" == *"red for 1 run(s)"* ]]
    [[ "$output" != *"uspect the runner image"* ]]
}

@test "a lane that reports no toolset is cleared only by an empty diff" {
    _tip failure
    _runs failure success
    _diff s108 s109 docs/a.md scripts/dev/x.sh
    run bash "$SCRIPT" --nudge
    [[ "$output" == *"red for 1 run(s)"* ]]
    [[ "$output" != *"uspect the runner image"* ]]
    _diff s108 s109
    run bash "$SCRIPT" --nudge
    [[ "$output" == *"no input of this lane changed"* ]]
}

@test "a build red with no build input changed points at the runner image; an equal toolset does not" {
    _tip failure
    _runs failure success
    _diff s108 s109 docs/a.md README.md
    _toolset 1080 "VCToolsVersion=14.44 cl=19.44.1 image=win22/1"
    _toolset 1090 "VCToolsVersion=14.44 cl=19.44.1 image=win22/1"
    run bash "$SCRIPT" --nudge
    echo "$output"
    [[ "$output" == *"no input of this lane changed"* ]]
    [[ "$output" != *"toolset changed"* ]]
}

@test "a publish script is a build input, and an unknown compiler is not a toolset change" {
    _tip failure
    _runs failure success
    _diff s108 s109 scripts/publish/release-github.sh docs/a.md
    _toolset 1080 "VCToolsVersion=14.44 cl=19.44.1 image=win22/1"
    _toolset 1090 "VCToolsVersion=14.44 cl=19.44.1 image=win22/1"
    run bash "$SCRIPT" --nudge
    [[ "$output" == *"red for 1 run(s)"* ]]
    [[ "$output" != *"uspect the runner image"* ]]
    _toolset 1090 "VCToolsVersion=14.44 cl=unknown image=win22/1"
    run bash "$SCRIPT" --nudge
    [[ "$output" == *"red for 1 run(s)"* ]]
    [[ "$output" != *"uspect the runner image"* ]]
}

@test "a truncated compare list proves nothing" {
    _tip failure
    _runs failure success
    local many=() i
    for i in $(seq 300); do many+=("docs/$i.md"); done
    _diff s108 s109 "${many[@]}"
    _toolset 1090 "VCToolsVersion=14.44 cl=19.44.1 image=win22/1"
    run bash "$SCRIPT" --nudge
    [[ "$output" == *"red for 1 run(s)"* ]]
    [[ "$output" != *"no input of this lane changed"* ]]
}

@test "with no green run in reach the age is a floor" {
    _tip failure
    _runs failure failure
    run bash "$SCRIPT" --nudge
    echo "$output"
    [[ "$output" == *"red for at least 2 run(s), since s108"*"last green: none in the runs read"* ]]
}

@test "the nudge still reports the red when the run history cannot be read" {
    _tip failure
    run bash "$SCRIPT" --nudge
    [ "$status" -eq 0 ]
    [[ "$output" == *"NOT GREEN [unknown]: $LANE"* ]]
    [[ "$output" != *"red for"* ]]
}

@test "the nudge names the sweep's Issue and writes nothing" {
    _tip failure
    _runs failure success
    _api "repos/o/r/issues?state=open&per_page=100" \
        "[{\"number\":7,\"title\":\"Develop is red: $LANE\",\"body\":\"by hand\"},
          {\"number\":8,\"author_association\":\"NONE\",\"user\":{\"login\":\"github-actions[bot]\"},\"title\":\"Develop is red: $LANE\",\"body\":\"$(_block)\"}]"
    run bash "$SCRIPT" --nudge
    echo "$output"
    [[ "$output" == *"tracked in Issue #8"* ]]
    [ ! -s "$FIX/writes" ]
}

@test "sweep opens one labelled Issue at the third consecutive red" {
    _tip failure
    _runs failure failure failure success
    _commits s109
    run bash "$SCRIPT" --sweep
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"opened #77: $LANE"* ]]
    [ "$(cat "$FIX/writes")" = "POST repos/o/r/issues" ]
    grep -qxF "title=Develop is red: $LANE" "$FIX/fields"
    grep -qxF 'labels[]=build-break' "$FIX/fields"
    grep -qF 'body=<!-- develop-tip-sweep: ' "$FIX/fields"
}

@test "sweep stays quiet below the threshold" {
    _tip failure
    _runs failure failure success
    _commits s109
    run bash "$SCRIPT" --sweep
    [ "$status" -eq 0 ]
    [[ "$output" == *"red for 2 run(s), below 3"* ]]
    [ ! -s "$FIX/writes" ]
}

@test "sweep sees a red hidden behind a docs-only tip that skipped the lane, and refreshes its Issue" {
    _tip skipped
    _api "repos/o/r/commits/tip/check-runs?per_page=100" '{"check_runs":[]}'
    _checks s109 "$LANE" failure 109
    _checks s110 "$LANE" skipped 110
    _runs failure failure failure success
    _commits s110 tip s109
    _api "repos/o/r/issues?state=open&per_page=100" \
        "[{\"number\":8,\"author_association\":\"NONE\",\"user\":{\"login\":\"github-actions[bot]\"},\"title\":\"Develop is red: $LANE\",\"body\":\"$(_block)\"}]"
    _api "repos/o/r/issues/8" "{\"body\":\"$(_block)\\n\\nRoot cause: the pinned SDK moved.\"}"
    run bash "$SCRIPT" --sweep
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$FIX/writes")" = "PATCH repos/o/r/issues/8" ]
    # The block is replaced; what a person wrote under it stays.
    grep -qF 'is red on `develop`: red for 3 run(s)' "$FIX/fields"
    grep -qxF 'Root cause: the pinned SDK moved.' "$FIX/fields"
    [ "$(grep -c 'develop-tip-sweep: ' "$FIX/fields")" -eq 1 ]
}

@test "sweep does not overwrite a body whose block has lost its end line" {
    _tip failure
    _runs failure failure failure success
    _commits s109
    _api "repos/o/r/issues?state=open&per_page=100" "[{\"number\":8,\"author_association\":\"NONE\",\"user\":{\"login\":\"github-actions[bot]\"},\"title\":\"x\",\"body\":\"$(_block)\"}]"
    _api "repos/o/r/issues/8" "{\"body\":\"<!-- develop-tip-sweep: $LANE -->\\nmy notes\"}"
    run bash "$SCRIPT" --sweep
    [ "$status" -eq 1 ]
    [[ "$output" == *"could not refresh #8"* ]]
    [ ! -s "$FIX/writes" ]
}

@test "sweep finds a retitled Issue, and closes one whose lane left the commit window green" {
    _commits other
    _api "repos/o/r/commits/other/check-runs?per_page=100" '{"check_runs":[]}'
    _runs success failure failure failure
    _api "repos/o/r/issues?state=open&per_page=100" \
        "[{\"number\":8,\"author_association\":\"NONE\",\"user\":{\"login\":\"github-actions[bot]\"},\"title\":\"ARM lane red (image)\",\"body\":\"$(_block)\"}]"
    run bash "$SCRIPT" --sweep
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"closed #8"* ]]
    [ "$(head -n 1 "$FIX/writes")" = "PATCH repos/o/r/issues/8" ]
}

@test "sweep closes its own Issue when the lane is green and leaves a person's alone" {
    _tip success
    _commits s109
    _api "repos/o/r/issues?state=open&per_page=100" \
        "[{\"number\":7,\"title\":\"Develop is red: $LANE\",\"body\":\"by hand\"},
          {\"number\":8,\"author_association\":\"NONE\",\"user\":{\"login\":\"github-actions[bot]\"},\"title\":\"Develop is red: $LANE\",\"body\":\"$(_block)\"}]"
    run bash "$SCRIPT" --sweep
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$FIX/writes")" = "$(printf 'PATCH repos/o/r/issues/8\nPOST repos/o/r/issues/8/comments')" ]
}

@test "sweep judges the push runs when the newest run was scheduled" {
    _tip failure
    _runs failure failure failure success
    _api "repos/o/r/actions/runs/109" '{"workflow_id":5,"event":"schedule"}'
    _commits s109
    run bash "$SCRIPT" --sweep
    [ "$status" -eq 0 ]
    [[ "$output" == *"opened #77"* ]]
}

@test "sweep opens nothing for a lane that has no push run, or is green on push" {
    _tip failure
    _runs success failure failure failure
    _commits s109
    run bash "$SCRIPT" --sweep
    [ "$status" -eq 0 ]
    [[ "$output" == *"its newest push run is green"* ]]
    _api "repos/o/r/actions/workflows/5/runs?branch=develop&event=push&per_page=15" '{"workflow_runs":[]}'
    run bash "$SCRIPT" --sweep
    [ "$status" -eq 0 ]
    [[ "$output" == *"no push run with a verdict"* ]]
    [ ! -s "$FIX/writes" ]
}

@test "sweep fails when the run history cannot be read far enough to judge" {
    _tip failure
    _runs failure failure failure success
    _commits s109
    rm "$FIX/api/$(printf 'repos/o/r/actions/runs/108/jobs?per_page=100' | tr -c 'A-Za-z0-9' '_')"
    run bash "$SCRIPT" --sweep
    [ "$status" -eq 1 ]
    [[ "$output" == *"could not read the run history"* ]]
    [ ! -s "$FIX/writes" ]
}

@test "an Issue by an outsider that holds the marker is not the sweep's" {
    _tip failure
    _runs failure failure failure success
    _commits s109
    _api "repos/o/r/issues?state=open&per_page=100" \
        "[{\"number\":666,\"author_association\":\"NONE\",\"user\":{\"login\":\"someone\"},\"title\":\"Develop is red: $LANE\",\"body\":\"$(_block)\"}]"
    run bash "$SCRIPT" --nudge
    [[ "$output" != *"#666"* ]]
    run bash "$SCRIPT" --sweep
    [ "$status" -eq 0 ]
    [[ "$output" == *"opened #77"* ]]
    [ "$(cat "$FIX/writes")" = "POST repos/o/r/issues" ]
}

@test "sweep fails loud when it cannot list Issues, read develop, or write" {
    _tip failure
    _runs failure failure failure success
    run bash "$SCRIPT" --sweep
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot read develop"* ]]
    _commits s109
    touch "$FIX/readonly"
    run bash "$SCRIPT" --sweep
    [ "$status" -eq 1 ]
    [[ "$output" == *"could not open an Issue"* ]]
    rm "$FIX/api/$(printf 'repos/o/r/issues?state=open&per_page=100' | tr -c 'A-Za-z0-9' '_')"
    run bash "$SCRIPT" --sweep
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot list the open Issues"* ]]
    [ ! -s "$FIX/writes" ]
}

# _slow <path> <seconds>
_slow() { echo "$2" > "$FIX/slow/$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '_')"; }

# _own_issue — Issue #8, written by the sweep for the lane.
_own_issue() {
    _api "repos/o/r/issues?state=open&per_page=100" \
        "[{\"number\":8,\"author_association\":\"NONE\",\"user\":{\"login\":\"github-actions[bot]\"},\"title\":\"x\",\"body\":\"$(_block)\"}]"
}

@test "every page of a commit's check runs is read, each with its own time limit" {
    _tip failure
    _runs failure failure failure success
    _commits s109
    local first="repos/o/r/commits/s109/check-runs?per_page=100" second
    second="$first&page=2"
    cp "$FIX/api/$(printf '%s' "$first" | tr -c 'A-Za-z0-9' '_')" "$FIX/api/$(printf '%s' "$second" | tr -c 'A-Za-z0-9' '_')"
    _api "$first" "$(jq -n '{check_runs: [range(100) | {name: "c\(.)", status: "completed", conclusion: "success"}]}')"
    _slow "$first" 2
    _slow "$second" 2
    SMATCHET_DEVTIP_REQUEST_SECS=3 run bash "$SCRIPT" --sweep
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"opened #77: $LANE"* ]]
}

@test "sweep names a commit it cannot read, says why, and judges the others" {
    _tip failure
    _runs failure failure failure success
    _checks s110 "$LANE" failure 110
    _commits s110 gone s109
    _slow "repos/o/r/commits/s110/check-runs?per_page=100" 4
    SMATCHET_DEVTIP_REQUEST_SECS=2 run bash "$SCRIPT" --sweep
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"no answer within 2 s: repos/o/r/commits/s110/check-runs"* ]]
    [[ "$output" == *"::warning::develop-tip sweep: commit s110 left out"* ]]
    [[ "$output" == *"HTTP 404"*"request failed (exit 1): repos/o/r/commits/gone/check-runs"* ]]
    [[ "$output" == *"commit gone left out"* ]]
    [[ "$output" == *"opened #77: $LANE"* ]]
}

@test "a commit whose second page cannot be read is left out" {
    _tip failure
    _commits s109 s108
    _checks s108 "$LANE" success 108
    _api "repos/o/r/commits/s109/check-runs?per_page=100" \
        "$(jq -n '{check_runs: [range(100) | {name: "c\(.)", status: "completed", conclusion: "success"}]}')"
    run bash "$SCRIPT" --sweep
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"check-runs?per_page=100&page=2"* ]]
    [[ "$output" == *"commit s109 left out"* ]]
}

@test "sweep still works but ends red when as many commits are left out as make a standing red" {
    _tip success
    _commits gone1 gone2 gone3 s109
    _own_issue
    _runs success failure
    run bash "$SCRIPT" --sweep
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"3 or more commits left out"* ]]
    [[ "$output" == *"closed #8"* ]]
    _commits gone1 gone2 s109
    run bash "$SCRIPT" --sweep
    [ "$status" -eq 0 ]
}

@test "a sweep whose time for the run history is up opens and closes nothing" {
    _tip failure
    _runs failure failure failure success
    _commits s109
    _slow "repos/o/r/issues?state=open&per_page=100" 2
    SMATCHET_DEVTIP_BUDGET_SECS=1 run bash "$SCRIPT" --sweep
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"could not read the run history of $LANE"* ]]
    [ "$(grep -c 'actions/' "$GH_LOG")" -eq 0 ]
    [ ! -s "$FIX/writes" ]
}

@test "sweep fails when no commit can be read, and stops reading when its time is up" {
    _tip failure
    _commits gone
    run bash "$SCRIPT" --sweep
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot read develop's check runs"* ]]
    _commits s109 s108
    _checks s108 "$LANE" failure 108
    _slow "repos/o/r/commits/s109/check-runs?per_page=100" 4.2
    _runs failure failure failure success
    SMATCHET_DEVTIP_READ_SECS=4 run bash "$SCRIPT" --sweep
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"out of time before page 1: repos/o/r/commits/s108/"* ]]
    [[ "$output" == *"opened #77"* ]]
}

@test "with a commit left out, a green on an older commit does not close the Issue of a red lane" {
    _tip success
    _commits gone s109
    _own_issue
    _runs failure success
    run bash "$SCRIPT" --sweep
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Issue #8 stays open, a newer push run is red: $LANE"* ]]
    [ ! -s "$FIX/writes" ]
    # Green in the run history too: closed.
    _runs success failure
    run bash "$SCRIPT" --sweep
    echo "$output"
    [[ "$output" == *"closed #8: $LANE is green"* ]]
}

@test "the nudge says nothing about a request that fails" {
    _tip success
    rm "$FIX/api/$(printf 'repos/o/r/commits/s109/check-runs?per_page=100' | tr -c 'A-Za-z0-9' '_')"
    run bash "$SCRIPT" --nudge
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "the repo comes from the origin remote, without a GraphQL call" {
    unset REPO
    git init -q "$FIX/repo"
    git -C "$FIX/repo" remote add origin https://github.com/o/r.git
    _tip failure
    cd "$FIX/repo"
    run bash "$SCRIPT" --nudge
    [[ "$output" == *"NOT GREEN"* ]]
    [ "$(grep -c '^repo view' "$GH_LOG")" -eq 0 ]
}
