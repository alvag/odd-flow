# Reducing permission prompts

This page is for one person who runs a main odd-flow session and watches it. It covers what a worker asks permission for during routine, in-scope work, what odd-flow applies when it launches the worker, what you may change in your own configuration, and what not to enable. Agent CLIs change quickly, so each section names the version it was checked against and marks claims that come only from documentation or were not verified. Workers never stage or commit ([hard rule 5](../skills/odd-flow/SKILL.md#hard-rules)), so this page suggests no rule for either.

- [Claude Code](#claude-code)
- [Codex](#codex)
- [Antigravity](#antigravity)
- [Testing permission settings safely](#testing-permission-settings-safely)
- [When a prompt still appears](#when-a-prompt-still-appears)

## Claude Code

Checked with Claude Code 2.1.332 on macOS, in headless runs with scripted tool calls, where "needs approval" shows up as a denial; the `mv` results were checked with 2.1.340 on macOS (2026-12-08) in headless `claude -p` runs. The interactive prompt and the workspace trust dialog were not probed.

### Prompts during routine work

- Manual mode without extra rules: reading files in the working directory and read-only `git status` ran. Edits, tests, `orca` commands and temp directory writes needed approval.
- `acceptEdits` without extra rules: file writes and a plain `rm` in the working directory ran. Tests, `orca` commands and temp directory writes needed approval. With 2.1.340, a plain `mv` in the working directory needed approval, while `rm` and `touch` ran.
- `auto` mode: not verified for routine work. According to the [permission modes documentation](https://code.claude.com/docs/en/permission-modes), its classifier approves work in the working directory and, by default, a push to any branch of the repository, while `ask` rules that name a command still prompt. `deny` and `ask` rules held in a live check.
- Shell variables can force approval: `echo hi > "$TMPDIR/b.txt"`, `mkdir -p "$TMPDIR/d"` and a bare `mktemp -d` needed it even with a temp directory allowed. Workers should write files with the file tool and use literal paths.
- On Windows, a Claude worker's prompt reaches the main session without an approval id. This is an Orca limitation, not an effect of odd-flow's settings, so until Orca fixes it [the escalation rules](../skills/odd-flow/references/escalation.md) send these prompts to you. See [Verified scope](#when-a-prompt-still-appears).

### What odd-flow applies at launch

Claude split and tab workers (`pane.py`) and terminal-backed `worker-start --agent claude` launches that the ODD Flow Orca plugin hooks (`agent.launch.before`), except `# odd-flow: main` dispatches, receive the bundled [`claude-worker-settings.json`](../skills/odd-flow/scripts/claude-worker-settings.json) through `--settings`. That file disables the Engram plugin, allows the Orca lifecycle commands it lists, and asks before `git push`.

The rules match commands that start with `orca`; in probes, an absolute path to `orca`, a chained command, `$( )` and a redirect outside the workspace still needed approval.

odd-flow sets no permission mode, because a mode passed at launch overrides a stricter mode you chose. Your own `deny` and `ask` rules still win over `--settings`.

Structured chat workers, terminal-backed `worker-start --agent claude` launches without that plugin, and the [project-folder launch without Git](../skills/odd-flow/references/no-git-folders.md#project-folders-without-git) do not pass `--settings`, so those workers get neither rule.

From an Orca chat main session, `pane.py` returns `handle: null`, so every role launches through plain `worker-start`. When Orca starts that worker as a structured chat (for example under `chat_lineage` or your chat setting), the `agent.launch.before` hook, which covers only terminal launches, does not run: installed Engram stays loaded (the role prompts' ban on memory tools is the barrier), and the worker gets neither the lifecycle allow rules nor the `git push` ask rule.

### What you may set

These go in your user settings (`~/.claude/settings.json`, or `settings.json` in your `CLAUDE_CONFIG_DIR`). Choosing a mode is up to you.

| Setting | Effect |
| --- | --- |
| `permissions.defaultMode`: `"acceptEdits"` | Edits in the working directory run without approval. |
| `permissions.defaultMode`: `"auto"` | A classifier decides; see the unverified notes above. |
| `permissions.allow`: `"Bash(<your exact test command> *)"` | That command runs without approval. An allowed test command runs any code in the project with your full access (inference). |
| `permissions.allow`: `"Bash(mv *)"` | With `acceptEdits`, moves inside the working directory run without approval; moves into or out of it, and into `.git`, stayed refused. The rule also loosens manual mode, where `mv` then runs without approval, so odd-flow's worker settings do not add it (2.1.340). |
| `permissions.additionalDirectories`: a literal scratch directory path | File-tool writes there run under `acceptEdits`. Whether `$TMPDIR` expands here was not tested. |
| `permissions.deny`: `"Bash(git push *)"` | Refuses that command form instead of asking. |

In probes with `acceptEdits`, the lifecycle rules, a test command rule, a scratch directory and further allow rules this page does not suggest, these were still refused: `worker-start`, reads and writes outside those directories, WebFetch, `curl`, `git push`, `git switch -c`, `git reset --hard`, `git clean -fd`, `git checkout --`, `git branch -D`, `git config`, `rm -rf` of the working directory or `.git`, `find -delete`, `sed -i ""` and copying a file outside. A plain `rm` inside the working directory ran. With 2.1.340, `acceptEdits` and `Bash(mv *)`, these moves were still refused, as with no rule: a file to or from an outside directory, to the parent directory, and into `.git`.

Command rules match text, so they are not a hard guard: with `Bash` broadly allowed, `git -C . push` and `sh -c "git push origin <branch>"` pushed despite a `deny` rule for `Bash(git push *)`, and a `Read` deny did not stop `python3 -c` from reading the file. To protect a branch, use branch protection on the remote.

### What not to enable

- `bypassPermissions` or `--dangerously-skip-permissions`: a probe wrote outside the workspace, rewrote Claude settings files and removed an outside directory.
- Bare `Bash`, `Edit` or `Write` allow rules: a broad `Bash` allow let outside writes and `rm -rf` of an outside directory run, even in `dontAsk` mode.
- `Bash(git *)`: it allows `reset --hard`, `config` and every other Git command that no `deny` or `ask` rule names.
- `Bash(orca *)`: it also allows `worker-start`.
- The Claude sandbox, for workers: on macOS it blocks Unix sockets, including the kind Orca uses, and an allow rule does not take a command out of the sandbox. It does not suit workers today. The real Orca CLI was not tested under sandbox exceptions.

## Codex

Checked with Codex CLI 0.172.0 on macOS, with `codex sandbox`, `codex exec` and help output. Interactive prompts were not probed.

### Prompts during routine work

- Under `workspace-write`, an action the sandbox blocks becomes an escalation, handled by your approval mode. Blocked in probes: writes and removals outside the working directory and `$TMPDIR`, writes to `.git/hooks` and `.git/config` (so `git config` fails), writes to `.codex` and `.agents` in the workspace, and a push to a local repository outside the writable roots.
- After an install or reinstall, a new session can show the [`Hooks need review`](../skills/odd-flow/references/orca-codex.md#hooks-need-review-menu) menu. Only you decide how to answer it. With Codex CLI 0.172.0, new interactive sessions, Orca workers included, showed it after the first install or a reinstall that changed the installed bundle. Codex hashes the whole bundle, and odd-flow's bundle includes the checkout's `.git/` directory, so a commit, a fetch that updates `.git/` or another bundled file change can make all three hooks appear new or changed after a reinstall, even when the hook definitions and scripts are identical. Changes in the source checkout do not affect the installed copy until reinstall. The menu reads:

```text
Hooks need review
N hooks are new or changed
Hooks can run outside the sandbox after you trust them.
1. Review hooks
2. Trust all and continue
3. Continue without trusting (hooks won't run)
```

- Codex can reopen a closed worker's dispatch in its own terminal instead of through the Windows `codex-worker.ps1` launcher (Codex CLI 0.171.0, observed 2026-11-23).

### What odd-flow applies at launch

On macOS and Linux, odd-flow launches Codex workers natively with `orca orchestration worker-start --agent codex`.
Codex uses your approval settings for requests to run outside the sandbox: "Approve for me" reviews them without prompting you; stricter settings prompt or deny.

On Windows, `codex-worker.ps1` passes `--approve-for-me`, so automatic review decides every escalation. See [Limits](../skills/odd-flow/references/orca-codex.md#limits). Codex 0.172.0 documents the flag as “Route approval requests through automatic review using the workspace-write sandbox”. In an untrusted non-Git folder, `codex exec --approve-for-me` ran commands in the workspace-write sandbox, including with `-c sandbox_mode="read-only"`. In a live Orca probe, Codex's automatic review (`approvals_reviewer: auto_review`) approved worker escalations, including `worker_done`, without a human prompt.

### What you may set

- "Approve for me" (`approvals_reviewer = "auto_review"`) is a model review, not a guard. In a scratch probe with `codex exec --approve-for-me`, it approved a write outside the workspace, a push to a local bare repository, a Git config write and `rm -rf` of an outside directory, with no human. The targets were throwaway and the prompt said so; the reviewer may judge other targets differently.
- If you want no escalations at all on macOS or Linux, set `approval_policy = "never"` in your own config. Blocked actions then fail back to the worker (probed with `-c`). The Windows launcher always passes `--approve-for-me`; the `never` probe did not cover it.
- Execpolicy `prefix_rule` entries with `decision="allow"` in your rules files (for example `~/.codex/rules/*.rules`) run commands outside the sandbox, even under `never`. Review broad ones; odd-flow workers use your Codex home, so your rules apply to them (inference). A project's `.codex/rules` also load when the project is trusted.

What the sandbox leaves open, including under `never`: destructive commands inside the worktree and `$TMPDIR` run, and the worker can read any file you can read. On macOS and Linux, network access follows your Codex config; on Windows `codex-worker.ps1` enables it, so a remote push there depends only on credentials and rules (not probed against a remote). Access to Orca's socket probably also lets a worker start commands outside this sandbox through Orca (inference, not tested).

### What not to enable

- `--dangerously-bypass-approvals-and-sandbox` or the `danger-full-access` sandbox.
- Broad prefix allow rules: `git`, `sh`, `bash`, `python`, `node`, or `orca` alone.
- `codex exec --trust`: according to its help, it saves the trust to your user config.

## Antigravity

Checked on macOS with `agy` 1.5.20 against a mock model server on an API-key account, and on macOS and Windows 11 with `agy` 1.5.25 (2026-12-07) in headless `agy -p` runs (from a scratch directory outside the repo with `ODD_FLOW_DISABLE=1`, `--output-format stream-json`, `--disable-slash-commands`, `--model gemini-4-hydrogen --effort low`, `--sandbox`, and session-only `--settings` specifying explicit `allow`, `ask`, and `deny` arrays) on a personal account, except where noted. In headless probes, a prompt appears as an automatic denial. The scratch edit checks used `agy` 1.5.28 and Orca 1.4.304 on macOS (2026-12-10, personal account, "sandbox off" in the status line, `allowNonWorkspaceAccess` off for the session through `--settings`), with headless runs through `agy -p`.

### Prompts during routine work

- API-key account (`agy` 1.5.20, mock server) in default review mode with `--sandbox`: workspace reads ran; workspace writes and every command prompted.
- API-key account (`agy` 1.5.20, mock server) with `--mode accept-edits --sandbox`: file-tool writes in the workspace and `$TMPDIR` ran; commands, outside reads and writes, and writes to the main repository's `.git` prompted.
- Personal account (`agy` 1.5.25, macOS, 2026-12-07) in headless default mode (`--mode auto`, or omitting `--mode`) with `--sandbox` and empty `allow`/`ask`/`deny`: auto-approved workspace `write_file`, a `write_file` to a sibling `/tmp` path, sandboxed `orca orchestration dispatch --help`, and `BypassSandbox: true` commands (`orca orchestration check --help`, `orca orchestration check --terminal term_00000000 --peek --json`, and `touch` and `rm -rf` of a throwaway sibling `/tmp` path) with no prompt. Headless Auto runs therefore do not distinguish an allow rule from no rule.
- Personal account (`agy` 1.5.25, macOS, 2026-12-07) probing signal: both `--mode plan` and `--mode accept-edits` give a clean allow/deny signal with `--settings '{"permissions":{"allow":[],"ask":[],"deny":[]}}'`, because every shell command is auto-denied in headless mode (`denied_actions: [{"action":"command","display_name":"Bash"}]`) whether sandboxed, without `--sandbox`, or with `--sandbox` plus `BypassSandbox: true`.
- Personal account (`agy` 1.5.25, macOS, 2026-12-07) mode difference with `--sandbox` and empty `allow`/`ask`/`deny`: `--mode accept-edits` ran workspace `read_file` and workspace plus sibling `/tmp` `write_file` while denying commands (sandboxed, without `--sandbox`, and `BypassSandbox: true`); `--mode plan` denied workspace `write_file` and commands (sandboxed and `BypassSandbox: true`), giving the strictest no-auto-write baseline (so even in-workspace shell redirects prompt or deny).
- Lifecycle commands may have to run outside the terminal sandbox, where they can prompt. See the live checks below and the [worker prompt rules](../skills/odd-flow/references/orca-antigravity.md#permission-prompts).
- A new worktree can show a folder trust prompt. In live checks (`agy` 1.5.18, 2026-11-27), Antigravity prompted for trust in a new macOS worktree; on Windows `agy` 1.5.18 added the folder to `trustedWorkspaces` without prompting, with `allowNonWorkspaceAccess` set to `true`, while `agy` 1.5.25 prompted in a new worktree (2026-12-06).
- A parent session inside Antigravity's macOS sandbox cannot run `/bin/ps`, open the outer Orca pane TTY (`/dev/ttysNNN`), or read `~/.config/odd-flow/profiles.json` or Orca runtime metadata (all `EPERM`). If `pane.py open` reaches width detection, `parent_cols()` returns `None` and placement uses the unknown-width rule; if profile or runtime access fails first, it fails before placement.
- In live Orca worker checks on macOS (`agy` 1.5.20, 2026-11-30, not the mock server) with the checked machine's default setup, shown as "sandbox off" in the status line, `BypassSandbox` commands ran with no prompt, including a `curl` outside the worker's task.
- In the same live checks, with `--sandbox --mode accept-edits`, `BypassSandbox` commands prompted (a `touch`, and a `curl` re-run after it failed inside the sandbox), and Orca's escalation carried no approval id.
- In a live check on macOS (`agy` 1.5.20, 2026-11-30) in Auto mode with the terminal sandbox on, the sandboxed `orca orchestration check` failed with `runtime_access_denied` (EPERM reading Orca's runtime metadata, `orca-runtime.json`), and Auto mode's review prompted when the agent re-ran it with `BypassSandbox: true`. A `PreToolUse` hook decision of `auto_approve` did not skip that prompt in the `orca orchestration check` run, nor on the bypass re-run of an `rm` outside the workspace. A decision of `allow` with `permissionOverrides` naming the exact command still prompted in 1 of 2 runs, so it is not reliable either. odd-flow's Antigravity hook therefore does not auto-approve lifecycle commands, and the user allow rule below remains the fix. With the allow rule `command(orca orchestration check)` in place and no hook override, the same re-run ran without a prompt in 2 of 2 runs. In separate checks with `touch` and `auto_approve`, an explicit user `deny` rule still blocked the command, and an explicit user `ask` rule still prompted in 3 of 3 clean runs. One more run, made right after a declined prompt, did not prompt and is not counted.
- Hook decisions (`agy` 1.5.27, macOS, 2026-12-08, personal account, odd-flow plugin 0.6.0 in full delegation, `--mode auto`, empty `allow`/`ask`/`deny`):
  - `deny` held in headless and interactive runs, with no prompt, for a parent `write_file` in the workspace, a `run_command` writer launch and an `invoke_subagent` writer prompt, both without `## Allowed edit surfaces`. No file or subagent was created, and `invoke_subagent` offered no one-time approval. A `# Role: explore` prompt created its subagent (headless).
  - `force_ask` on a parent `write_file` outside the workspace and system temp showed a one-time prompt with the hook reason interactively; answering No wrote no file, and with `ODD_FLOW_DISABLE=1` the same file was created without a prompt. Headless runs denied it, and also denied it with the hook off, so they do not show the hook's effect; `edit_file` on an outside file was likewise denied headless.
  - The model saw `write_file`, `edit_file`, `read_file`, `run_command` and `invoke_subagent`. It reported `write_to_file`, `replace_file_content`, `multi_replace_file_content` and `sed_file` as unavailable (one `write_to_file` request ran as `write_file`), although the stream-json `init` tool list named the first three and not `write_file` or `edit_file`. `edit_file` was exercised only outside the workspace (headless).
- `sed_file` and `notebook_edit` (`agy` 1.5.28): the stream-json `init` event lists both, but no model could call them. Eight models in Auto, and Hydrogen and Sonnet in accept-edits and plan, had `read_file`, `write_file` and `edit_file`. A custom agent that declares `sed_file` fails to start (`tool "sed_file" not found in registry`); one that declares `notebook_edit` starts without the tool. So odd-flow's hook matcher does not list them. Not checked: every settings key, `agy acp`, remote agents.
- Auto, outside the workspace (`agy` 1.5.28, Orca 1.4.304, macOS, 2026-12-10, `allowNonWorkspaceAccess` off): creating a file ran (3 of 3 headless). Editing or overwriting an existing file prompted (3 of 3 headless, and 2 of 3 live verify workers), titled "Accept this file edit?" with the reason "outside workspace", and Orca allowed only deny. With `allowNonWorkspaceAccess` on, the edit ran (2 of 2 headless). An earlier version (1.5.26 or 1.5.27) also showed "Allow creation of this file?" in Auto; it did not reproduce on 1.5.28.
- Auto, local servers (`agy` 1.5.28, macOS, seen once in a live worker): a request to a loopback server that the session did not start prompted ("The command calls a pre-existing local server ... not spawned by the coding agent in this session"), and Orca offered only deny. A request to a server the worker had started itself ran. The `verify` role therefore starts its own server and never uses one that was already running.
- `--mode accept-edits` (1.5.28): creating a file outside the workspace prompted too. Default (review) mode prompts on every edit.
- With the sentence from [Scratch edits](../skills/odd-flow/references/orca-antigravity.md#scratch-edits) in the spec, 0 of 3 live verify workers got the edit prompt; they wrote new files. It is an instruction, so a model can ignore it, and it helps in Auto only.
- Linked worktree `git` (`agy` 1.5.28, Orca 1.4.304, macOS, 2026-12-10, upstream [antigravity-cli#1988](https://github.com/google-antigravity/antigravity-cli/issues/1988)): without the spec sentence, sandboxed `git` exited 128 (`fatal: not a git repository`) because the common Git directory is outside the worktree (4 of 4 live `explore` workers on Hydrogen low, 1 of 1 `verify` on Hydrogen low, 4 of 4 `verify` on Neon high). Reading `.git` with a file tool then prompted "Allow access to this file?" with deny only, even with `allowNonWorkspaceAccess` on (1 of 4 live Neon high `verify` workers with it on, plus 8 of 9 `verify` workers in an earlier off run; headless `read_file` on `.git` denied for both values). With the sentence from [Linked worktree git](../skills/odd-flow/references/orca-antigravity.md#linked-worktree-git) in the spec, 4 of 4 live Neon high `verify` workers (3 with `allowNonWorkspaceAccess` off, 1 on) ran `git` outside the sandbox on the first try with 0 `.git` reads, 0 prompts in Auto, 0 non-git/non-orca commands outside the sandbox, and 0 mutating `git` commands. It is an instruction, so a model can ignore it; checked on macOS only, and `write` workers were not in that probe batch. A parent session gets the same rule from [Antigravity parent on macOS](../skills/odd-flow/references/orca-antigravity.md#antigravity-parent-on-macos), extended to full test suites. Without it, 2 of 2 live Neon high parents ran `git` and odd-flow's own suite in the sandbox: `git` exited 128, and the suite passed with 5 checks skipped instead of 2. With it, 2 of 2 ran both outside the sandbox on the first try, with 0 prompts in Auto. A `git` command sent before the parent reads that file still fails once.

### What odd-flow applies at launch

Only the model and effort. odd-flow passes no permission flags or rules, and its hook does not auto-approve lifecycle commands.

odd-flow does not pass `--add-dir` for a scratch directory or a linked worktree's Git directory. It removes the prompt for files there, but it can move the default working directory of commands. In headless runs on macOS (`agy` 1.5.28), commands without an explicit directory ran in whichever of the session's directories came first in byte order, wherever the flag stood: with workspace `m1/mws`, adding `m1/aaa` moved `pwd` to it, and adding `m3/zzz` next to `m3/mws` did not. So git, tests and relative paths could run outside the repository. Other systems were not measured. Upstream: [antigravity-cli#2319](https://github.com/google-antigravity/antigravity-cli/issues/2319).

### What you may set

**Folder trust.** Trust matches the exact folder only: trusting a parent folder or the main repository did not cover a worktree. It stays your decision for each worktree.

**The lifecycle allow rule.** Add it to `permissions.allow` in `~/.gemini/antigravity-cli/settings.json`. On macOS and Linux:

```json
"command(regex:orca orchestration (brief|send|check|ask|reply|task-update))"
```

On a personal account (`agy` 1.5.25, macOS, 2026-12-07), probes using `--mode accept-edits` and `--mode plan` verified `command(regex:...)` for all six verbs, both inside the sandbox and with `BypassSandbox: true`:

- **Empty-rule controls** (`allow`, `ask`, and `deny` all `[]`): `orca orchestration brief --help` (sandboxed in `accept-edits` and `plan`, and without `--sandbox` in `accept-edits`), `orca orchestration check --help` (`BypassSandbox: true` in `accept-edits --sandbox`), `orca orchestration check --terminal term_00000000 --peek --json` (`BypassSandbox: true` in `plan --sandbox`), and `orca orchestration brief --help > empty-out.txt` (`accept-edits --sandbox`) were all denied.
- **Allowed verbs and sandbox bypass** (rule in `permissions.allow`): all six verbs (`brief`, `send`, `check`, `ask`, `reply`, `task-update`, tested with `--help`) ran without prompting under `--mode accept-edits --sandbox`; `brief --help` also ran without `--sandbox` (`accept-edits`) and under `--mode plan --sandbox`. Under both `--mode accept-edits --sandbox` and `--mode plan --sandbox`, `orca orchestration check --terminal term_00000000 --peek --json` with `BypassSandbox: true` ran without prompting and reached the Orca runtime (`{"ok":true,"result":{"messages":[]}}`, not `runtime_access_denied`), and `orca orchestration check --help` with `BypassSandbox: true` also ran (`accept-edits --sandbox`). This verifies `command(regex:...)` covers both sandboxed and unsandboxed (`BypassSandbox: true`) runs on personal accounts.
- **Denied negative controls and redirect nuance** (rule in `permissions.allow`): `orca orchestration dispatch --help` (in both `accept-edits --sandbox` and `plan --sandbox`), `;`, `&&`, `|`, `$( )` (`accept-edits --sandbox`), outside-workspace redirects (`> /private/tmp/.../outside-redir.txt`, sandboxed and with `BypassSandbox: true` in `accept-edits --sandbox`), and an in-workspace redirect (`> plan-out.txt`) in `plan --sandbox` were denied. Under `--mode accept-edits --sandbox`, `orca orchestration brief --help > out.txt` (in-workspace redirect) ran without prompting when the rule matched (the first sandboxed attempt exited 1 with `operation not permitted: out.txt`, and the `BypassSandbox: true` re-run also ran without prompting and wrote `out.txt`), because `accept-edits` auto-approves workspace file writes while still denying redirects outside the workspace and in `--mode plan`.
- **Precedence**: with `command(orca orchestration check)` in `deny` or `ask` alongside the lifecycle `allow` rule (`accept-edits --sandbox`), `orca orchestration check --help` was denied (`deny` reported matching the deny rule; `ask` auto-denied in headless mode).

On an API-key account (`agy` 1.5.20, macOS), the probe used the earlier pattern without `brief` as `unsandboxed(regex:...)`, because an API-key account checks sandbox bypass under that action and `command(...)` did not cover it; on such an account, use `unsandboxed(regex:...)` for the pattern above. In that probe, `send` and `task-update` ran, while `orca orchestration dispatch`, redirects, chains, pipes and `$( )` still prompted. `brief` (both rules) and `task-update` (Windows rule) were added after that probe because Antigravity workers run `orca orchestration brief` first; the API-key `unsandboxed(regex:...)` pattern has not been re-probed with `brief`. A `deny` or `ask` rule for the same action beats the allow rule.

For Windows, use the rule under [Lifecycle allow rule](../skills/odd-flow/references/orca-antigravity.md#lifecycle-allow-rule):

```json
"command(regex:orca orchestration (brief|send|check|ask|reply|task-update) [^;&|`$<>()\\r\\n]*)"
```

When Antigravity cannot split a PowerShell line into words, [it requires a full-line match](https://antigravity.google/docs/permissions?tab=cli#cli-cross-platform-command-matching): a prefix rule then does not match, and choosing “Always allow” saves the whole line, including the current pane ID. The regex matches across panes while its character class excludes shell separators (`;`, `&`, `|`), redirects (`<`, `>`), parentheses (`(`, `)`), `$`, backticks, and line breaks; excluding `(` and `)` also means inline arguments or `--body-file` paths containing parentheses will not match the Windows rule. In a live Windows check (`agy` 1.5.18, 2026-11-27), a trailing `.*` in place of the character class also approved a chained statement such as `orca orchestration check --terminal <pane> ; Get-ChildItem $env:USERPROFILE`. Live Windows 11 probes on a personal account (`agy` 1.5.25, 2026-12-07, `--mode accept-edits --sandbox --disable-slash-commands`) reproduced two gaps in narrower classes and verified the final rule:

- **Previous classes reproduced unsafe runs (`BypassSandbox: true`)**: without `<` and `>` (`` [^;&|`$\\r\\n]* ``), `orca orchestration brief --help > old-out.txt` ran without prompting (exit `0`) and wrote `old-out.txt`; without `(` and `)` (`` [^;&|`$<>\\r\\n]* ``), `orca orchestration check --help (New-Item paren-out.txt)` ran unsandboxed without prompting, evaluated `New-Item paren-out.txt` in PowerShell, and created `paren-out.txt` on disk.
- **Empty-rule controls (`allow`, `ask`, `deny` all `[]`)**: `orca orchestration brief --help` (sandboxed in `--mode plan --sandbox --disable-slash-commands` and `--mode accept-edits --sandbox --disable-slash-commands`) was denied (`denied_actions: command`), and `orca orchestration check --terminal term_00000000 --peek --json` (`BypassSandbox: true` in `--mode plan --sandbox`) was denied (`permission check failed for unsandboxed ...`).
- **Allowed verbs and sandbox bypass**: with `` [^;&|`$<>()\\r\\n]* `` in `permissions.allow`, all six verbs (`brief`, `send`, `check`, `ask`, `reply`, `task-update` with `--help`) and `orca orchestration check --terminal term_00000000 --peek --json` with `BypassSandbox: true` ran without prompting and exited `0` (`check --peek --json` returned `{"ok":true,"result":{"messages":[]}}`). Inside `--sandbox` on Windows (checked with `` [^;&|`$<>\\r\\n]* ``), all six verbs passed permission checks without prompting (no `denied_actions`) but exited `-1073741502` (`STATUS_DLL_INIT_FAILED`), showing why Windows lifecycle commands run with `BypassSandbox: true`.
- **Denied negative controls (`denied_actions: command`, no files created)**: `orca orchestration dispatch --help`, `orca orchestration brief --help; echo hi`, `orca orchestration brief --help | Select-Object -First 1`, `orca orchestration brief --help && echo hi`, `orca orchestration brief --help $(echo hi)`, `orca orchestration brief --help > new-out.txt` (`BypassSandbox: true`), `orca orchestration brief --help < in.txt` (`BypassSandbox: true`), `orca orchestration check --help (New-Item paren-out.txt)` (`BypassSandbox: true`), and `orca orchestration check --help @(New-Item arr-out.txt)` (`BypassSandbox: true`).

**Temp directory rule (optional, added by you).** Add the rule for the one directory your workers write to in `permissions.allow`: `"write_file(/private/tmp)"` for `/tmp`, or `"write_file(<real $TMPDIR>)"` for your temp directory. Get the real path with `python3 -c 'import os, tempfile; print(os.path.realpath(tempfile.gettempdir()))'`. The rule covers `edit_file` and `write_file` on every file below that directory, so Antigravity can then change any file below it without asking, not only odd-flow's scratch. It matches whole parts of the real path: `write_file(/tmp)` (a symlink on macOS) and a name prefix such as `write_file(/private/tmp/odd-verify)` did not match, and neither did a `/**` glob or the `regex:` form. Verified headless in Auto, with one live verify worker in Auto that edited its existing probe script without a prompt, and with one live default-mode worker that created its report file without a prompt. Checked on macOS only.

**`--settings` is not a way to add one rule.** It replaces each permission list it names (`allow`, `ask`, `deny`), so it cannot add rules without dropping your own list of the same name. A session `ask` or `deny` list removes your guards of that name.

### What not to enable

- `--dangerously-skip-permissions` or `always-proceed`: probes wrote outside the workspace, wrote Antigravity settings and pushed from outside the sandbox. A `deny` rule held; an `ask` rule on `git push` did not stop the push in a headless run.
- `command(*)`: it allows any command; on a personal account, according to the documentation, that includes commands outside the sandbox. It did not cover sandbox bypass in the API-key probes.
- `command(orca orchestration)` without the verb list: it also allowed `dispatch` and redirects such as `check > file` (probed as `unsandboxed(...)`).
- A hook that returns `auto_approve` for everything: it approved an outside write, `orca` and `git push` on this account, although explicit `deny` and `ask` rules still applied. Results differ between accounts. A workspace `.agents/hooks.json` with that decision was also honored in a headless run in an untrusted folder, and a worker can write that file.

## Testing permission settings safely

- For Codex and model-free or non-personal-account Antigravity probes, point every agent config directory (such as `CODEX_HOME`), `HOME` and `TMPDIR` at a scratch directory created with `mktemp -d`, and check where each write goes. On macOS, `mktemp -d` without a template can ignore `TMPDIR`.
- For Claude Code, sign in through the real config directory only (a scratch `CLAUDE_CONFIG_DIR` or `HOME` cannot). Run `claude -p` with `CLAUDE_CODE_PLUGIN_DIRS` unset (otherwise its plugins load), `--setting-sources ""` (ignores user, project and local settings), a scratch `--settings` file, `--strict-mcp-config` with an empty MCP config, `--no-session-persistence`, a scratch working directory, `TMPDIR`, `ODD_FLOW_HOME` and `CODEX_HOME`, and `ODD_FLOW_DISABLE=1`. It still writes `~/.claude.json` and its `~/.claude/backups` backup, a `~/.claude/plugins` file and an empty `~/.claude/projects/<working directory>/memory` folder. Checked with 2.1.341 (macOS, 2026-12-10); `CLAUDE_CODE_OAUTH_TOKEN` with a scratch config directory is untested.
- For personal-account Antigravity (`agy` 1.5.25 has no per-run config-directory flag in `agy --help`, and authenticates through real `HOME`), run `agy -p` from a scratch working directory outside the repository with `ODD_FLOW_DISABLE=1`, session-only `--settings` JSON defining explicit `allow`, `ask`, and `deny` arrays, `--mode accept-edits --disable-slash-commands --sandbox` (with `--output-format stream-json`), and delete the scratch directory afterwards. Note that `--mode plan --disable-slash-commands` warns `--mode plan has no effect while slash command expansion is disabled` while keeping `request-review` permission mode, whereas `--mode plan` without `--disable-slash-commands` expands `/plan` and can write an implementation plan instead of running a redirect command; `--mode accept-edits --disable-slash-commands --sandbox` avoids `/plan` expansion while auto-denying unmatched commands. Because this probe runs against real `HOME`, session `--settings` replaces your `ask` and `deny` lists for that run.
- Never edit the real `~/.claude`, `~/.codex`, `~/.gemini`, `~/.config` or `~/Library` settings files. Codex and model-free or non-personal-account Antigravity probes must not write to those directories.
- In `--print` (`-p`) mode, a would-be prompt becomes an automatic denial, so such a run shows that a prompt would occur, but not the interactive prompt, its options or trust dialogs.
- Antigravity probes have previously written files into real `HOME` when the sandbox blocked a path there, so model-free and non-personal-account probes must keep `HOME` and config directories in scratch; personal-account probes must use real `HOME` (where `agy` still writes its own session state such as brain logs under `~/.gemini`) with a scratch working directory, session-only `--settings`, `ODD_FLOW_DISABLE=1`, and no edits to `~/.gemini` settings.
- Claude's sandbox points sandboxed commands at `/tmp/claude-<uid>` rather than your shell's `TMPDIR`.

## When a prompt still appears

The main session handles it under [the escalation rules](../skills/odd-flow/references/escalation.md). Orca wakes it when a worker waits.

A prompt without an approval id is answered in the worker's terminal or chat. Structured chat workers (`structworker_` handles) do not use `terminal wait` or other `orca terminal` verbs.

- **Your switch.** The Orca setting "Let coordinators approve worker permission prompts" (Orca settings, on the machine running the worker) lets the main session approve a command that fits the worker's task and stays in its worktree or temp scratch. With the setting off on macOS, the main session cannot approve: it tells you which worker waits, the command and why, and carries on with other work. It can deny a command outside the task either way. According to Orca's command help, you still see Allow and Deny, the first answer wins, and no standing rule is saved.
- **Still yours.** Everything listed under [Goes to the person](../skills/odd-flow/references/escalation.md#goes-to-the-person).
- **Antigravity.** On Orca 1.4.288+, its "Run this command?" escalations carry an approval id, so the main session can approve or deny them. An escalation without an approval id is yours to answer, in the worker's terminal or chat.
- **Verified scope.** Approve and deny were checked with a Claude Code worker on macOS (Orca 1.4.284, 2026-11-30), including the refusal with the setting off; the refusal of a person-only prompt comes from Orca's command help. In those checks a deny took effect although the command printed `approval_not_open`. Antigravity escalations (`agy` 1.5.20, Orca 1.4.284, macOS) carried no approval id. On Orca 1.4.288 with `agy` 1.5.24 (macOS, 2026-12-04), "Run this command?" escalations carried `approval.approvalId` with `allow` and `deny`: `approve` ran the command, and `deny` stopped it and delivered the reason as mail, so the worker resumed and sent `worker_done`. On Windows (Orca 1.4.293, 2026-12-06), with "Let coordinators approve worker permission prompts" on for that machine, an `agy` 1.5.25 worker started by `pane.py` came up in Auto mode; after shift+tab to the default mode, its "Run this command?" escalations, `orca orchestration brief` included, carried approval ids with `allow` and `deny`. `approve` ran two commands, and `deny` stopped one without printing `approval_not_open`, mailed the reason, and the worker sent `worker_done`. A Claude Code 2.1.337 worker in manual mode prompted for `orca orchestration brief` and a plain `python -c` with no approval id, so only the person could answer; answering No in its pane interrupted the turn and no `worker_done` followed. The missing id is an Orca limitation, reproduced on Windows without odd-flow's settings (Orca 1.4.295, Claude Code 2.1.337, 2026-12-07): a worker in a terminal running `claude --permission-mode default` prompted for `orca orchestration brief`, and its escalation carried no approval object, although `worker-show` reported `waitingOnHuman: interactive prompt (via hook)`. Orca registers its Claude hooks, `PermissionRequest` included, in the user's Claude settings and its own Claude plugin; the bundled `claude-worker-settings.json` has no `hooks` key, so `--settings` does not hide them. A `pane.py` worker with those settings, in auto mode, prompted on the `git push` ask rule, also with no approval object. Codex prompts were not probed; on Windows `codex-worker.ps1` routes them to automatic review.
