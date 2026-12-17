# Guards

Load when a hook guard denies or blocks a launch or edit, or treats a worker as the parent. The surface format rules are in [delegation.md](delegation.md#allowed-edit-surfaces).

Hooks fail open everywhere: anything a hook cannot decide (unresolved mode, invalid `profiles.json`, missing or non-string path, unclassifiable patch target, non-literal, directory-changing, or opaque launch, missing or unreadable spec file, unreadable payload, or internal error) is allowed.

## Worker prompt context

In Claude Code, Codex and Antigravity, the prompt hook marks a session as a worker only so the parent edit guard exempts it, when its first prompt starts with a known Orca dispatch preamble (see below for the main-session line) or recognized `# Role:` header, or any full line is a valid `odd-flow-worker: <role> <token>` marker (the first valid token is used, even inside a code fence).

The ODD Flow Orca plugin issues a token when an orchestration dispatch contains a recognized `# Role:` line, unless the first non-empty task line is `# odd-flow: main`; `scripts/spec.py build --worker-token` issues one and writes the marker after that line, in a spec only its owner can read (mode `0600` on POSIX), or fails without leaving a spec or a token record. A token is accepted when the role matches (`explore`, `write`, `verify`, `review`, `refute`, `advise`), the token is 32 lowercase hex characters, its record matches the role within 15 minutes old to 60 seconds future, and the hook removes it. Bare markers and invalid or reused tokens do not identify a worker.

Records live under `$ODD_FLOW_STATE_DIR/worker-tokens/` (default `~/.odd-flow/worker-tokens/`), which must be a real user-owned directory with mode `0700` on POSIX, or owner-/`SYSTEM`-/`Administrators`-only DACL on Windows (see `orca-plugin/README.md`).

An Orca preamble does not mark a worker when the first non-empty line after the first `=== TASK ===` line is exactly `# odd-flow: main` (surrounding whitespace ignored, case-sensitive); that is how a dispatcher starts a main session. A valid token or first-line `# Role:` header still marks a worker, and Windows pointer prompts carry no task text, so they stay workers.

From that prompt on, in both modes, a worker gets a reminder on each prompt to follow its spec's role rules, and SessionStart (resume, clear, compaction) gives it only a short worker reminder instead of the core block and profile. Parent and unmarked sessions get only the one-time mode-change notice. In Antigravity, `PreInvocation` reads `conversationId` and `lastUserInput`, stores the marker under `PLUGIN_DATA`, and injects context only on `invocationNum == 0` (default `0`).

## Parent edit guard

The guard acts on the parent in full delegation only. No runtime's guard covers shell writes (`Bash`, including `sed -i` and redirection, or `run_command`).

### Claude Code

Checks the parent's `Edit`, `Write` and `NotebookEdit` targets (including Code Mode REPL `write()`/`edit()`), checking both a final symlink entry and its referent (`deny` before `ask`). Allows workspace Markdown files directly under `odd/tasks/`, and non-symlink targets whose lexical and resolved paths match an unmerged path (`git ls-files -u -z`) during an active `MERGE_HEAD`, `CHERRY_PICK_HEAD`, `REVERT_HEAD`, `rebase-merge/`, or `rebase-apply/`; denies other workspace targets. External system temp and validated `ORCA_CHAT_SCRATCH_DIR` targets (without `..`, when the scratch root neither equals nor contains a discovered Git top level) stay allowed; other external targets ask for [exact-diff confirmation](delegation.md#files-outside-the-workspace).

Native subagents and marked worker sessions (`CLAUDE_PLUGIN_DATA`) are exempt. Without a valid token, a worker whose first prompt lacks a recognized Orca preamble or first-line `# Role:` header is treated as the parent.

### Codex

In Codex 0.171.0+, checks the coordinator's direct local `apply_patch` calls with the same path rules, covering every hunk, both move endpoints, and both a final symlink and its referent (checking `deny` across all targets before `ask`, and denying evaluated workspace or external targets even if another hunk fails to resolve). Codex `PreToolUse` lacks `ask`, denying direct patches outside the workspace, system temp, and `ORCA_CHAT_SCRATCH_DIR` with the named-file and exact-diff requirement.

Orca workers (`PLUGIN_DATA`) and native `ThreadSpawn` children (`agent_id`) are exempt. Shell writes and remote execution are not covered.

### Antigravity

Checks parent `write_file`, `edit_file`, `write_to_file`, `replace_file_content`, `multi_replace_file_content` (last three untested live) via each tool's own `Path` or `TargetFile` field across all non-scratch `workspacePaths` roots (using the innermost matching root; relative targets without `cwd` check every workspace folder); same path rules, external non-temp targets: `force_ask`, except `ORCA_CHAT_SCRATCH_DIR` and the current conversation's `scratch` folder under `artifactDirectoryPath` (without `..`, when not at or above a discovered Git top level). Exempts marked workers (`PLUGIN_DATA`), `1.5.22+` native subagents (`rootConversationId != conversationId`).

## Writer launch admission

`spec.py build --role write` (before minting a worker token or writing `--out`) and `pane.py open --spec-file` for writer specs (before any Orca call or pane/tab creation) reject an invalid surface first.

In both modes across Claude Code, Codex and Antigravity, `PreToolUse` checks `## Allowed edit surfaces` only for literal writer briefs (`# Role: write`):

- `Agent`/`Task`, `spawn_agent` (plaintext `message` or v1 text `items`), and `invoke_subagent` (`Prompt`): checks the prompt text directly.
- T3 Code's `delegate_task` (`mcp__t3-code__delegate_task`, in Codex `mcp__t3_code__delegate_task` or `mcp__t3_code_direct__delegate_task`, `call_mcp_tool` with server `t3-code` in Antigravity): checks the `task` text; its `role` argument is ignored.
- `Bash`, `PowerShell`, and `run_command`: splits commands on unquoted newlines, `;`, `&`, `|`, and parentheses (joining `\` line continuations; bash escapes for Claude `Bash` and POSIX Codex/Antigravity, literal backslashes for Claude `PowerShell`). On segments matching `orca[.exe] orchestration worker-start|task-create`, plain direct `orca`/`orca.exe` commands check parsed `--spec-file <path>`/`--spec-file=<path>` words, while other segments—and direct segments the parser cannot fully read (non-ASCII, comments, multi-line, unclosed or doubled quotes, ANSI-C quoting)—check raw literal `--spec-file` matches (skipping empty paths or `$`, backtick, `*`, `?`, `~`, `%`, line breaks), denying on the first failing writer spec. Windows Codex/Antigravity keep the previous single scan (`\"`/`\\` paired only in double quotes, raw `--spec-file`) because their shell is unknown; non-launch segments are ignored.

Non-literal paths, missing or unreadable files, inline `--spec` text, `worker-start --task`, directory changes (`cd`, `pushd`, `popd`, `Set-Location`, `sl`, `Push-Location`, `Pop-Location`, `chdir` anywhere in the command), heredocs (`<<`), and command substitutions (`$(`, backticks) skip the check and are allowed.
