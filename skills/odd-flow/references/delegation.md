# Delegation triggers

Who writes, and the writer triggers, are the active mode file's rule. The triggers below hold in both modes; each is mandatory only when its condition truly holds, with the reason recorded in one line before launching.

| Trigger | Condition | Role |
|---|---|---|
| Mapping | Independent areas can run in parallel, or large reading needs only a compact answer; otherwise read directly | `explore` |
| Advise | (1) Before the first writer of a large or high-risk task, on plan and approach; (2) at a real design fork, before asking the user or deciding a delegated fork; (3) when stuck: a second correction round for the same problem, or a verified change that failed in real use | `advise` (optional) |
| Verification | The change's Risk line names a high-risk item | `verify` |
| Review | The user asks for review (ordinary or dual), or verification passed on a change that names a high-risk item | `review`, `refute`; dual also uses `review-second` |
| Named agent | User explicitly requests another agent ("have Codex check this") | matching role |

Optional `advise`: skip silently, with no default-agent fallback, when `profile.py resolve advise` reports `configured: false`; a configured `advise` may use its [role fallback](role-fallback.md) on an availability failure. One consultation per trigger, no back-and-forth, no other uses; pass context, options, and lean; for (3), only symptom, reproduction steps and pinned commit, omitting failed attempts and lean. Not a gate: nothing waits on it beyond its own answer, and the main session may set it aside with a stated reason.

Triggers name roles, not runtimes; missing Orca never stops work.

## Units

- One unit = one independent behavior (code, tests, docs together); never split by file type.
- A delivery that depends on another is not independent: run them in order.
- Each writer prompt names existing shared-state helpers it must reuse and their invariants.

## Allowed edit surfaces

Every `write` launch carries `## Allowed edit surfaces`:

- workspace-relative paths/narrow globs, one per line; never `.`, `./`, repo root or non-Git folder root, absolute path, drive-qualified, `~`, or `..` segment;
- no wildcard in first segment, no unfilled placeholder, no empty entries/sections;
- one optional `- ` or `* ` bullet and one outer backtick pair are stripped; remaining backtick, dollar, brace, comma, leading list marker or quote marker is rejected;
- outside code fences, section ends at next heading; every non-empty line is an entry and all declarations are checked;
- list pre-existing untracked targets explicitly; directories only for needed new files; nothing wider than the task.

Writers needing another path return it with a reason: add it if in-scope; ask the user only for new scope, another repo, or destructive actions. Parallel writers in one worktree need disjoint surfaces; overlapping units run sequentially or in separate worktrees. In Claude Code auto mode, mail-added paths may be denied; relaunch with an updated spec.

Hooks check surfaces at [supported writer launches](guards.md#writer-launch-admission) in either mode, not later edits; otherwise prompt-only—check specs with `python3 -I skills/odd-flow/scripts/surface.py check <spec-file>` from plugin root. Record `python3 -I <skill-dir>/scripts/surface.py baseline` before launching; after return, run `surface.py changed <baseline> <spec-file>...` (all specs sharing the worktree) and reject out-of-surface edits (without Git, see [shadow snapshots](no-git-folders.md#shadow-snapshots)).

## Files outside the workspace

In both modes, only the parent may write a file outside the workspace: the user must name the file, see the exact diff and confirm it before the write. Never delegate it. The workspace root is the Git top level, or the session's project directory without Git. Auto-approved Codex escalations never satisfy that confirmation.

## What the parent passes

- `Spec: odd/tasks/<feature>.md, T<n>, S<a>-S<b>` and "read until `## Log`", or the user's request verbatim when there is no document (redact secrets).
- Secret-redaction exception: replace pasted credentials, tokens and other secrets once, at intake, with labeled placeholders (e.g., `<redacted: GitHub token>`), noting a value was withheld when reproduction needs it, never copying them into `odd/tasks/*.md`, Engram mirrors or worker briefs.
- `## Allowed edit surfaces` (writers), `## Skills to load before work` with exact `SKILL.md` paths that match the task, `## Done evidence` (writers, `verify`), `## Verification` with exact commands, optional `## Known environmental failures`.
- The test-first policy and runner.
- For `verify`, after formatters run, pin and pass `Base commit` (writer's start commit, or `HEAD` if the parent committed in between) and `Candidate commit` before launch with `python3 -I <skill-dir>/scripts/surface.py pin <baseline> <spec-file>... [--base <commit>]`, which rechecks the surface on the snapshot it pins and runs `git commit-tree <tree> -p <base>` in a temporary index without touching the real index or branch. Once verify passes, record the candidate on the feature document's `Candidates:` line, if any. At close, run `python3 -I <skill-dir>/scripts/verify_delta.py <candidate>...` (oldest first; if uncommitted, also run it with `--working-copy`), name every listed commit and path, and recommend verifying them or not, with a one-line reason from what they touch; never launch that verify unasked.

## Correction bounds

- Worker: one correction per failing check; a second only if the same check still fails; then `partial` with diagnosis.
- Refusal or content-filter stop: do not retry the same spec unchanged on the same agent; change the spec, route the unit to another agent the profile allows, or ask the person.
- Verifier code blockers: one batch fixing all blockers, one targeted recheck, a second fix only for the same failing blocker (new findings earn no round). Setup blockers return to the parent outside this bound; do not send them to a writer as code fixes.
- Exhausting a bound ends the worker cycle, not the unit; see the active mode file (After a worker exhausts its bound).
- Spot check: before accepting a worker result, re-run the reported command that proves the main acceptance criterion (the RED-to-GREEN test when the writer worked test-first). If the worker did not report that command, run it yourself from the spec's `## Verification` and say in the close that the report left it out.
