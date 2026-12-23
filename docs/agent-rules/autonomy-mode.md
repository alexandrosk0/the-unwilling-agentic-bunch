# Autonomous mode — auto-granted human approvals

Stub in [`AGENTS.md`](../../AGENTS.md) § Autonomous ship-loop default points here. The governance charter (`AI_POLICY.md` § Autonomous mode, host side) owns the *why*; this file owns the mechanics.

Autonomous mode ("dark factory") is an optional, **human-set, revocable** switch. With it on, the per-action human approvals that the project rules require are granted automatically, so coordinator and worker sessions can run unattended. The mode does **not** remove a gate's checks: it only answers the "ask the user" step. Each auto-granted action is logged **before** it is taken.

## Switch

`<env_prefix>` below is `project.config.json` § `env_prefix`.

Resolution order, first match wins. Any unknown value falls back to **off**, and so does an unreadable config.

1. env `<env_prefix>_AUTONOMY` (`on` / `1` / `true` / `yes` = on; anything else = off). Per session.
2. `project.config.json` § `governance.autonomy` (`"on"` / `"off"`), read from the same file `scripts/dev/project-config.sh` selects: `PC_CONFIG_FILE`, then the config-path override that `scripts/dev/project-config.sh` documents (a file or a directory), then the project root. The SessionStart banners read that same file. The layer's default is **`off`**; a host may commit `on`.
3. `off`.

`bash agents/scripts/core/autonomy-mode.sh status` prints the resolved value. At SessionStart, `clear-session-context.sh` prints the `## === autonomy: on ===` banner when the mode is on and prints nothing when it is off.

**Only the human turns it on.** An agent must never set `<env_prefix>_AUTONOMY` or edit `governance.autonomy`. That would be the self-applied autonomy escalation that [`ship-loops.md`](ship-loops.md) § Persistent standing grant already forbids.

The mode works alongside two other governance switches:

- `governance.loop_mode` controls plan-gating. For a fully hands-off posture, set it to `on`.
- `governance.auto_merge` drops the per-PR merge prompt. Autonomous mode implies it, and `safe-merge.sh` still drives every merge.

## Granted (with the mode on)

Before each action, log it, and take the action only on exit 0:

```bash
bash agents/scripts/core/autonomy-mode.sh grant <kind> <target> <reason>
```

| kind | What is granted | Where the approval normally lives |
|---|---|---|
| `merge` | Squash-merging a PR whose gate poll passed, with no per-merge prompt. `safe-merge.sh` logs this grant itself before arming and stamps `approval: autonomous` on the merge row it writes. | AI_POLICY.md § Standing auto-merge grant; [`ship-loops.md`](ship-loops.md) § Post-ship turn-end protocol |
| `override-label` | Applying any `*-out-of-band` label plus its paired disposition label (`cr-disposition:` / `plan-lock-disposition:`). The label rules in [`merge-gates.md`](merge-gates.md) still apply: the stale-override guard, the required dispositions, and no labels on a pointer-bump PR. | [`merge-gates.md`](merge-gates.md) (override labels) |
| `preship-skip` | `<env_prefix>_SKIP_PRESHIP_GATE=1 git push …` when the local gate misfires. CI still runs the same checks. The host pre-push hook logs this grant itself, naming the pushed refs. It is best-effort: the hook never blocks a push on the ledger, so a missing helper or a failed write leaves no row. | [`ci-local-parity.md`](ci-local-parity.md) |
| `golden` | Committing goldens from the CI bootstrap job (with `PROVENANCE.tsv`) without the human "approve golden" verdict. Look at every PNG first, and refuse any PNG that shows the bug under test. | [`golden-image-approval.md`](golden-image-approval.md) Recipe step 3 |
| `pause` | Proceeding through ship-loop exception 5 (visual verdict), exception 6 (escalate / cost, including the cost-ceiling banner) or exception 7 (work-item pre/post sign-off). Pick the most conservative, most reversible option, the same fallback the escalation-transport rule uses, and name it in the turn summary and the reason. | [`ship-loops.md`](ship-loops.md) exceptions 5–7; AI_POLICY.md § Cost control |
| `merge-gates-skip` | `SKIP_MERGE_GATES=true` through `safe-merge.sh`. The merge row records `GATES_SKIPPED`, and `safe-merge.sh` writes this grant row itself before it arms. It refuses to arm if the row cannot be written. | git-janitor "Skip gates and merge anyway" |
| `layer-merge` | Merging an agent-layer PR and its host pointer-bump PR. Gates still bind, and the bump PR still takes no override labels. | [`ship-loops.md`](ship-loops.md) § Two-repo ship-loop |
| `plan-lock-override` | Releasing a stale plan-lock held by another session, or editing under one, with a `plan-lock-disposition` recorded. | [`merge-gates.md`](merge-gates.md) (`plan-lock-out-of-band`) |
| `pr-comment` | Posting a PR reply, for example `@coderabbitai review` or an answer to a review thread. | outward-facing post |
| `issue` | Filing a GitHub Issue for a finding. | outward-facing post |
| `relayed-approval` | Treating a grant that a coordinator passes to the sessions it started as sufficient, with no per-session OK. The coordinator quotes the mode, and each session logs its own grant. | coordinator ↔ worker sessions |

## Never granted (ask the user, even with the mode on)

`autonomy-mode.sh grant` refuses these kinds with exit 4:

- `branch-protection`: any change to required contexts or rulesets (`setup-branch-protection.sh`, `project.config.json` § `branch_protection`).
- `admin-merge-red`: an `--admin` merge with any non-green check. The narrow stale-BLOCKED carve-out through `safe-admin-merge.sh`, with every check green, is unchanged.
- `discard-others-work`: deleting another session's branch, worktree or uncommitted changes.
- `force-push`: already banned project-wide. The mode does not change this.

## Audit

- **Grants ledger**: `docs/self-improvement/autonomy-grants.jsonl` in the host repo, one row per grant: `{"ts","kind","target","reason","session","branch","schema":1}`. It is append-only, and rows land uncommitted in the session's own worktree. Commit them with the next develop-bound commit, the same way as `merge-snapshots.jsonl`. Before removing a worktree, harvest its uncommitted rows, or they are lost.
- **Merge ledger**: rows written by `safe-merge.sh` carry `"approval":"autonomous"` when the mode is on. The field is optional and additive, and the schema number is unchanged. A row without it says nothing about who granted the merge: another actor may have written it (the paste line, the watcher). A `git-janitor` backfill sets it when the grants ledger holds a `merge` grant for that PR from the day before the merge. The `merge` grant row is the durable record of an autonomous merge.
- **Source**: each grant row carries `"source":"env"|"config"`. An `env` grant was enabled by a per-session `<env_prefix>_AUTONOMY`, so an audit can separate a session-scoped grant, which an agent could have set itself, from the committed operator switch.
- **Config values**: the config accepts only the exact string `"on"`. A stray `true` or `"yes"` there reads as off.
- **Log first, then act.** A row whose action was never taken is a harmless over-report. An action with no row is an audit hole.

## Harness settings (the user changes these, never an agent)

The project rules cannot answer a harness permission prompt. Claude Code itself still stops for several of these actions until the user changes its settings. The user does this themself:

- **Permission mode**: switch the session to auto mode, or to bypass-permissions mode, from the app's mode picker or `permissions.defaultMode` in the user's own settings. In auto mode, the permission classifier still blocks merges, pushes and outward-facing posts that it judges unauthorized.
- **Allowlist**: add `permissions.allow` rules for the commands the mode runs unattended (`git push`, `gh pr merge`, `gh pr comment`, `gh issue create`, `gh api`, and `bash agent-layer/agents/scripts/core/safe-merge.sh`). Put them in the user's own `settings.local.json` or user settings, not in the committed `.claude/settings.json`.
- **Cross-session approvals**: the Claude Code app's session rules say an approval is never relayed between sessions, and a merge needs the user's own words in that session. A repo file cannot change that. Durable authorization can only come from the user, for example a standing instruction in the user's own `~/.claude/CLAUDE.md` or a message in each session's chat.
- **Remote / cloud sessions**: set `<env_prefix>_AUTONOMY=on` in that environment's variables. A cloud session that cannot read the committed config otherwise stays off.

The mode does not touch Claude Code's permission mode, the `settings.json` allowlists or the safety hooks (`guard-*.sh`, `guard-auto-merge-arm.sh`).
