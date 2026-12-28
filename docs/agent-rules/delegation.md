# Delegation — when to spawn an agent, and the spawn contracts

> Lifted from [`AGENTS.md`](../../AGENTS.md) § Delegation. Unqualified `AGENTS.md § <subsection>` references resolve against this file's headings. Edit this file directly — no parallel copy in AGENTS.md.

## Default behaviour

The main thread does the work. It loads the skill or rule doc the [`AGENTS.md`](../../AGENTS.md) on-demand table names for the task (debugging, perf, tests, PR-bot feedback, cleanup, builds) and runs it inline. Spawn a subagent only where a separate context is the capability:

- **`architect`** — a design that spans two or more subsystems, or changes a shared interface (a backend contract, the command registry, view storage, a wire schema). Hand off **before** code exists; it returns a plan the main thread implements.
- **`code-review`** — before every commit ([`process-rules.md`](process-rules.md) § Code-review before every commit) and on every PR diff.
- **`security-review`** — on a diff that adds or widens a trust boundary, at plan time and pre-merge ([`ship-loops.md`](ship-loops.md) § Plan-time security review).
- **Built-in `Explore` / `general-purpose`** — broad read-only fan-out (one reader per subsystem or question), or a mechanical edit handed to a cheap model ([`process-rules.md`](process-rules.md) § Mechanical edits).

## Orchestrator delegation packet

Before delegating a multi-step slice, build a compact handoff packet so the spawn does not re-read the same docs, rediscover the same call sites, or re-litigate invariants. Each packet includes:

- **Parallel-plan pre-flight**: query the live ref-based plan-lock state via `bash agents/scripts/core/locks-show.sh` before composing the packet. The generated snapshot [`docs/plans/active/_plan-locks.generated.md`](../plans/active/_plan-locks.generated.md) may lag by up to 30 minutes ([`.github/workflows/locks-render.yml`](../../.github/workflows/locks-render.yml)) — never the authoritative read. Intersect the slice's planned write set with every active claim. **Empty** → claim via `bash agents/scripts/core/lock-claim.sh <slug> <write-set-file>` (env `AGENT_ID`, `LOCK_BRANCH`, `LOCK_PLAN` populate `claim.json`). **Non-empty** → STOP: coordinate with the holder (re-scope, sequence behind it, pick another slice) or escalate the overlap via `AskUserQuestion` (autonomous mode: do not ask, follow the plan-lock row in [`autonomy-mode.md`](autonomy-mode.md) § With the mode on). Every packet carries the literal sentence: *"Run `bash agents/scripts/core/locks-show.sh` first. Refuse if your write set overlaps any active claim; surface to the orchestrator. On scope growth, run `bash agents/scripts/core/lock-claim-update.sh <slug> <write-set-file>`."* Each PR holding a lock carries a `lock-slug: <slug>` body line so [`.github/workflows/lock-cleanup.yml`](../../.github/workflows/lock-cleanup.yml) releases the ref on close. [`docs/plans/active/_plan-locks-archive.md`](../plans/active/_plan-locks-archive.md) is a frozen audit trail.
- **Owner + scope**: the owning subsystem, the allowed write set, and the files / modules explicitly out of scope.
- **Inline task context**: paste only the relevant design-doc section(s); say "do not reopen the design doc unless blocked" when the excerpt is complete.
- **Shared inventory**: for exact symbol / literal work, run one exhaustive text-search in the orchestrator and pass matches as `<file>:<line>:<role>` (`(cfg-read)`, `(draft-write)`, `(audit-only)`).
- **Invariant decisions**: scan the task against the hard rules and the touched leaf `AGENTS.md`; where the plan collides with a backend contract, the command registry, view storage, a wire schema or the dual-target constraint, pre-resolve the intended option in the prompt.
- **Plan-time probes — file existence, symbol + build-variable resolution, INTERFACE-target linkage, file-split closure, Post-split include-replication rule, pure-helper TU-split recipe, regex budgets**: run them per the [`author-plan-doc`](../../agents/_shared/skills/author-plan-doc/SKILL.md) skill § Pre-seal probes before delegating. The packet states a split's closure rule (never a symbol list from memory) and pre-authorises a pure-helper split in the write set; the host plan template § Files to modify names the project paths and precedents.
- **Subsystem split**: if a design doc spans more than one subsystem, split the *work* before delegating unless one cross-cutting design decision is still open. That splits write sets, not PRs.
- **Who opens the PR**: a writing spawn or session gets the literal sentence *"Do not open a PR. Push your branch and report its name and head SHA; it ships in batch `<branch>`."* ([`ship-loops.md`](ship-loops.md) § PR batching).
- **Output budget**: request `Report <= 200 words, table form, no prose paragraphs` unless the task needs a design write-up.
- **Comment discipline**: code comments explain durable intent, never the task / PR / temporary plan (no `PR 4:` or `remove in PR 7`).
- **Pre-push lint gate**: include, verbatim, *"before push run `bash agents/scripts/project/test-lint-rules.sh --diff origin/develop` and fix every FAIL (comment-noise, function-size, strict-zone) — a green dual-target build does NOT run these"*. Those gates fire only via `test-all.sh` or CI's bucket-A step, never via a targeted `cmake --build` / `ctest`.
- **Build-touching packets — no-reconfigure clause + FetchContent pre-seed**: include, verbatim, *"verify with `cmake --build --preset <preset> --target ...` against the already-provisioned build dir; do NOT run `cmake --preset` / reconfigure / wipe it (a stray reconfigure re-picks the wrong side-by-side toolset or drops `/EHsc` and breaks the dir for the next consumer); if a dir looks broken, STOP and report"* ([`build.md`](build.md) § Fresh-worktree configure pitfalls #5). A worktree-isolated build spawn also pre-seeds `-DFETCHCONTENT_BASE_DIR=<main-repo>/.fetchcontent-src` for its first configure (#6).
- **Plan revision contract**: name the originating `docs/plans/active/<slug>.md` and remind the spawn to append § Implementation log + § Deviations from plan + § Verification per [`process-rules.md`](process-rules.md) § Plan revision after implementation.
- **Verification automation handoff**: the spawn lists every manual verification step in its report ("no manual steps" is a valid statement); the main thread then converts each one, loading the [`test-authoring`](../../agents/_shared/skills/test-authoring/SKILL.md) skill.
- **Subagent progress markers reminder** (per § Subagent progress markers): include the literal sentence *"Emit one-line progress markers to `.progress.log` via `bash agents/scripts/core/agent-progress.sh "<phase>: <text>"` at each major step (start, lock, design, code, test, gate, commit, push, pr, end) so `tail-agent.sh` shows live progress."*

## Parallel dispatch

Run two or more subagents in a **single tool-use block** when their contracts are independent:

- Pre-merge gate → `code-review` + `security-review` concurrently.
- Broad read-only question → one built-in `Explore` per subsystem or sub-question.
- Multi-subsystem feature with disjoint write sets → `general-purpose` spawns, each in its own worktree after the lock pre-flight.

**Do not parallelise when one delegation feeds another** (`architect` → implementation). For **deterministic** fan-out (barrier / pipeline / loop-until-dry / adversarial-verify) or a **saved** multi-agent recipe, use a `Workflow` — [`workflow-fleets.md`](workflow-fleets.md) holds the decision rule, the fan-out-safe roster, the boundaries and the cost guardrails. Claude-Code-only; other harnesses stay on manual dispatch.

## Child sessions

A child session (Claude Code `start_session`) wakes the session that started it every time it ends a turn, and each wake re-reads that session's whole context. For a bounded piece with one result, use an `Agent` or `Workflow` worker, which returns once. Start a child session when the user asks for one, or when the work needs its own long-lived branch. It pushes the branch; the coordinator opens the PR (§ Orchestrator delegation packet, **Who opens the PR**).

- **Every child brief carries:** *"End your turn only when the work is done, when you are blocked or need the user, or when one background script is all that is left to wait for. Chain the build and tests into one background script instead of ending a turn per step. Then run the pre-first-push gate as written: `pre-ship.sh` and the `code-review` agent in one batch, fix, ack, commit, record the verdict, push. Do not end a turn to report progress, and do not send a message that repeats your closing report. Final report: outcome, branch@sha, what is not done."* A blocked or waiting-on-the-user turn is still reported at once.
- **Pass a model when starting a child** (§ Model tiering). A child started without one inherits the coordinator's model.
- **Keep coordinator state in one file**: child id, branch@sha, PR, state, blocker, decisions taken. Update it when a child finishes, so a fresh session can take over supervision from the file instead of a long context.
- **Cheap lookups**: `get_session` for one child; `list_sessions` with `linked: true` and a small `limit`; `list_events` with a limit of 20 or less. For a long build or test log, write it to a file and print only the failures and the last lines.
- **Answer a reviewer once per round** ([`process-rules.md`](process-rules.md), **Code-review before every commit**): each message after an idle spell makes the reviewer re-read its whole context. Resume it all the same: a fresh reviewer costs more and has lost the first pass.
- **Finished children**: when the PR carrying a child's work has merged and its result is recorded, offer the user to archive it. Never archive without their yes: git-ignored files in its worktree can be lost. In autonomous mode do not offer: list the finished children in the final report.

## Session scratchpad protocol

A per-session orchestrator scratchpad lives at `.session-context.md` at the repo root (gitignored). The `SessionStart` hook (`agents/scripts/core/clear-session-context.sh`) archives the prior scratchpad (when it carries any agent-appended `## ` section) to `.session-context.archive/<ts>-<sid8>.md`, then writes a fresh banner. The `SubagentStop` hook (`agent-token-log.py`) appends a dated header block from each subagent whose report carries a `## Session context append` section.

- **Subagents do not Read or Edit `.session-context.md`.** The orchestrator reads it once per turn and passes the relevant context inline — no races between parallel spawns.
- **Subagents emit `## Session context append`** for session-durable facts — repro state, file:line evidence, decisions locked, open questions. The hook appends; the agent never writes the file.
- **Append-only.** The hook never edits prior entries.
- **Cross-session archive.** Archives are gitignored, never auto-pruned, and surfaced on demand by the [`scratchpad-recall`](../../agents/_shared/skills/scratchpad-recall/SKILL.md) skill — use it when the user references "last session", "yesterday's run" or "what did <agent> find earlier".

Section shape:

```
# Session context append
- <fact 1 with file:line>
- <decision locked>
- <open question handed back to orchestrator>
```

## Subagent progress markers

A subagent in an isolated worktree emits single-line progress markers to `.progress.log` at the worktree root (gitignored); the orchestrator and the user tail it with `bash agents/scripts/core/tail-agent.sh`.

```bash
bash agents/scripts/core/agent-progress.sh "<phase>: <one-line message>"
# or two-arg form:
bash agents/scripts/core/agent-progress.sh <phase> <one-line message>
```

The helper resolves the worktree root via `git rev-parse --show-toplevel` and appends `[HH:MM:SS] <phase>: <message>`; each call is its own process, so `tail -f` sees the line within ~1 s. Emit at least at `start`, `lock` (claim filed), `design` (first production file drafted), `code` (each major chunk landed), `test` (each new test TU), `gate` (before and after each build / ctest / `test-all.sh`), `commit`, `push`, `pr` (with the URL) and `end`. Under `SMATCHET_AGENT_VCS=p4` also emit `p4-shelf`, `inter-slice`, `end-gate`, `prepare-review-cl` and `promote` ([`ship-loops.md`](ship-loops.md) § P4-gated ship-loop). Best-effort, not a merge gate. Quote phase + message as one shell-safe arg (no embedded newlines; single-quote anything with backticks or braces).

## Tool-trace contract

Captured automatically. The `SubagentStop` hook counts `tool_use` blocks in the transcript and writes a `tool_trace` field on each JSONL row (e.g. `"Edit×4, Read×8, Bash×2"`); `agents/scripts/core/agent-tokens-report.py` and `agents-statusline.py` surface it. A `## Tool trace: ...` line in a report is for the reader only.

## Agent output contract

Each agent's prompt defines its report body (architect: the plan sections; the review agents: severity-ranked findings). Every report — an agent's or a `general-purpose` spawn's — ends with:

- `## Outcome: <value>`, one of `applied | halted | failed | partial | aborted`; the telemetry hook keys on it. A halted report adds a `halt_reason:` line naming the blocker.
- `## Session context append` when it has session-durable facts (§ Session scratchpad protocol).
- `## Self-improvement` per [`AGENTS.md`](../../AGENTS.md) § Self-improvement loop — empty is fine.

**Durable finding-append** — a spawn that accumulates findings over a long run (a finder, an auditor, a sweep) appends each finding to a repo file (`build/<run>/findings/<charter>.jsonl`, one JSON object per line) the moment evidence confirms it, not only in its final report, so a session- or token-limit death loses one finding, never the run. Fleet counterpart: [`workflow-fleets.md`](workflow-fleets.md) § Checkpoint contract.

**Pushing spawns run the pre-first-push gate** — a spawn that reports a *pushed* branch ran the `[pre-first-push gate]` ([`ship-loops.md`](ship-loops.md) § Autonomous ship-loop default) before that push and reports its results.

## Stay in the orchestrator for

- Routine command registration, ImGui panels, view-column additions and field-catalog tweaks — follow the touched subsystem's leaf `AGENTS.md`
- Localization strings and annotate UI tweaks
- Additive SQLite schema changes
- Adding or scoping unit tests (the [`test-authoring`](../../agents/_shared/skills/test-authoring/SKILL.md) skill § Unit rig)
- Build breaks ([`build.md`](build.md) § Fix discipline), behavioural bugs (the [`debug-instrument`](../../agents/_shared/skills/debug-instrument/SKILL.md) skill), perf work (the perf skills), PR-bot feedback (the [`coderabbit-triage`](../../agents/_shared/skills/coderabbit-triage/SKILL.md) skill)

## Heuristic

- \>3 files across ≥2 top-level dirs **and** the design isn't obvious → `architect`
- Prompt already specifies file paths + symbols + commit messages → design is resolved; **skip `architect`** and implement
- "Refactor" that one regex + replacement expresses (rename, format pass, typo sweep) → mechanical edit per [`process-rules.md`](process-rules.md) § Mechanical edits; a refactor that moves an interface or module boundary → `architect`
- "Review this" / pre-merge / `/review` → `code-review`; "address the CodeRabbit / Bugbot comments" → the `coderabbit-triage` skill
- "Prove it" / "double-check your work" before declaring your own edits done → the [`but-for-real`](../../agents/_shared/skills/but-for-real/SKILL.md) skill (a self-review, no spawn)
- Crash / wrong output / "doesn't work" / a hang that never recovers / regression without perf wording → the debug pause-loop ([`ship-loops.md`](ship-loops.md) § Debug-mode pause-loop); slow AND wrong → the wrong output first, then the perf workflow
- Slow / FPS / lag / hitch / stutter / freeze / brief or intermittent stall / spike / optimize / profile / high memory or CPU / perf regression → the perf workflow guide (a stall that recovers on its own → its § Spikes) + the `perf-measure` / `perf-instrument` / `perf-gatekeeper` skills
- Else the orchestrator handles it directly

## Model tiering

**Planning and review always run on Opus at high effort** (user standing rule, 2026-12-14). Design and review are one-shot-or-lose, so they are never tiered down to save cost, and they are **pinned, not inherited**: a cheaper or lower-effort session must not silently downgrade a plan or a merge-gating review.

| Work | How it is pinned |
|---|---|
| `architect`, `code-review`, `security-review` agents | top-level `model: opus` + `effort: high` in the frontmatter (what Claude Code executes), mirrored in `harness-hints.claude-code` (what the pi/codex generators read) |
| Built-in `Plan` subagent, or any ad-hoc planning / review spawn | the spawn passes `model: opus` **and** `effort: high` (prefer `architect` for a cross-subsystem design) |
| Plan docs ([`author-plan-doc`](../../agents/_shared/skills/author-plan-doc/SKILL.md)), work-item spec / design / plan stages, [`grill-with-docs`](../../agents/_shared/skills/grill-with-docs/SKILL.md) | written by a session running Opus at high effort; a session on another model or a lower effort switches (`/model opus`, `/effort high`) before planning, or delegates the plan to `architect` |
| Workflow `agent()` calls that review, judge, plan, design or synthesise | `model: 'opus', effort: 'high'` on every such call; [`fleet-preflight.sh`](../../agents/scripts/core/fleet-preflight.sh) flags one pinned lower ([`workflow-fleets.md`](workflow-fleets.md) § Model pinning) |
| Review-panel Claude legs (`run-review.sh`) | the roster's Claude models are Opus only; the launcher passes `--effort high` to every Claude leg ([`review-panels.md`](review-panels.md)) |
| Independent-review runs (the `independent-review:` PR-body line) | the reviewing session or agent runs Opus at high effort; a `code-review` spawn already does |

Only work that is neither planning nor review may run cheaper: read-only survey / miner / locator fan-out ([`workflow-fleets.md`](workflow-fleets.md) § Model pinning) and mechanical edits ([`process-rules.md`](process-rules.md) § Mechanical edits). An ad-hoc `general-purpose` spawn or a child session otherwise inherits the session model, so pass a cheaper model when starting one (`haiku` for mechanical edits, `sonnet` for survey work, CI-log reading and status checks). A child session or spawn that only implements an approved plan written on Opus may also run on Sonnet (user go-ahead, 2026-12-28): its diff still gets the Opus `code-review`, every gate binds, and it hands any design decision the plan does not settle to `architect` instead of deciding it. It applies a review finding that has one clear fix. A finding it would reject, defer or redesign for goes back to the Opus coordinator, and so does work that turns out to need one of the following. Hard-bug diagnosis, and changes to security, consent, stored data or threading, stay on Opus. Do not switch a long-running session **down** to a cheaper model to save cost: that rewrites its whole cache. Start a cheap worker instead. The switch **up** to Opus at high effort before planning or deciding on review findings (table above) always applies, or delegate the plan to `architect`. Non-Claude review-panel legs keep their own harness's models; the Opus pin binds the Claude legs. pi runs the agents on its session model unless a `PI_MODEL_OPUS` map is set.

**Double-key invariant:** the top-level `model:` / `effort:` must equal `harness-hints.claude-code.model` / `.effort`, and every planning or review agent (name contains `review`, or `architect`) must be `opus` / `high`. To retier an agent, edit **both keys together**; `test-agent-contract.sh` enforces the lockstep and the floor.

## Agent versioning

Bump an agent's frontmatter `version: <N>` when a capability tag, a mandatory report section or the output shape changes, not for prose edits; the token log (`agent-token-log.py`) records it with each run.
