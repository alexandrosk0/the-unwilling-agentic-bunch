# Autonomous mode — auto-granted human approvals

Stub in [`AGENTS.md`](../../AGENTS.md) § Autonomous ship-loop default points here. The governance charter (`AI_POLICY.md` § Autonomous mode, host side) owns the *why*; this file owns the mechanics.

Autonomous mode ("dark factory") is an optional, **human-set, revocable** switch. With it on, the per-action human approvals that the project rules require are granted automatically, so coordinator and worker sessions can run unattended. The mode does **not** remove a gate's checks: it only answers the "ask the user" step. Each auto-granted action is logged **before** it is taken.

## With the mode on: decide, log, continue

**Do not ask the user.** No `AskUserQuestion`, no turn that ends on a question, an offer or a "waiting for you", no next-step prompt that needs a click. Wherever a rule, skill or banner of this project says *ask*, *confirm*, *pause*, *halt for*, *wait for* or *get sign-off from* the user, read it as this procedure. It applies whether or not a human is reachable, and to stops that no table below names.

1. **Make it checkable.** Read the code, write the test, run the gate, capture the screenshot. Most questions are a check nobody ran.
2. **Decide.** Use the default below. With none, take the option that matches documented rules and existing behaviour; if still tied, the one that fails closed; then the smaller, more reversible one. With `loop_mode` `in`, decide only within the approved plan and park the rest.
3. **Log it** with the matching grant kind (`pause` when no other fits), before acting. Routine steps below need no row.
4. **Continue**, and list the decision with its rejected alternative under *Decisions taken* in the PR body and the final report, so the user can reverse it.
5. **Park what you may not or cannot do**: a never-granted kind, a destructive, irreversible or external-service action that the request does not name and no kind in § Granted names, a harness refusal, a fact only the user has, a step that stays unverifiable. Leave that item undone, finish everything else, and state it once under *Parked* in the final report, as a statement and not a question. Never act on an unvalidated assumption to avoid parking.

A direct instruction from the user always wins over this section, including "ask me first" for a task.

| Recurring stop | Default |
|---|---|
| Unclear request, or scope of the task | State the reading and its scope in the first message and proceed: everything the request literally names, plus this session's own unfinished work. Not a live sibling's work. |
| Design, UX or product fork | The recommended option, by the tie-break in step 2. Security or trust fork: the option that grants no extra trust. |
| Review finding: now or later | Correctness and security findings, and every Critical or High finding of any kind: fix in this PR. The review gate's "waived by the user" option is not granted: one that cannot be fixed parks the PR, and no `.review-ack` is recorded over it. Design-only findings below High: file them. |
| Missing test, or a red test-first gate | Write the test, never waive it. If the order is wrong, land a tests-only PR first (with `pr-split: test-first order` in its body), then sync develop and cite it. Never claim coverage that is not there. |
| Commit, push, open a PR, merge when green | Do it, one PR per batch ([`ship-loops.md`](ship-loops.md) § PR batching); when the batching guard refuses, do what it names: join a PR that fits by area and risk and has no merge armed, or push ledger rows to the rolling branch. When nothing fits, add a `pr-split: <reason>` line. After `gh pr create`, start `safe-merge.sh <pr>` as a background task; its exit resumes the session. |
| CI pending, cancelled or flaky | Never a question, and the user is never the wake-up. Wait in the background; in a cloud session, as § Cloud sessions: fewer prompts says. Re-run a cancelled run, a runner failure or a failure outside the diff once per head; a second failure of the same test is real, so investigate it. |
| CodeRabbit silent, skipped or rate-limited | The playbook in [`merge-gates.md`](merge-gates.md): trigger first, then waive. Posted findings are fixed or rebutted, never waived untriaged. |
| Another session's plan-lock | In order: (1) avoid or split out the locked file (a generated file in `plan_locks.generated_paths` is held by no lock: regenerate it); (2) delete the lock if it is abandoned: its branch is gone and its last claim or update is at least 14 days old. `lock-release-abandoned.sh <slug>` checks both, logs the deletion and needs no approval, in either autonomy setting; it keeps any lock whose branch still exists or cannot be checked, and nothing else may delete one on those grounds. A lock whose PR has merged may also be released; (3) message the holder, do other work, re-check; (4) go past a live lock only for files this session has already changed, and only where the CI gate warns instead of blocking ([`process-rules.md`](process-rules.md), **What the CI gate (Layer C) only warns about**): both branches changed the file and a trial merge with the holder's pushed branch is clean, or the lock's branch has been off the remote for 24 h since its last claim or update. The pre-push hook still refuses these: log one grant naming every overlapping lock, then push with `<env_prefix>_ALLOW_UNLOCKED_PUSH=1`. A CI warning needs no label and no disposition. A file the holder has not changed yet stays held, even if the trial merge is clean; (5) otherwise, and on a Plan-lock gate still red after one re-run, park it. A `guard-plan-lock.sh` deny at edit time is a harness refusal: never write the file another way. |
| Branch behind or conflicted | `git merge origin/develop` into the session's own branch and resolve. |
| Local UI tests unreliable on this machine | Retry once, then read the per-test results in the CI bucket-E job log for the affected tests: per-test failures there are masked, so a green check is not proof. A failure that does not also happen on develop is real. Name every case with no passing result in the PR body. |
| Contract or storage-shape change with no approved plan entry | The alternative that leaves the contract unchanged. If none works, write the § Interface contracts entry, get a clean `architect` pass on it and log a `pause` grant. A non-additive change to persisted user data: park it. |
| Perf baseline bump | Only when the measured numbers improved, in the same PR, with before and after numbers in the PR body and a `pause` grant. Never to absorb a regression, and never pass one with `perf-out-of-band` either: fix it or park the PR. |
| Visual verdict | Capture and inspect the changed surface, attach it to the PR, list it as *not checked by a human*. Never write a human sign-off. No capture possible: leave the PR open and park it. |
| Bug-report fact only the user has | Try every setup the question would have listed. Fix what reproduces, park the rest. |
| Uncommitted changes in a worktree this session does not own | Its live owner's. Do not touch them; mention them. |

**Routine, no approval and no grant row**: ledger rows (with your next PR or on the rolling ledger branch, never a PR per merge), `setup-harness.sh` after a pointer move, the next slice of an approved plan, draft or ready state of own PRs, closing an own PR whose replacement merged, and label cleanup after a merge.

**Before ending a turn**: if a next step is in scope and granted, do it instead of offering it. A progress turn ends with a status line. Do not repeat an old question; re-read the live state and decide it.

## Switch

`<env_prefix>` below is `project.config.json` § `env_prefix`.

Resolution order, first match wins. Any unknown value falls back to **off**, and so does an unreadable config.

1. env `<env_prefix>_AUTONOMY` (`on` / `1` / `true` / `yes` = on; anything else = off). Per session.
2. `project.config.json` § `governance.autonomy` (`"on"` / `"off"`), read from the same file `scripts/dev/project-config.sh` selects: `PC_CONFIG_FILE`, then the config-path override that `scripts/dev/project-config.sh` documents (a file or a directory), then the project root. The SessionStart banners read that same file. The layer's default is **`off`**; a host may commit `on`.
3. `off`.

`bash agents/scripts/core/autonomy-mode.sh status` prints the resolved value. At SessionStart, `clear-session-context.sh` prints the `## === autonomy: on ===` banner to the session and to `.session-context.md` when the mode is on, and nothing about it when it is off. In a host checkout the script path starts with `agent-layer/`.

**Only the human turns it on.** An agent must never set `<env_prefix>_AUTONOMY` or edit `governance.autonomy`. That would be the self-applied autonomy escalation that [`ship-loops.md`](ship-loops.md) § Persistent standing grant already forbids.

The mode works alongside two other governance switches:

- `governance.loop_mode` controls plan-gating, and `in` still binds: autonomous mode then asks nothing but stays inside the approved plan. Decide and log choices within its scope, and park work it does not cover. For a fully hands-off posture, set it to `on`.
- `governance.auto_merge` drops the per-PR merge prompt. Autonomous mode implies it for the PRs the `merge` grant below covers, and limits it to them; `safe-merge.sh` still drives every merge.

## Granted (with the mode on)

Before each action, log it, and take the action only on exit 0:

```bash
bash agents/scripts/core/autonomy-mode.sh grant <kind> <target> <reason>
```

| kind | What is granted | Where the approval normally lives |
|---|---|---|
| `merge` | Squash-merging a PR this session opened or owns, or one the user's request names, whose gate poll passed, with no per-merge prompt. `safe-merge.sh` logs this grant itself before arming and stamps `approval: autonomous` on the merge row it writes. | AI_POLICY.md § Standing auto-merge grant; [`ship-loops.md`](ship-loops.md) § Post-ship turn-end protocol |
| `override-label` | Applying any `*-out-of-band` label plus its paired disposition label (`cr-disposition:` / `plan-lock-disposition:`). The label rules in [`merge-gates.md`](merge-gates.md) still apply: the stale-override guard, the required dispositions, and no labels on a pointer-bump PR. | [`merge-gates.md`](merge-gates.md) (override labels) |
| `preship-skip` | `<env_prefix>_SKIP_PRESHIP_GATE=1 git push …` when the local gate misfires. CI still runs the same checks. The host pre-push hook logs this grant itself, naming the pushed refs. It is best-effort: the hook never blocks a push on the ledger, so a missing helper or a failed write leaves no row. | [`ci-local-parity.md`](ci-local-parity.md) |
| `golden` | Committing goldens from the CI bootstrap job (with `PROVENANCE.tsv`) without the human "approve golden" verdict. Look at every PNG first, and refuse any PNG that shows the bug under test. | [`golden-image-approval.md`](golden-image-approval.md) Recipe step 3 |
| `pause` | Proceeding through ship-loop exception 1 (debug rounds and fix acceptance), 5 (visual verdict), 6 (escalate / cost, including the cost-ceiling banner) or 7 (work-item pre/post sign-off), the start-of-task clarification batch, a design or scope fork, a merge-gate halt prompt, and any other stop no kind here names, except ship-loop exceptions 2–4. `pause` never covers a destructive or irreversible operation, a merge or ready-flip of another session's PR, or a write to an external service or another repository: those need their own kind in this table or a direct user instruction, otherwise park them. Name the decision in the reason. On the cost banner: start no new fan-out, finish with bounded spawns, report the spend. | [`ship-loops.md`](ship-loops.md) exceptions 1 and 5–7; AI_POLICY.md § Cost control |
| `merge-gates-skip` | `SKIP_MERGE_GATES=true` through `safe-merge.sh`, only for poller return code 5 (pagination overflow) after every gate was checked by hand and found clean. Never past a red, pending or missing check, an untriaged finding or an unresolved human comment, and never on a bump PR ([`merge-gates.md`](merge-gates.md) § Halt prompts). The merge row records `GATES_SKIPPED`, and `safe-merge.sh` writes this grant row itself before it arms. It refuses to arm if the row cannot be written. | git-janitor "Skip gates and merge anyway" |
| `layer-merge` | Merging an agent-layer PR and its host pointer-bump PR. Gates still bind, and the bump PR still takes no override labels. | [`ship-loops.md`](ship-loops.md) § Two-repo ship-loop |
| `plan-lock-override` | Releasing another session's plan-lock after its PR merged, or pushing past a live one under step 4 of the plan-lock default above, with every crossed lock slug named in the grant reason. Deleting an abandoned lock with `lock-release-abandoned.sh` needs no grant: the script logs it to `docs/self-improvement/plan-lock-releases.jsonl`. | [`merge-gates.md`](merge-gates.md) (`plan-lock-out-of-band`) |
| `pr-comment` | Posting a PR reply, for example `@coderabbitai review` or an answer to a review thread. | outward-facing post |
| `issue` | Filing a GitHub Issue for a finding, and `issue-sweep.sh --apply` (relabels or closes bot-authored Issues only, and strips leftover `*-out-of-band` labels from merged PRs). Never closing or relabelling a human-authored Issue. | outward-facing post |
| `relayed-approval` | Rarely needed: every session reads the committed switch itself (`autonomy-mode.sh status`) and logs its own grants. Messages between sessions carry facts and work, not permission, and a coordinator never answers another session's harness denial. Use this kind only to record that a worker acted on a coordinator's assignment. | coordinator ↔ worker sessions |

## Never granted (park and report, even with the mode on)

`autonomy-mode.sh grant` refuses these kinds with exit 4. Do not do them and do not stop for them: park the item (§ With the mode on, step 5) and finish the rest. The user can order one directly.


- `branch-protection`: any change to required contexts or rulesets (`setup-branch-protection.sh`, `project.config.json` § `branch_protection`).
- `admin-merge-red`: an `--admin` merge with any non-green check. The narrow stale-BLOCKED carve-out through `safe-admin-merge.sh`, with every check green, is unchanged.
- `discard-others-work`: deleting another session's branch, worktree or uncommitted changes.
- `force-push`: already banned project-wide. The mode does not change this.

## Cloud sessions: fewer prompts

A cloud session's reminder tools and cross-session messages can stop on a permission prompt, and an unanswered prompt holds the session. These rules drop calls that are not needed. They are no way around a prompt: when a call is needed, make it, and if it is refused, park the item (§ With the mode on, step 5).

- **Wait on events first.** After opening or adopting a PR, subscribe to its activity (`subscribe_pr_activity`): a failed check, a review or a comment wakes the session. On every wake, re-read the gates. If they pass and the merge is granted, merge through `safe-merge.sh`, unless one is already running for that PR. Without `gh`, follow [`ship-loops.md`](ship-loops.md), **Fourth writer**.
- **At most one pending reminder per session, only for what no event reports.** The subscription may not report that all checks went green, or a merge conflict, and nothing reports a CodeRabbit rate-limit window, the wait after a review trigger, or a plan-lock release. Set one `send_later` for the moment the wait should be over (for CI, its usual duration including the queue), covering every PR the session owns; with several waits, use the earliest. If nothing has changed when it fires, set the next one at least twice as far out. No hourly "safety net" checks.
- **One watcher per PR.** The session that opened a PR watches it, unless another session has said that it took over. Any other session waiting on that PR finishes its own work, names the PR in its final report, and ends.
- **Leave an outdated reminder alone.** A one-shot reminder fires once, and the session then sees that nothing is left to do. Do not spend a `delete_trigger` or `update_trigger` call on it, unless its text would now cause a wrong action.
- **Report in the final reply.** A worker's result, and anything the coordinator needs, goes there. Use `send_message` only when another session must act before this one ends, such as a plan-lock holder, or a coordinator whose decision this session needs before it can finish. Send no interim CI counts, and do not write "report to @parent" into a reminder. After an `elevated_session_untrusted_device` refusal, send that session nothing more: put the text in the reply once, and for a lock holder go on with step 4 of the plan-lock default.
- **Do not relay an approval.** A running session cannot check it and will refuse. When a step needs the owner, park it and state once, in the final report, the exact line the owner can type and in which session. Do not ask a worker to push outside its own branch. New work that the owner asked for in your own chat can go to a new session with its own branch; a step that a session or the harness refused cannot.
- **Guard the path when clearing scratch files.** Write `rm -f "${dir:?}"/*.log` or a literal path from the start: with an empty variable, `rm -f $dir/*.log` becomes `/*.log`, so Claude Code stops to ask. A new directory per run needs no `rm`. This is how to write the first attempt, not a way to reword a refused command.

A reminder is not certain either: one that fires while the container is suspended can be lost. The SessionStart nudge for quiet PRs (`unwatched-pr-nudge.sh`) is a partial backstop: it skips drafts and needs `gh`.

## Audit

- **Grants ledger**: `docs/self-improvement/autonomy-grants.jsonl` in the host repo, one row per grant: `{"ts","kind","target","reason","session","branch","schema":1}`. It is append-only, and rows land uncommitted in the session's own worktree. Commit them with your next PR or on the rolling ledger branch ([`ship-loops.md`](ship-loops.md) § PR batching), the same way as `merge-snapshots.jsonl`. Before removing a worktree, harvest its uncommitted rows, or they are lost.
- **Merge ledger**: rows written by `safe-merge.sh` carry `"approval":"autonomous"` when the mode is on. The field is optional and additive, and the schema number is unchanged. A row without it says nothing about who granted the merge: another actor may have written it (the paste line, the watcher). A `git-janitor` backfill sets it when the grants ledger holds a `merge` grant for that PR from the day before the merge. The `merge` grant row is the durable record of an autonomous merge.
- **Source**: each grant row carries `"source":"env"|"config"`. An `env` grant was enabled by a per-session `<env_prefix>_AUTONOMY`, so an audit can separate a session-scoped grant, which an agent could have set itself, from the committed operator switch.
- **Config values**: the config accepts only the exact string `"on"`. A stray `true` or `"yes"` there reads as off.
- **Log first, then act.** A row whose action was never taken is a harmless over-report. An action with no row is an audit hole.

## Harness settings (the user changes these, never an agent)

The project rules cannot answer a harness permission prompt. Claude Code itself still stops for several of these actions until the user changes its settings. **A harness refusal is final for the agent**: do not reword the command, switch tools or hand it to another session to get past it. Park the item, continue, report it once. The user changes these themself:

- **Permission mode**: switch the session to auto mode, or to bypass-permissions mode, from the app's mode picker or `permissions.defaultMode` in the user's own settings. In auto mode, the permission classifier still blocks merges, pushes and outward-facing posts that it judges unauthorized.
- **Allowlist**: add `permissions.allow` rules for the commands the mode runs unattended (`git push`, `gh pr merge`, `gh pr comment`, `gh issue create`, `gh api`, and `bash agent-layer/agents/scripts/core/safe-merge.sh`). Put them in the user's own `settings.local.json` or user settings, not in the committed `.claude/settings.json`.
- **Cross-session approvals**: the Claude Code app's session rules say an approval is never relayed between sessions, and a merge needs the user's own words in that session. A repo file cannot change that. Durable authorization can only come from the user, for example a standing instruction in the user's own `~/.claude/CLAUDE.md` or a message in each session's chat.
- **Remote / cloud sessions**: set `<env_prefix>_AUTONOMY=on` in that environment's variables. A cloud session that cannot read the committed config otherwise stays off. The allowlist above does not reach a hosted cloud session: it reads neither the user's settings nor `settings.local.json`, and per the Claude Code docs (read 2026-12-23) `permissions.allow` in a committed `.claude/settings.json` is not applied there. What helps is making fewer calls (§ Cloud sessions: fewer prompts).

The mode does not touch Claude Code's permission mode, the `settings.json` allowlists or the safety hooks (`guard-*.sh`, `guard-auto-merge-arm.sh`).
