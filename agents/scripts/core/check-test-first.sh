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
#   * `covered`: every named path matches `test_globs` (or the host's
#     `covered_seam_globs`, e.g. an existing scenario the PR does not change)
#     and is a FILE at
#     both the merge-base and the head, i.e. it pre-dates the change and
#     survives it (a test this PR adds or deletes is not prior coverage);
#   * `characterization <sha>`: <sha> is a non-merge commit in merge-base..head
#     that adds or modifies tests, deletes no test and touches no product
#     file (non-product files such as a driver script are fine), and is a
#     strict ancestor of every commit in the range that
#     touches product code (tests first). A merge commit counts only for what
#     the merge itself changed, so syncing the branch with the base is not a
#     product change;
#   * `n/a`: a non-empty reason follows.
# Honest limit: like the review verdict line, `covered` proves the named tests
# existed before the change, not that they exercise the changed lines — the
# code-review agent owns that judgement (agents/core/code-review.md step 4b).
#
# The rule's config is read from the MERGE-BASE copy of the config file when it
# carries a `coverage.test_first` block, so a PR cannot widen test_globs, drop
# the block or flip `blocking` to exempt itself.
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
    r = subprocess.run(["git", *args], capture_output=True, text=True,
                       encoding="utf-8", errors="replace")
    if r.returncode != 0:
        raise RuntimeError("git %s: %s" % (" ".join(args), r.stderr.strip()))
    return r.stdout

def test_first_of(cfg):
    return (cfg.get("coverage") or {}).get("test_first") if isinstance(cfg, dict) else None

try:
    with open(config_file, encoding="utf-8") as fh:
        work_cfg = json.load(fh)
except FileNotFoundError:
    print("check-test-first: no %s — rule not configured, nothing to check." % config_file)
    sys.exit(0)
except (OSError, ValueError) as e:
    print("check-test-first: cannot read %s: %s" % (config_file, e), file=sys.stderr)
    sys.exit(2)
tf = test_first_of(work_cfg)
if not tf:
    print("check-test-first: coverage.test_first not configured — nothing to check.")
    sys.exit(0)

def load(tf):
    g = lambda k: [x for x in tf.get(k, []) if isinstance(x, str) and x]
    return (g("product_globs"), g("test_globs"), g("exclude_globs"), tf.get("blocking") is True,
            g("covered_seam_globs"))

product_globs, test_globs, exclude_globs, blocking, covered_seam_globs = load(tf)

def matches(path, globs):
    return any(fnmatch.fnmatchcase(path, g) for g in globs)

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
    global product_globs, test_globs, exclude_globs, blocking, covered_seam_globs
    mb = git("merge-base", base, head).strip()
    head_sha = git("rev-parse", "--verify", head + "^{commit}").strip()
    # The rule's own config comes from the MERGE-BASE when it has one there, so
    # a PR cannot exempt itself (widen test_globs, drop the block, flip
    # `blocking`) in the same diff the check judges.
    top = git("rev-parse", "--show-toplevel").strip()
    rel = os.path.relpath(os.path.abspath(config_file), top).replace(os.sep, "/")
    if not rel.startswith("../"):
        shown_cfg = subprocess.run(["git", "show", "%s:%s" % (mb, rel)], capture_output=True, text=True,
                                   encoding="utf-8", errors="replace")
        if shown_cfg.returncode == 0:
            try:
                base_tf = test_first_of(json.loads(shown_cfg.stdout))
            except ValueError:
                base_tf = None
            if base_tf:
                (product_globs, test_globs, exclude_globs, blocking,
                 covered_seam_globs) = load(base_tf)
    if not product_globs or not test_globs:
        raise RuntimeError("coverage.test_first needs non-empty product_globs and test_globs")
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
                "if not, land characterization tests in a commit before any product change "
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
            with open(body_file, encoding="utf-8", errors="replace") as fh:
                body = fh.read()
        except OSError as e:
            raise RuntimeError("cannot read body %s: %s" % (body_file, e))
    else:
        body = os.environ.get("PR_BODY", "") or ""

    # Text GitHub does not render as a plain line cannot carry the evidence: HTML
    # comments (closed or not), fenced code blocks and indented (4-space / tab)
    # code lines. CRLF normalised first. A blockquote `>` prefix is allowed.
    stripped = re.sub(r'(?s)<!--.*?(?:-->|\Z)', '', body.replace('\r\n', '\n'))
    stripped = re.sub(r'(?ms)^[ \t]*(`{3,}|~{3,}).*?(?:^[ \t]*\1[`~]*[ \t]*$|\Z)', '', stripped)
    stripped = re.sub(r'(?m)^(?: {4,}|\t).*$', '', stripped)
    line_re = re.compile(
        r'(?mi)^ {0,3}(?:>\s*)*(?:[-*+]\s+)?(?:\[[ xX]\]\s+)?[*_`]*test-first[*_`]*\s*:[*_]*\s*'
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

    def kind_at(rev, path):
        r = subprocess.run(["git", "cat-file", "-t", "%s:%s" % (rev, path)], capture_output=True, text=True,
                           encoding="utf-8", errors="replace")
        return r.stdout.strip() if r.returncode == 0 else ""

    if kind == "covered":
        # Candidate paths: backticked spans, else comma/whitespace-separated tokens.
        tokens = re.findall(r'`([^`\n]+)`', rest) or re.split(r'[\s,;]+', rest)
        paths = [re.sub(r'^\./', '', t.strip()).strip('.,;:') for t in tokens]
        # A test file, or an in-tree test seam the host declares in
        # covered_seam_globs (e.g. a scenario TU: product code that exists to
        # drive and assert). A seam this PR changes is not prior coverage —
        # it is part of the change (a file cannot vouch for itself).
        paths = [p for p in paths if p and (is_test(p) or matches(p, covered_seam_globs))]
        if not paths:
            verdict(False, "`test-first: covered` names no test file matching %s." % ", ".join(test_globs + covered_seam_globs))
        self_cited = [p for p in paths if not is_test(p) and p in changed]
        if self_cited:
            verdict(False, "`test-first: covered` cites a test seam this PR itself changes, which is part of "
                    "the change, not prior coverage: %s." % ", ".join(self_cited))
        # A covering test is a FILE that existed before the change and still
        # exists after it — not a directory, not a test this PR adds or deletes.
        bad = [p for p in paths if kind_at(mb, p) != "blob" or kind_at(head_sha, p) != "blob"]
        if bad:
            verdict(False, "`test-first: covered` must name test files present both at the merge-base %s "
                    "and at the head (a directory, a test this PR adds, or one it deletes is not prior "
                    "coverage): %s." % (mb[:12], ", ".join(bad)))
        verdict(True, "covered by %s (present at merge-base %s and head)." % (", ".join(paths), mb[:12]))

    # characterization <sha> (optionally backticked)
    sm = re.match(r'\s+`?([0-9a-fA-F]{7,40})`?(?![0-9A-Za-z])', rest)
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
    status = [ln.split("\t", 1) for ln in
              git("diff-tree", "--no-commit-id", "--name-status", "--no-renames", "-r", sha).splitlines()
              if "\t" in ln]
    # A characterization commit adds or modifies tests and deletes nothing. It
    # may also touch non-product files (a driver script, a test CMake list): a
    # non-product edit is never ordering-gated anywhere in the PR, so allowing
    # it here opens nothing. It may NOT touch any product file — not even a
    # new test seam such as a scenario: git cannot tell a new seam from a
    # behaviour change hidden in it (a copy of a scenario minus its path
    # confinement, a repointed registry entry). A new scenario ships as its own
    # PR first and is then cited with `covered`.
    rejected = [p for st, p in status
                if is_product(p) or (st.startswith("D") and is_test(p))]
    evidence = [p for st, p in status if st[:1] in ("A", "M") and is_test(p)]
    if rejected or not evidence:
        verdict(False, "characterization commit %s must only add or modify tests (plus non-product files), "
                "touching no product file and deleting no test%s." % (sha[:12],
                (": " + ", ".join(rejected[:3])) if rejected else ""))
    late = []
    for c in range_commits:
        if len(git("rev-list", "--parents", "-n", "1", c).split()) > 2:
            # A merge: only what the merge itself changed (paths differing from
            # EVERY parent). Syncing with the base brings the base's own product
            # commits, which are not this PR's behaviour change.
            files = git("diff-tree", "--no-commit-id", "--name-only", "-c", c).splitlines()
        else:
            files = git("diff-tree", "--no-commit-id", "--name-only", "--no-renames", "-r", c).splitlines()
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
except Exception as e:  # noqa: BLE001 — any fault but a verdict (SystemExit) is "cannot verify"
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
        mkdir -p src/scen && echo 'old seam' > src/scen/OldScenario.cpp && echo 'reg' > src/scen/Registry.cpp
        printf '{"coverage":{"test_first":{"product_globs":["src/*"],"test_globs":["tests/*"],"covered_seam_globs":["src/scen/*Scenario.cpp"],"blocking":true}}}' > cfg.json
        git add -A && git commit -qm base
        git checkout -qb feat
        echo 'pin' > tests/f_test.cpp && git add -A && git commit -qm 'test(characterize): f'
        echo 'int f(){return 2;}' > src/f.cpp && git add -A && git commit -qm 'fix: f'
        git checkout -qb late develop
        echo 'int f(){return 3;}' > src/f.cpp && git add -A && git commit -qm 'fix: f first'
        echo 'pin' > tests/late_test.cpp && git add -A && git commit -qm 'test: after the fact'
        git checkout -qb del develop
        git rm -q tests/old_test.cpp && mkdir -p tests && echo 'weaker' > tests/new_test.cpp && git add -A && git commit -qm 'test: swap the pin'
        echo 'int f(){return 4;}' > src/f.cpp && git add -A && git commit -qm 'fix: f unpinned'
        git checkout -qb seam develop
        mkdir -p scripts && echo 'drive' > scripts/test-new.sh && echo 'pin' > tests/n_test.cpp
        echo 'new seam' > src/scen/NewScenario.cpp && git add -A && git commit -qm 'test(characterize): with a new scenario'
        echo 'int f(){return 6;}' > src/f.cpp && git add -A && git commit -qm 'fix: f after seam'
        git checkout -qb drv develop
        mkdir -p scripts && echo 'drive' > scripts/test-d.sh && echo 'pin' > tests/d_test.cpp && git add -A && git commit -qm 'test(characterize): test + driver'
        echo 'int f(){return 7;}' > src/f.cpp && git add -A && git commit -qm 'fix: f after driver'
        git checkout -qb rmdoc develop
        echo 'doc' > notes.md && git add -A && git commit -qm 'docs'
        git rm -q notes.md && echo 'pin' > tests/r_test.cpp && git add -A && git commit -qm 'test(characterize): pin + drop a doc'
        echo 'int f(){return 8;}' > src/f.cpp && git add -A && git commit -qm 'fix: f after rm'
        git checkout -qb noevid develop
        mkdir -p scripts && echo 'drive' > scripts/test-only.sh && git add -A && git commit -qm 'test: a driver, no test'
        echo 'int f(){return 9;}' > src/f.cpp && git add -A && git commit -qm 'fix: f with no pin'
        git checkout -qb selfcite develop
        echo 'loosened' >> src/scen/OldScenario.cpp && git add -A && git commit -qm 'fix: change the scenario'
        git checkout -qb sync develop
        echo 'doc' > notes.md && git add -A && git commit -qm 'docs: plan'
        git checkout -q develop && echo 'int g(){return 0;}' > src/g.cpp && git add -A && git commit -qm 'develop moves'
        git checkout -q sync && git merge -q --no-edit develop
        echo 'pin' > tests/s_test.cpp && git add -A && git commit -qm 'test(characterize): f'
        echo 'int f(){return 5;}' > src/f.cpp && git add -A && git commit -qm 'fix: f after sync'
    ) >/dev/null 2>&1 || { echo "check-test-first selftest: fixture setup failed" >&2; return 2; }
    # `set -e` is inert inside a subshell guarded by `||`, so prove every
    # fixture branch got its full history rather than trusting the chain.
    local b n
    for b in feat:3 late:3 del:3 seam:3 drv:3 rmdoc:4 noevid:3 selfcite:2 sync:6; do
        n="$(git -C "$tmp" rev-list --count "${b%%:*}" 2>/dev/null || echo 0)"
        [ "$n" -ge "${b##*:}" ] || { echo "check-test-first selftest: fixture branch ${b%%:*} incomplete ($n commits)" >&2; return 2; }
    done
    local first; first="$(git -C "$tmp" rev-parse feat~1)"
    local last; last="$(git -C "$tmp" rev-parse feat)"
    local after; after="$(git -C "$tmp" rev-parse late)"
    local delsha; delsha="$(git -C "$tmp" rev-parse del~1)"
    local syncchar; syncchar="$(git -C "$tmp" rev-parse sync~1)"
    local seamsha; seamsha="$(git -C "$tmp" rev-parse seam~1)"
    local drvsha; drvsha="$(git -C "$tmp" rev-parse drv~1)"
    local rmsha; rmsha="$(git -C "$tmp" rev-parse rmdoc~1)"
    local noevsha; noevsha="$(git -C "$tmp" rev-parse noevid~1)"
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
    head_ref=del
    expect 1 "a characterization commit that deletes a test fails, even beside an added one" "test-first: characterization $delsha — x"
    head_ref=seam
    expect 1 "a characterization commit that adds a new scenario (product) fails" "test-first: characterization $seamsha — x"
    # Pin the product-file rule itself, not only the late-ordering backstop
    # that also rejects this commit.
    case "$out" in *"touching no product file"*) ;; *) echo "selftest FAIL: product-file rule did not fire: $out" >&2; rc=1 ;; esac
    head_ref=drv
    expect 0 "tests plus a non-product driver script is characterization" "test-first: characterization $drvsha — pins f"
    head_ref=rmdoc
    expect 0 "a characterization commit may delete a non-product file" "test-first: characterization $rmsha — pins f"
    head_ref=noevid
    expect 1 "a characterization commit with no test file (driver only) fails" "test-first: characterization $noevsha — x"
    head_ref=feat
    expect 0 "an existing, unchanged scenario is valid covering evidence" "test-first: covered — src/scen/OldScenario.cpp"
    expect 0 "a ./-prefixed covering path is accepted" "test-first: covered — ./src/scen/OldScenario.cpp"
    expect 1 "a product file outside covered_seam_globs is not covering evidence" "test-first: covered — src/scen/Registry.cpp"
    head_ref=selfcite
    expect 1 "a scenario the PR itself changes cannot cite itself as coverage" "test-first: covered — src/scen/OldScenario.cpp"
    head_ref=sync
    expect 0 "a sync merge from the base before the tests is not a product change" "test-first: characterization $syncchar — pins f"
    head_ref=feat
    expect 1 "covered naming a directory fails" "test-first: covered — tests/"
    expect 0 "backticked sha passes" "test-first: characterization \`$first\` — pins f"
    # The config is read from the merge-base: flipping `blocking` in the PR's
    # own tree must not exempt it.
    sed -i 's/"blocking":true/"blocking":false/' "$tmp/cfg.json"
    expect 1 "a PR cannot switch its own check to WARN" "nothing"
    git -C "$tmp" checkout -q cfg.json
    # An untracked config (no copy at the merge-base) is read from the tree.
    printf '{"coverage":{"test_first":{"product_globs":["src/*"],"test_globs":["tests/*"],"blocking":false}}}' > "$tmp/warn.json"
    printf 'nothing' > "$tmp/body.md"
    out="$(cd "$tmp" && _run develop feat "$tmp/body.md" "$tmp/warn.json" 2>&1)" && st=0 || st=$?
    case "$st:$out" in 0:*"::warning title=test-first::"*) ;; *) echo "selftest FAIL: missing line only WARNs when not blocking — rc=$st: $out" >&2; rc=1 ;; esac
    if [ "$rc" -eq 0 ]; then echo "check-test-first --selftest: PASS (22/22)"; fi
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
