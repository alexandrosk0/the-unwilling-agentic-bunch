# `agents/_shared/token-tracking/`

Canonical sources for the agent token-tracking infrastructure (Layers B / D / C from [`docs/guides/agent-token-tracking.md`](../../../docs/guides/agent-token-tracking.md)).

These files are **harness-agnostic in intent**: the Python logic, JSONL schema, pricing table, and CLI report all work without any Claude-Code-specific assumption. The wiring INTO a specific harness is handled by `bash agents/scripts/core/setup-harness.sh <name>`, which junctions / symlinks the canonical tree into the harness's expected location.

## Files

| Canonical | Purpose |
|---|---|
| `agent-token-log.py` | Reads stdin JSON describing a finished subagent call (`session_id`, `agent_id`, `agent_type`, `agent_transcript_path`, `last_assistant_message`). Parses the subagent's own transcript (never the parent's `transcript_path`), sums `input_tokens` / `output_tokens` / `cache_*_tokens` once per assistant `message.id`, appends one JSONL row to `$CLAUDE_PROJECT_DIR/.claude/.agent-tokens.jsonl`. |
| `agents-statusline.py` | Tails the JSONL, renders a one-line statusline badge with the top-N agents for the current session and the running cost. Optionally invokes caveman's statusline first to concatenate both badges. |
| `SKILL.md` | Slash-skill definition. `/agent-tokens [--all|--since 24h]` shells out to `agents/scripts/core/agent-tokens-report.py` and emits the report into chat. |

`agents/scripts/core/agent-tokens-report.py` is harness-agnostic and lives in `scripts/`, invoked the same way from any harness.

## Row format

One JSON object per subagent stop. Readers skip rows whose `v` is not `2`.

| Field | Meaning |
|---|---|
| `v` | Row version, `2` |
| `ts`, `session`, `agent`, `agent_id`, `agent_version` | UTC time, session id, `agent_type`, subagent id, prompt version |
| `model`, `model_full` | Family and API id of the counted messages |
| `in`, `out`, `cache_create`, `cache_read` | Tokens added since the previous stop of this subagent |
| `cache_create_1h` | The 1-hour-TTL part of `cache_create` |
| `long` | Only when present: the same five token fields for requests with a prompt over 100k tokens |
| `outcome`, `halt_reason`, `tools_used`, `tool_trace`, `duration_ms` | Report tag and tool calls |
| `note` | Why a row is all zeros |

## Wiring for other harnesses

The hook + statusline + skill names + paths are Claude-Code conventions, but the underlying contract is portable:

- **Hook contract**: any harness that fires an event when a delegated agent finishes can pipe `{"session_id":..., "agent_type":..., "agent_transcript_path":...}` to `agent-token-log.py` and get a JSONL row.
- **Transcript format**: assumes Anthropic-style transcripts where assistant messages carry a `usage` dict with `input_tokens` / `output_tokens` / `cache_creation_input_tokens` / `cache_read_input_tokens`. Harnesses using non-Anthropic transcripts need a translator.
- **Statusline**: anything that runs a shell command for a status badge can invoke `agents-statusline.py` directly.
- **Report**: `agents/scripts/core/agent-tokens-report.py` is just a CLI; bind it to whatever skill / shortcut your harness uses.

See `AGENTS.md` § Harness adapter for the wider mapping.

## Design

Full design in [`docs/guides/agent-token-tracking.md`](../../../docs/guides/agent-token-tracking.md).
