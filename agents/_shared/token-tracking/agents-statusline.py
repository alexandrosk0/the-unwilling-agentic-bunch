#!/usr/bin/env python3
"""Statusline badge — appends a per-session agent-token summary to whatever
the existing caveman statusline emits.

Wiring (per-user, in ~/.claude/settings.json):
    "statusLine": {
        "type": "command",
        "command": "python \"<repo>/.claude/hooks/agents-statusline.py\""
    }

If caveman is installed, this script also invokes its statusline first so
both badges appear (caveman compression badge + the project's agent-token badge).

Reads:
    $CLAUDE_PROJECT_DIR/.claude/.agent-tokens.jsonl  (tail-only; fast)

Output (single line):
    [CAVEMAN] ⛏ 12.4k    [AGENTS] 🤖 code-review 14k · architect 8k · total 28k · $0.42

Silent on every error path. Statusline must never fail — Claude Code refreshes
this on every interaction.
"""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
from pathlib import Path

# Force UTF-8 stdout — Windows default (cp1252) can't encode the agent emoji.
# Statusline must never crash on an encoding error.
try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except (AttributeError, OSError):
    pass

MAX_TAIL_LINES = 200  # cap statusline scan; older rows just don't count for this session
TOP_N_AGENTS = 3      # show top N agents by token spend in the session


def _fmt_k(n: int) -> str:
    if n >= 1_000_000: return f"{n/1_000_000:.1f}M"
    if n >= 1_000:     return f"{n/1_000:.1f}k"
    return str(n)


def _report_module(project_dir: Path):
    """agent-tokens-report.py, which owns the price table and the row version."""
    for root in (project_dir / "agent-layer", project_dir):
        path = root / "agents" / "scripts" / "core" / "agent-tokens-report.py"
        if not path.is_file():
            continue
        spec = importlib.util.spec_from_file_location("agent_tokens_report", path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module
    return None


def _caveman_badge() -> str:
    """Run the existing caveman statusline (best-effort)."""
    home = Path.home()
    candidates = [
        home / ".claude" / "hooks" / "caveman-statusline.ps1",
        home / ".claude" / "hooks" / "caveman-statusline.sh",
    ]
    for script in candidates:
        if not script.exists():
            continue
        try:
            if script.suffix == ".ps1":
                out = subprocess.run(
                    ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass",
                     "-File", str(script)],
                    capture_output=True, encoding="utf-8", errors="replace", timeout=2,
                )
            else:
                out = subprocess.run(
                    ["bash", str(script)],
                    capture_output=True, encoding="utf-8", errors="replace", timeout=2,
                )
            return out.stdout.strip()
        except (OSError, subprocess.SubprocessError):
            continue
    return ""


def _agents_badge() -> str:
    project_dir = os.environ.get("CLAUDE_PROJECT_DIR")
    if not project_dir:
        return ""
    log_path = Path(project_dir) / ".claude" / ".agent-tokens.jsonl"
    if not log_path.exists():
        return ""

    report = _report_module(Path(project_dir))
    if report is None:
        return ""

    lines = _tail_lines(log_path, MAX_TAIL_LINES)

    rows: list[dict] = []
    for line in lines:
        line = line.strip()
        if not line:
            continue
        try:
            rows.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    rows = [r for r in rows if r.get("v") == report.ROW_VERSION]
    if not rows:
        return ""

    # Latest session = most-recent row's session id.
    latest = rows[-1].get("session")
    session_rows = [r for r in rows if r.get("session") == latest]
    if not session_rows:
        return ""

    # Aggregate by agent.
    by_agent: dict[str, dict] = {}
    for r in session_rows:
        agent = r.get("agent", "unknown")
        b = by_agent.setdefault(agent, {"tokens": 0, "cost": 0.0})
        b["tokens"] += (
            int(r.get("in", 0)) + int(r.get("out", 0))
            + int(r.get("cache_create", 0)) + int(r.get("cache_read", 0))
        )
        b["cost"] += report._row_cost(r)

    if not by_agent:
        return ""

    top = sorted(by_agent.items(), key=lambda kv: -kv[1]["tokens"])[:TOP_N_AGENTS]
    parts = [f"{name} {_fmt_k(b['tokens'])}" for name, b in top]
    total_tokens = sum(b["tokens"] for b in by_agent.values())
    total_cost = sum(b["cost"] for b in by_agent.values())

    # Halt count this session — visible only when >0 so the badge stays quiet on
    # clean runs. Count ONLY genuine `halted` outcomes: the badge is labelled
    # "halted", so counting every non-applied row (partial/failed/aborted) over-
    # reported it — especially now that `partial` is the honest default for a
    # tag-forgetting run. The full outcome breakdown lives in the agent-tokens report.
    halts = sum(1 for r in session_rows if str(r.get("outcome") or "applied").lower() == "halted")
    halt_segment = f" · halted: {halts}" if halts else ""

    return f"[AGENTS] 🤖 " + " · ".join(parts) + f" · total {_fmt_k(total_tokens)} · ${total_cost:.2f}{halt_segment}"


def _skills_badge() -> str:
    """Per-session skill-load tally from .skill-loads.jsonl.

    Surfaces invocation count + approximate token cost (file-size/4 heuristic
    when SKILL.md is resolvable — plugin skills resolve to 0). Stays quiet
    when no skill has been invoked this session.
    """
    project_dir = os.environ.get("CLAUDE_PROJECT_DIR")
    if not project_dir:
        return ""
    log_path = Path(project_dir) / ".claude" / ".skill-loads.jsonl"
    if not log_path.exists():
        return ""

    lines = _tail_lines(log_path, MAX_TAIL_LINES)
    rows: list[dict] = []
    for line in lines:
        line = line.strip()
        if not line:
            continue
        try:
            rows.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    if not rows:
        return ""

    latest = rows[-1].get("session")
    session_rows = [r for r in rows if r.get("session") == latest]
    if not session_rows:
        return ""

    by_skill: dict[str, dict] = {}
    for r in session_rows:
        name = str(r.get("skill") or "unknown")
        b = by_skill.setdefault(name, {"count": 0, "approx_tokens": 0})
        b["count"] += 1
        b["approx_tokens"] += int(r.get("approx_tokens") or 0)

    top = sorted(by_skill.items(), key=lambda kv: -kv[1]["count"])[:TOP_N_AGENTS]
    parts = [f"{name}×{b['count']}" for name, b in top]
    total_loads = sum(b["count"] for b in by_skill.values())
    total_approx = sum(b["approx_tokens"] for b in by_skill.values())

    tail = f" · loads={total_loads}"
    if total_approx > 0:
        tail += f" · ~{_fmt_k(total_approx)}t"
    return f"[SKILLS] 🧠 " + " · ".join(parts) + tail


def _tail_lines(path: Path, max_lines: int) -> list[str]:
    """Read at most the last max_lines without scanning the whole JSONL."""
    try:
        with path.open("rb") as handle:
            handle.seek(0, os.SEEK_END)
            pos = handle.tell()
            chunks: list[bytes] = []
            newline_count = 0
            block_size = 8192

            while pos > 0 and newline_count <= max_lines:
                read_size = min(block_size, pos)
                pos -= read_size
                handle.seek(pos)
                chunk = handle.read(read_size)
                chunks.append(chunk)
                newline_count += chunk.count(b"\n")

        data = b"".join(reversed(chunks))
        return data.decode("utf-8", errors="ignore").splitlines()[-max_lines:]
    except OSError:
        return []


def main() -> int:
    try:
        caveman = _caveman_badge()
        agents = _agents_badge()
        skills = _skills_badge()
    except Exception:
        # Statusline must never blow up. Swallow everything.
        sys.stdout.write("")
        return 0

    pieces = [p for p in (caveman, agents, skills) if p]
    sys.stdout.write("    ".join(pieces))
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception:
        # Last-resort silent exit; statusline cannot block the shell.
        raise SystemExit(0)
