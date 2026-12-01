# Antigravity

Load when the worker or this parent session is Antigravity. It adds to [orca-dispatch.md](orca-dispatch.md).

## Antigravity parent on macOS

Run `pane.py open` with the sandbox bypassed (for example, `BypassSandbox: true`), not as an auto-approved sandboxed command. Antigravity's macOS sandbox blocks (`EPERM`) the process list, the outer pane TTY, the odd-flow profiles and Orca runtime metadata. Placement then either fails before it starts or, when only the width is unreadable, uses the unknown-width rule: split below when a right column exists, otherwise open a tab. `--cols <n>` overrides the measured width; it does not bypass the sandbox.

## Workspace trust prompt

Antigravity may ask for trust in a new worktree. If terminal step 3 of [Launch one worker](orca-dispatch.md#launch-one-worker) exits 1 with `"blockedReason": "agent-trust-workspace"`, keep the terminal open and do not run step 4 yet. Read the prompt with `ORCA terminal read --terminal <handle> --screen` and relay it and its options to the user unchanged. Only the user decides how to answer for that worktree. Re-run the wait after applying the user's choice and continue to step 4 only once it succeeds.

## Permission prompts

An Antigravity worker can pause with `stopReason=needs-input`. The `orca orchestration` lifecycle commands (`send`, `check`, `ask`, `reply`, `task-update`) can run outside the terminal sandbox, which blocks Orca on Windows. Outside the sandbox, Auto mode's review sometimes approves these commands and sometimes asks. Declining a prompt ends the worker's turn before it can send `worker_done`.

When the escalation has no approval id (observed on macOS), the user answers in the worker's terminal: tell them which worker waits, the command and why, as [Worker permission prompts](escalation.md#worker-permission-prompts) says. They can approve once or fix the allow rule; never persist a rule for them. odd-flow's Antigravity hook does not auto-approve lifecycle commands; the user's allow rule is the fix.

## Lifecycle allow rule

To avoid repeated prompts, the user can add the JSON string for their OS to `permissions.allow` in `~/.gemini/antigravity-cli/settings.json` (Windows: `%USERPROFILE%\.gemini\antigravity-cli\settings.json`). Do not use `agy --settings` to add the rule: `--settings` replaces each permission list it names (`allow`, `ask`, `deny`), so a session allow list drops the person's own allow rules for that session.

macOS/Linux:

```json
"command(regex:orca orchestration (send|check|ask|reply|task-update))"
```

Do not shorten it to the bare `orca orchestration` prefix: that older rule also allowed `orca orchestration dispatch` and redirects such as `check > file`. An API-key account checks sandbox bypass as `unsandboxed(...)`, so it needs `unsandboxed(regex:...)`; `command(...)` for personal accounts follows Antigravity's documentation and is not verified.

Windows (keep the doubled backslashes in JSON):

```json
"command(regex:orca orchestration (send|check|ask|reply) [^;&|`$\\r\\n]*)"
```

The Windows rule does not list `task-update`, and when tried on macOS it allowed a redirect. Workers must keep inline arguments free of the excluded characters for it to match. On startup, Antigravity may rewrite `settings.json` and store the rule's `&` as `\u0026`; the rule is unchanged.

Use the regex, not a prefix rule: for a PowerShell line Antigravity cannot split, a prefix rule does not match and “Always allow” saves the whole line, including the current pane ID. Do not allow all Orca commands or replace the character class with a trailing `.*`: the wildcard also approves chained statements.

## Windows launch guard

The Antigravity launch guard reads `run_command` with PowerShell quoting: backslashes are literal; single-quoted words and double-quoted words without `$` or backticks are supported. The guard denies unsupported PowerShell syntax in launch commands.
