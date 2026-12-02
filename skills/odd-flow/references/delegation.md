# Delegation triggers

Who writes, and the writer triggers, are the active mode file's rule. The triggers below hold in both modes; each is mandatory only when its condition truly holds, with the reason recorded in one line before launching.

| Trigger | Condition | Role |
|---|---|---|
| Mapping | Understanding needs more than the parent's read budget (3 calls, ~10k tokens) or more than ~5 sequential lookups | `explore` |
| Verification | The change's Risk line names a high-risk item | `verify` |
| Review | The user asks for review (ordinary or dual), or verification passed on a change that names a high-risk item | `review`, `refute`; dual also uses `review-second` |
| Named agent | The user explicitly asks for another agent ("have Codex check this") | role that matches the request |

A trigger names a role, not a runtime; it never stops the work because Orca is missing.

## Units

- A unit is one independent behavior with its code, tests and docs together. Never split one behavior into test, docs and code workers.
- A delivery that depends on another is not independent: run them in order.
- Each writer prompt names the existing helpers it must reuse for shared state and the invariants they keep.

## Allowed edit surfaces

Every `write` launch carries `## Allowed edit surfaces`:

- paths or narrow globs relative to the workspace root, one per line; never `.`, `./`, the repo root or non-Git folder root, an absolute path, a drive-qualified path, a `~` path, or a path with a `..` segment;
- no wildcard in the first path segment, no unfilled template placeholder, and no empty entries or sections;
- one optional `- ` or `* ` bullet and one pair of surrounding backticks are stripped; any remaining backtick, dollar sign, brace, comma, leading list marker or quote marker is rejected;
- outside fenced code blocks, the section ends at the next heading and every non-empty line inside it is an entry; all declarations are checked;
- pre-existing untracked targets listed explicitly; directories for new files only when the task needs them;
- nothing wider than the task.

A writer that needs another path returns it with a reason. Add it yourself when it serves the authorized objective; ask the user only for new scope, another repository or a destructive operation. Parallel writers in one worktree must have disjoint surfaces; units that need the same file run in order or in separate worktrees. In Claude Code auto mode, a path mailed to a running writer can still be denied; launch a new writer whose spec lists it.

A hook checks surfaces at [supported writer launches](guards.md#writer-launch-admission) in either mode, not later edits. Without one, it is prompt-only; check specs with `python3 -I skills/odd-flow/scripts/surface.py check <spec-file>` from plugin root. Before each writer launches, run `surface.py snapshot <spec-file> <root> <scratch-file>` keeping its digest; after return, run `surface.py agent-config <scratch-file> <digest> <root>`, comparing `git diff --name-only` (or [shadow status](no-git-folders.md#shadow-snapshots) without Git) against its surface; reject non-zero exits (1 flagged, 2 could not check) or out-of-surface edits.

Edit tools deny workers and native subagents Git dirs and [agent hook and settings files](guards.md#worker-agent-config-guard) in either mode. A writer may edit an agent-config file only when its first prompt names that exact file under `## Allowed edit surfaces` (no glob, directory or root); name it only when the person's request covers that change. Git dirs and native subagents get no exception.

## Files outside the workspace

In both modes, only the parent may write a file outside the workspace: the user must name the file, see the exact diff and confirm it before the write. Never delegate it. The workspace root is the Git top level, or the session's project directory without Git. An auto-approved Codex escalation can allow a write outside the workspace, but it does not satisfy the user's exact-diff confirmation requirement.

## What the parent passes

- `Spec: odd/tasks/<feature>.md, T<n>, S<a>-S<b>` and "read until `## Log`", or the user's request verbatim when there is no document.
- `## Allowed edit surfaces` (writers), `## Skills to load before work` with exact `SKILL.md` paths that match the task, `## Verification` with exact commands, optional `## Known environmental failures`.
- The test-first policy and runner.
- For `verify`, the parent pins and passes `Base commit` and `Candidate commit` before launch. Take the paths from the writer's report, check them against its allowed edit surface and `git status`, and use the writer's starting commit as the base, or `HEAD` if the parent committed in between. Build the candidate from the base in a temporary Git index, add only the writer's changed paths (including new files and deletions), and use `git commit-tree` to create an unreferenced commit. Do not change the real index or move a branch.

## Correction bounds

- Worker: one correction per failing check; a second only when the same check still fails; then `partial` with the diagnosed cause.
- Verifier code blockers: one correction batch that fixes every blocker, one recheck limited to those blockers, a second correction only for the same blocker still failing. A new finding never earns another round. Setup blockers return to the parent outside this bound; do not send them to a writer as code fixes.
- A worker that exhausts its bound ends its cycle, not the unit. What follows is in the active mode file (After a worker exhausts its bound).
- Spot check: before accepting a worker result, re-run the reported command that proves the main acceptance criterion (the RED-to-GREEN test when the writer worked test-first). If the worker did not report that command, run it yourself from the spec's `## Verification` and say in the close that the report left it out.
