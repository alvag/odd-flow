# Codex workers

Load when the resolved agent is `codex`. It adds to [orca-dispatch.md](orca-dispatch.md).

## Pointer spec

On every platform, pass `task-create --spec-file` a separate pointer spec instead of the full spec (Orca types it into Codex's prompt, and on Windows a long brief can lose the Enter keystroke). It contains only these parts, in order:

- The full spec's first line (`# Role: <role>`).
- One line telling the worker to read the whole file at the full spec's resolved literal path before anything else and follow it as its task spec.
- For writers only, the full spec's `## Allowed edit surfaces` section copied unchanged so the launch guard can check it. Keep it last: the guard reads each line after the heading up to the next heading as a path entry.

The file-tool and literal-path rules of [Launch one worker](orca-dispatch.md#launch-one-worker) apply to both files.

## Hooks need review menu

New Codex sessions can show `Hooks need review` after an install, or a reinstall that changes the installed bundle (which includes the checkout's `.git/`), even with identical hooks.

The wait in terminal step 3 exits 1 with `"blockedReason": "agent-hooks-review-prompt"`. Read the menu with `ORCA terminal read --terminal <handle> --screen` and relay it and its options to the user unchanged. Only the user decides what to select, unless they already chose for this install. Expect `1. Review hooks`, `2. Trust all and continue` and `3. Continue without trusting (hooks won't run)`.

- If the user declines or does not answer, close the pane and report the `taskId`, as for a failed step.
- With the user's choice, run `ORCA terminal send --terminal <handle> --text <n>`, then `ORCA terminal send --terminal <handle> --text '' --enter` (a startup menu, not an agent prompt). Option 1 opens a review screen these steps do not cover; with option 3, the odd-flow hooks do not run in that worker. Re-run the wait and continue to step 4 only once it succeeds.
- If the wait still reports the menu after you apply the choice but the screen shows the Codex prompt, close the pane (`ORCA terminal close --terminal <handle>`), repeat placement (step 3 of [Launch one worker](orca-dispatch.md#launch-one-worker)) for a fresh pane, and resume at terminal step 3 with the new handle.
- The menu can appear after the wait succeeds: read the screen once before step 4 and handle it as above.

## Unsent draft

If `worker-start` reports `turn_start_unobserved` and the screen shows the brief unsent in Codex's composer, send only Enter, once, with `ORCA terminal send --terminal <handle> --enter`; never resend the text. If no turn starts after that, treat it as a start that failed at readiness and use the [Without Orca](orca-dispatch.md#without-orca) fallback.

## When Orca wakes you

- To correct a Codex writer whose split pane or tab has closed, follow [Launch one worker](orca-dispatch.md#launch-one-worker), placement and terminal steps included, with the original spec plus the correction. The relaunch continues the same unit and counts as the correction against the original worker's [correction bound](delegation.md#correction-bounds).
- Do not send a follow-up with `ORCA orchestration send --to dispatch:<dispatch_id>`: Orca can return `"delivery": "reopened"` and start Codex in its own terminal, not through `scripts/codex-worker.sh`, so the launcher's sandbox and network pins are not guaranteed.
- If a reopened dispatch shows a folder or workspace trust prompt, never answer it for the user. Stop the dispatch with `ORCA orchestration worker-stop --environment local --dispatch <dispatch_id>`, or relay the screen unchanged if the user wants to answer it.

## Limits

- `scripts/codex-worker.sh` pins `--sandbox workspace-write`, even in untrusted folders or with a configured read-only sandbox. On Windows, `scripts/codex-worker.ps1` passes `--approve-for-me` instead because the workspace-write sandbox cannot reach Orca's named pipe.
- On Windows, Codex's automatic review, not the user, decides every escalation the worker requests, not just `orca` commands. An approved escalation runs outside the sandbox and can write outside the edit surfaces or the [workspace](delegation.md#files-outside-the-workspace) with no prior surface check; the check after the report still applies.
- On macOS and Linux, escalations follow the person's Codex approval mode. With "Approve for me" a model can approve them, even outside writes, pushes and destructive commands: the sandbox is a first line, not a hard boundary. `approval_policy = "never"` in the person's config removes escalations. Execpolicy allow rules in the person's rules files run commands outside the sandbox even under `never`.
- Both launchers pass `-c sandbox_workspace_write.network_access=true`, disable the Engram plugin, and disable the `engram` MCP server only if Codex finds it in the effective config. Neither launcher changes the user's config.
- On Windows, Orca terminals run PowerShell, so the resolved `terminal_command` (and the Codex `split_command`) is `powershell -NoProfile -ExecutionPolicy Bypass -File '<skill-dir>\scripts\codex-worker.ps1' '<model>' '<effort>'`, quoted by PowerShell single-quote rules. `-ExecutionPolicy Bypass` applies only to that process; a policy set by Group Policy still wins.
