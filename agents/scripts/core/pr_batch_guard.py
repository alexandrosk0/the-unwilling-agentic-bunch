#!/usr/bin/env python3
"""pr_batch_guard.py - refuse to open a pull request that belongs in an existing one.

Mechanical half of docs/agent-rules/ship-loops.md § PR batching. Reads a PreToolUse
tool call (JSON on stdin) and denies `gh pr create` or a GitHub-MCP
`create_pull_request` when one of these holds:

  ledger  the diff is only ledger rows and is not the rolling ledger branch, or
          holds fewer than `ledger_rows` new rows;
  bump    another open PR already moves the agent-layer pointer;
  small   the diff is under both `small_files` and `small_lines` while this author
          has another open PR it can ride in;
  cap     this author already has `max_open` open PRs.

Escape: a `pr-split: <reason>` line in the PR body. It stays in the PR, so every
split is visible to a reviewer.

It is a workflow nudge, not a security boundary: anything it cannot read (no gh,
no network, unparseable input) allows the call. Allow = no output, exit 0.
Deny = a permissionDecision JSON, exit 0.

A body it cannot read (a pipe, an unknown variable) allows the call too: the escape
may be in it.

Limits: `pr_batching` in project.config.json overrides DEFAULTS key by key.
Test seam: PR_BATCH_GUARD_OPEN_JSON names a file used in place of `gh pr list`.
"""
import datetime
import json
import os
import re
import shlex
import subprocess
import sys

DEFAULTS = {"max_open": 6, "small_files": 10, "small_lines": 200, "ledger_rows": 10}
LEDGER_BRANCH = "chore/ledger-rows"
LEDGER_PATH = re.compile(r"^docs/self-improvement/[^/]+\.jsonl$")
BUMP_TITLE = re.compile(r"^chore\(agent-layer\):\s*bump\b", re.I)
SPLIT = re.compile(r"(?:\b|(?<=[\\`]n))pr-split:[ \t]*(?!<)(\S[^\n]{9,})", re.I)
MCP_TOOL = re.compile(r"^mcp__.+__create_pull_request$")
STAMP = re.compile(r"\b\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d")
READ = r"(?:cat|Get-Content|gc)[ \t]+(?:-(?:Raw|Path|LiteralPath)[ \t]+)*('[^']+'|\"[^\"]+\"|[^\s)|;<]+)"
CAT = re.compile(r"\$?\([ \t]*" + READ + r"[^)]*\)", re.I)
READ_CMD = re.compile(r"(?<![\w-])" + READ, re.I)
HEREDOC = re.compile(r"<<-?[ \t]*(['\"]?)(\w+)\1([^\n]*)\n.*?^[ \t]*\2[ \t]*$", re.S | re.M)
OPERATORS = set("();<>|&\n")
VALUE_FLAGS = {"-t": "title", "--title": "title", "-F": "body_file", "--body-file": "body_file",
               "-H": "head", "--head": "head", "-B": "base", "--base": "base",
               "-R": "repo", "--repo": "repo", "-b": "body", "--body": "body"}


def run(args, cwd, timeout=20):
    try:
        p = subprocess.run(args, cwd=cwd, timeout=timeout, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    except (OSError, ValueError, subprocess.SubprocessError):
        return None
    return p.stdout.decode("utf-8", "replace") if p.returncode == 0 else None


def native(path):
    """A Git Bash path (/c/..., /tmp/...) as a drive path; anything else unchanged."""
    if os.name != "nt" or not path.startswith("/"):
        return path
    return (run(["cygpath", "-m", path], None) or path).strip()


def expand(word, cwd):
    """word with $VAR / ${VAR} / $env:VAR filled in; what is unknown keeps its $."""
    def value(m):
        return cwd if m.group(1) == "PWD" else os.environ.get(m.group(1), m.group(0))
    return re.sub(r"\$\{?(?:env:)?(\w+)\}?", value, word)


def simple_commands(text, powershell=False):
    if powershell:
        text = re.sub(r"`\r?\n", " ", text)
    text = HEREDOC.sub(lambda m: m.group(3) + "\n", text)
    if not powershell:
        text = re.sub(r"\\\r?\n", " ", text)
    lex = shlex.shlex(text, posix=True,
                      punctuation_chars="".join(sorted(OPERATORS)))
    lex.whitespace = " \t\r"
    lex.whitespace_split = True              # keeps the colon in C:/x and owner:branch
    if powershell:
        lex.escape = ""
    lex.commenters = ""
    words = []
    for tok in lex:
        if tok and set(tok) <= OPERATORS:
            yield words
            words = []
        else:
            words.append(tok)
    yield words


def parse_create(words):
    """The flags of a `gh pr create` simple command, or None."""
    i = 0
    while i < len(words) and re.match(r"^(\w+=.*|\$|\$\w+|=|\{|if|then|else|do|!|env|command|time|timeout|\d+[smh]?)$", words[i], re.S):
        i += 1
    if i >= len(words) or not re.search(r"(^|[/\\])gh(\.exe)?$", words[i]):
        return None
    opts, positional, i = {}, [], i + 1
    while i < len(words):
        w = words[i]
        name, eq, val = w.partition("=")
        if w in VALUE_FLAGS and i + 1 < len(words):
            opts[VALUE_FLAGS[w]] = words[i + 1]
            i += 1
        elif eq and name in VALUE_FLAGS:
            opts[VALUE_FLAGS[name]] = val
        elif w in ("-h", "--help", "--dry-run"):
            return None
        elif not w.startswith("-"):
            positional.append(w)
        i += 1
    return opts if positional[:2] in (["pr", "create"], ["pr", "new"]) else None


def find_create(text, cwd, powershell=False):
    """(flags, cwd) of the first PR creation in a shell command, or None."""
    try:
        for words in simple_commands(text, powershell):
            if words and words[0] in ("cd", "pushd", "Set-Location"):
                to = [w for w in words[1:] if w not in ("--", "-Path", "-LiteralPath")]
                if to:                       # a later word is only the fd number of a redirect
                    cwd = os.path.join(cwd, native(expand(to[0], cwd)))
                continue
            opts = parse_create(words)
            if opts is not None:
                return opts, cwd
        text = HEREDOC.sub(lambda m: m.group(3) + "\n", text)
        inner = re.search(r"\$\([ \t]*(gh[ \t]+pr[ \t]+create\b.*)", text, re.S)
        return find_create(inner.group(1), cwd, powershell) if inner else None
    except ValueError:                       # unbalanced quoting: nothing to judge
        return None


def slug_of(url):
    m = re.search(r"[:/]([^/:]+/[^/]+?)(?:\.git)?/?\s*$", url or "")
    return m.group(1).lower() if m else ""


def ref_of(cwd, head):
    """The local or pushed ref of a PR head ("" = the checkout), or None."""
    if not head:
        return "HEAD"
    head = head.split(":")[-1]
    for ref in (head, "origin/" + head):
        if run(["git", "rev-parse", "--verify", "-q", ref + "^{commit}"], cwd):
            return ref
    return None


def diff_of(cwd, base, head):
    """[(added+deleted, added, path)] from the merge base, or None when unreadable."""
    ref = ref_of(cwd, head)
    if ref is None:
        return None
    out = run(["git", "-c", "core.quotepath=off", "diff", "--numstat", "--no-renames",
               "origin/%s...%s" % (base, ref)], cwd)
    if out is None:
        return None
    rows = []
    for line in out.splitlines():
        parts = line.split("\t", 2)
        if len(parts) == 3:
            add, rem = (int(p) if p.isdigit() else 0 for p in parts[:2])
            rows.append((add + rem, add, parts[2]))
    return rows


def open_prs(cwd, repo):
    fake = os.environ.get("PR_BATCH_GUARD_OPEN_JSON")
    if fake:
        with open(fake, encoding="utf-8") as f:
            return json.load(f)
    out = run(["gh", "pr", "list", "--state", "open", "--author", "@me", "--limit", "100",
               "--json", "number,title,headRefName"] + (["--repo", repo] if repo else []), cwd)
    return None if out is None else json.loads(out)


def limits(cwd):
    top = (run(["git", "rev-parse", "--show-toplevel"], cwd) or "").strip()
    conf = dict(DEFAULTS)
    try:
        with open(os.path.join(top, "project.config.json"), encoding="utf-8") as f:
            own = json.load(f).get("pr_batching") or {}
        conf.update({k: v for k, v in own.items() if k in DEFAULTS and type(v) is int and v >= 0})
    except (OSError, ValueError, AttributeError):
        pass
    return conf


def day_old(cwd, base, head):
    """Whether the oldest ledger row the branch adds is over a day old."""
    out = run(["git", "diff", "-U0", "origin/%s...%s" % (base, ref_of(cwd, head)), "--",
               "docs/self-improvement"], cwd) or ""
    found = [STAMP.search(line) for line in out.splitlines() if line.startswith("+{")]
    stamps = sorted(m.group(0) for m in found if m)
    limit = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=1)
    return bool(stamps) and stamps[0] < limit.strftime("%Y-%m-%dT%H:%M:%S")


def unread_body(data, opts, cwd, powershell):
    """(text of the body files, True when a body source could not be read)."""
    raw = opts.get("body") or ""
    paths = CAT.findall(raw)
    var = re.match(r"^\s*\$\{?(\w+)\}?\s*$", raw)
    if var:                                  # the body is one variable: find what this command put in it
        value = re.search(r"(?:^|[\s;&])\$?%s[ \t]*=[ \t]*(.*)" % var.group(1), data, re.S)
        if not value or re.match(r"\"?\$\((?![ \t]*cat\b)", value.group(1)):
            return "", True
    if var or (powershell and not raw):      # --body (Get-Content x): the paren ends the word list
        paths += READ_CMD.findall(HEREDOC.sub("", data))
    if "$(" in re.sub(r"\$\(\s*cat\s*\)", "", CAT.sub("", raw)):
        return "", True
    paths = [path.strip("'\"") for path in paths]
    if opts.get("body_file") == "-":
        return "", "<<" not in data or "<<<" in data
    if opts.get("body_file"):
        paths.append(opts["body_file"])
    text = ""
    for word in paths:
        path = expand(word, cwd)
        if powershell:
            path = path.replace("\\", "/")
        try:
            with open(os.path.join(cwd, native(path)), encoding="utf-8") as f:
                text += "\n" + f.read()
        except (OSError, ValueError):
            written = r"(?:>|\btee\b)[ \t|]*['\"]?" + re.escape(word)
            if "<<" not in data or not re.search(written, data):
                return text, True            # else a heredoc here writes the file: its text is in data
    return text, False


def verdict(diff, prs, branch, title, conf, aged=False):
    """The reason to refuse, or None."""
    prs = [p for p in prs or [] if p.get("headRefName") != branch]
    if diff and all(LEDGER_PATH.match(path) for _, _, path in diff):
        rows = sum(added for _, added, _ in diff)
        if branch != LEDGER_BRANCH:
            return ("this diff is only ledger rows. Push them to the rolling branch %s instead; "
                    "it gets one PR for many merges." % LEDGER_BRANCH)
        if rows < conf["ledger_rows"] and not aged:
            return ("only %d ledger row(s) so far. Leave them pushed on %s; open its PR at %d rows, "
                    "or when the oldest is a day old." % (rows, LEDGER_BRANCH, conf["ledger_rows"]))
        return None
    if BUMP_TITLE.match(title or "") or (diff and [p for _, _, p in diff] == ["agent-layer"]):
        for p in prs:
            if BUMP_TITLE.match(p.get("title") or ""):
                return ("#%s already moves the agent-layer pointer. Push the newer pin to its "
                        "branch %s." % (p.get("number"), p.get("headRefName")))
        return None
    own = [p for p in prs if not str(p.get("headRefName") or "").startswith("bot/")]
    listing = "; ".join("#%s %s [%s]" % (p.get("number"), str(p.get("title") or "")[:60],
                                         p.get("headRefName")) for p in own[:8])
    if len(own) > 8:
        listing += "; +%d more" % (len(own) - 8)
    if len(own) >= conf["max_open"]:
        return ("%d of your PRs are already open (limit %d). Merge this branch into the open PR "
                "nearest in area, or land some first. Open: %s"
                % (len(own), conf["max_open"], listing))
    if diff and own and len(diff) < conf["small_files"] \
            and sum(n for n, _, _ in diff) < conf["small_lines"]:
        return ("this is a small change (%d file(s), %d line(s)) and you have a PR open it can "
                "ride in. Open: %s" % (len(diff), sum(n for n, _, _ in diff), listing))
    return None


def decide(call):
    tool, data = str(call.get("tool_name") or ""), call.get("tool_input") or {}
    cwd = native(str(call.get("cwd") or os.getcwd()))
    if tool in ("Bash", "PowerShell"):
        text = str(data.get("command") or "")
        shell = tool == "PowerShell"
        found = find_create(text, cwd, shell)
        if found is None:
            return None
        opts, cwd = found
        more, unread = unread_body(text, opts, cwd, shell)
        if unread:
            return None
        text += more
    elif MCP_TOOL.match(tool):
        opts = {k: str(data.get(k) or "") for k in ("title", "head", "base")}
        opts["repo"] = "%s/%s" % (data.get("owner"), data.get("repo"))
        text = str(data.get("body") or "")
    else:
        return None
    if SPLIT.search(text) or not os.path.isdir(cwd):
        return None
    repo = opts.get("repo") or ""
    here = slug_of(run(["git", "remote", "get-url", "origin"], cwd))
    branch = (opts.get("head") or run(["git", "branch", "--show-current"], cwd) or "").strip()
    branch = branch.split(":")[-1]
    diff = None
    if not repo or slug_of("/" + repo) == here:      # a PR for another repo has no diff here
        diff = diff_of(cwd, opts.get("base") or "develop", opts.get("head"))
    aged = branch == LEDGER_BRANCH and day_old(cwd, opts.get("base") or "develop", opts.get("head"))
    return verdict(diff, open_prs(cwd, repo), branch, opts.get("title"), limits(cwd), aged)


def main():
    try:
        why = decide(json.loads(sys.stdin.buffer.read().decode("utf-8", "replace")))
    except Exception:  # a broken guard must never stop the session's work
        return 0
    if why:
        reason = ("PR batching: " + why + " Join a PR only if it fits by area and risk and is not "
                  "already being merged. Otherwise (urgent fix, test-first order, file ceiling, "
                  "nothing fits, the user asked) put a line `pr-split: <reason, 10+ characters>` in "
                  "the PR body. See docs/agent-rules/ship-loops.md § PR batching.")
        print(json.dumps({"hookSpecificOutput": {
            "hookEventName": "PreToolUse", "permissionDecision": "deny",
            "permissionDecisionReason": reason}}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
