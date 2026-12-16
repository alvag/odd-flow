# Orca dispatch

## Before the first launch of a session

Resolve the Orca executable as the installed `orchestration` skill says (`ORCA_CLI_COMMAND`, else `orca`). Run `ORCA skills get orchestration` once and follow it; this file only adds the ODD layer.

## Launch one worker

1. Resolve the role:
   `python3 <skill-dir>/scripts/profile.py resolve <role> --json`
   Use its `flags` exactly and print `notice`. On non-zero exit, stop and report the error; never guess flags. A profile entry counts as user-named, allowing its model and effort.
   For `codex`, load [orca-codex.md](orca-codex.md) before building the spec; when the worker or session is Antigravity, [orca-antigravity.md](orca-antigravity.md).
2. Write the spec body from `assets/spec-template.md` with the file tool (never heredocs) outside the worktree (e.g. `$TMPDIR/odd-flow/<session>/<task-id>.body.md`), then run `python3 <skill-dir>/scripts/spec.py build --role <role> --body <body-file> --out <spec-file>` (pass `review` for `review-*` roles). Windows Codex workers also need a [pointer spec](orca-codex.md#pointer-spec).
   Pass `--spec-file` a literal path, quoted if needed; a non-literal path skips the launch format check.
   A dependent unit's spec must cite the feature document or upstream commits; Orca omits them.
3. For a writer in a folder without Git, follow [no-git-folders.md](no-git-folders.md#project-folders-without-git) instead of pane placement. Otherwise run placement for this launch:
   `python3 <skill-dir>/scripts/pane.py open --spec-file <spec-file> --title "<T# role: short title>" --json`
   `pane.py` reads the role from the spec and resolves agent, model and effort itself; launch with what it returns. Pass `--role <role>` too for `review-*` roles. Run `pane.py open` again for every launch; never reuse a placement result or handle.
   On non-zero exit, report the error without launching. Load [orca-recovery.md](orca-recovery.md) on that exit, `orphan_leaf`, an unusable reply, or a Windows parent. Report any `title_error` and continue.
   - A returned `handle` (Claude, Antigravity and Codex on Windows; split pane or tab): use it for terminal steps 1, 3 and 4 below and skip step 2.
   - Only when `handle` is `null`: start via the resolve `launch` field. This includes Orca chats (`placement: "chat"`, no terminal opened): every role uses plain `worker-start`.
   - `worker-start`:
     `ORCA orchestration worker-start --environment local --spec-file <file> --task-title "<T# role: short title>" --worktree current <flags>`
     For a dependent unit, create the Task up front with terminal step 1. Once it can launch, use `--task <taskId>` instead of `--spec-file` and `--task-title`.
   - Terminal steps.
     1. `ORCA orchestration task-create --environment local --spec-file <file> --task-title "<T# role: short title>" --json`, and keep `taskId`.
        On `run_required` (no bound Run), run `ORCA orchestration run-create --environment local --objective "<short goal>" --json` once and reuse it for this request's later Tasks.
        Only for a [unit](delegation.md#units) depending on another in this request, add `--deps '<JSON array of dependency taskIds>'` (same Run) when creating the Task up front and record `taskId`. Defer placement and remaining steps until ready, then resume without recreating the Task.
     2. Folders without Git only: [open the terminal](no-git-folders.md#project-folders-without-git).
     3. `ORCA terminal wait --terminal <handle> --for tui-idle --timeout-ms 60000 --json`.
        A trust or hooks prompt blocks the wait without failing the step: keep the terminal open, do not run step 4 yet, and relay it unchanged; only the user decides. On `"blockedReason": "agent-hooks-review-prompt"`, follow the [hooks menu steps](orca-codex.md#hooks-need-review-menu); on `"agent-trust-workspace"`, the [workspace trust steps](orca-antigravity.md#workspace-trust-prompt).
     4. `ORCA orchestration worker-start --environment local --task <taskId> --terminal <handle> --json`, without `flags`.
     If a step fails (send one Enter first for an [unsent Codex draft](orca-codex.md#unsent-draft)), close what you opened (`ORCA terminal close --terminal <handle>`) and report the error with any `taskId`. The task stays unassigned to retry with `worker-start --task`.
4. End the turn. Orca wakes you; never poll.

## Several workers

Before parallel writers in one worktree, run `python3 -I <skill-dir>/scripts/surface.py overlap <writer-spec>...`; on exit 1, run them sequentially. Start a parallel batch in one shell command per `orchestration`'s `references/parallel-start.md`; serial launches void the parallel-writer reason. Each worker runs `pane.py open` and launch steps sequentially in its own background group.

## When Orca wakes you

Write every `ORCA orchestration send` and `reply` body, even one line, with the file tool (never heredocs) to a scratch file in the OS temp directory outside the repository (`$TMPDIR` or `/tmp`; `%TEMP%` on Windows) and pass its literal path with `--body-file`; never put report or question text in `--body` (double-quoted backticks execute and break permission rules). Keep every inline argument of `orca orchestration` commands (such as `--subject`, `--outcome`, and `--question`) free of `;&|$<>()`, backticks, and line breaks; put that text in the body file instead.

- `worker_done`: read the report, check it against the role's Return format, spot-check the reported command that proves the main acceptance criterion (`delegation.md`, Correction bounds), compare a writer's changed files with its surface, then update the feature document.
- After `worker_done` on terminal or split-pane launches, run `ORCA orchestration worker-release --environment local --dispatch <dispatch_id>`. Orca keeps terminals it did not start (`reason=external_terminal`): if `ORCA terminal list --json` shows one, run `ORCA terminal close --terminal <handle>` unless asked to keep it.
- On Windows, before correcting a closed-terminal Codex writer, follow [the Codex wake rules](orca-codex.md#when-orca-wakes-you).
- `question`: answer from task or user instructions per [escalation.md](escalation.md). Relay only what it sends to the person, unchanged: options, labels, descriptions, order and allowed answers. Return a valid answer once.
- `escalation` with `stopReason=needs-input`: follow [Worker permission prompts](escalation.md#worker-permission-prompts); for Antigravity also [permission prompt rules](orca-antigravity.md#permission-prompts); for Codex [approval limits](orca-codex.md#limits).
- `escalation` or a lost worker: apply `delegation.md` correction bounds. Lost includes "Mail did not reach the stopped worker", "Mail did not reach the ended worker", "Worker never became ready", or a send failing `dispatch_inactive` or `recipient_unreachable`. That worker will not read the mail: relaunch through [Launch one worker](#launch-one-worker) with spec plus correction, same bound; never retry a launch blindly. Never send to that dispatch again: a queued send reopens it in Orca's own terminal.
- Stalled mid-turn (stall bound, no progress): interrupt once: `ORCA orchestration send --environment local --interrupt --to dispatch:<dispatch_id>` (`--subject`, `--body-file`). If the receipt's `interrupt` says "delivered as normal mail", run `ORCA orchestration worker-stop --environment local --dispatch <dispatch_id>`, or `ORCA terminal close --terminal <handle>` on `stop_unknown` (a `pane.py` pane). Then apply `delegation.md` correction bounds; a stopped worker is lost (above).
- If a dependency fails or exhausts its bound, per the active mode cancel each pending dependent with `ORCA orchestration task-update --environment local --id <task_id> --status failed --result cancelled`, or keep it pending for a relaunch that continues the unit; never leave it pending silently.
- After those checks on every wake, run `ORCA orchestration task-list --environment local --ready --brief` and start this request's ready Tasks. Orca marks dependents ready on success alone, so each dependency's report must first pass those checks.

## Without Orca

`profile.py show` (`orca:` line) and resolve JSON (`orca_terminal`, `orca_chat`) show availability. Missing Orca never stops ODD. Route without asking when `orca_terminal` and `orca_chat` are null, `orca` is missing, `ORCA status --json` fails, or a start fails without an active sender or at readiness:

1. `hc` terminal, if `hc_terminal` is present: launch per [hc-dispatch.md](hc-dispatch.md).
2. T3 Code, if `t3_thread` is present: route per [t3-dispatch.md](t3-dispatch.md).
3. Subagent, when available (Claude Code: Agent tool). Pass the same spec and role prompt; its final message is the Return-format report. Hard rule 5 applies (no commits, staging, scratch deletion, further workers). Launch parallel writers in one message.
4. No subagent: follow the active mode file (Without Orca).

Subagent and later fallbacks run on the session agent: pass profile model and effort only if the agent matches and the tool accepts them (Claude Code's does). Print `notice` with the mode file's fallback name and any unapplied fields.

After a non-`hc` fallback, Orca messaging steps (release, `question`, `escalation`) do not apply, but report checks do: check the role's Return format, spot-check the reported command that proves the main acceptance criterion (`delegation.md`, Correction bounds), compare a writer's changed files with its surface, then update the feature document with the active mode file's route.

Exception, Named agent trigger: use any path running that agent (subagent, CLI, plugin runtime), read-only for read-only requests; if none, report it unreachable and ask whether to use the session agent.

An agent or model launch failure is not an Orca outage: for an availability failure on a role with a fallback, follow [role-fallback.md](role-fallback.md); otherwise report it under hard rule 3.

## Limits

- `--effort` requires `--model`; neither combines with `--terminal`. An `effort`-only role is invalid.
- Claude split, tab, and plugin-hooked (`agent.launch.before`) terminal `worker-start --agent claude` launches, except `# odd-flow: main` dispatches, pass the bundled `--settings` file: it disables only the Engram plugin (hooks and MCP server), allows the Orca lifecycle commands it lists, asks before `git push`, and sets no permission mode. Structured chat workers, launches without that plugin, and [folder launches without Git](no-git-folders.md#project-folders-without-git) (`ORCA agent launch ... <flags>`) still load installed Engram and get neither rule; the role prompts' memory-tool ban is their barrier.
- Antigravity cannot disable Engram per session. Subagent writers inherit the parent session's plugin hooks.
- OpenCode takes no effort; agents outside Claude, Codex, Cursor, Antigravity, Grok, Muse, OMP and Pi use their own configured model.
- `--worktree current` workers share your tree: parallel writers need disjoint surfaces or `--worktree new-child`.
- Never equalize pane heights; Orca's “Equalize pane sizes” is manual.
