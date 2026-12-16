# Antigravity

Load when the worker or this parent session is Antigravity. It adds to [orca-dispatch.md](orca-dispatch.md).

## Antigravity parent on macOS

Run `pane.py open` with the sandbox bypassed (for example, `BypassSandbox: true`), not as an auto-approved sandboxed command. Antigravity's macOS sandbox blocks (`EPERM`) the process list, outer pane TTY, odd-flow profiles and Orca runtime metadata. Placement then fails before starting or, when only width is unreadable, uses the unknown-width rule: split below if a right column exists, else open a tab. `--cols <n>` overrides measured width without bypassing the sandbox.

In a linked Git worktree, also run `git` and full test suites with the sandbox bypassed: inside it, `git` exits 128, and a suite can skip checks and still pass.

## Workspace trust prompt

Antigravity may ask for trust in a new worktree. If terminal step 3 of [Launch one worker](orca-dispatch.md#launch-one-worker) exits 1 with `"blockedReason": "agent-trust-workspace"`, keep the terminal open and hold step 4. Read the prompt with `ORCA terminal read --terminal <handle> --screen` and relay it and its options to the user unchanged. Only the user decides for that worktree. Re-run the wait after applying the user's choice and continue to step 4 once it succeeds.

## Permission prompts

An Antigravity worker can pause with `stopReason=needs-input`. The `orca orchestration` lifecycle commands (`brief`, `send`, `check`, `ask`, `reply`, `task-update`) can run outside the terminal sandbox, which blocks Orca on Windows. Outside it, Auto mode's review may approve or ask. On Orca 1.4.288+, these prompts carry an approval id: see [Worker permission prompts](escalation.md#worker-permission-prompts). `deny` mails its reason, so the worker sends `worker_done`; declining without mail ends its turn.

Without an approval id, the user answers in the worker's terminal or chat: tell them which worker waits, the command and why. They can approve once or fix the allow rule; never persist a rule. odd-flow's Antigravity hook does not auto-approve lifecycle commands; the user's allow rule is the fix.

## Scratch edits

The parent adds this sentence, exactly, to the body of each Antigravity spec:

> In scratch, never edit or overwrite a file with a file tool: write a new file with a new name instead.

Running `spec.py build --target-agent antigravity [--cwd <worker dir>]` appends this sentence automatically when absent. In Auto with `allowNonWorkspaceAccess` off, Antigravity can prompt when a file tool edits or overwrites an existing file outside the workspace, and Orca offers only deny; creating a file does not prompt. The optional temp directory rule is in the Antigravity section of the permission prompts page, `docs/permission-prompts.md`.

## Linked worktree git

When the worker runs in a linked Git worktree, the parent adds this sentence, exactly, to the body of each Antigravity spec:

> Run git outside the terminal sandbox and do not read `.git` with a file tool.

Running `spec.py build --target-agent antigravity [--cwd <worker dir>]` appends this sentence automatically when `<worker dir>` is a linked worktree and it is absent. On macOS (`agy` 1.5.28, upstream `antigravity-cli#1988`), sandboxed `git` in a linked worktree exits 128 because the sandbox blocks the common Git directory, and a file-tool read of `.git` prompts with deny only even when `allowNonWorkspaceAccess` is on. Do not pass `--add-dir` for the Git directory (`antigravity-cli#2319` can move shell `pwd`); see `docs/permission-prompts.md` for measured runs.

## Lifecycle allow rule

To avoid repeated prompts, the user can add the OS-matching JSON string to `permissions.allow` in `~/.gemini/antigravity-cli/settings.json` (Windows: `%USERPROFILE%\.gemini\antigravity-cli\settings.json`). Do not add it with `agy --settings`: `--settings` replaces each named list (`allow`, `ask`, `deny`), so a session allow list drops the user's own allow rules for that session.

macOS/Linux:

```json
"command(regex:orca orchestration (brief|send|check|ask|reply|task-update))"
```

Do not shorten it to bare `orca orchestration`: that allowed `orca orchestration dispatch` and redirects (`check > file`). `command(regex:...)` is verified on a personal account (`agy` 1.5.25, macOS) for all six verbs, including sandbox bypass; API-key accounts check sandbox bypass as `unsandboxed(...)`, so use `unsandboxed(regex:...)` there.

Windows (keep the doubled backslashes in JSON):

```json
"command(regex:orca orchestration (brief|send|check|ask|reply|task-update) [^;&|`$<>()\\r\\n]*)"
```

Verified on Windows (`agy` 1.5.25, personal account) for all six verbs, sandbox bypass included. Replace any older Windows rule rather than keeping both, since older classes still allow redirects or `(...)` expressions. Workers must keep inline arguments free of excluded characters for it to match. On startup, Antigravity may rewrite `&` as `\u0026` in `settings.json` (rule unchanged).

Use the regex, not a prefix rule: for a PowerShell line Antigravity cannot split, a prefix rule does not match and “Always allow” saves the whole line, including the current pane ID. Do not allow all Orca commands or replace the character class with a trailing `.*`: the wildcard also approves chained statements.
