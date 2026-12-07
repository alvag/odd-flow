# Antigravity

Load when the worker or this parent session is Antigravity. It adds to [orca-dispatch.md](orca-dispatch.md).

## Antigravity parent on macOS

Run `pane.py open` with the sandbox bypassed (for example, `BypassSandbox: true`), not as an auto-approved sandboxed command. Antigravity's macOS sandbox blocks (`EPERM`) the process list, the outer pane TTY, the odd-flow profiles and Orca runtime metadata. Placement then either fails before it starts or, when only the width is unreadable, uses the unknown-width rule: split below when a right column exists, otherwise open a tab. `--cols <n>` overrides the measured width; it does not bypass the sandbox.

## Workspace trust prompt

Antigravity may ask for trust in a new worktree. If terminal step 3 of [Launch one worker](orca-dispatch.md#launch-one-worker) exits 1 with `"blockedReason": "agent-trust-workspace"`, keep the terminal open and do not run step 4 yet. Read the prompt with `ORCA terminal read --terminal <handle> --screen` and relay it and its options to the user unchanged. Only the user decides how to answer for that worktree. Re-run the wait after applying the user's choice and continue to step 4 only once it succeeds.

## Permission prompts

An Antigravity worker can pause with `stopReason=needs-input`. The `orca orchestration` lifecycle commands (`brief`, `send`, `check`, `ask`, `reply`, `task-update`) can run outside the terminal sandbox, which blocks Orca on Windows. Outside it, Auto mode's review may approve or ask. On Orca 1.4.288+, these prompts carry an approval id: see [Worker permission prompts](escalation.md#worker-permission-prompts). `deny` mails its reason, so the worker sends `worker_done`; declining without mail ends its turn.

Without an approval id, the user answers in the worker's terminal: tell them which worker waits, the command and why. They can approve once or fix the allow rule; never persist a rule. odd-flow's Antigravity hook does not auto-approve lifecycle commands; the user's allow rule is the fix.

## Lifecycle allow rule

To avoid repeated prompts, the user can add the JSON string for their OS to `permissions.allow` in `~/.gemini/antigravity-cli/settings.json` (Windows: `%USERPROFILE%\.gemini\antigravity-cli\settings.json`). Do not use `agy --settings` to add the rule: `--settings` replaces each permission list it names (`allow`, `ask`, `deny`), so a session allow list drops the person's own allow rules for that session.

macOS/Linux:

```json
"command(regex:orca orchestration (brief|send|check|ask|reply|task-update))"
```

Do not shorten it to bare `orca orchestration`: that allowed `orca orchestration dispatch` and redirects (`check > file`). `command(regex:...)` is verified on a personal account (`agy` 1.5.25, macOS) for all six verbs, including sandbox bypass; API-key accounts check sandbox bypass as `unsandboxed(...)`, so use `unsandboxed(regex:...)` there.

Windows (keep the doubled backslashes in JSON):

```json
"command(regex:orca orchestration (brief|send|check|ask|reply|task-update) [^;&|`$<>()\\r\\n]*)"
```

Verified on Windows (`agy` 1.5.25, personal account) for all six verbs including sandbox bypass, denying redirects and parenthesized expressions. Keep inline arguments free of excluded characters. Antigravity may rewrite `&` as `\u0026` in `settings.json`; the rule is unchanged.

Use the regex, not a prefix rule: for a PowerShell line Antigravity cannot split, a prefix rule does not match and “Always allow” saves the whole line, including the current pane ID. Do not allow all Orca commands or replace the character class with a trailing `.*`: the wildcard also approves chained statements.
