# Shell-script self-review checklist

The rules every `scripts/dev/*.sh` ships through. The five below and rules 10 to 12 are the ones to keep in mind while writing; the script header documents all twelve. Enforced by `agents/scripts/core/test-shell-lint.sh` (auto-runs via `scripts/dev/test-all.sh` at the pre-push gate). Rules 1 to 5 each close a real CodeRabbit finding class from session 2026-05-28. Plan: [`../plans/shipped/shell-script-self-review-lint.md`](../plans/shipped/shell-script-self-review-lint.md).

Bypass: `SMATCHET_SKIP_SHELL_LINT=1` (logged; emergency-only).

---

## 1. Dependency preflight (rule id `SHELL_LINT_DEPS`)

Every external command in the closed 19-entry allowlist must have a `command -v <name>` (or `which <name>` / `type -p <name>`) guard somewhere in the script body.

**Allowlist** (`curl`, `gh`, `cmake`, `python`, `python3`, `jq`, `7z`, `cppcheck`, `clang-format`, `clang-tidy`, `shellcheck`, `actionlint`, `bats`, `p4`, `cl.exe`, `clang-cl`, `link.exe`, `cygpath`, `tasklist`). `git` is intentionally **omitted** — it's effectively a shell builtin in any dev environment and preflighting it generates ~25 spurious violations across the existing tree.

**Why** — PR #482's `git-janitor.sh` shipped without a `python` preflight; on python3-only hosts the script silently produced empty PR_STATE and wrong "expected MERGED" refusal output.

**Bad**:
```bash
set -euo pipefail
python -c 'import json; ...'
```

**Good**:
```bash
set -euo pipefail
command -v python >/dev/null 2>&1 || { echo "python required" >&2; exit 2; }
python -c 'import json; ...'
```

**Allowlist drift** — using a tool not on the allowlist (e.g. `node`, `npm`, `ripgrep`, `docker`) emits a non-blocking `INFO: tool '<name>' not in allowlist; consider adding to agents/scripts/core/test-shell-lint.sh`. Extending the allowlist is a one-line change in that script.

---

## 2. shellcheck clean (rule id `SHELL_LINT_SHELLCHECK`)

Run `shellcheck` against every script; fail on these codes regardless of shellcheck's default severity gating:

| Code | What it catches |
|---|---|
| SC2086 | Unquoted variable expansion (word-split / glob expansion) |
| SC2046 | Word-split on unquoted command substitution |
| SC2128 | Array referenced as scalar (silently picks element 0) |
| SC2155 | `local foo=$(...)` masks the command's return value from `set -e` |
| SC2068 | `$@` referenced unquoted in array context |

**Why** — PR #478's `p4-git-sync-check.sh` had unquoted `$git_not_p4` / `$p4_not_git` in `printf`, causing word-splitting / glob expansion on paths with spaces.

**Bad**:
```bash
echo $input        # SC2086 — word-splits / globs
local foo=$(...)   # SC2155 — masks $?
printf '%s\n' $@   # SC2068 — array as scalar
```

**Good**:
```bash
echo "$input"
local foo
foo=$(...)
printf '%s\n' "$@"
```

**Intentional word-splitting** (rare — e.g. expanding `set -- $a` to split a `"X Y Z"` tuple, or splitting a caller-passed multi-arg string) gets a `# shellcheck disable=SC2086` annotation on the line above, with a rationale comment naming why the split is intentional.

---

## 3. `curl -f` everywhere (rule id `SHELL_LINT_CURL_FAIL`)

Every `curl` invocation must carry `-f` or `--fail`. Without it, a 4xx/5xx server response lands as a "successful" download (silent body containing an HTML error page, not the expected payload).

**Why** — PR #477's Font Awesome download used `curl -sSL` without `-f`; the upstream URL returned a 404 HTML page that was saved as `fa-solid-900.ttf`, breaking icon rendering until detected at runtime.

**Bad**:
```bash
curl -sSL "$URL" -o assets/font.ttf
```

**Good**:
```bash
curl -fsSL "$URL" -o assets/font.ttf
```

`-f` is even appropriate on probe-style requests (e.g. localhost health checks) — without it, a server-side 500 silently masquerades as "endpoint responded", giving false success.

---

## 4. sha256 verify on file downloads (rule id `SHELL_LINT_SHA256`)

Every `curl -o <path>` / `curl --output <path>` must be followed within 10 lines by `sha256sum -c` or `--checksum`. Supply-chain integrity check; also detects the silent-404-as-HTML case from rule #3 even when somebody forgets the `-f`.

**Why** — PR #477's Font Awesome download (`fa-solid-900.ttf` from the `6.x` mutable branch) had no checksum verify; even with `-f` added later, the upstream tag could be silently re-pointed.

**Bad**:
```bash
curl -fsSL "$URL" -o assets/font.ttf
mv assets/font.ttf assets/fa-solid-900.ttf
```

**Good**:
```bash
curl -fsSL "$URL" -o assets/font.ttf
echo "$EXPECTED_SHA  assets/font.ttf" | sha256sum -c -
mv assets/font.ttf assets/fa-solid-900.ttf
```

---

## 5. `--key=value` ↔ `--key value` parity (rule id `SHELL_LINT_FLAG_PARITY`)

When a script's argument parser has a `--<flag>)` case-branch **AND that branch is value-taking** (consumes `$2` or does `shift 2`), it must also have a `--<flag>=*)` case branch. Vice versa: an `--<flag>=*)` case must also have a bare `--<flag>)` twin.

Boolean flags (`--<flag>)` with `shift` only, no `$2`) are skipped — `--verbose` doesn't need a `--verbose=*)` twin.

**Why** — PR #477's CLI parser supported `--threshold <N>` with input validation, but `--threshold=<N>` skipped that validation entirely. Either form should accept (or reject) the same inputs.

**Bad**:
```bash
case "$1" in
    --threshold)
        [[ "$2" =~ ^[0-9]+$ ]] || { echo "must be int" >&2; exit 2; }
        THRESHOLD="$2"; shift 2 ;;
esac
# missing --threshold=*) — `script --threshold=foo` parses silently
```

**Good**:
```bash
case "$1" in
    --threshold)
        [[ "$2" =~ ^[0-9]+$ ]] || { echo "must be int" >&2; exit 2; }
        THRESHOLD="$2"; shift 2 ;;
    --threshold=*)
        THRESHOLD="${1#--threshold=}"
        [[ "$THRESHOLD" =~ ^[0-9]+$ ]] || { echo "must be int" >&2; exit 2; }
        shift ;;
esac
```

---

## 10. Never delete `TMP`, `TEMP`, `TMPDIR`, `BATS_TMPDIR` or `HOME` recursively (rule id `SHELL_LINT_ENV_DIR_DELETE`)

The environment sets these names (Windows always sets `TMP`). A script that reuses one for its own directory deletes the machine's directory whenever it stops before its own `mktemp`. In bats, `teardown` runs even when `setup` skips.

**Why**: on 2026-12-25 a suite skipped for a missing PyYAML before its `mktemp`, and its `teardown` wiped `/tmp`.

**Bad**:
```bash
setup() { command -v python3 >/dev/null || skip "no python"; TMP="$(mktemp -d)"; }
teardown() { rm -rf "$TMP"; }
```

**Good**:
```bash
SANDBOX=""
setup() { command -v python3 >/dev/null || skip "no python"; SANDBOX="$(mktemp -d)"; }
teardown() { rm -rf "$SANDBOX"; }
```

`BATS_TEST_TMPDIR` needs no cleanup at all. The rule reads every `*.sh`, `*.bash` and `*.bats` of the tree and the git hooks, runs without shellcheck too, and has no exemption: another name always works. It does not see a delete through a second variable, a function argument, `find -delete`, or a `cd` into the directory followed by `rm -rf ./*`. Rule 11 covers the other names a suite deletes in `teardown`.

---

## 11. A bats `teardown` that is safe after a skip (rule ids `SHELL_LINT_TEARDOWN_STATUS`, `SHELL_LINT_TEARDOWN_UNSET`)

bats runs `teardown` also when `setup` skips or fails. If its last command is `[ … ] && cmd` and the test is false, the skipped test is reported as failed. If it deletes a variable that `setup` had not reached yet, it deletes the path the environment gave that name.

**Bad**:
```bash
setup() { command -v python3 >/dev/null || skip "no python"; WORK="$(mktemp -d)"; }
teardown() { [ -n "${WORK:-}" ] && rm -rf "$WORK"; }
```

**Good**:
```bash
WORK=""
setup() { command -v python3 >/dev/null || skip "no python"; WORK="$(mktemp -d)"; }
teardown() { [ -z "$WORK" ] || rm -rf "$WORK"; }
```

The rule reads every `*.bats` of the tree and runs without shellcheck too. `setup` also stops on any failing command, so a value set there counts only if nothing before it can fail: `WORK="$(mktemp -d)"` as its first command is fine. A variable from `setup_file` is the exception: bats reads the file again for each test, and `X=""` would wipe it, so set it first in `setup_file` instead. The rule does not see a delete inside a helper function, or a false test inside a final `if … fi`.

---

## 12. No `| grep -q` under pipefail (rule id `SHELL_LINT_PIPEFAIL_GREP_Q`)

`grep -q` (and `-m`) exits at its first match. If the command before the pipe is still writing, it gets SIGPIPE, and under `set -o pipefail` the pipeline reports that 141: a real match reads as "no match". It happens at random and never in msys bash, so it passes locally and turns a CI check red, or a gate wrong, some of the time.

**Bad**:
```bash
if echo "$hay" | grep -qF "$needle"; then
if some_command | grep -q x; then
```

**Good**:
```bash
if grep -qF -- "$needle" <<<"$hay"; then
if [ -n "$(some_command | grep x)" ]; then
```

`grep x >/dev/null` is not a way out: GNU grep stops at the first match there too. A here-string of an empty variable is one empty line, not no input: with `-v`, or a pattern that matches an empty line, use the `[ -n "$(…)" ]` form.

The same goes for `| head` anywhere in a pipeline (rule 6, `SHELL_LINT_PIPEFAIL_HEAD`): end it with `|| true`, not with `|| exit 1`, `|| x=""` or `|| echo none`: those also run when the pipeline did its work. `SHELL_LINT_UNREAD` means the lint could not follow a quote, heredoc, `case` or `[[` to its end and did not read what comes after; write that spot in a simpler form.

---

## Running the lint manually

```bash
# Repo-wide
bash agents/scripts/core/test-shell-lint.sh

# Single script
bash agents/scripts/core/test-shell-lint.sh --target scripts/dev/my-script.sh

# Bypass (emergency only — logged)
SMATCHET_SKIP_SHELL_LINT=1 bash agents/scripts/core/test-shell-lint.sh
```

Output format: `<path>:<line>: <rule-id>: <message>`. Final summary line `Passed: N  Failed: M` is consumed by `scripts/dev/test-all.sh`.
