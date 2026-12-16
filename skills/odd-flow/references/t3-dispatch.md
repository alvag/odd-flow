# T3 Code dispatch

Load when `resolve --json` reports `t3_thread`. In Codex the session-start context cannot see T3 Code, which gives the thread id only to shell commands: trust the `resolve` output.

## Route

- `t3_target` present: launch with T3 Code's `delegate_task`; the feature-document route is `t3:<role>`.
- `t3_target` absent, by the first case that applies:
  - `configured: false`: follow [delegation.md](delegation.md#delegation-triggers); optional `advise` is skipped silently.
  - The role's agent is the session's own: use a native subagent, with the profile's model and effort when the tool takes them.
  - The role's agent has no T3 Code driver (such as Grok): take the subagent fallback of [Without Orca](orca-dispatch.md#without-orca) on the session's agent; print `notice` and name the profile's model and effort as not applied.

  A subagent's route is `subagent:<role>`.
- No `delegate_task` tool in the session (an agent started by hand in T3 Code's terminal also has `T3CODE_THREAD_ID`): take the native subagent fallback, then the active mode file's, for every role.

## Launch workers

1. Resolve the role: `python3 <skill-dir>/scripts/profile.py resolve <role> --json`. On success print `notice` and continue; on non-zero exit, stop and report the error. Never guess a target; switch agent or model only by [role-fallback.md](role-fallback.md).
2. Before the first launch of the thread, call `orchestrator_capabilities` once.
3. Write the spec body from `assets/spec-template.md` (file tool, no heredocs) outside the worktree (`$TMPDIR/odd-flow/<session>/<task-id>.body.md`).
4. Right before launching, run `python3 <skill-dir>/scripts/spec.py build --role <role> --body <body-file> --out <spec-file> --worker-token` (`--role review` for `review-*`). The token identifies the worker to the hooks, lasts 15 minutes and works once: every relaunch needs a new build. If the build fails, report it; never launch without the marker.
5. Call `delegate_task` with:
   - `task`: the whole built file, unchanged, starting at its `# Role:` line.
   - `target`: `t3_target`, unchanged.
   - `title`: `<T# role: short title>`.
   - No `role`, `runtimeMode` or `isolation`: the child shares the checkout.

   Call the MCP tool directly, never through `tool_call` or a shell transport: the [launch check](guards.md#writer-launch-admission) sees only the direct call (`call_mcp_tool` in Antigravity).
6. Keep `taskId` and `childThreadId`, and show the person the child's `link`.

Before launching independent parallel writers in one worktree, run `python3 -I <skill-dir>/scripts/surface.py overlap <writer-spec>...`; launch together in one turn, or sequentially on exit 1. If T3 Code rejects the provider or model for availability on a role with a fallback, follow [role-fallback.md](role-fallback.md) (`resolve <role> --fallback --json` and a fresh `--worker-token` build; without `t3_target`, route to `subagent:<role>` only when the fallback matches the session agent and keeps writer independence; otherwise report under hard rule 3); otherwise report role, profile and error (hard rule 3).

## Wait for completion

End the turn when no other work is left. Completion wakes the thread; never poll.

## Questions and approvals

- A worker asks by ending with `status: interaction_required` and a closed `question:`. Settle it by [escalation.md](escalation.md) and answer in the same child: `t3_thread_send` to `childThreadId`.
- Only the person answers a permission prompt in a child, in that child's thread: give them its `link`, the command and why it is needed, and carry on with other work.

## Collect report and verify

- The completion message is the report. Handle `status: interaction_required` as above.
- Run the `worker_done` checks ([delegation.md](delegation.md#correction-bounds)): Return format, proof command, [surface check](delegation.md#allowed-edit-surfaces) (`surface.py changed <baseline> <spec-file>...`, or with `--ignored` and the shadow Git env in a [folder without Git](no-git-folders.md#shadow-snapshots)), then update the feature document. For parallel writers in one worktree, take one `baseline` before the batch, pass all specs to one `changed` call (checking the surfaces union), and re-run each proof command after the batch completes before marking `done`.
- Corrections within a worker's bound continue the same child with `t3_thread_send` to `childThreadId`; keep the new `taskId` it returns. Reviews and re-checks are new launches.

## Stop a worker

Run `task_cancel` with the current `taskId`. Check a stopped writer's partial edits against its surface before relaunching or continuing.

## Antigravity profiles

T3 Code runs Antigravity on a private profile that isolates plugins. Without odd-flow linked there, a worker still works, since its spec carries the role rules, but has no hooks; an Antigravity coordinator has no odd-flow at all.

With odd-flow installed for Antigravity, `/odd-flow check` inspects each profile (`~/.t3/userdata/providers/antigravity/<id>`) and prints the link command when a link is missing or a copy is found. Links live outside the workspace: only the person creates one or removes a copy.

## Limits

T3 Code cannot turn Engram off per child: the role prompts' ban on memory tools is the only barrier.
