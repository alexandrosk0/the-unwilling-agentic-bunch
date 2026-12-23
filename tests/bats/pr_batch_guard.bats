#!/usr/bin/env bats
# tests/bats/pr_batch_guard.bats
# ----------------------------------------------------------------------------
# Coverage for agents/scripts/core/pr-batch-guard.sh + pr_batch_guard.py, the
# PreToolUse guard behind docs/agent-rules/ship-loops.md § PR batching.
#
# Deny = a permissionDecision "deny" JSON on stdout (exit 0); allow = exit 0 with
# no output. The open-PR list comes from a fixture file, so no network is used.
#
# Requires: bash, bats, jq, git, python 3.
# ----------------------------------------------------------------------------

setup() {
    REPO_ROOT="$(git rev-parse --show-toplevel)"
    GUARD="$REPO_ROOT/agents/scripts/core/pr-batch-guard.sh"
    TMPL="$REPO_ROOT/docs/harness/claude-code/settings.json.tmpl"
    REPO="$BATS_TEST_TMPDIR/repo"
    export PR_BATCH_GUARD_OPEN_JSON="$BATS_TEST_TMPDIR/open.json"
    git init -q -b develop "$REPO"
    cd "$REPO" || return 1
    git config user.email t@example.com
    git config user.name t
    git config core.autocrlf false
    git remote add origin https://github.com/o/r.git
    mkdir -p docs/self-improvement src
    echo '{"pr":1}' > docs/self-improvement/merge-snapshots.jsonl
    save base
    git update-ref refs/remotes/origin/develop HEAD
    git switch -qc claude/work
    prs 0
}

save() { git add . && git commit -qm "$1"; }

# prs <count> [title] — that many open PRs by this author.
prs() {
    jq -n --argjson n "$1" --arg t "${2:-fix: something}" \
        '[range($n) | {number: (100 + .), title: $t, headRefName: "claude/other-\(.)"}]' \
        > "$PR_BATCH_GUARD_OPEN_JSON"
}

# change <files> <lines-per-file> — commit a source change of that size.
change() {
    local i
    for ((i = 0; i < $1; i++)); do seq "$2" > "src/f$i.txt"; done
    save change
}

ledger() { # <rows>
    local i
    for ((i = 0; i < $1; i++)); do echo "{\"pr\":9$i}" >> docs/self-improvement/merge-snapshots.jsonl; done
    save rows
}

sh_call() { # <command> [tool]
    run bash "$GUARD" <<<"$(jq -n --arg c "$1" --arg t "${2:-Bash}" --arg d "$PWD" \
        '{tool_name: $t, cwd: $d, tool_input: {command: $c}}')"
}

mcp_call() { # <body>
    run bash "$GUARD" <<<"$(jq -n --arg b "$1" --arg d "$PWD" \
        '{tool_name: "mcp__github__create_pull_request", cwd: $d,
          tool_input: {owner: "o", repo: "r", title: "t", head: "claude/work", base: "develop", body: $b}}')"
}

denied() { # <text the reason must hold>
    [ "$status" -eq 0 ] || return 1
    jq -e --arg w "$1" '.hookSpecificOutput | .permissionDecision == "deny"
        and (.permissionDecisionReason | contains($w))' >/dev/null <<<"$output"
}

allowed() { [ "$status" -eq 0 ] && [ -z "$output" ]; }

@test "small: denied while another own PR is open, and names it" {
    change 2 5
    prs 1
    sh_call 'gh pr create --title "fix: x" --body y'
    denied "small change"
    denied "#100"
}

@test "small: allowed when no other PR is open" {
    change 2 5
    sh_call 'gh pr create --title "fix: x" --body y'
    allowed
}

@test "small: ten files is not small" {
    change 10 1
    prs 1
    sh_call 'gh pr create --fill'
    allowed
}

@test "small: two hundred lines is not small" {
    change 1 200
    prs 1
    sh_call 'gh pr create --fill'
    allowed
}

@test "cap: denied at the limit whatever the size; one under is allowed" {
    change 12 50
    prs 6
    sh_call 'gh pr create --fill'
    denied "limit 6"
    prs 5
    sh_call 'gh pr create --fill'
    allowed
}

@test "cap: bot branches and this branch's own PR do not count" {
    change 12 50
    jq -n '[range(6) | {number: ., title: "t", headRefName: "bot/x\(.)"}]
        + [{number: 9, title: "t", headRefName: "claude/work"}]' > "$PR_BATCH_GUARD_OPEN_JSON"
    sh_call 'gh pr create --fill'
    allowed
}

@test "cap: project.config.json pr_batching overrides the limit" {
    echo '{"pr_batching": {"max_open": 2}}' > project.config.json
    change 12 50
    prs 2
    sh_call 'gh pr create --fill'
    denied "limit 2"
}

@test "ledger: rows on any branch but the rolling one are denied, with no PR open" {
    ledger 20
    sh_call 'gh pr create --fill'
    denied "chore/ledger-rows"
}

@test "ledger: the rolling branch needs ten rows" {
    git switch -qc chore/ledger-rows
    ledger 9
    sh_call 'gh pr create --fill'
    denied "only 9 ledger row"
    ledger 1
    prs 6
    sh_call 'gh pr create --fill'
    allowed
}

@test "bump: a second pointer bump is denied, the first is allowed at the cap" {
    change 1 1
    prs 1 'chore(agent-layer): bump to abc'
    sh_call 'gh pr create --title "chore(agent-layer): bump to def" --body x'
    denied "already moves the agent-layer pointer"
    prs 6
    sh_call 'gh pr create --title "chore(agent-layer): bump to def" --body x'
    allowed
}

@test "escape: pr-split with a reason, inline, heredoc and body file" {
    change 1 1
    prs 6
    sh_call 'gh pr create --title t --body "pr-split: urgent data-loss fix"'
    allowed
    sh_call $'gh pr create --title t --body "$(cat <<\'EOF\'\n## Intent\nit\'s urgent\npr-split: develop is red without this\nEOF\n)"'
    allowed
    printf 'x\npr-split: develop is red without this\n' > "$BATS_TEST_TMPDIR/body.md"
    sh_call "gh pr create --title t --body-file '$BATS_TEST_TMPDIR/body.md'"
    allowed
}

@test "escape: an empty or placeholder reason does not count" {
    change 1 1
    prs 6
    sh_call 'gh pr create --title t --body "pr-split: "'
    denied "limit 6"
    sh_call 'gh pr create --title t --body "pr-split: <reason goes here>"'
    denied "limit 6"
}

@test "command shapes that create a PR are seen" {
    change 1 1
    prs 6
    local c
    for c in 'git push -u origin HEAD && gh pr create --fill' \
             'GH_TOKEN=x gh pr create --fill' \
             'url=$(gh pr create --fill)' \
             'url="$(gh pr create --fill)"' \
             'timeout 60 gh pr create --fill' \
             '{ gh pr create --fill; }' \
             'gh -R o/r pr create --fill' \
             $'cat > b.md <<\'EOF\'\nit\'s a body\nEOF\ngh pr create --body-file b.md' \
             $'gh pr create \\\n  --title t \\\n  --body y'; do
        sh_call "$c"
        denied "limit 6" || { echo "missed: $c"; return 1; }
    done
    sh_call 'gh pr create --fill' PowerShell
    denied "limit 6"
}

@test "commands that only mention PR creation are allowed" {
    change 1 1
    prs 6
    local c
    for c in 'gh pr view 12' 'gh pr create --help' 'gh pr create -h' 'gh pr create --dry-run --fill' \
             'git log --grep "when to run gh pr create"' \
             'grep -rn "gh pr create" docs' \
             $'cat > n.md <<\'EOF\'\ngh pr create --fill\nEOF'; do
        sh_call "$c"
        allowed || { echo "blocked: $c"; return 1; }
    done
}

@test "cd before the command selects that repository's diff" {
    change 1 1
    prs 1
    cd "$BATS_TEST_TMPDIR"
    sh_call 'cd repo && gh pr create --fill'
    denied "small change"
}

# mixed <path> — a C:/ style path on Windows, unchanged elsewhere.
mixed() { cygpath -m "$1" 2>/dev/null || printf '%s' "$1"; }

@test "unquoted drive paths: cd target and body file are read" {
    change 1 1
    prs 1
    local repo body="$BATS_TEST_TMPDIR/body.md"
    repo="$(mixed "$PWD")"
    echo 'pr-split: develop is red without this' > "$body"
    cd "$BATS_TEST_TMPDIR"
    sh_call "cd $repo && gh pr create --fill"
    denied "small change"
    sh_call "cd $repo && gh pr create --title t --body-file $(mixed "$body")"
    allowed
}

@test "escape is found in a body the command reads from a file" {
    change 1 1
    prs 6
    local c
    echo 'pr-split: develop is red without this' > body.md
    for c in 'gh pr create --title t --body "$(cat body.md)"' \
             'gh pr create --title t --body-file "$PWD/body.md"'; do
        sh_call "$c"
        allowed || { echo "blocked: $c"; return 1; }
    done
    for c in 'gh pr create --title t --body-file .\body.md' \
             $'gh pr create `\n  --title t `\n  --body-file body.md' \
             'gh pr create --title t --body (Get-Content body.md -Raw)'; do
        sh_call "$c" PowerShell
        allowed || { echo "blocked: $c"; return 1; }
    done
    echo 'no escape here' > body.md
    sh_call 'gh pr create --title t --body "$(cat body.md)"'
    denied "limit 6"
    sh_call '$url = gh pr create --title t --body-file .\body.md' PowerShell
    denied "limit 6"
}

@test "a body that cannot be read is let through" {
    change 1 1
    prs 6
    local c
    for c in 'cat body.md | gh pr create --title t --body-file -' \
             'gh pr create --title t --body-file "$NO_SUCH_VAR_X/body.md"' \
             'gh pr create --title t --body "$(make-body)"'; do
        sh_call "$c"
        allowed || { echo "blocked: $c"; return 1; }
    done
}

@test "ledger: a day-old row opens the rolling branch's PR below ten rows" {
    git switch -qc chore/ledger-rows
    echo "{\"pr\":2,\"mergedAt\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}" >> docs/self-improvement/merge-snapshots.jsonl
    save fresh
    sh_call 'gh pr create --fill'
    denied "only 1 ledger row"
    echo '{"pr":3,"mergedAt":"2026-01-01T00:00:00Z"}' >> docs/self-improvement/merge-snapshots.jsonl
    save old
    sh_call 'gh pr create --fill'
    allowed
}

@test "a multi-line or heredoc body without the escape is still refused" {
    change 1 1
    prs 6
    echo 'no escape here' > body.md
    local c
    for c in $'gh pr create --title t --body "$(cat <<\'EOF\'\n## Intent\nit\'s ordinary\nEOF\n)"' \
             $'gh pr create \\\n  --title t \\\n  --body-file body.md' \
             'BODY="$(cat body.md)"; gh pr create --title t --body "$BODY"' \
             'BODY="plain text"; gh pr create --title t --body "$BODY"'; do
        sh_call "$c"
        denied "limit 6" || { echo "missed: $c"; return 1; }
    done
    sh_call $'$body = Get-Content body.md -Raw\ngh pr create --title t --body $body' PowerShell
    denied "limit 6"
}

@test "the same shapes with the escape in the file are allowed" {
    change 1 1
    prs 6
    echo 'pr-split: develop is red without this' > body.md
    local c
    for c in $'gh pr create \\\n  --title t \\\n  --body-file body.md' \
             'BODY="$(cat body.md)"; gh pr create --title t --body "$BODY"' \
             'gh pr create --title t --body "$SET_EARLIER"'; do
        sh_call "$c"
        allowed || { echo "blocked: $c"; return 1; }
    done
    sh_call $'$body = Get-Content body.md -Raw\ngh pr create --title t --body $body' PowerShell
    allowed
}

@test "directory changes with a redirect or a named parameter are followed" {
    change 1 1
    prs 1
    cd "$BATS_TEST_TMPDIR"
    sh_call 'cd repo 2>/dev/null && gh pr create --fill'
    denied "small change"
    sh_call 'Set-Location -LiteralPath repo; gh pr create --fill' PowerShell
    denied "small change"
}

@test "a command that cannot be parsed is let through" {
    change 1 1
    prs 6
    sh_call "gh pr create --fill # don't wait"
    allowed
}

@test "ledger: a day-old row counts with --head from another branch" {
    git switch -qc chore/ledger-rows
    echo '{"pr":3,"mergedAt":"2026-01-01T00:00:00Z"}' >> docs/self-improvement/merge-snapshots.jsonl
    save old
    git switch -q claude/work
    sh_call 'gh pr create --head chore/ledger-rows --title t --body b'
    allowed
}

@test "quoted capture, escaped newlines and an unrelated heredoc keep the escape working" {
    change 1 1
    prs 6
    echo 'pr-split: develop is red without this' > body.md
    local c
    for c in 'URL="$(gh pr create -t t --body-file body.md)"; echo $URL' \
             'gh pr create -t t --body $'"'"'## Intent\nx\npr-split: develop is red now'"'" \
             $'cat > notes.md <<EOF\nnotes\nEOF\nF=body.md; gh pr create -t t --body-file "$F"'; do
        sh_call "$c"
        allowed || { echo "blocked: $c"; return 1; }
    done
    sh_call 'gh pr create -t t --body "## Intent`nx`npr-split: develop is red now"' PowerShell
    allowed
}

@test "the same three shapes without the escape are refused" {
    change 1 1
    prs 6
    echo 'nothing special' > body.md
    local c
    for c in 'URL="$(gh pr create -t t --body-file body.md)"; echo $URL' \
             'URL="$(gh pr create -t t --body "two words")"' \
             'gh pr create -t t --body $'"'"'## Intent\nx\nplain'"'" \
             $'cat > new.md <<EOF\nnotes\nEOF\ngh pr create -t t --body-file new.md'; do
        sh_call "$c"
        denied "limit 6" || { echo "missed: $c"; return 1; }
    done
}

@test "mcp: create_pull_request is checked, and its body can hold the escape" {
    change 1 1
    prs 1
    mcp_call 'b'
    denied "small change"
    mcp_call 'pr-split: the user asked for it'
    allowed
}

@test "another repository's PR is never judged by this checkout's diff" {
    change 1 1
    prs 1
    sh_call 'gh pr create -R o/elsewhere --head x --title t --body b'
    allowed
}

@test "fail open: unreadable PR list, garbage input, no python" {
    change 1 1
    echo 'not json' > "$PR_BATCH_GUARD_OPEN_JSON"
    sh_call 'gh pr create --fill'
    allowed
    run bash "$GUARD" <<<'{gh pr create'
    allowed
    prs 6
    export SMATCHET_RESOLVE_PY_FORCE_NONE=1
    sh_call 'gh pr create --fill'
    allowed
}

@test "wiring: the settings template runs the guard on shell and MCP creation" {
    run jq -r '.hooks.PreToolUse[] | select(any(.hooks[]; .command | contains("agents/scripts/core/pr-batch-guard.sh"))) | .matcher' "$TMPL"
    [ "$status" -eq 0 ]
    local m="${output//$'\r'/}"
    [[ "mcp__github__create_pull_request" =~ ^($m)$ ]] || return 1
    [[ "Bash" =~ ^($m)$ ]] || return 1
    [[ "PowerShell" =~ ^($m)$ ]] || return 1
}
