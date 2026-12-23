#!/usr/bin/env python3
"""relocated-symbol-readers.py - who still reads the old file after a script split?

A script's own suite cannot see the files that grep, copy or fingerprint it. When a diff moves a
top-level definition out of a shell or Python file into another file, this lists every tracked
file the diff did NOT touch that names the old file: a drift guard that greps it, a fixture that
copies it, a freshness list that hashes it, a module that imports it. Each needs a look before the
push. A file name cannot be told from an equal one in another directory, so expect some noise.

Usage:
  python3 relocated-symbol-readers.py [--base origin/develop]

Advisory: exit 0 with or without findings, 2 when git cannot answer.
C++ is out of scope: its compiler and linker already report a moved symbol.
"""
import argparse
import os
import re
import subprocess
import sys

SCRIPT_RE = re.compile(r"\.(sh|bash|py)$")
# Column 0 only: an indented assignment is local to a function.
DEF_RE = re.compile(
    r"^(?:(?:function\s+|def\s+|class\s+)(?P<a>[A-Za-z_]\w*)"
    r"|(?P<b>[A-Za-z_]\w*)\s*\(\)\s*\{?"
    r"|(?:(?:export|readonly|declare(?:\s+-\w+)*)\s+)?(?P<c>[A-Z_][A-Z0-9_]{3,})\s*=)")
# Names every script defines for itself; the same one in two files is not a move.
GENERIC = {"main", "usage", "die", "log", "warn", "fail", "cleanup", "run_selftest", "SCRIPT_DIR",
           "SELF_DIR", "REPO_ROOT", "ROOT", "HERE"}
# Records of past work name files as they were.
HISTORY_RE = re.compile(r"^docs/(plans/shipped|self-improvement|adr)/")
MAX_LISTED = 20


def git(*args, ok=(0,)):
    res = subprocess.run(["git", "-c", "core.quotepath=off", "-c", "color.ui=false", "-c", "grep.column=false", *args],
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if res.returncode not in ok:
        raise RuntimeError("git %s: %s" % (args[0], res.stderr.decode("utf-8", "replace").strip()))
    return res.stdout.decode("utf-8", "replace")


def is_script(path):
    return bool(SCRIPT_RE.search(path)) or "." not in os.path.basename(path)


def record(table, path, line):
    m = DEF_RE.match(line)
    symbol = m and (m.group("a") or m.group("b") or m.group("c"))
    if symbol and symbol not in GENERIC and is_script(path):
        table.setdefault(symbol, set()).add(path)


def definitions_changed(base):
    """({symbol: {files losing it}}, {symbol: {files gaining it}}, changed paths)."""
    removed, added = {}, {}
    old = new = ""
    diff = git("diff", "--no-renames", "--no-color", "--no-ext-diff", "-U0",
               "--src-prefix=a/", "--dst-prefix=b/", base)
    for line in diff.splitlines():
        if line.startswith("--- "):
            old = line[6:] if line.startswith("--- a/") else ""
        elif line.startswith("+++ "):
            new = line[6:] if line.startswith("+++ b/") else ""
        elif line[:1] in "+-":
            if line[0] == "+":
                record(added, new, line[1:])
            else:
                record(removed, old, line[1:])
    changed = set(git("diff", "--no-renames", "--name-only", base).splitlines())
    # The new half of a split is often not added yet.
    for path in git("ls-files", "--others", "--exclude-standard").splitlines():
        changed.add(path)
        # A nested repository or a dangling link is listed too.
        if is_script(path) and os.path.isfile(path):
            with open(path, encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    record(added, path, line)
    return removed, added, changed


def moves(removed, added):
    """{old file: {new file: [symbols]}} - a symbol redefined in its own file did not move."""
    out = {}
    for symbol in sorted(set(removed) & set(added)):
        for old in sorted(removed[symbol] - added[symbol]):
            for new in sorted(added[symbol] - removed[symbol]):
                out.setdefault(old, {}).setdefault(new, []).append(symbol)
    return out


def readers(old, changed):
    # Whole file name only: `gates.sh` must not match inside `merge-gates.sh`.
    name = os.path.basename(old)
    stem = name[:-3] if name.endswith(".py") else ""
    edge = re.compile(r"(?<![\w.-])" + re.escape(name) + r"(?![\w-])"
                      + (r"|^\s*(?:from|import)\s.*\b" + re.escape(stem) + r"\b" if stem else ""))
    found = []
    for hit in git("grep", "-I", "-n", "-F", "-e", stem or name, ok=(0, 1)).splitlines():
        path, num, text = hit.split(":", 2)
        if path not in changed and not HISTORY_RE.match(path) and edge.search(text):
            if not found or found[-1][0] != path:
                found.append((path, num))
    return found


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--base", default="origin/develop")
    args = ap.parse_args()
    try:
        os.chdir(git("rev-parse", "--show-toplevel").strip())
        base = git("merge-base", args.base, "HEAD").strip()
        removed, added, changed = definitions_changed(base)
        for old, targets in moves(removed, added).items():
            hits = readers(old, changed)
            if not hits:
                continue
            for new, symbols in targets.items():
                print("WARN: moved out of %s into %s: %s" % (old, new, ", ".join(symbols)))
            print("  These unchanged files name %s. Check that each still finds what it reads:" % old)
            for path, num in hits[:MAX_LISTED]:
                print("    %s:%s" % (path, num))
            if len(hits) > MAX_LISTED:
                print("    ... and %d more" % (len(hits) - MAX_LISTED))
    except (OSError, RuntimeError) as err:
        print("relocated-symbol-readers: %s" % err, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
