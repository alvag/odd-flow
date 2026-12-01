# Orca dispatch

## Before the first launch of a session

Resolve the Orca executable as the installed `orchestration` skill says (`ORCA_CLI_COMMAND`, else `orca`). Run `ORCA skills get orchestration` once and follow it; this file only adds the ODD layer.

## Launch one worker

1. Resolve the role:
   `python3 <skill-dir>/scripts/profile.py resolve <role> --json`
   Use its `flags` exactly and print its `notice`. On a non-zero exit, stop and report the error; do not launch with guessed flags. A profile entry counts as the user naming the model, so its model and effort are allowed.
   For a `codex` agent, load [orca-codex.md](orca-codex.md) before building the spec; when the worker or this session is Antigravity, [orca-antigravity.md](orca-antigravity.md).
2. Build the full spec from `assets/spec-template.md` and `assets/roles/<role>.md` and write it with the file tool, never heredocs, to a scratch file outside the worktree (for example `$TMPDIR/odd-flow/<session>/<task-id>.md`). Codex workers also need a [pointer spec](orca-codex.md#pointer-spec).
   Pass `--spec-file` the resolved literal path, quoted if needed, not a variable (such as `$SPEC`), command substitution, or glob. In Claude Code, a guard denial means the launch did not run: fix the spec or path and retry; do not bypass the guard, which checks the declaration at launch, not later edits.
   A dependent unit's spec must point to the feature document or commits for upstream results; Orca does not include them.
3. For a writer in a folder without Git, follow [no-git-folders.md](no-git-folders.md#project-folders-without-git) instead of pane placement. Otherwise run placement for this launch:
   `python3 <skill-dir>/scripts/pane.py open --role <role> --title "<T# role: short title>" --json`
   Pass the unit’s own role to `--role`; never hardcode a role in a reused helper or loop. Run `pane.py open` again for every launch; never reuse a placement result or handle.
   On a non-zero exit, report the error and do not launch. Load [orca-recovery.md](orca-recovery.md) on that exit, an `orphan_leaf`, an unusable reply or a Windows parent. Report any `title_error` but continue.
   Before `task-create`, compare the returned `agent`, `model` and `effort` with the same fields in the resolve JSON from step 1 (`null` means the profile does not set that field). On a mismatch, close the returned handle, if any, with `ORCA terminal close --terminal <handle>` and report the mismatch without launching.
   - A returned `handle` (Claude, Codex and Antigravity; split pane or tab): use it for terminal steps 1, 3 and 4 below and skip step 2.
   - Only when `handle` is `null`: start by the `launch` field of the resolve result.
   - `worker-start`:
     `ORCA orchestration worker-start --environment local --spec-file <file> --task-title "<T# role: short title>" --worktree current <flags>`
     For a dependent unit, create the Task up front with terminal step 1. Once it can launch, use `--task <taskId>` instead of `--spec-file` and `--task-title`.
   - Terminal steps. Codex always uses them: `worker-start --agent codex` sandboxes it away from Orca, so it could never report.
     1. `ORCA orchestration task-create --environment local --spec-file <file> --task-title "<T# role: short title>" --json`, and keep `taskId`.
        On `run_required` (no Run bound for this request), run `ORCA orchestration run-create --environment local --objective "<short goal>" --json` once and reuse that Run for the request's later Tasks.
        Only for a [unit](delegation.md#units) that depends on another unit of this request, add `--deps '<JSON array of dependency taskIds>'` (IDs from the same Run) when creating the Task up front, and record the new `taskId`. Defer placement and the remaining steps until it can launch, then resume without creating the Task again.
     2. Folders without Git only: [open the terminal](no-git-folders.md#project-folders-without-git).
     3. `ORCA terminal wait --terminal <handle> --for tui-idle --timeout-ms 60000 --json`.
        A trust or hooks prompt blocks the wait without failing the step: keep the terminal open, do not run step 4 yet, and relay it unchanged; only the user decides. On `"blockedReason": "agent-hooks-review-prompt"`, follow the [hooks menu steps](orca-codex.md#hooks-need-review-menu); on `"agent-trust-workspace"`, the [workspace trust steps](orca-antigravity.md#workspace-trust-prompt).
     4. `ORCA orchestration worker-start --environment local --task <taskId> --terminal <handle> --json`, without `flags`.
     If a step fails (an [unsent Codex draft](orca-codex.md#unsent-draft) gets its one Enter first), close what you opened (`ORCA terminal close --terminal <handle>`) and report the error with any `taskId`. The task stays unassigned for a retry with `worker-start --task`; never fall back to `worker-start --agent codex`.
4. End the turn. Orca wakes you; never poll.

## Several workers

Start a parallel batch from a single shell command, as the orchestration guide's `references/parallel-start.md` shows; serial launches void the parallel writer reason. Each worker's `pane.py open` and launch steps run in order in its own background group.

## When Orca wakes you

For every `ORCA orchestration send` and `ORCA orchestration reply` message body, even one line, write the body with the file tool (never heredocs) to a scratch file in the OS temp directory outside the repository (`$TMPDIR` or `/tmp` on macOS/Linux, `%TEMP%` on Windows) and pass its literal path with `--body-file` instead of `--body`; never put report or question text in `--body` (double-quoted backticks execute and break permission rules). Keep every inline argument of `orca orchestration` commands (such as `--subject`, `--outcome`, and `--question`) free of `;`, `&`, `|`, backticks, `$`, and line breaks; put that text in the body file instead.

- `worker_done`: read the report, check it against the role's Return format, spot-check the reported command that proves the main acceptance criterion (`delegation.md`, Correction bounds), compare a writer's changed files with its surface, then update the feature document.
- After `worker_done` of a terminal or split-pane launch, run `ORCA orchestration worker-release --environment local --dispatch <dispatch_id>`. Orca leaves open a terminal it did not start (`reason=external_terminal`): if `ORCA terminal list --json` still shows the handle, run `ORCA terminal close --terminal <handle>`, unless the user asked to keep it.
- To correct a Codex writer whose terminal has closed, or on a reopened dispatch, follow [the Codex wake rules](orca-codex.md#when-orca-wakes-you) before sending anything.
- `question`: answer from the task or the user's instructions, as [escalation.md](escalation.md) says. Relay only what it sends to the person, unchanged: every option, label and description in original order, and the allowed answers. Return a valid answer to the worker once.
- `escalation` with `stopReason=needs-input` (a waiting prompt): follow [Worker permission prompts](escalation.md#worker-permission-prompts); for an Antigravity worker, also its [permission prompt rules](orca-antigravity.md#permission-prompts).
- `escalation` or a lost worker: apply the correction bounds in `delegation.md`; never retry a launch blindly.
- When a dependency unit fails or exhausts its bound, follow the active mode: cancel each pending dependent with `ORCA orchestration task-update --environment local --id <task_id> --status failed --result cancelled`, or keep it pending for a relaunch that continues the unit; never leave it pending silently.
- On every wake, after the message and any checks above, run `ORCA orchestration task-list --environment local --ready --brief` and start this request's ready Tasks. Orca marks a dependent ready on success alone: start it only after every dependency's report passes those checks.

## Without Orca

The startup `orca:` line of `profile.py show` and `orca_terminal` in the resolve JSON show whether the session runs in an Orca terminal; outside one it cannot start workers (`worker-start` fails with `no_active_sender_terminal`).

Missing Orca never stops ODD. Use the fallback without asking when `orca_terminal` is null, the `orca` executable is missing, `ORCA status --json` fails, or a start fails with `no_active_sender_terminal` or at readiness:

1. Subagent, when the runtime offers one (Claude Code: the Agent tool). Pass the same spec and role prompt; its final message is the report in the role's Return format. It obeys hard rule 5: no commits, no staging, no scratch deletion, no further workers. Parallel writers start as subagents in one message.
2. No subagent: the active mode file (Without Orca) says what runs instead.

The fallback runs on the session agent: pass the profile's model and effort only when its agent matches and the subagent tool accepts them (Claude Code's Agent tool takes `model` and `effort`). Print the notice with the mode file's fallback name and every part of the profile entry not applied.

After a fallback, the messaging steps above (release, `question`, `escalation`) do not apply, but the report checks do: compare it with the role's Return format, spot-check the reported command that proves the main acceptance criterion (`delegation.md`, Correction bounds), compare a writer's changed files with its surface, then update the feature document with the route the active mode file names.

Exception, the Named agent trigger: use any path that runs that agent (subagent, CLI or plugin runtime), read-only for a read-only request. With none, say it is unreachable without Orca and ask whether to run the work on the session agent.

An agent or model launch failure is not an Orca outage: report it under hard rule 3, without fallback.

## Limits

- `--effort` requires `--model`; neither combines with `--terminal`. A role with only `effort` is invalid.
- Claude split and tab launches pass the bundled `--settings` file: it disables only the Engram plugin (hooks and MCP server), allows the five lifecycle commands (`orca orchestration send`, `check`, `ask`, `reply` and `task-update`), asks before `git push` and sets no permission mode. The no-handle `worker-start --agent claude` path and the [folder launch without Git](no-git-folders.md#project-folders-without-git) (`ORCA agent launch ... <flags>`) do not pass it, so they load Engram when installed and get neither rule.
- Antigravity has no per-session switch to disable Engram. Subagent writers run in the parent's session and inherit its plugin hooks.
- OpenCode takes no effort; agents outside Claude, Codex, Cursor, Antigravity, Grok, Muse, OMP and Pi use their own configured model.
- Workers in `--worktree current` share your tree: parallel writers need disjoint surfaces or `--worktree new-child`.
- Never equalize pane heights from the skill; Orca's “Equalize pane sizes” is manual.
