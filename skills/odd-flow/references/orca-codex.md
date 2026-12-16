# Codex workers

Load when the resolved agent is `codex`. It adds to [orca-dispatch.md](orca-dispatch.md). On macOS and Linux, `worker-start --agent codex` launches Codex natively: only the hooks menu and Limits apply. The rest is Windows-only: `scripts/codex-worker.ps1` launches it.

## Pointer spec

On Windows, pass `task-create --spec-file` a separate pointer spec instead of the full spec (a long brief can lose the Enter keystroke). Running `spec.py build --target-agent codex --pointer-out <file>` produces it alongside the full spec. It contains only these parts, in order:

- The full spec's first line (`# Role: <role>`).
- One line telling the worker to read the whole file at the full spec's resolved literal path before anything else and follow it as its task spec.
- For writers only, the full spec's `## Allowed edit surfaces` section copied unchanged so the launch guard can check it. Keep it last: the guard reads each line after the heading up to the next heading as a path entry.

The file-tool and literal-path rules of [Launch one worker](orca-dispatch.md#launch-one-worker) apply to both files.

## Hooks need review menu

New Codex sessions can show `Hooks need review` after an install, or a reinstall that changes the installed bundle (which includes the checkout's `.git/`), even with identical hooks. It also blocks `worker-start --agent codex`; Orca delivers the brief once the menu is answered.

Read the menu with `ORCA terminal read --terminal <handle> --screen` and relay it and its options to the user unchanged. The handle comes from `ORCA terminal list --json`, or from the failed wait in terminal step 3 (`"blockedReason": "agent-hooks-review-prompt"`). Only the user decides what to select, unless they already chose for this install. Expect `1. Review hooks`, `2. Trust all and continue` and `3. Continue without trusting (hooks won't run)`.

- If the user declines or does not answer, stop: close the pane and report the `taskId`, or run `ORCA orchestration worker-stop --environment local --dispatch <dispatch_id>` for a `worker-start` worker.
- With the user's choice, run `ORCA terminal send --terminal <handle> --text <n>`, then `ORCA terminal send --terminal <handle> --enter` (a startup menu, not an agent prompt). Option 1 opens a review screen these steps do not cover; with option 3, the odd-flow hooks do not run in that worker.
- In terminal steps, re-run the wait and continue to step 4 only once it succeeds; if it still reports the menu while the screen shows the Codex prompt, close the pane, repeat placement and resume at step 3. The menu can also appear after the wait succeeds: read the screen once before step 4.

## Unsent draft

On Windows, if `worker-start` reports `turn_start_unobserved` and the screen shows the brief unsent in Codex's composer, send only Enter, once, with `ORCA terminal send --terminal <handle> --enter`; never resend the text. If no turn starts after that, use the [Without Orca](orca-dispatch.md#without-orca) fallback.

## When Orca wakes you

On Windows, correct a Codex writer whose terminal has closed by relaunching it through [Launch one worker](orca-dispatch.md#launch-one-worker) with the original spec plus the correction; it counts against the original worker's [correction bound](delegation.md#correction-bounds). Never send it a follow-up with `ORCA orchestration send --to dispatch:<dispatch_id>`: Orca can reopen the dispatch in its own terminal, outside `scripts/codex-worker.ps1`. Never answer a trust prompt on a reopened dispatch for the user: stop it with `worker-stop`, or relay the screen unchanged.

## Limits

- On macOS and Linux, native `worker-start --agent codex` follows the user's Codex approval config for escalations; the ODD Flow Orca plugin (`agent.launch.before`) disables Engram for terminal workers (not `# odd-flow: main` dispatches), while structured chat workers and launches without that plugin still load it.
- On Windows, `codex-worker.ps1` passes `--approve-for-me` because workspace-write cannot reach Orca's named pipe, so Codex's automatic review, not the user, decides every escalation. Approved escalations run unsandboxed and may write outside edit surfaces or the [workspace](delegation.md#files-outside-the-workspace) without a prior surface check; post-report checks still apply. Never fall back to `worker-start --agent codex` there. It also enables sandbox network access and disables the Engram plugin. `terminal_command` and `split_command` invoke `powershell -NoProfile -ExecutionPolicy Bypass -File` with PowerShell single-quoting; Bypass is process-only, so Group Policy still wins.
