#!/usr/bin/env python3
"""SubagentStop hook — append one JSONL line of usage stats per subagent call.

Schema: see docs/guides/agent-token-tracking.md § Layer B.

Accounting (row version 2):
  - Reads `agent_transcript_path`, the finished subagent's own transcript.
    `transcript_path` is the PARENT session and is never read: without the
    subagent path the row is all zeros with a `note`.
  - A transcript repeats one assistant message across several lines, so usage is
    counted once per `message.id` (largest output wins) and a tool call once per
    block id.
  - The model comes from the counted messages, the agent name from `agent_type`.
  - Rows without `"v": 2` were inflated; readers skip them and the first run
    moves a log that starts with one to `.agent-tokens.legacy.jsonl`. If that
    move fails (Windows: a reader holds the log open), rows written before it
    succeeds leave with the old ones.
  - Row fields: token-tracking/README.md § Row format.

Output:
  - $CLAUDE_PROJECT_DIR/.claude/.agent-tokens.jsonl (gitignored).
  - $CLAUDE_PROJECT_DIR/.session-context.md (gitignored) — appended when the
    agent's final report carries a `## Session context append` section.
    Lifecycle: the live scratchpad is rotated to
    `.session-context.archive/<ts>-<sid8>.md` by the SessionStart hook
    (`agents/scripts/core/clear-session-context.sh`); recall via the `scratchpad-recall`
    skill. See AGENTS.md § Session scratchpad protocol.

Silent on success; warnings to stderr on parse failure. Never blocks the user.
"""

import contextlib
import json
import os
import re
import sys
import time
from pathlib import Path


def _warn(msg: str) -> None:
    sys.stderr.write(f"agent-token-log: {msg}\n")


ROW_VERSION = 2

# Prompt size (input + cache write + cache read) above which some models charge
# a higher rate per request. The report needs the tokens of those requests apart.
LONG_PROMPT_TOKENS = 100_000


# ---------------------------------------------------------------------------
# State file — tracks how many JSONL lines of each transcript have been
# processed so each SubagentStop only accounts for the *delta* since the
# previous hook invocation, not the cumulative session total.
# ---------------------------------------------------------------------------

def _state_path(project_dir: Path) -> Path:
    return project_dir / ".claude" / ".agent-token-state.json"


def _load_state(state_file: Path) -> dict:
    if not state_file.is_file():
        return {}
    try:
        return json.loads(state_file.read_text(encoding="utf-8"))
    except Exception:
        return {}


def _save_state(state_file: Path, state: dict) -> None:
    # Replace, never truncate in place: a reader that saw a half-written file
    # would take it as empty and count a whole transcript again.
    tmp = state_file.with_name(f"{state_file.name}.{os.getpid()}.tmp")
    try:
        tmp.write_text(json.dumps(state), encoding="utf-8")
        os.replace(tmp, state_file)
    except OSError as exc:
        _warn(f"state write failed: {exc}")


@contextlib.contextmanager
def _file_lock(lock_path: Path, timeout: float = 5.0):
    """Best-effort cross-platform advisory file lock.

    Serialises the state read-modify-write + JSONL append across concurrent
    SubagentStop hooks (parallel subagent dispatch), which otherwise race: two
    hooks both load the shared state, both save, and the last writer drops the
    other's transcript key (double-count); and two >PIPE_BUF appends interleave
    into a garbled line. NEVER raises to the caller — on any failure (no
    fcntl/msvcrt, lock timeout, OS error) it proceeds UNLOCKED, because telemetry
    must not block the user.
    """
    handle = None
    locked = False
    try:
        handle = open(lock_path, "a+")  # noqa: SIM115 — released in finally.
    except OSError:
        yield
        return
    try:
        try:
            import fcntl
            deadline = time.monotonic() + timeout
            while True:
                try:
                    fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    locked = True
                    break
                except OSError:
                    if time.monotonic() >= deadline:
                        break
                    time.sleep(0.05)
        except ImportError:
            try:
                import msvcrt
                handle.seek(0)
                deadline = time.monotonic() + timeout
                while True:
                    try:
                        msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
                        locked = True
                        break
                    except OSError:
                        if time.monotonic() >= deadline:
                            break
                        time.sleep(0.05)
            except ImportError:
                pass  # no lock primitive — proceed best-effort, unlocked.
        yield
    finally:
        if locked:
            try:
                import fcntl
                fcntl.flock(handle, fcntl.LOCK_UN)
            except ImportError:
                try:
                    import msvcrt
                    handle.seek(0)
                    msvcrt.locking(handle.fileno(), msvcrt.LK_UNLCK, 1)
                except Exception:
                    pass
            except Exception:
                pass
        try:
            handle.close()
        except Exception:
            pass


def _model_family(model: str) -> str:
    """fable / mythos / opus / sonnet / haiku from a full Claude model id."""
    lo = model.lower()
    for fam in ("fable", "mythos", "opus", "sonnet", "haiku"):
        if fam in lo:
            return fam
    return model or "unknown"


def _read_stdin_json() -> dict:
    raw = sys.stdin.read()
    if not raw.strip():
        return {}
    try:
        return json.loads(raw)
    except json.JSONDecodeError as exc:
        _warn(f"hook stdin not valid JSON: {exc}")
        return {}


def _agent_version(agent_name: str, project_dir: Path) -> int:
    """Read the `version:` field from the canonical agent file's frontmatter.

    Probes the post-reorg layout (agents/core, agents/project) then the legacy
    flat path. Returns 1 when the field is absent or no file is found. (The flat
    `agents/<name>.md` lookup alone was dead after the core/project split, so this
    telemetry always returned the fallback 1.)

    agents/core/ is agent-layer content: once the layer is the agent-layer/
    submodule it sits under that mount, while agents/project/ stays in the
    project. Both layouts are probed, the mounted one first.
    """
    candidates = [
        project_dir / "agent-layer" / "agents" / "core" / f"{agent_name}.md",
        project_dir / "agents" / "core" / f"{agent_name}.md",
        project_dir / "agents" / "project" / f"{agent_name}.md",
        project_dir / "agents" / f"{agent_name}.md",
    ]
    candidate = next((c for c in candidates if c.is_file()), None)
    if candidate is None:
        return 1
    try:
        with candidate.open("r", encoding="utf-8") as handle:
            in_frontmatter = False
            for line in handle:
                stripped = line.strip()
                if stripped == "---":
                    if not in_frontmatter:
                        in_frontmatter = True
                        continue
                    break
                if in_frontmatter:
                    m = re.match(r"version:\s*(\d+)\s*$", stripped)
                    if m:
                        return int(m.group(1))
    except OSError:
        return 1
    return 1


def _walk_transcript(transcript_path: Path, start_line: int = 0):
    """Yield (line_index, parsed_obj) from the transcript file.

    start_line — skip the first N non-empty JSONL lines (delta tracking).
    Yields all lines when start_line=0 (full scan for agent-name lookup).
    """
    try:
        with transcript_path.open("r", encoding="utf-8", errors="replace") as handle:
            idx = 0
            for raw in handle:
                raw = raw.strip()
                if not raw:
                    continue
                try:
                    obj = json.loads(raw)
                except json.JSONDecodeError:
                    idx += 1
                    continue
                yield idx, obj
                idx += 1
    except OSError as exc:
        _warn(f"transcript read failed at {transcript_path}: {exc}")


def _assistant_msg(obj: dict) -> dict | None:
    msg = obj.get("message") if isinstance(obj.get("message"), dict) else obj
    if not isinstance(msg, dict):
        return None
    if msg.get("role") != "assistant":
        return None
    return msg


def _usage_counts(usage: dict) -> dict:
    """The token fields of one API response, under the row's key names."""
    split = usage.get("cache_creation")
    split = split if isinstance(split, dict) else {}
    return {
        "in": int(usage.get("input_tokens") or 0),
        "out": int(usage.get("output_tokens") or 0),
        "cache_create": int(usage.get("cache_creation_input_tokens") or 0),
        "cache_read": int(usage.get("cache_read_input_tokens") or 0),
        "cache_create_1h": int(split.get("ephemeral_1h_input_tokens") or 0),
    }


def _sum_usage_and_tools(
    transcript_path: Path, start_line: int = 0
) -> tuple[dict, str, dict, list[dict], int]:
    """Return (usage_dict, model_full, tool_counts, assistant_msgs, total_line_count).

    Covers assistant messages at line index >= start_line, so a resumed subagent
    is charged only for what it added. Usage is taken once per `message.id` (the
    entry with the most output) and tool calls once per block id. A message that
    already had lines before start_line adds only its output growth.
    total_line_count is the number of parsed JSONL lines (for state).
    """
    earlier_out: dict[str, int] = {}          # message id -> output already counted
    earlier_tools: set[str] = set()
    counted: dict[str, tuple[dict, str]] = {}  # message key -> (counts, model)
    tool_names: dict[str, str] = {}            # block key -> tool name
    assistant_msgs: list[dict] = []
    total_lines = 0

    for idx, obj in _walk_transcript(transcript_path):
        total_lines = idx + 1
        msg = _assistant_msg(obj)
        if not msg:
            continue
        msg_id = str(msg.get("id") or "")
        usage = msg.get("usage")
        counts = _usage_counts(usage) if isinstance(usage, dict) else None
        content = msg.get("content")
        blocks = [b for b in content if isinstance(b, dict) and b.get("type") == "tool_use"] \
            if isinstance(content, list) else []
        if idx < start_line:
            if msg_id and counts:
                earlier_out[msg_id] = max(earlier_out.get(msg_id, 0), counts["out"])
            earlier_tools.update(str(b["id"]) for b in blocks if b.get("id"))
            continue
        assistant_msgs.append(msg)
        if counts:
            key = msg_id or f"line:{idx}"
            if key not in counted or counts["out"] >= counted[key][0]["out"]:
                counted[key] = (counts, str(msg.get("model") or obj.get("model") or ""))
        for pos, block in enumerate(blocks):
            block_key = str(block.get("id") or f"line:{idx}:{pos}")
            if block_key not in earlier_tools:
                tool_names[block_key] = str(block.get("name") or "unknown")

    sums = {"in": 0, "out": 0, "cache_create": 0, "cache_read": 0, "cache_create_1h": 0}
    long_sums = dict(sums)
    by_model: dict[str, int] = {}
    for key, (counts, model) in counted.items():
        # Judged on the whole request, before an already-counted part is removed.
        is_long = counts["in"] + counts["cache_create"] + counts["cache_read"] > LONG_PROMPT_TOKENS
        if key in earlier_out:
            counts = dict.fromkeys(counts, 0) | {"out": max(0, counts["out"] - earlier_out[key])}
        for field, value in counts.items():
            sums[field] += value
            if is_long:
                long_sums[field] += value
        if model and model != "<synthetic>":
            by_model[model] = by_model.get(model, 0) + sum(counts.values())
    if any(long_sums.values()):
        sums["long"] = long_sums
    # A subagent runs on one model; after a mid-run fallback the larger share names the row.
    model_full = max(by_model, key=by_model.__getitem__) if by_model else ""

    tools: dict[str, int] = {}
    for name in tool_names.values():
        tools[name] = tools.get(name, 0) + 1
    return sums, model_full, tools, assistant_msgs, total_lines


_OUTCOME_TAG = re.compile(r"^\s*##\s+Outcome:\s*(applied|halted|failed|partial|aborted)\b",
                          re.IGNORECASE | re.MULTILINE)
# Halt fallback (no explicit `## Outcome:` tag): a halt keyword that LEADS a line
# (after markdown markers + an optional pronoun/article) within the trailing
# window. Leading-anchored on purpose — a genuine halt report opens with the halt
# phrase ("Cannot proceed: …", "Halted because …", "Blocked by …"), whereas a
# success report buries the word after other text ("All done. No traceback
# anymore.", "Fixed the crash; the old code was blocked by a lock, now resolved")
# — those must NOT flip a clean run to halted (the #M-token-tracking false-halt fix).
_HALT_LEAD = re.compile(
    r"^\s*[>*\-#\s]*"                          # markdown bullet / quote / heading markers
    r"(?:i|we|it|the|this|that)?\s*"           # optional leading pronoun/article filler
    r"(halt(?:ed|s)?|refus(?:e|ed)|cannot proceed|unable to proceed|"
    r"blocked by|fatal error|stack trace|traceback|halt[_ ]reason)\b",
    re.IGNORECASE)
_HALT_REASON = re.compile(r"^\s*\*?\*?halt[_ ]reason\*?\*?:\s*(.+?)\s*$",
                          re.IGNORECASE | re.MULTILINE)
_SELF_IMPROV = re.compile(r"^\s*##\s+Self-improvement\s*$", re.IGNORECASE | re.MULTILINE)
_SCRATCHPAD_SECTION = re.compile(
    r"(?ms)^\s*##\s+Session context append\s*\n(.*?)(?=^\s*##\s+|\Z)"
)


def _final_text(assistant_msgs: list[dict], last_message: str = "") -> str:
    """The subagent's report.

    A `SubagentHandback` call carries the report when the agent used one (the
    payload's `last_assistant_message` then holds only closing text); else the
    payload field; else the text of the last message in the transcript.
    """
    for msg in reversed(assistant_msgs):
        content = msg.get("content")
        for block in content if isinstance(content, list) else []:
            if (
                isinstance(block, dict)
                and block.get("type") == "tool_use"
                and block.get("name") == "SubagentHandback"
            ):
                inp = block.get("input")
                report = inp.get("message") if isinstance(inp, dict) else None
                if isinstance(report, str) and report:
                    return report
    if last_message:
        return last_message
    if not assistant_msgs:
        return ""
    last_id = assistant_msgs[-1].get("id")
    tail = [m for m in assistant_msgs if last_id and m.get("id") == last_id] or assistant_msgs[-1:]
    parts: list[str] = []
    for msg in tail:
        content = msg.get("content")
        if isinstance(content, str):
            parts.append(content)
        for block in content if isinstance(content, list) else []:
            if isinstance(block, dict) and block.get("type") == "text" and isinstance(block.get("text"), str):
                parts.append(block["text"])
    return "\n".join(parts)


def _infer_outcome(final_text: str) -> tuple[str, str | None]:
    """Return (outcome, halt_reason).

    Priority (per AGENTS.md § Agent output contract):
      1. Explicit `## Outcome: applied|halted|failed|partial|aborted` line.
         This is the contract; every agent prompt mandates it.
      2. A halt phrase LEADING a line in the trailing window → `halted`
         (defensive — agent forgot the tag but opened a line with a halt
         signal). Leading-anchored + trailing-window so a negated/past-tense
         mention mid-prose ("No traceback anymore", "was blocked by …; now
         resolved") does not false-flag a successful run.
      3. Default → `partial`. An agent that did not emit `## Outcome:` and
         didn't open a line with a halt signal is **not** automatically green;
         the missing tag is itself a signal that something diverged. The
         former rule ("`## Self-improvement` present → `applied`") was
         dropped because it silently green-washed halted runs — see
         docs/plans/shipped/agent-contract-alignment.md § Pre-resolved decision 5.
    """
    m = _OUTCOME_TAG.search(final_text)
    if m:
        outcome = m.group(1).lower()
        reason = None
        rm = _HALT_REASON.search(final_text)
        if rm:
            reason = rm.group(1).strip()
        return outcome, reason
    # Scan only the trailing window — a real halt notice lands at the end of the
    # report, not buried in an early quoted error — and require the halt phrase
    # to lead the line (see _HALT_LEAD).
    tail = [ln for ln in final_text.splitlines() if ln.strip()][-25:]
    for line in tail:
        if _HALT_LEAD.search(line):
            return "halted", line.strip()[:200]
    return "partial", None


def _extract_scratchpad_block(final_text: str) -> str:
    """Return the body (lines) of the `## Session context append` section, stripped.
    Empty string if absent."""
    m = _SCRATCHPAD_SECTION.search(final_text)
    if not m:
        return ""
    return m.group(1).strip()


def _format_tools(tools: dict) -> str:
    if not tools:
        return ""
    parts = [f"{name}×{count}" for name, count in sorted(tools.items(), key=lambda kv: -kv[1])]
    return ", ".join(parts)


def _append_scratchpad(project_dir: Path, agent_name: str, outcome: str, body: str) -> None:
    if not body:
        return
    scratchpad = project_dir / ".session-context.md"
    ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    header = f"\n## {agent_name} · {ts} · {outcome}\n\n"
    try:
        with scratchpad.open("a", encoding="utf-8") as handle:
            handle.write(header)
            handle.write(body.rstrip() + "\n")
    except OSError as exc:
        _warn(f"scratchpad append failed at {scratchpad}: {exc}")


def _rotate_legacy_log(log_path: Path) -> None:
    """Move a log that starts with a pre-v2 (inflated) row aside, once."""
    legacy = log_path.with_name(".agent-tokens.legacy.jsonl")
    if legacy.exists():
        return  # already rotated; readers skip any later pre-v2 row.
    try:
        with log_path.open("r", encoding="utf-8", errors="replace") as handle:
            first = handle.readline().strip()
        if not first:
            return
        try:
            row = json.loads(first)
        except json.JSONDecodeError:
            row = None
        if not (isinstance(row, dict) and row.get("v") == ROW_VERSION):
            os.replace(log_path, legacy)
    except FileNotFoundError:
        return
    except OSError as exc:
        _warn(f"legacy log rotation failed: {exc}")


def main() -> int:
    try:
        return _log_stop()
    except Exception as exc:  # noqa: BLE001 — a hook must never fail the user's turn.
        _warn(f"unexpected error, no row written: {exc!r}")
        return 0


def _log_stop() -> int:
    stdin_obj = _read_stdin_json()

    project_dir_str = os.environ.get("CLAUDE_PROJECT_DIR") or os.getcwd()
    project_dir = Path(project_dir_str)
    log_path = project_dir / ".claude" / ".agent-tokens.jsonl"
    log_path.parent.mkdir(parents=True, exist_ok=True)

    session_id = str(stdin_obj.get("session_id") or "unknown")
    agent_name = str(stdin_obj.get("agent_type") or "unknown")
    transcript_raw = str(stdin_obj.get("agent_transcript_path") or "")
    last_message = stdin_obj.get("last_assistant_message")
    last_message = last_message if isinstance(last_message, str) else ""
    transcript_path = Path(transcript_raw) if transcript_raw else None

    ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())

    # One critical section: state read, transcript sum, state write and JSONL
    # append, so parallel SubagentStop hooks neither lose each other's state keys
    # nor interleave two appends into one garbled line.
    lock_path = log_path.parent / ".agent-tokens.lock"
    with _file_lock(lock_path):
        # Load transcript-position state for delta tracking.
        state_file = _state_path(project_dir)
        state = _load_state(state_file)
        transcript_key = str(transcript_path) if transcript_path else ""
        start_line = int(state.get(transcript_key, 0)) if transcript_key else 0

        row: dict = {
            "v": ROW_VERSION,
            "ts": ts,
            "session": session_id,
            "agent": agent_name,
            "agent_id": str(stdin_obj.get("agent_id") or ""),
            "model": "unknown",
            "model_full": "",
            "in": 0,
            "out": 0,
            "cache_create": 0,
            "cache_read": 0,
            "duration_ms": None,
            # Default to "partial", NOT "applied": a row with no transcript / no
            # explicit `## Outcome:` tag has zero evidence of success, so green-washing
            # it as applied is wrong (matches the missing-tag inference rule in
            # docs/plans/shipped/agent-contract-alignment.md). _infer_outcome overwrites
            # this when a transcript is present.
            "outcome": "partial",
            "halt_reason": None,
            "agent_version": _agent_version(agent_name, project_dir),
            "tools_used": {},
            "tool_trace": "",
        }

        advance_to: int | None = None  # new transcript position to persist (under lock).
        if transcript_path and transcript_path.is_file():
            usage, model_full, tools, assistant_msgs, total_lines = \
                _sum_usage_and_tools(transcript_path, start_line)
            row.update(usage)
            row["model_full"] = model_full
            row["model"] = _model_family(model_full)
            row["tools_used"] = tools
            row["tool_trace"] = _format_tools(tools)

            final_text = _final_text(assistant_msgs, last_message)
            outcome, halt_reason = _infer_outcome(final_text)
            row["outcome"] = outcome
            row["halt_reason"] = halt_reason

            # Append scratchpad ONLY when the report explicitly carries the section.
            _append_scratchpad(project_dir, agent_name, outcome,
                               _extract_scratchpad_block(final_text))

            if transcript_key and total_lines > start_line:
                advance_to = total_lines
        else:
            if transcript_raw:
                _warn(f"agent_transcript_path '{transcript_raw}' missing; logging zero-row")
                row["note"] = "agent-transcript-missing"
            else:
                row["note"] = "no-agent_transcript_path"

        if advance_to is not None:
            state[transcript_key] = advance_to
            _save_state(state_file, state)
        _rotate_legacy_log(log_path)
        try:
            with log_path.open("a", encoding="utf-8") as handle:
                handle.write(json.dumps(row, separators=(",", ":")) + "\n")
        except OSError as exc:
            _warn(f"log write failed at {log_path}: {exc}")
            return 0  # never block user

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
