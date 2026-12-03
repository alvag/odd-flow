# Delegation triggers

Writer triggers live in the active mode file. The triggers below hold in both modes; mandatory triggers apply only when met, with a one-line reason before launch.

| Trigger | Condition | Role |
|---|---|---|
| Mapping | Needs more than the parent's read budget (3 calls, ~10k tokens) or ~5 sequential lookups | `explore` |
| Advise | (1) Before the first writer of a large or high-risk task, on plan and approach; (2) at a real design fork, before asking the user or deciding a delegated fork; (3) when stuck: a second correction round for the same problem, or a verified change that failed in real use | `advise` (optional) |
| Verification | The change's Risk line names a high-risk item | `verify` |
| Review | The user asks for review (ordinary or dual), or verification passed on a change that names a high-risk item | `review`, `refute`; dual also uses `review-second` |
| Named agent | User explicitly requests another agent ("have Codex check this") | matching role |

Optional `advise`: skip silently with no fallback when `profile.py resolve advise` reports `configured: false`. One consultation per trigger, no back-and-forth, no other uses; pass context, options, and lean. Not a gate: may set aside with a stated reason.

Triggers name roles, not runtimes; missing Orca never stops work.

## Units

- One unit = one independent behavior (code, tests, docs together); never split by file type.
- Run dependent deliveries in order.
- Writer prompts name existing shared-state helpers to reuse and their invariants.

## Allowed edit surfaces

Every `write` launch carries `## Allowed edit surfaces`:

- workspace-relative paths/narrow globs, one per line; never `.`, `./`, repo root or non-Git folder root, absolute path, drive-qualified, `~`, or `..` segment;
- no wildcard in first segment, no unfilled placeholder, no empty entries/sections;
- one `- ` or `* ` bullet and one outer backtick pair are stripped; remaining backtick, dollar, brace, comma, leading list marker or quote marker is rejected;
- outside code fences, section ends at next heading; every non-empty line is an entry and all declarations are checked;
- list pre-existing untracked targets explicitly; directories only for needed new files; nothing wider than the task.

Writers needing another path return it with a reason: add it if in-scope; ask the user only for new scope, another repo, or destructive actions. Parallel writers in one worktree need disjoint surfaces; overlapping units run sequentially or in separate worktrees. In Claude Code auto mode, mail-added paths may be denied; relaunch with an updated spec.

Hooks check surfaces at [supported writer launches](guards.md#writer-launch-admission) (not later edits); otherwise prompt-only—check specs with `python3 -I skills/odd-flow/scripts/surface.py check <spec-file>`. After return, compare `git diff --name-only` (or [shadow status](no-git-folders.md#shadow-snapshots)) against the surface and reject out-of-surface edits.

## Files outside the workspace

In both modes, only the parent may write a file outside the workspace: the user must name the file, see the exact diff and confirm it before the write. Never delegate it. Workspace root is Git top level (or project directory without Git). Auto-approved Codex escalations may allow external writes but never replace the user's exact-diff confirmation.

## What the parent passes

- `Spec: odd/tasks/<feature>.md, T<n>, S<a>-S<b>` and "read until `## Log`", or the user's request verbatim when there is no document.
- `## Allowed edit surfaces` (writers), `## Skills to load before work` with exact `SKILL.md` paths that match the task, `## Verification` with exact commands, optional `## Known environmental failures`.
- The test-first policy and runner.
- For `verify`, pin and pass `Base commit` (writer's start commit, or `HEAD` if committed since) and `Candidate commit`: verify writer-reported paths against its surface and `git status`, stage only those paths (including adds/deletions) from base in a temporary index, and run `git commit-tree` for an unreferenced commit without touching the real index or branch.

## Correction bounds

- Worker: one correction per failing check; a second only if the same check still fails; then `partial` with diagnosis.
- Verifier code blockers: one batch fixing all blockers, one targeted recheck, a second fix only for the same failing blocker (new findings earn no round). Setup blockers return to parent outside this bound.
- Exhausting a bound ends the worker cycle, not the unit (see active mode file).
- Spot check: before accepting a worker result, re-run the reported command that proves the main acceptance criterion (the RED-to-GREEN test when the writer worked test-first). If the worker did not report that command, run it yourself from the spec's `## Verification` and say in the close that the report left it out.
