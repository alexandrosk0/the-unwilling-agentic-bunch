#!/usr/bin/env bash
# check-test-first.sh — verify a PR's `test-first:` evidence line against git
# (docs/agent-rules/ship-loops.md § Test-first).
#
# The rule: before a behaviour change, the code about to change is covered by
# tests; any gap is closed FIRST by characterization tests landed as their own
# commit, before the change. The PR body records which case applies, one line:
#
#   test-first: covered — <existing test file(s)>
#   test-first: characterization <sha> — <what it pins>
#   test-first: n/a — <reason>
#
# What this checks, deterministically and cheaply, from git alone:
#   * the line is required only when the PR changes product code
#     (project.config.json `coverage.test_first.product_globs`, minus
#     `exclude_globs` such as vendored code, minus `test_globs`);
#   * `covered`: every named test path matches `test_globs` and EXISTS at the
#     merge-base, i.e. it pre-dates the change (a test added by this PR is not
#     "already covered");
#   * `characterization <sha>`: <sha> is a non-merge commit in merge-base..head,
#     every path it touches matches `test_globs`, and it is a strict ancestor of
#     every commit in the range that touches product code (tests first);
#   * `n/a`: a non-empty reason follows.
# Honest limit: like the review verdict line, `covered` proves the named tests
# existed before the change, not that they exercise the changed lines — the
# code-review agent owns that judgement (agents/core/code-review.md step 4b).
#
# WARN-first: with `coverage.test_first.blocking` false (the default) a missing
# or failing line prints a `::warning::` and exits 0; true makes it exit 1.
# No `coverage.test_first` block in the config → the rule is not configured for
# this project → exit 0 (a portable no-op for a consumer with no product code).
#
# Usage:
#   check-test-first.sh --base <ref> [--head <ref>] [--body <file>] [--config <file>]
#   (each value flag also takes the --flag=value form)
#   check-test-first.sh --selftest
# The PR body comes from --body, else $PR_BODY. --head defaults to HEAD.
#
# Exit: 0 = satisfied / not required / WARN-only (a WARN run exits 0 even when
#       git cannot verify); 1 = failed while blocking (or --selftest failure);
#       2 = usage / config error, or git cannot verify while blocking.
#
# selftest: asserts-failure
set -euo pipefail

_ctf_self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=agents/scripts/core/lib/resolve-py.sh
. "$_ctf_self/lib/resolve-py.sh"
PY="$(resolve_py)" || { echo "check-test-first: python3 required (no working interpreter on PATH)" >&2; exit 2; }

usage() {
    echo "usage: check-test-first.sh --base <ref> [--head <ref>] [--body <file>] [--config <file>] | --selftest" >&2
}

# _run <base> <head> <body-file> <config-file> — the check itself. Every input
# reaches python through argv / files, never through the program text.
_run() {
    "$PY" - "$1" "$2" "$3" "$4" <<'PY'
import fnmatch, json, os, re, subprocess, sys

base, head, body_file, config_file = sys.argv[1:5]

def git(*args):
    r = subprocess.run(["git", *args], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError("git %s: %s" % (" ".join(args), r.stderr.strip()))
    return r.stdout

try:
    with open(config_file, encoding="utf-8") as fh:
        cfg = json.load(fh)
except FileNotFoundError:
    print("check-test-first: no %s — rule not configured, nothing to check." % config_file)
    sys.exit(0)
except (OSError, ValueError) as e:
    print("check-test-first: cannot read %s: %s" % (config_file, e), file=sys.stderr)
    sys.exit(2)
tf = (cfg.get("coverage") or {}).get("test_first")
if not tf:
    print("check-test-first: coverage.test_first not configured — nothing to check.")
    sys.exit(0)
product_globs = [g for g in tf.get("product_globs", []) if isinstance(g, str) and g]
test_globs = [g for g in tf.get("test_globs", []) if isinstance(g, str) and g]
exclude_globs = [g for g in tf.get("exclude_globs", []) if isinstance(g, str) and g]
blocking = tf.get("blocking") is True
if not product_globs or not test_globs:
    print("check-test-first: coverage.test_first needs non-empty product_globs and test_globs", file=sys.stderr)
    sys.exit(2)

# Git pathspec glob semantics: `*` also matches `/`, as fnmatchcase does.
def is_test(path):
    return any(fnmatch.fnmatchcase(path, g) for g in test_globs)

def is_product(path):
    return (not is_test(path)
            and not any(fnmatch.fnmatchcase(path, g) for g in exclude_globs)
            and any(fnmatch.fnmatchcase(path, g) for g in product_globs))

# An environment fault (git cannot resolve a ref, a shallow clone without the
# merge-base, an unreadable body file) is not evidence about the PR: it exits 2
# only while blocking; WARN-first, it annotates and passes, so this check can
# never red a PR before the graduation flips `blocking`.
def main():
    mb = git("merge-base", base, head).strip()
    head_sha = git("rev-parse", "--verify", head + "^{commit}").strip()
    changed = [p for p in git("diff", "--name-only", "--no-renames", mb, head_sha).splitlines() if p]

    product_changed = [p for p in changed if is_product(p)]
    if not product_changed:
        print("check-test-first: not required — no product code changed.")
        sys.exit(0)

    def verdict(ok, msg):
        if ok:
            print("check-test-first: OK — " + msg)
            sys.exit(0)
        text = ("test-first: " + msg + " Before changing behaviour, confirm existing tests cover it; "
                "if not, land characterization tests as the branch's first commit "
                "(docs/agent-rules/ship-loops.md § Test-first).")
        if blocking:
            print("check-test-first: FAIL — " + text, file=sys.stderr)
            sys.exit(1)
        # WARN-first: annotate, never red the check.
        print("::warning title=test-first::" + text)
        print("check-test-first: WARN (not blocking) — " + msg)
        sys.exit(0)

    body = ""
    if body_file:
        try:
            with open(body_file, encoding="utf-8") as fh:
                body = fh.read()
        except OSError as e:
            raise RuntimeError("cannot read body %s: %s" % (body_file, e))
    else:
        body = os.environ.get("PR_BODY", "") or ""

    # Text GitHub does not render as a plain line cannot carry the evidence: HTML
    # comments (closed or not) and fenced code blocks. CRLF normalised first.
    stripped = re.sub(r'(?s)<!--.*?(?:-->|\Z)', '', body.replace('\r\n', '\n'))
    stripped = re.sub(r'(?ms)^[ \t]*(`{3,}|~{3,}).*?(?:^[ \t]*\1[`~]*[ \t]*$|\Z)', '', stripped)
    line_re = re.compile(
        r'(?mi)^\s*(?:[-*+]\s+)?(?:\[[ xX]\]\s+)?[*_`]*test-first[*_`]*\s*:[*_]*\s*'
        r'(?P<kind>covered|characterization|n/a)\b(?P<rest>.*)$')
    m = line_re.search(stripped)
    shown = ", ".join(product_changed[:3]) + (" …" if len(product_changed) > 3 else "")
    if not m:
        verdict(False, "MISSING `test-first:` line in the PR body (product code changed: %s). Add "
                "`test-first: covered — <test files>`, `test-first: characterization <sha> — <what>` "
                "or `test-first: n/a — <reason>`." % shown)
    kind = m.group("kind").lower()
    rest = m.group("rest")

    if kind == "n/a":
        reason = re.sub(r'^[\s—–:-]+', '', rest).strip()
        if not reason or reason.startswith("<"):
            verdict(False, "`test-first: n/a` needs a reason (`n/a — <why no behaviour changes>`).")
        verdict(True, "n/a — %s" % reason)

    if kind == "covered":
        # Candidate paths: backticked spans, else comma/whitespace-separated tokens.
        tokens = re.findall(r'`([^`\n]+)`', rest) or re.split(r'[\s,;]+', rest)
        paths = [t.strip().strip('.,;:') for t in tokens]
        paths = [p for p in paths if p and is_test(p)]
        if not paths:
            verdict(False, "`test-first: covered` names no test file matching %s." % ", ".join(test_globs))
        missing = []
        for p in paths:
            r = subprocess.run(["git", "cat-file", "-e", "%s:%s" % (mb, p)], capture_output=True)
            if r.returncode != 0:
                missing.append(p)
        if missing:
            verdict(False, "`test-first: covered` names test(s) that do not exist at the merge-base %s "
                    "(missing, or added by this PR, so not prior coverage): %s." % (mb[:12], ", ".join(missing)))
        verdict(True, "covered by %s (present at merge-base %s)." % (", ".join(paths), mb[:12]))

    # characterization <sha>
    sm = re.match(r'\s+([0-9a-fA-F]{7,40})\b', rest)
    if not sm:
        verdict(False, "`test-first: characterization` needs the commit sha: `characterization <sha> — <what it pins>`.")
    try:
        sha = git("rev-parse", "--verify", "--quiet", sm.group(1) + "^{commit}").strip()
    except RuntimeError:
        verdict(False, "`test-first: characterization %s` does not name a commit." % sm.group(1))
    range_commits = [c for c in git("rev-list", "%s..%s" % (mb, head_sha)).split() if c]
    if sha not in range_commits:
        verdict(False, "characterization commit %s is not on this PR (%s..%s)." % (sha[:12], mb[:12], head_sha[:12]))
    if len(git("rev-list", "--parents", "-n", "1", sha).split()) > 2:
        verdict(False, "characterization commit %s is a merge commit; land the tests as a plain commit." % sha[:12])
    touched = [p for p in git("diff-tree", "--no-commit-id", "--name-only", "--no-renames", "-r", sha).splitlines() if p]
    non_test = [p for p in touched if not is_test(p)]
    if not touched or non_test:
        verdict(False, "characterization commit %s must touch only test paths; it also touches: %s."
                % (sha[:12], ", ".join(non_test[:3]) or "(nothing)"))
    late = []
    for c in range_commits:
        files = git("diff-tree", "--no-commit-id", "--name-only", "--no-renames", "-r", "-m", c).splitlines()
        if not any(is_product(p) for p in files if p):
            continue
        if c == sha or subprocess.run(["git", "merge-base", "--is-ancestor", sha, c]).returncode != 0:
            late.append(c[:12])
    if late:
        verdict(False, "characterization commit %s does not precede the product change(s) in %s — "
                "tests must land first." % (sha[:12], ", ".join(late)))
    verdict(True, "characterization tests %s land before every product change." % sha[:12])

try:
    main()
except RuntimeError as e:
    if blocking:
        print("check-test-first: cannot verify — %s" % e, file=sys.stderr)
        sys.exit(2)
    print("::warning title=test-first::test-first check could not run: %s" % e)
    print("check-test-first: WARN (not blocking) — could not verify: %s" % e)
    sys.exit(0)
PY
}

# --- selftest ----------------------------------------------------------------
# Builds a throwaway repo and asserts both directions: a violating PR must FAIL
# under blocking (and only WARN when not blocking), a compliant one must pass.
run_selftest() {
    local tmp rc=0 out st
    tmp="$(mktemp -d)" || return 2
    # shellcheck disable=SC2064  # expand now: $tmp is fixed for this run
    trap "rm -rf '$tmp'" RETURN
    (
        cd "$tmp" && git init -q -b develop . && git config user.email t@t && git config user.name t
        mkdir -p src tests
        echo 'int f(){return 1;}' > src/f.cpp
        echo 'old' > tests/old_test.cpp
        printf '{"coverage":{"test_first":{"product_globs":["src/*"],"test_globs":["tests/*"],"blocking":true}}}' > cfg.json
        git add -A && git commit -qm base
        git checkout -qb feat
        echo 'pin' > tests/f_test.cpp && git add -A && git commit -qm 'test(characterize): f'
        echo 'int f(){return 2;}' > src/f.cpp && git add -A && git commit -qm 'fix: f'
        git checkout -qb late develop
        echo 'int f(){return 3;}' > src/f.cpp && git add -A && git commit -qm 'fix: f first'
        echo 'pin' > tests/late_test.cpp && git add -A && git commit -qm 'test: after the fact'
    ) >/dev/null 2>&1 || { echo "check-test-first selftest: fixture setup failed" >&2; return 2; }
    local first; first="$(git -C "$tmp" rev-parse feat~1)"
    local last; last="$(git -C "$tmp" rev-parse feat)"
    local after; after="$(git -C "$tmp" rev-parse late)"
    local head_ref=feat

    expect() {  # <want-rc> <label> <body>
        printf '%s' "$3" > "$tmp/body.md"
        out="$(cd "$tmp" && _run develop "$head_ref" "$tmp/body.md" "$tmp/cfg.json" 2>&1)" && st=0 || st=$?
        if [ "$st" -ne "$1" ]; then
            echo "selftest FAIL: $2 — want rc=$1, got rc=$st: $out" >&2; rc=1
        fi
    }
    expect 1 "missing line fails when blocking" "## Intent\nx"
    expect 0 "characterization first passes" "test-first: characterization $first — pins f"
    expect 1 "characterization naming the product commit fails" "test-first: characterization $last — x"
    expect 1 "covered by a test the PR added fails" "test-first: covered — tests/f_test.cpp"
    expect 0 "covered by a pre-existing test passes" "test-first: covered — \`tests/old_test.cpp\`"
    expect 1 "line inside an HTML comment does not count" "<!-- test-first: n/a — docs -->"
    expect 0 "n/a with a reason passes" "test-first: n/a — comment-only change"
    head_ref=late
    expect 1 "tests-only commit AFTER the product change fails" "test-first: characterization $after — late"
    head_ref=feat
    sed -i 's/"blocking":true/"blocking":false/' "$tmp/cfg.json"
    expect 0 "missing line only WARNs when not blocking" "nothing"
    if [ "$rc" -eq 0 ]; then echo "check-test-first --selftest: PASS (9/9)"; fi
    return "$rc"
}

BASE="" HEAD_REF="HEAD" BODY="" CONFIG=""
while [ $# -gt 0 ]; do
    case "$1" in
        --selftest) run_selftest; exit $? ;;
        --base)     [ $# -ge 2 ] || { usage; exit 2; }; BASE="$2"; shift 2 ;;
        --base=*)   BASE="${1#*=}"; shift ;;
        --head)     [ $# -ge 2 ] || { usage; exit 2; }; HEAD_REF="$2"; shift 2 ;;
        --head=*)   HEAD_REF="${1#*=}"; shift ;;
        --body)     [ $# -ge 2 ] || { usage; exit 2; }; BODY="$2"; shift 2 ;;
        --body=*)   BODY="${1#*=}"; shift ;;
        --config)   [ $# -ge 2 ] || { usage; exit 2; }; CONFIG="$2"; shift 2 ;;
        --config=*) CONFIG="${1#*=}"; shift ;;
        -h|--help)  usage; exit 0 ;;
        *)          usage; exit 2 ;;
    esac
done
[ -n "$BASE" ] || { usage; exit 2; }
if [ -z "$CONFIG" ]; then
    CONFIG="${PROJECT_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}/project.config.json"
fi
_run "$BASE" "$HEAD_REF" "$BODY" "$CONFIG"
