# Guards

Load when a hook guard denies or blocks a launch or edit, or treats a worker as the parent. The surface format rules and the exact-file exception for agent-config files are in [delegation.md](delegation.md#allowed-edit-surfaces).

## Worker prompt context

In Claude Code, Codex and Antigravity, the prompt hook marks a session as a worker when its first prompt starts with a known Orca dispatch preamble or recognized `# Role:` header, or its last non-empty line is a valid `odd-flow-worker: <role> <token>` marker; if it ends with a `</pasted_content id="...">` closing tag (quoted or unquoted ID), the hook skips that line and checks the previous non-empty line instead.

The ODD Flow Orca plugin issues a token and appends the marker when an orchestration dispatch contains a recognized `# Role:` line anywhere in the prompt. A token is accepted only when:

- on the marker line, stripped of surrounding whitespace, the role matches under ASCII case folding (`explore`, `write`, `verify`, `review`, `refute`) and the token is exactly 32 lowercase hexadecimal characters;
- its record matches the role, is no more than 15 minutes old and no more than 60 seconds in the future, and the hook removes it successfully.

The hook consumes a valid token on the first prompt even when the preamble or first-line role header already identifies the worker. Bare markers and invalid or already-used tokens do not identify a worker.

Records live under `~/.odd-flow/worker-tokens/` by default, or `$ODD_FLOW_STATE_DIR/worker-tokens/` when non-empty and absolute. No record is read if `ODD_FLOW_STATE_DIR` is relative or `worker-tokens` is not a real directory (not a symlink) owned by the running user with mode `0700`. On Windows, `worker-tokens` must be a real directory (not a symlink or junction) owned by the current user with a DACL allowing only the current user, `SYSTEM` and `Administrators`; the hook never changes ACLs (see `orca-plugin/README.md` for the fix).

From that prompt on, full-delegation workers get a reminder to follow their spec's role rules instead of session-start coordinator rules; parent and unmarked sessions keep the coordinator reminder. Organic sessions get only the parent's one-time mode-change notice. In Antigravity, `PreInvocation` reads `conversationId` and `lastUserInput`, stores the marker under `PLUGIN_DATA`, and injects context only on each turn's first invocation (`invocationNum == 0`; 0-indexed in `agy` 1.5.16, `0` when omitted or `None`); other invocations and malformed input get an empty `injectSteps`.

## Parent edit guard

The guard acts on the parent in full delegation only. No runtime's guard covers shell writes (`Bash`, including `sed -i` and redirection, or `run_command`).

### Claude Code

The guard checks the parent's `Edit`, `Write` and `NotebookEdit` targets. After resolving symlinks, it allows workspace Markdown files directly under `odd/tasks/` and denies other workspace targets. It also allows non-symlink targets, excluding the agent hook and settings files under [worker agent-config guard](#worker-agent-config-guard), whose lexical and resolved paths match an unmerged path (`git ls-files -u -z`) while `MERGE_HEAD`, `CHERRY_PICK_HEAD`, `REVERT_HEAD`, `rebase-merge/`, or `rebase-apply/` exists in the target's Git dir, failing closed on Git errors or timeouts; Codex and Antigravity use the same path rules. External system temp targets stay allowed; other external targets ask for confirmation; the [exact-diff confirmation](delegation.md#files-outside-the-workspace) still applies. It covers these tools with Code Mode on or off: Code Mode REPL `write()` and `edit()` reach the hook as `Write` and `Edit`.

Native subagent calls and marked worker sessions are exempt from the parent guard but subject to the [worker agent-config guard](#worker-agent-config-guard). The prompt hook records the [first-prompt decision](#worker-prompt-context) under `CLAUDE_PLUGIN_DATA`. A valid token appended by the ODD Flow Orca plugin can identify a worker even when the Orca preamble changes. Without a valid token, including when the plugin is not installed, a worker whose first prompt has neither a recognized Orca preamble nor a first-line role header is treated as the parent.

### Codex

In Codex 0.171.0, the guard checks the coordinator's direct local `apply_patch` calls with the same path rules, covering every hunk, both move endpoints, and both a final symlink and its referent. One prohibited or unclassifiable target denies the invocation. Codex `PreToolUse` lacks `ask`, denying direct patches outside the workspace and system temp with the named-file and exact-diff requirement. Unresolved mode denies the parent's direct patch; an invalid `profiles.json` can trigger this even in organic sessions. On 0.173.0+, `PreToolUse` sets `onFailure: "block"`, failing closed on hook errors or timeouts.

Orca workers are exempt through the first-prompt decision recorded under `PLUGIN_DATA`. Native `ThreadSpawn` children are exempt when the hook receives their runtime-supplied `agent_id`. Without either, the guard treats an Orca Codex child as the parent; it does not infer worker identity from model, agent type or shell environment. It does not cover shell patches, and does not claim coverage of remote execution or specialized paths that do not dispatch these hooks. The manifest's `Bash` and `spawn_agent` matchers are for [writer launch admission](#writer-launch-admission), not write enforcement.

### Antigravity

In Antigravity, `PreToolUse` checks parent `write_file`, `edit_file`, `write_to_file`, `replace_file_content`, `multi_replace_file_content` (last three untested live) via `Path`/`TargetFile` using Claude Code rules (symlink and referent); external non-temp targets return `force_ask` (named-file, exact-diff). Marked workers (`PLUGIN_DATA`) and native subagents (`1.5.22+`: `rootConversationId != conversationId`, not `agent_id`) are exempt but hit [worker agent-config guard](#worker-agent-config-guard); unresolved mode denies.

Live checks: the parent guard and a first-line worker role on 2026-11-24 (`edcf3e0`, `agy` 1.5.16 in Orca); marking of an Orca-dispatched worker on 2026-11-25 (`agy` 1.5.17, Orca 1.4.274).

## Writer launch admission

In Claude Code, Codex and Antigravity, `PreToolUse` checks that the [edit surface](delegation.md#allowed-edit-surfaces) is present and well-formed for supported writer launches, in either mode. It recognizes a writer by the `# Role: write` brief, not by the selected model or native agent type. For Codex 0.171.0, it checks native `spawn_agent` plaintext `message` and v1 text in `items`, and literal local Orca `task-create` and `worker-start` specs in `Bash`. Relative literal `--spec-file` paths use the hook's reported cwd. A `worker-start --task` references an existing task and does not recheck its spec. In Antigravity 1.5.16, it checks literal local Orca specs in `run_command` (`CommandLine`) and the `invoke_subagent` `Prompt` the same way.

The Codex launch check cannot validate opaque native payloads, non-text briefs, remote spec paths, or launches bypassing these hooks, and does not evaluate shell expressions to recover a spec.

## Worker agent-config guard

On [parent-guarded](#parent-edit-guard) edit tools, in either mode, `PreToolUse` denies a marked worker or native subagent Git dirs (workspace `.git`, and worktree git dir and common dir except paths inside workspace root; never grantable) and these workspace paths (any depth/case):

- Claude Code: `.claude/settings.json`, `.claude/settings.local.json`, `.mcp.json`, under `.claude/hooks/`, `.claude/agents/`, `.claude/skills/`, `.claude/commands/`;
- Codex: `.codex/config.toml`, `.codex/hooks.json`, under `.codex/rules/`, `.codex/hooks/`, `.codex/agents/`;
- Antigravity, under `.agents`/`.agent`/`_agents`/`_agent`: `hooks.json`, `mcp_config.json`, `plugins.json`, `skills.json`, `agents.json`, under `agents/`, `plugins/<name>/`.

[Exact-file exceptions](delegation.md#allowed-edit-surfaces): first-prompt snapshots skip external targets, Git dirs; `surface.py` checks `git:` `hooks/`, `config`, `config.worktree` (ignoring `[branch "..."]`, `remote` `url`/`pushurl`/`fetch`, `submodule` `url`/`active`).

## Worker action guard

In Claude Code (`Bash`, `PowerShell`), Codex (`Bash`), and Antigravity (`run_command`), `PreToolUse` guards Orca-marked `write` workers (first-prompt role) and native subagents (`agent_id`, or Antigravity 1.5.22+ `rootConversationId != conversationId`), in either mode; parent, unmarked, and non-`write` workers (`explore`, `verify`, `review`, `refute`) stay exempt.

- **Workspace-scoped actions** (effective directory after literal `cd`/`pushd`, `env -C`, `git -C`, `--git-dir`, `--work-tree`, or tool dir flags is inside the workspace; non-literal or external directories stay open): destructive git (`reset`, `clean`, `checkout`, `switch`, `restore`, `rebase`, `stash` except `list`/`show`, `cherry-pick`, `merge`, `pull`, `revert`, `am`, `branch` `-d`/`-D`/`-f`/`-m`/`-M`, `update-ref`), package installs (`npm`/`pnpm`/`yarn`/`bun` `install`/`i`/`add`/`ci`, `pip`/`pip3`/`python -m pip install`, `uv` `add`/`sync`/`pip install`, `poetry`/`cargo` `add`/`install`, `gem`/`bundle` `install`, `composer` `install`/`require`, `go` `get`/`install`, `brew install`), migrations (`manage.py migrate`, `rails`/`rake db:migrate`, `prisma migrate`, `alembic` `upgrade`/`downgrade`, `knex migrate:*`, `sequelize db:migrate`), and repo-wide formatters (`prettier --write`, `eslint --fix`, `black`, `ruff format`/`--fix`, `gofmt -w`, `cargo fmt` with no path, `.`, `./`, or workspace root).
- **Secret reads** (any directory): arguments or input redirections naming `.env`/`.env.<suffix>` (except `.example`, `.sample`, `.template`), `~/.ssh`, `~/.aws/credentials`, `~/.netrc`/`.netrc`, `.npmrc`, `.pypirc`, `id_rsa`/`id_ed25519`, or another user's home (`/Users/<other>`, `/home/<other>`).
- **Spec grants** (snapshotted write-once at first prompt; none for native subagents): a simple command whose whitespace-normalized text matches a whitespace-normalized line under `## Verification`, or an exact non-glob, non-directory secret file under `## Allowed edit surfaces`.
- **Limits**: a command the guard cannot parse is denied; literal detection only—project scripts (`npm run ...`), `eval`, interpreter one-liners (`python -c`, `node -e`), and file-read tools (Claude Code `Read`/`Grep`/`Glob`, Antigravity `view_file`) are not covered; generators are out of scope.

## Seam-check reminder

In full delegation, `PreToolUse` counts admitted writer launches per parent session across Claude Code, Codex and Antigravity and denies a non-`--amend` `git commit` once when two or more writer launches ran since the last commit, resetting the counter so the retry passes.
