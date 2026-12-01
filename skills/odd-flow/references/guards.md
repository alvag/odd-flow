# Guards

Load when a hook guard denies or blocks a launch or edit, or treats a worker as the parent. Writer launch admission (edit surfaces) and the worker agent-config guard are in [delegation.md](delegation.md#allowed-edit-surfaces).

## Worker prompt context

In Claude Code, Codex and Antigravity, the prompt hook marks a session as a worker when its first prompt starts with a known Orca dispatch preamble or a recognized `# Role:` header, or when its last non-empty line is a valid `odd-flow-worker: <role> <token>` marker. If the prompt ends with a `</pasted_content id="...">` closing tag (an unquoted ID is also accepted), the hook skips that one line and checks the previous non-empty line instead.

The ODD Flow Orca plugin issues a token and appends the marker when an orchestration dispatch contains a recognized `# Role:` line anywhere in the prompt. A token is accepted only when:

- on the marker line, stripped of surrounding whitespace, the role matches under ASCII case folding (`explore`, `write`, `verify`, `review`, `refute`) and the token is exactly 32 lowercase hexadecimal characters;
- its record matches the role, is no more than 15 minutes old and no more than 60 seconds in the future, and the hook removes it successfully.

The hook consumes a valid token on the first prompt even when the preamble or first-line role header already identifies the worker. Bare markers and invalid or already-used tokens do not identify a worker.

Records live under `~/.odd-flow/worker-tokens/` by default, or under `$ODD_FLOW_STATE_DIR/worker-tokens/` when the variable is non-empty and absolute. The hook reads no record if `ODD_FLOW_STATE_DIR` is relative or if `worker-tokens` is not a real directory (not a symlink) owned by the running user with permissions exactly `0700`. On Windows, `worker-tokens` must be a real directory (not a symlink or junction) owned by the current user with a DACL allowing only the current user, `SYSTEM` and `Administrators`; the hook never changes ACLs (see `orca-plugin/README.md` for the fix command).

From that prompt on, full-delegation workers get a reminder to follow their spec's role rules instead of the coordinator rules from session start. Parent sessions and sessions without a marker keep the coordinator reminder. Organic sessions get no context except the parent's one-time mode-change notice. In Antigravity, the `PreInvocation` hook reads `conversationId` and `lastUserInput`, stores the marker under `PLUGIN_DATA`, and injects context only on the first invocation of each turn (`invocationNum == 0`; 0-indexed in `agy` 1.5.16, and `0` when `invocationNum` is omitted or `None`); other invocations and malformed input get an empty `injectSteps`.

## Parent edit guard

The guard acts on the parent in full delegation only. No runtime's guard covers shell writes (`Bash`, including `sed -i` and redirection, or `run_command`).

### Claude Code

The guard checks the parent's `Edit`, `Write` and `NotebookEdit` targets. After resolving symlinks, it allows workspace Markdown files directly under `odd/tasks/` and denies other workspace targets. It leaves targets in system temp directories outside the workspace alone and asks for confirmation on any other external target; the [exact-diff confirmation](delegation.md#files-outside-the-workspace) still applies. It covers these tools with Code Mode on or off: Code Mode REPL `write()` and `edit()` reach the hook as `Write` and `Edit`.

Native subagent calls and marked worker sessions are exempt from the parent guard but subject to the [worker agent-config guard](delegation.md#allowed-edit-surfaces). The prompt hook records the [first-prompt decision](#worker-prompt-context) under `CLAUDE_PLUGIN_DATA`. A valid token appended by the ODD Flow Orca plugin can identify a worker even when the Orca preamble changes. Without a valid token, including when the plugin is not installed, a worker whose first prompt has neither a recognized Orca preamble nor a first-line role header is treated as the parent.

### Codex

In Codex 0.171.0, the guard checks the coordinator's direct local `apply_patch` calls with the same path rules, covering every hunk, both endpoints of a move, and both a final symlink and its referent. One prohibited or unclassifiable target denies the entire invocation. Codex `PreToolUse` does not support `ask`, so a direct patch outside the workspace and system temp is denied with the named-file and exact-diff requirement. If the hook cannot resolve the mode, it denies the parent's direct patch; an invalid `profiles.json` can trigger this even in a session intended to be organic.

Orca workers are exempt through the first-prompt decision recorded under `PLUGIN_DATA`. Native `ThreadSpawn` children are exempt when the hook receives their runtime-supplied `agent_id`. Without either, the guard treats an Orca Codex child as the parent; it does not infer worker identity from model, agent type or shell environment. It does not cover patches executed through the shell, and does not claim coverage of remote execution or specialized paths that do not dispatch these hooks. The manifest's `Bash` and `spawn_agent` matchers are for [writer launch admission](delegation.md#allowed-edit-surfaces), not write enforcement.

### Antigravity

In Antigravity 1.5.16, the `PreToolUse` guard checks the parent's `write_file`, `edit_file`, `write_to_file`, `replace_file_content` and `multi_replace_file_content` targets (`Path` or `TargetFile`) with the Claude Code path rules, checking both a final symlink and its referent. An external target outside system temp returns `force_ask` with the named-file and exact-diff requirement. Marked workers are exempt through the `PLUGIN_DATA` marker. An unresolved mode denies the edit. The last three tool names come from the contract and remain untested live.

Live checks: the parent guard and a first-line worker role on 2026-11-24 (`edcf3e0`, `agy` 1.5.16 in Orca); marking of an Orca-dispatched worker on 2026-11-25 (`agy` 1.5.17, Orca 1.4.274).
