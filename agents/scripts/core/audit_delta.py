#!/usr/bin/env python3
"""Base-side helpers shared by the whole-tree delta audits (dup_audit.py, function_size_audit.py).

Both compare the working tree with a base ref over every first-party file. Reading the base side with
one `git show` per file starts more than a thousand processes, which takes minutes on Windows. A
file that git reports as unchanged has the same content at the base, so the caller can reuse the
result it already computed for the working tree and read only the changed files.
"""

import os
import subprocess
import sys
import threading

BUDGET_ENV = "SMATCHET_AUDIT_BUDGET_SECS"
DEFAULT_BUDGET_SECS = 60.0


def changed_since(ref):
    """Set of paths whose working-tree content differs from <ref> (staged and unstaged edits, adds and
    deletes; a rename counts as both paths). None when git cannot tell: the caller must then treat
    every file as changed. Untracked files are not listed, and a base file is never untracked-only.
    Files marked assume-unchanged or skip-worktree count as changed: git diff does not look at them."""
    p = subprocess.run(["git", "diff", "--name-only", "--no-renames", "--no-ext-diff", "-z", ref, "--"],
                       capture_output=True, text=True, encoding="utf-8", errors="replace")
    if p.returncode != 0:
        return None
    changed = {f for f in p.stdout.split("\0") if f}
    flags = subprocess.run(["git", "ls-files", "-v", "-z", "--full-name", ":/"],
                           capture_output=True, text=True, encoding="utf-8", errors="replace")
    if flags.returncode != 0:
        return None
    # "<tag> <path>": a lower-case tag is assume-unchanged, S is skip-worktree.
    changed.update(e[2:] for e in flags.stdout.split("\0") if e and (e[0].islower() or e[0] == "S"))
    return changed


class PhaseWatch(object):
    """Says on stderr which phase a long run is in, once per budget interval, so a slow gate is never
    mistaken for a hung one. Budget: SMATCHET_AUDIT_BUDGET_SECS (default 60). 0 announces every phase
    as it starts. Purely informational: it never changes a result or an exit code."""

    def __init__(self, tool):
        self._tool = tool
        self._phase = "start"
        self._stop = threading.Event()
        try:
            budget = float(os.environ.get(BUDGET_ENV, "") or DEFAULT_BUDGET_SECS)
        except ValueError:
            budget = DEFAULT_BUDGET_SECS
        # Rejects nan and inf too: Event.wait() raises on inf and never waits on nan.
        self._budget = budget if 0 <= budget < threading.TIMEOUT_MAX else DEFAULT_BUDGET_SECS
        self._thread = None

    def __enter__(self):
        if self._budget > 0:
            self._thread = threading.Thread(target=self._run, daemon=True)
            self._thread.start()
        return self

    def __exit__(self, *_exc):
        self._stop.set()
        if self._thread is not None:
            self._thread.join()
        return False

    def phase(self, name):
        self._phase = name
        if self._budget == 0:
            self._say("phase: %s" % name)

    def _say(self, text):
        print("%s: %s" % (self._tool, text), file=sys.stderr)
        sys.stderr.flush()

    def _run(self):
        elapsed = 0.0
        while not self._stop.wait(self._budget):
            elapsed += self._budget
            self._say("still running after %g s (budget %g s), phase: %s" % (elapsed, self._budget, self._phase))
