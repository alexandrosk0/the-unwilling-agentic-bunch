#!/usr/bin/env python3
"""Read .claude/.agent-tokens.jsonl and emit a session + lifetime usage report.

Usage:
  python agents/scripts/core/agent-tokens-report.py            # current session only
  python agents/scripts/core/agent-tokens-report.py --all      # lifetime
  python agents/scripts/core/agent-tokens-report.py --since 24h  # time window

Filtering rules:
  - default: latest `session` id seen in the JSONL.
  - --all:   every row.
  - --since N{h|d|w}: rows with ts >= now - N.

Pricing table (USD per million tokens) is hardcoded at the top of the script —
review quarterly. Output prints the cutoff in the report banner so stale prices
are visible. Rows without `"v": 2` were inflated by the old hook and are left
out. Not modelled: fast mode, batch, US-only inference.
"""

from __future__ import annotations

import argparse
import datetime as _dt
import json
import os
import re
import sys
from pathlib import Path

ROW_VERSION = 2  # agent-token-log.py

# --- Pricing -------------------------------------------------------------
# USD per 1M tokens. Source: platform.claude.com/docs/en/about-claude/pricing,
# read on PRICING_CUTOFF. Update here; agents-statusline.py imports this table.
PRICING_CUTOFF = "2026-12-28"


def _rates(base_in: float, write_5m: float, write_1h: float, read: float, out: float) -> dict:
    return {"in": base_in, "cache_create": write_5m, "cache_create_1h": write_1h,
            "cache_read": read, "out": out}


_FABLE_5_2 = _rates(8, 10, 16, 0.20, 40)
_FABLE_5_1 = _rates(10, 12.50, 20, 0.25, 50)
_FABLE_5 = _rates(10, 12.50, 20, 1.00, 50)
_OPUS_5_5 = _rates(4, 5, 8, 0.20, 20)
_OPUS_4_5 = _rates(5, 6.25, 10, 0.50, 25)
_OPUS_4 = _rates(15, 18.75, 30, 1.50, 75)
_SONNET_5_5 = _rates(2, 2.50, 4, 0.10, 10)
_SONNET_4 = _rates(3, 3.75, 6, 0.30, 15)

PRICING = {
    "fable-5-2": _FABLE_5_2, "mythos-5-2": _FABLE_5_2,
    "fable-5-1": _FABLE_5_1, "mythos-5-1": _FABLE_5_1,
    "fable-5": _FABLE_5, "mythos-5": _FABLE_5,
    "opus-5-6": _OPUS_5_5, "opus-5-5": _OPUS_5_5,
    "opus-5": _OPUS_4_5, "opus-4-8": _OPUS_4_5, "opus-4-7": _OPUS_4_5,
    "opus-4-6": _OPUS_4_5, "opus-4-5": _OPUS_4_5,
    "opus-4-1": _OPUS_4, "opus-4": _OPUS_4,
    "sonnet-5-6": _SONNET_5_5, "sonnet-5-5": _SONNET_5_5,
    "sonnet-5": _rates(2, 2.50, 4, 0.20, 10),
    "sonnet-4-6": _SONNET_4, "sonnet-4-5": _SONNET_4, "sonnet-4": _SONNET_4,
    "haiku-5-5": _rates(0.10, 0.125, 0.20, 0.01, 0.50),
    "haiku-4-5": _rates(1, 1.25, 2, 0.10, 5),
    # No longer on the pricing page; kept from the 2026-05 table for old transcripts.
    "opus-3": _OPUS_4,
    "haiku-3-5": _rates(0.80, 1.00, 1.60, 0.08, 4),
    "haiku-3": _rates(0.25, 0.30, 0.50, 0.03, 1.25),
}
# Requests with a prompt over 100k tokens (the row's `long` sub-totals).
LONG_PRICING = {"haiku-5-5": _rates(0.50, 0.625, 1.00, 0.05, 2.50)}
# A version the table does not know takes the newest rate of its family.
FAMILY_DEFAULT = {"fable": "fable-5-2", "mythos": "mythos-5-2", "opus": "opus-5-6",
                  "sonnet": "sonnet-5-6", "haiku": "haiku-5-5"}


def _parse_since(spec: str) -> _dt.timedelta:
    m = re.fullmatch(r"(\d+)([hdw])", spec.strip())
    if not m:
        raise ValueError(f"--since must be like '24h', '7d', '2w'; got '{spec}'")
    n, unit = int(m.group(1)), m.group(2)
    if unit == "h": return _dt.timedelta(hours=n)
    if unit == "d": return _dt.timedelta(days=n)
    return _dt.timedelta(weeks=n)


def _load_rows(path: Path) -> list[dict]:
    if not path.exists():
        return []
    rows: list[dict] = []
    with path.open("r", encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                rows.append(json.loads(line))
            except json.JSONDecodeError:
                continue
    return rows


def _normalized_model_name(row: dict) -> str:
    raw = str(row.get("model_full") or row.get("model") or "unknown").lower()
    return re.sub(r"[^a-z0-9]+", "-", raw).strip("-")


def _pricing_key(row: dict) -> str:
    """Version-specific table key first, then the family default."""
    name = _normalized_model_name(row)
    families = "|".join(FAMILY_DEFAULT)
    m = re.search(rf"({families})-(\d{{1,2}})(?:-(\d{{1,2}})(?![0-9a-z]))?(?![0-9])", name)
    if m:
        family, major, minor = m.groups()
    else:
        old = re.search(rf"(?<!\d)(\d)(?:-(\d))?-({families})", name)  # claude-3-5-haiku
        major, minor, family = old.groups() if old else (None, None, None)
    if family:
        key = "-".join(part for part in (family, major, minor) if part)
        if key in PRICING:
            return key
    for fam, default in FAMILY_DEFAULT.items():
        if fam in name:
            return default
    return name or "unknown"


def _tokens_cost(tokens: dict, rates: dict) -> float:
    write_1h = tokens.get("cache_create_1h", 0)
    return (
        tokens.get("in", 0) * rates["in"]
        + (tokens.get("cache_create", 0) - write_1h) * rates["cache_create"]
        + write_1h * rates["cache_create_1h"]
        + tokens.get("cache_read", 0) * rates["cache_read"]
        + tokens.get("out", 0) * rates["out"]
    ) / 1_000_000


def _row_cost(row: dict) -> float:
    key = _pricing_key(row)
    rates = PRICING.get(key)
    if not rates:
        return 0.0
    cost = _tokens_cost(row, rates)
    long = row.get("long")
    if isinstance(long, dict) and key in LONG_PRICING:
        cost += _tokens_cost(long, LONG_PRICING[key]) - _tokens_cost(long, rates)
    return cost


def _fmt_k(n: int) -> str:
    if n >= 1_000_000: return f"{n/1_000_000:.1f}M"
    if n >= 1_000:     return f"{n/1_000:.1f}k"
    return str(n)


def _select_rows(rows: list[dict], mode: str, since: _dt.timedelta | None) -> list[dict]:
    if mode == "all":
        return rows
    if mode == "since":
        cutoff = _dt.datetime.now(_dt.timezone.utc).replace(tzinfo=None) - (since or _dt.timedelta(hours=24))
        out: list[dict] = []
        for r in rows:
            ts = r.get("ts")
            if not ts:
                continue
            try:
                t = _dt.datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ")
            except ValueError:
                continue
            if t >= cutoff:
                out.append(r)
        return out
    # default: latest session
    if not rows:
        return []
    latest_session = rows[-1].get("session")
    return [r for r in rows if r.get("session") == latest_session]


def _aggregate(rows: list[dict]) -> dict[tuple[str, str], dict]:
    """Group by (agent, model). Sum tokens + call count + cost."""
    buckets: dict[tuple[str, str], dict] = {}
    for r in rows:
        model = str(r.get("model_full") or r.get("model") or "unknown").removeprefix("claude-")
        key = (r.get("agent", "unknown"), model)
        b = buckets.setdefault(key, {
            "calls": 0, "in": 0, "out": 0, "cache_create": 0, "cache_read": 0, "cost": 0.0,
        })
        b["calls"]        += 1
        b["in"]           += int(r.get("in", 0))
        b["out"]          += int(r.get("out", 0))
        b["cache_create"] += int(r.get("cache_create", 0))
        b["cache_read"]   += int(r.get("cache_read", 0))
        b["cost"]         += _row_cost(r)
    return buckets


def _render(rows: list[dict], header: str) -> str:
    buckets = _aggregate(rows)
    lines: list[str] = [header, ""]
    # Header row
    lines.append(f"{'Agent':<20} {'Model':<16} {'Calls':>6}  {'In':>8}  {'Out':>8}  {'Cache':>8}  {'Est. USD':>9}")
    lines.append("-" * 86)
    total = {"calls": 0, "in": 0, "out": 0, "cache_create": 0, "cache_read": 0, "cost": 0.0}
    # Sort by descending cost
    for (agent, model), b in sorted(buckets.items(), key=lambda kv: -kv[1]["cost"]):
        cache = b["cache_create"] + b["cache_read"]
        lines.append(
            f"{agent:<20.20} {model:<16.16} {b['calls']:>6}  {_fmt_k(b['in']):>8}  {_fmt_k(b['out']):>8}  {_fmt_k(cache):>8}  ${b['cost']:>7.4f}"
        )
        for k in ("calls", "in", "out", "cache_create", "cache_read", "cost"):
            total[k] += b[k]
    lines.append("-" * 86)
    total_cache = total["cache_create"] + total["cache_read"]
    lines.append(
        f"{'Total':<20} {'':<16} {total['calls']:>6}  {_fmt_k(total['in']):>8}  {_fmt_k(total['out']):>8}  {_fmt_k(total_cache):>8}  ${total['cost']:>7.4f}"
    )
    lines.append("")

    # Outcome breakdown (new in 2026-05; older rows lack the field and count
    # as "applied" since that was the historic default before
    # docs/plans/shipped/agent-contract-alignment.md tightened the inference rule
    # so missing-tag now resolves to "partial" rather than "applied").
    outcomes: dict[str, int] = {}
    halt_reasons: dict[str, int] = {}
    versions: dict[str, set[int]] = {}
    for r in rows:
        outcome = str(r.get("outcome") or "applied")
        outcomes[outcome] = outcomes.get(outcome, 0) + 1
        reason = r.get("halt_reason")
        if reason:
            halt_reasons[str(reason)] = halt_reasons.get(str(reason), 0) + 1
        ver = r.get("agent_version")
        if ver is not None:
            agent = r.get("agent", "unknown")
            versions.setdefault(agent, set()).add(int(ver))

    if outcomes:
        lines.append("Outcomes:")
        for k in ("applied", "halted", "failed", "partial", "aborted"):
            if outcomes.get(k):
                lines.append(f"  {k:<10} {outcomes[k]:>4}")
        # Surface anything unexpected.
        for k, v in outcomes.items():
            if k not in {"applied", "halted", "failed", "partial", "aborted"}:
                lines.append(f"  {k:<10} {v:>4}")
        lines.append("")

    if halt_reasons:
        lines.append("Top halt reasons:")
        for reason, count in sorted(halt_reasons.items(), key=lambda kv: -kv[1])[:5]:
            short = reason if len(reason) <= 70 else reason[:67] + "..."
            lines.append(f"  ({count}) {short}")
        lines.append("")

    # Surface prompt-version drift — same agent running on two versions in one window.
    drift = {a: sorted(vs) for a, vs in versions.items() if len(vs) > 1}
    if drift:
        lines.append("Agent-version drift in window:")
        for agent, vs in drift.items():
            lines.append(f"  {agent}: versions {vs}")
        lines.append("")

    lines.append(f"Pricing cutoff: {PRICING_CUTOFF} (update in agents/scripts/core/agent-tokens-report.py).")
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description="Smatchet agent token usage report.")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--all", action="store_true", help="Lifetime report (all rows).")
    group.add_argument("--since", metavar="WINDOW", help="Time window like 24h / 7d / 2w.")
    args = parser.parse_args()

    project_dir = os.environ.get("CLAUDE_PROJECT_DIR") or os.getcwd()
    log_path = Path(project_dir) / ".claude" / ".agent-tokens.jsonl"
    rows = _load_rows(log_path)

    legacy = sum(1 for r in rows if r.get("v") != ROW_VERSION)
    rows = [r for r in rows if r.get("v") == ROW_VERSION]
    if legacy:
        sys.stdout.write(f"Skipped {legacy} pre-v2 rows (inflated by the old hook).\n")

    if not rows:
        sys.stdout.write(
            f"No agent token data yet. Log path: {log_path}\n"
            "Hint: spawn a subagent and the SubagentStop hook will write a row.\n"
        )
        return 0

    mode = "all" if args.all else "since" if args.since else "session"
    since = _parse_since(args.since) if args.since else None
    filtered = _select_rows(rows, mode, since)

    if mode == "all":
        header = f"Lifetime (all sessions, {len(filtered)} agent calls)"
    elif mode == "since":
        header = f"Last {args.since} ({len(filtered)} agent calls)"
    else:
        header = f"Session {filtered[0].get('session','?') if filtered else '—'} ({len(filtered)} agent calls)"

    sys.stdout.write(_render(filtered, header) + "\n")

    # Lifetime footer for the default session view
    if mode == "session" and rows:
        sessions = {r.get("session") for r in rows if r.get("session")}
        lifetime_cost = sum(_row_cost(r) for r in rows)
        sys.stdout.write(
            f"\nLifetime: {len(rows)} calls across {len(sessions)} sessions, ${lifetime_cost:.2f}.\n"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
