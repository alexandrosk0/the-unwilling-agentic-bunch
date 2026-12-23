#!/usr/bin/env python3
"""Find assertions inside a bats @test body that cannot fail the test.

bats runs a test under `set -e`, and bash does not exit on
  * a negated pipeline (`! cmd`, `! [[ ... ]]`), nor on
  * a failure of any command but the last in an `&&` list.
So `! grep -q x f` in the middle of a test checks nothing, and
`[ a ] && [ b ]` checks only `b`. As the test's LAST command both work, because
bats then reads the exit status itself; those are not reported.

Reported: a statement starting with `!`, and a chain of two or more
`[ ... ]` / `[[ ... ]]` tests joined by `&&`. Not reported: `run ! cmd`, any
statement containing `||`, conditions (`if`, `while`, `until`), text inside a
heredoc or a multi-line quote, and helpers outside a @test. A body whose quoting
the reader cannot follow is a hit too, never a silent skip.

Usage: bats_inert_audit.py <file.bats>...
Prints `file:line: message` per hit. Exit 0 clean, 1 hits, 2 usage error.
"""
import re
import sys

HEREDOC = re.compile(r"<<(-?)\s*(?:'([^']+)'|\"([^\"]+)\"|\\?([A-Za-z_][A-Za-z0-9_]*))")
TEST_OPEN = re.compile(r"^@test\s.*\{\s*(?:#.*)?$")
TEST_CMD = r"(?:\[\[\s.*?\s\]\]|\[\s.*?\s\])"
AND_CHAIN = re.compile(rf"^{TEST_CMD}\s*&&\s*{TEST_CMD}(?:\s*&&\s*{TEST_CMD})*$")
# `done` is not here: only a loop's last pass can fail through its closing `done`.
BLOCK_END = re.compile(r"^(?:\}|\)|fi|esac|;;)(?:\s|;|$)")
HELPER_OPEN = re.compile(r"^(?:function\s+)?[\w:.-]+\s*(?:\(\s*\))?\s*\{$")
BLOCK_OPEN = re.compile(r"^(?:(?:do|then|else|\{|\()\s+)+")

SQ, ANSI, DQ, SUB, ARITH = "'", "$'", '"', "(", "(("
QUOTES = (SQ, ANSI, DQ)


def scan_line(line, stack):
    """(code, heredocs) for one physical line; updates `stack` in place.

    `stack` holds the open constructs, outermost first: a quote, a `$( )` or
    subshell, an arithmetic `(( ))`. `code` is the text outside every quote, with
    comments dropped, so operators and braces inside a string are not mistaken for
    shell syntax. `heredocs` is a list of (delimiter, strip leading tabs).
    """
    out, docs, i = [], [], 0

    def emit(text):
        if not any(c in QUOTES for c in stack):
            out.append(text)

    while i < len(line):
        ch, top = line[i], stack[-1] if stack else ""
        if top == SQ:
            if ch == "'":
                stack.pop()
                emit("Q")
            i += 1
            continue
        if ch == "\\":
            emit("\\" if i + 1 == len(line) else "\\_")
            i += 2
            continue
        if top == ANSI:
            if ch == "'":
                stack.pop()
                emit("Q")
            i += 1
            continue
        if line.startswith("$((", i):
            emit("$((")
            stack += [ARITH, ARITH]
            i += 3
            continue
        if line.startswith("$(", i):
            emit("$(")
            stack.append(SUB)
            i += 2
            continue
        if top == DQ:
            if ch == '"':
                stack.pop()
                emit("Q")
            i += 1
            continue
        if line.startswith("$'", i):
            stack.append(ANSI)
            i += 2
            continue
        if ch in "'\"":
            stack.append(ch)
            i += 1
            continue
        if ch == "#" and top != ARITH and (i == 0 or line[i - 1] in " \t;(&|"):
            break
        if ch == "(":
            emit(ch)
            if top == ARITH or line.startswith("((", i):
                stack.append(ARITH)
                if top != ARITH:
                    emit(ch)
                    stack.append(ARITH)
                    i += 1
            elif top == SUB:
                stack.append(SUB)
            i += 1
            continue
        if ch == ")" and top in (SUB, ARITH):
            stack.pop()
            emit(ch)
            i += 1
            continue
        if line.startswith("<<<", i):
            emit("<<<")
            i += 3
            continue
        if line.startswith("<<", i) and top != ARITH:
            doc = HEREDOC.match(line, i)
            if doc:
                docs.append((doc.group(2) or doc.group(3) or doc.group(4), doc.group(1) == "-"))
                emit("<<Q")
                i = doc.end()
                continue
        emit(ch)
        i += 1
    return "".join(out), docs


def statements(lines, start):
    """(statements, end, problem) of the @test body that opens on line index `start`.

    Each statement is (line number, code); `end` is the index of the body's
    closing brace, or of the last line read. `problem` is the line number where the
    quoting could no longer be followed, else 0: the tests after it would go
    unchecked, so the caller must report it.
    """
    found = []
    stack, pending, buf, buf_line = [], [], "", 0
    i = start + 1
    while i < len(lines):
        raw = lines[i]
        i += 1
        if pending:
            delim, strip_tabs = pending[0]
            if (raw.lstrip("\t") if strip_tabs else raw) == delim:
                pending.pop(0)
            continue
        if not stack and not buf and raw.rstrip() == "}":
            return found, i - 1, 0
        if TEST_OPEN.match(raw):
            return found, i - 2, i
        code, docs = scan_line(raw, stack)
        pending += docs
        if not buf:
            buf_line = i
        if any(c in QUOTES for c in stack):
            buf += code
            continue
        stripped = code.rstrip()
        if stripped.endswith("\\") or re.search(r"(?:&&|\|\||\|)$", stripped):
            buf += stripped.rstrip("\\") + " "
            continue
        text = (buf + code).strip()
        buf = ""
        if text:
            found.append((buf_line, text))
    return found, i, start + 1


def commands(body):
    """`body` with each statement cut at its `;`, and `do`, `then`, `{` dropped.

    A one-line `{ ...; }` stays whole, so a `|| false` after it still counts.
    """
    out = []
    for lno, text in body:
        group = re.match(r"^\{\s", text) and "}" in text
        for part in [re.sub(r"\s*;\s*\}$", "", text)] if group else re.split(r"(?<!;);(?!;)", text):
            part = BLOCK_OPEN.sub("", part.strip()).strip()
            if part:
                out.append((lno, part))
    return out


def is_last(body, pos):
    """True when nothing but block closers follows `pos` in its test or helper."""
    in_helper = any(HELPER_OPEN.match(t) for _, t in body[:pos])
    for _, text in body[pos + 1:]:
        if not BLOCK_END.match(text):
            return False
        if in_helper and text.startswith("}"):
            return True
    return True


def audit(path):
    with open(path, encoding="utf-8", errors="replace", newline=None) as fh:
        lines = fh.read().split("\n")
    hits = []
    idx = -1
    while idx + 1 < len(lines):
        idx += 1
        if not TEST_OPEN.match(lines[idx]):
            continue
        # Resume after the body: a heredoc inside it may hold its own `@test`.
        body, idx, problem = statements(lines, idx)
        if problem:
            hits.append((problem, "cannot follow the quoting of the test here, so what comes after it "
                                  "is not checked; simplify the quoting"))
        body = commands(body)
        for pos, (lno, text) in enumerate(body):
            if is_last(body, pos) or "||" in text:
                continue
            if re.match(r"^!\s", text):
                hits.append((lno, "a leading `!` cannot fail the test here; "
                                  "write `run ! cmd`, or append `|| false`"))
            elif AND_CHAIN.match(text):
                hits.append((lno, "only the last test of this `&&` chain can fail the test here; "
                                  "put one check on each line"))
    return hits


def main(argv):
    if not argv or argv[0].startswith("-"):
        sys.stderr.write(__doc__)
        return 2
    found = 0
    for path in argv:
        try:
            hits = audit(path)
        except OSError as exc:
            sys.stderr.write(f"bats_inert_audit: {exc}\n")
            return 2
        for lno, msg in hits:
            print(f"{path}:{lno}: {msg}")
        found += len(hits)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
