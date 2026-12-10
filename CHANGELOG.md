# Changelog

This file tracks notable changes to odd-flow. It follows
[Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/) and uses
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Release headings are odd-flow versions. The ODD Flow Orca plugin is versioned
separately; see the [compatibility table](docs/compatibility.md).

## [Unreleased]

### Added

- `skills/odd-flow/scripts/verify_delta.py` lists the commits and paths on `HEAD` that no verified candidate covers, so the close names them as unverified (#267).
- `skills/odd-flow/scripts/spec.py build --worker-token` issues a one-use worker token and writes its `odd-flow-worker:` marker after the `# Role:` line. On POSIX only the owner can read that spec, and a failed build leaves neither a spec nor a token record.
- `scripts/pre-tool-use.py` checks `## Allowed edit surfaces` on writer briefs sent through T3 Code's `delegate_task` in Claude Code, Codex (servers `t3-code` and `t3-code-direct`) and Antigravity, in both modes, with the same denial as a native subagent launch.
- `skills/odd-flow/scripts/profile.py` detects the T3 Code thread named by `T3CODE_THREAD_ID` when neither Orca nor `hc` is active: `show` reports it, `--json` output adds `t3_thread`, and `resolve --json` adds `t3_target`, the `delegate_task` target for a role on another agent.
- `skills/odd-flow/references/t3-dispatch.md` tells the coordinator how to launch, wait for, answer, correct and stop role workers through T3 Code's `delegate_task`; feature documents record them as `t3:<role>`.
- `skills/odd-flow/scripts/install_check.py` reports whether odd-flow is linked in each of T3 Code's Antigravity profiles and prints the command for a missing link. Exit codes do not change, and nothing new is printed without such profiles.

### Fixed

- `tests/verify-delta-check.sh` builds the newline, SOH and carriage return path cases with `git mktree -z` and `git commit-tree` instead of files on disk, so it runs to the end on Windows, where Git Bash rewrites control characters in file names (#280).

- `docs/permission-prompts.md` gives one method for Claude Code permission probes: sign in through the real config directory with `--setting-sources ""`, `--no-session-persistence`, a scratch `--settings` file and `CLAUDE_CODE_PLUGIN_DIRS` unset, and lists what it still writes. The Codex and Antigravity bullets no longer contradict it (#274).
- `skills/odd-flow/scripts/verify_delta.py` now names merges that discard one parent's changes (such as `git merge -s ours`) via `rev-list --full-history --simplify-merges` without naming ordinary clean merges, reports `candidates share no common ancestor` on exit 2 when `git merge-base --octopus` fails with empty stderr, and keeps path keys as raw bytes so distinct non-UTF-8 paths do not collapse into one key; `tests/verify-delta-check.sh` covers these fixes and closes the root-commit, SOH, CR/CRLF/LF, and error-reason test gaps (#270).

- `skills/odd-flow/references/orca-antigravity.md` tells an Antigravity parent in a linked Git worktree on macOS to run `git` and full test suites outside the sandbox, because inside it a suite can skip checks and still pass. `docs/permission-prompts.md` records the measured runs (#279).

- In a linked Git worktree on macOS (`agy` 1.5.28, upstream `antigravity-cli#1988`), sandboxed `git` exits 128 because the sandbox blocks the common Git directory, and reading `.git` with a file tool prompts with deny only even when `allowNonWorkspaceAccess` is on. `skills/odd-flow/references/orca-antigravity.md` adds the sentence the parent puts in linked-worktree Antigravity specs so workers run `git` outside the sandbox and skip `.git` file reads, `docs/permission-prompts.md` records the measured runs and extends the `--add-dir` note to the Git directory, and `tests/agy-permission-rules-check.sh` pins the spec sentence (#278).

- With `allowNonWorkspaceAccess` off, Antigravity in Auto prompts when a file tool edits or overwrites an existing file outside the workspace (`agy` 1.5.28, macOS), and Orca offers only deny; creating a file does not prompt. `skills/odd-flow/references/orca-antigravity.md` has the sentence the parent adds to each Antigravity spec, so workers write new files in scratch. `docs/permission-prompts.md` records the trigger by mode, the optional `write_file` temp directory rule, and why odd-flow does not pass `--add-dir`: it can move the default working directory of commands (#275).

- `docs/permission-prompts.md` notes that `sed_file` and `notebook_edit` appear in `agy` 1.5.28's tool list but no model could call them, so odd-flow's hook matcher does not list them (#273).

- `skills/odd-flow/assets/roles/verify.md` now instructs `verify` workers to build probe copies inside Git repositories via a local `git clone --shared --no-checkout` and detached checkout into scratch rather than `git worktree add` or a plain copy (and to copy or extract from the shadow Git directory outside Git), and to report any skip caused by the copy under `unverified` (#276).

- Fixed broken inline code spans containing a literal backtick around the Windows Antigravity character class in `docs/permission-prompts.md` and `CHANGELOG.md` using CommonMark double-backtick spans (#264), told upgraders in `skills/odd-flow/references/orca-antigravity.md` to replace any older Windows rule rather than keeping both, noted in `docs/permission-prompts.md` that the personal-account probe's session `--settings` replaces the user's `ask` and `deny` lists for that run, and scoped the `--settings` and `ODD_FLOW_DISABLE=1` checks in `tests/agy-permission-rules-check.sh` to the safety section (#265).

- Hardened the Windows Antigravity lifecycle allow rule to `` "command(regex:orca orchestration (brief|send|check|ask|reply|task-update) [^;&|`$<>()\\r\\n]*)" `` after live Windows 11 `agy` 1.5.25 personal-account probes showed the prior rules allowed `>` redirects and unsandboxed PowerShell `(...)` subexpressions, verified all six verbs (including `BypassSandbox: true`) while denying redirects and `(...)`/`@(...)` expressions, and synchronized the inline-argument exclusion list across `skills/odd-flow/references/orca-dispatch.md`, all six role prompts (`skills/odd-flow/assets/roles/{explore,write,verify,review,refute,advise}.md`), `skills/odd-flow/references/orca-antigravity.md`, `docs/permission-prompts.md`, `tests/worker-arg-chars-check.sh`, and `tests/agy-permission-rules-check.sh` (#261). Also removed the nonexistent `agy --gemini_dir` flag from `docs/permission-prompts.md` and documented the personal-account Antigravity probe pattern alongside scratch-`HOME` guidance for other agents and model-free probes (#263).

- `skills/odd-flow/references/orca-dispatch.md` treats Orca 1.4.295's worker-mail bounce notices, “Worker never became ready”, `dispatch_inactive` and `recipient_unreachable` as a lost worker to relaunch, and stops a stalled worker whose `--interrupt` arrived as normal mail, closing its terminal when `worker-stop` answers `stop_unknown` (#259).

- The bundled Claude worker settings now allow `orca orchestration brief`, so a Claude Code worker in manual mode no longer prompts on its first command (#255). The ODD Flow Orca plugin is 0.2.5 for it, not yet published in `orca-catalog.json`.

- `scripts/prompt-submit.py` recognizes the first prompt Orca 1.4.292 sends to started workers ("You are a worker started by Orca, ..."), so Orca-started Claude writers are treated as workers again instead of being denied by the parent guard.

- The suggested Antigravity lifecycle allow rules now include `brief`, and `task-update` on Windows (#257). `docs/permission-prompts.md` points at `claude-worker-settings.json` instead of listing its rules and names which launches get `--settings`, and `tests/orca-plugin-docs-check.sh` fails on a carriage return in either settings copy (#258).

- Documented the personal-account `agy` 1.5.25 probe method (`--mode plan` and `--mode accept-edits`, since headless Auto mode approves commands without rules) and verified the macOS/Linux lifecycle allow rule `"command(regex:orca orchestration (brief|send|check|ask|reply|task-update))"` across all six verbs including `BypassSandbox: true` in `docs/permission-prompts.md`, `skills/odd-flow/references/orca-antigravity.md`, and `tests/agy-permission-rules-check.sh` (#262).

### Changed

- `scripts/prompt-submit.py` accepts a valid `odd-flow-worker:` marker on any full line of the first prompt instead of only the last one, so text that a runtime or launcher adds around a brief no longer hides the worker. It uses only the first valid token.
- Explore and write reports now carry bugs seen outside the task, and the close lists them as follow-ups for the person instead of fixing them in the branch (#269).
- Added a correction-bound rule in `skills/odd-flow/references/delegation.md` forbidding unchanged retries after a worker refusal or content-filter stop (#268).

- Added five coding and continuity rules to the core blocks and role prompts while keeping instruction word counts within base budgets (#260): keep workflow identifiers out of code, comments and test names (`skills/odd-flow/assets/roles/write.md`, `skills/odd-flow/assets/roles/review.md`); forbid adding `eslint-disable`, `ts-ignore`, `ts-expect-error` or equivalent suppressions unless requested (`write.md`); preserve and update useful comments when refactoring (`write.md`); treat unanswered questions as non-consent (`skills/odd-flow/assets/core-block.md`, `skills/odd-flow/assets/core-block-full-delegation.md`); and trace dependency -> service -> method -> invocation before calling code dead (`review.md`).

- The ODD Flow Orca plugin is released as 0.2.4 and published in `orca-catalog.json`, which still published 0.2.1 while the manifest was at 0.2.3. The release carries the plugin changes 0.6.0 lists: the launch hook that skips Engram on `worker-start`, bundled Claude worker settings, `advise` worker recognition, newest `profile.py` selection (#226), and panel read errors under Needs you. Install it from the catalog to get them (#228). `tests/version-check.sh` now fails when `orca-plugin/` changed after the commit that last bumped its version (added in 68ae169).

## [0.6.0] - 2026-12-04

### Added

- Hook opt-out: `scripts/session-start.py`, `scripts/prompt-submit.py` and `scripts/pre-tool-use.py` exit 0 with no output under `PI_CODING_AGENT=true` or `ODD_FLOW_DISABLE=1` for Claude Code, Codex and Antigravity (`scripts/optout.py`).

- Optional `advise` read-only consultation role (`skills/odd-flow/assets/roles/advise.md`, `profile.py`, `spec.py`, `pane.py`, `scripts/prompt-submit.py`, `orca-plugin/src/prompt-hook.ts`, `guards.md`, `delegation.md`, `odd-protocol.md`, `profiles.md`): `profile.py` validates `advise` in profiles and emits `configured` on `resolve advise --json` (returning `configured: false` with exit 0 and no fallback when absent) while leaving existing roles' `resolve --json` output unchanged; `spec.py build --role advise` builds advisor specs; `pane.py open` opens configured `advise` specs and exits 2 when unconfigured; `scripts/prompt-submit.py`, `orca-plugin/src/prompt-hook.ts`, and `guards.md` recognize `advise` workers and tokens; workflow triggers cover pre-writer plan check on large/high-risk tasks, real design forks, and stuck correction loops while keeping instruction text word-neutral.

- ODD Flow Orca plugin `agent.launch.before` hook (#39, #19): disables Engram on Orca `worker-start` launches for Claude Code and Codex while leaving main sessions untouched. The hook fails open if Orca lookup or config detection fails or times out, so launches are never blocked. Antigravity CLI still has no per-session switch to disable Engram (#40).

- Chat-session Orca dispatch (#199): `profile.py` detects Orca chat sessions (`ORCA_STRUCTURED_SESSION=1` with a valid `ORCA_AGENT_SESSION_ID` and no valid `ORCA_TERMINAL_HANDLE`), prints `orca: chat session <id>; workers start with worker-start in their own tab` in `show`, emits `orca_chat` in `resolve --json` and `show --json` only during chat sessions so terminal and non-Orca JSON stay unchanged, and resolves `launch` to `worker-start` for all agents including Codex; `pane.py open` exits 0 with `handle: null` and a chat placement note without calling Orca, and `skills/odd-flow/references/orca-dispatch.md` updates the Codex, Without Orca, and Limits notes.

- `skills/odd-flow/references/escalation.md` sets what the main session settles itself and what goes to the person. The main session answers worker permission prompts with Orca's `orchestration approve` and `deny`, never with pane keystrokes; approval needs the Orca setting "Let coordinators approve worker permission prompts". Verified with a Claude Code worker on macOS only.

- `docs/permission-prompts.md` explains, for Claude Code, Codex and Antigravity, which permission prompts a worker hits, what odd-flow applies at launch, what you may set in your own configuration and what not to enable.

- The ODD Flow Orca plugin uses `notifications:show` to alert you when an active worker of a coordinator in the focused workspace enters `waiting` or `blocked`, or needs `input` or `escalation` attention. It suppresses startup alerts and notifies once per wait. The status bar and panel callout both show `waiting` workers, even if desktop notifications are unavailable or denied. (#18)

- Bump the ODD Flow Orca plugin to 0.2.2. `tests/version-check.sh` requires a version bump when shipped files change, and `tests/orca-plugin-docs-check.sh` checks the catalog install link and rejects obsolete verification markers (#7, #56).

- `scripts/codex-worker.ps1` starts Codex workers from Orca terminals on Windows, which run PowerShell. It takes the same arguments and checks as `scripts/codex-worker.sh`. It passes `--approve-for-me` instead of `--sandbox workspace-write` because the sandbox cannot reach Orca's named pipe. Commands still use workspace-write, but Codex's automatic review decides all worker escalations, not just those for `orca` commands. `bash tests/codex-launch-check.sh` exercises `scripts/codex-worker.ps1` against a fake `codex` when PowerShell is installed.

### Changed

- macOS and Linux Codex workers now launch natively with `worker-start --agent codex` (#221, #142): `profile.py resolve` returns `launch: "worker-start"` with no `terminal_command` or `split_command` for Codex, `scripts/codex-worker.sh` is removed, and `references/orca-codex.md` keeps only the hooks menu, Limits and the Windows notes. Codex escalations follow the user's Codex approval config. Windows keeps `scripts/codex-worker.ps1`, which still passes `--approve-for-me`.

- Worker reports keep the main session's context small (#170): the five role prompts replace the "whole report" paragraph and the `~2000 tokens` cap with a per-role word budget (explore 300, write 250, verify 300, review 300, refute 200). The `worker_done` body holds the verdict, blockers, risks and the one command that proves the main criterion with its result line; tables, mutant matrices, per-case results and logs go to scratch files listed under `scratch_paths`, which `review` and `refute` now report too. `tests/role-prompts-check.sh` pins the budgets and the shortened rule; no hook enforces them.
- The feature-document Engram mirror (`odd/<feature>/tasks`) is now saved only at close and when work stops unfinished (handoff or blocked), not at every task transition or plan change; resume still reads it and the file still wins. `references/memory.md` drops its "Conflicts after a save" section, which repeated the Engram server's own conflict instructions. (#36, #35)

- Move role splicing and spec-role placement into scripts (#191): `skills/odd-flow/scripts/spec.py build` combines `# Role: <role>`, the role prompt, and a body file so `SKILL.md` loads only `assets/spec-template.md` on launch, and `skills/odd-flow/scripts/pane.py open --spec-file` resolves the role from the spec header before any Orca call.
- Instruction diet follow-ups (#190): `SKILL.md` loads `assets/spec-template.md` and `assets/roles/<role>.md` on launch only instead of every wake, `skills/odd-flow/references/no-git-folders.md` marks terminal steps as Orca-only, `tests/instruction-budget-check.sh` checks its `always` list against `SKILL.md`, `tests/role-prompts-check.sh` and `tests/dual-review-check.sh` pin additional rules, and `README.md` and `NOTES.md` clarify the budget test and References index.
- Hardened the parent edit guard's conflict-resolution check (`conflict_resolution_allowed`) across Claude Code, Codex, and Antigravity: memoize repository discovery and unmerged lookups per hook invocation under a shared 3 s deadline, switch the unmerged lookup from `git diff` to index-only `git ls-files -u -z`, pass `-c core.fsmonitor=false` to Git calls in the conflict check so repository config cannot run commands, and close the `tests/conflict-edit-check.sh` gaps including skipping POSIX-only Git shims on Windows (#193).
- Removed the **Current work** section, **Workers** section, and Git summary line from the ODD Flow Orca plugin panel, keeping **Needs you**, **Feature tasks**, session profile and mode controls, the status bar, the mode toggle shortcut, and worker desktop alerts.
- The parent edit guard in Claude Code, Codex, and Antigravity now allows parent edits to unmerged conflict files during an active Git operation (merge, rebase, cherry-pick, or revert, including linked worktrees), while keeping all other workspace edits denied, judging a nested repository on its own operation and unmerged paths, and granting no allowance (so the edit stays denied) on symlinks, `..` escapes, or Git errors (#192).
- Instruction diet (#169, #13): `SKILL.md` now has one load-on-demand reference index. The Orca dispatch guide is split into a core plus `orca-codex.md`, `orca-antigravity.md`, `orca-recovery.md` and `no-git-folders.md`, hook guard mechanics move to the new `guards.md`, and the references and role prompts are trimmed. In full delegation, the always-read set drops from 3,789 to 2,495 words and the low-risk path from 9,647 to 4,996. The new `tests/instruction-budget-check.sh` caps both, and the README has a short contributor note.
- The undefined `Delivery` field and "delivery strategy" are removed from the tracking guide and the feature document template (#189).
- The "Still yours" bullet in `docs/permission-prompts.md` links to the "Goes to the person" list in `skills/odd-flow/references/escalation.md`. `tests/escalation-check.sh` pins the Decide step's clause about commands that reach outside the worker's worktree and temp scratch, and the escalation line in the full-delegation core block. `skills/odd-flow/references/delegation.md` notes that Claude Code auto mode can deny a writer's edit to a path added to its surface by mail, so launch a new writer with the path in its spec (#151).
- The bundled Claude worker settings allow the Orca lifecycle commands `orca orchestration send`, `check`, `ask`, `reply` and `task-update`, ask before `git push`, and set no permission mode.

- The Antigravity docs now record that a hook `auto_approve` or `permissionOverrides` does not reliably skip Auto mode's prompt for `orca orchestration` commands re-run outside the macOS sandbox, so the user allow rule remains the fix (#85).

### Fixed

- The ODD Flow Orca plugin with a blank `profileScript` now picks the `profile.py` with the newest version across the Claude Code cache, the Codex cache and the Antigravity install (#226), not the first location that has one. Equal versions keep the order Claude Code cache, Codex cache, Antigravity. Antigravity's version comes from `.antigravity-plugin/plugin.json`; an install without a valid version ranks last. An explicit `profileScript` still wins.

- On Windows, the conflict check's 2 s and 3 s Git timeouts in `scripts/pre-tool-use.py` (`run_git`) now bound the hook even when Git for Windows' `cmd\git.exe` launcher leaves a child holding the output pipes (#200). `run_git` runs Git with `Popen`, kills the whole process tree with `taskkill /F /T` on timeout, waits at most 1 s more for the pipes, and then raises the same `subprocess.TimeoutExpired`, so the conflict check still grants no allowance and the edit stays denied. Before, `subprocess.run` killed only the launcher and then waited for the pipes without a limit, which held the hook for as long as the child lived (30 s in the repro). Other platforms keep `subprocess.run`.

- `tests/conflict-edit-check.sh` no longer skips its fake-Git cases on Windows (#201, item 1): 101 PASS, 0 FAIL, 49 SKIP became 139 PASS, 0 FAIL, 16 SKIP, and only the symlink cases still skip there (WinError 1314). It compiles one generic `git.exe` launcher with the .NET Framework `csc.exe` (found under `%SystemRoot%\Microsoft.NET\Framework64`, then `Framework`; the cases skip with a reason if it is missing) into the scratch directory once per run. The launcher runs a Python shim body that mirrors each `#!/bin/sh` shim, and `PATH` is joined with `os.pathsep`. The Git failure paths (Git exits non-zero, Git times out) now run on Windows, and a new case checks that a Git child holding the pipes still gets the hook's decision in under 10 s.

- Antigravity native subagents in `agy` 1.5.22+ (`rootConversationId != conversationId`, falling back to `agent_id` only when `rootConversationId` is missing or empty, and never for main sessions where `rootConversationId == conversationId`) are now recognized in `scripts/pre-tool-use.py`: `antigravity_edit_decision` matches Claude Code by exempting native subagents from the parent edit guard in both modes (#167).

- SessionStart cleanup in `scripts/session-start.py` now writes `session-cleanup.stamp` at offset 0 and verifies the written byte count before truncating to the content length (`os.pwrite` then `os.ftruncate` on POSIX; `SetFilePointerEx(0)`, `WriteFile` length check, then `SetEndOfFile` on Windows), and keeps returning the budget or profile load-error note instead of dropping it when the stamp rewrite fails, while SessionStart continues to exit 0 (#207).

- `discover_plugin_data_dirs` in `skills/odd-flow/scripts/profile.py` now deduplicates per-root discovery errors by exception type, `errno`, `winerror`, and `ntstatus` instead of `exc.errno` alone, so distinct Windows errors sharing `EACCES` or `EIO` are not suppressed after a flood; `tests/discovery-errors-check.sh`, `tests/win-state-dir-check.sh`, and `tests/profile-check.sh` cover the ceiling, Windows error keys, and entry-level reporting (#207).

- `tests/spec-check.sh` on Windows now runs `pane.py` against the suite's Orca stub instead of the installed Orca CLI (#202).

- `tests/orca-catalog-check.sh` now reads both `orca-catalog.json` and `orca-plugin/` from the working tree (comparing working-tree, staged, and untracked plugin changes against the newest release commit) and requires releases to be listed newest first by SemVer precedence (equal-precedence build-metadata variants remain rejected as duplicates). `tests/orca-catalog-paths-check.sh` now skips with exit 77 in shallow clones, and `orca-plugin/README.md` notes `orca plugin catalog list --json` for finding the catalog ID (#43).

- The bounded SessionStart session-state cleanup no longer restarts at the first folder on every start (#28). When live entries use up its 1 s budget, it leaves a `budget:<n>` cursor in `session-cleanup.stamp`, adds one line to the SessionStart context saying the cleanup stopped at its budget, and the next start resumes at the next folder without waiting for the daily window. A finished run still writes the same stamp and adds nothing to the context.
- A failing `profile.py` load in the SessionStart cleanup no longer retries silently on every start (#28). The hook writes `load-error` to `session-cleanup.stamp`, adds one line to the SessionStart context saying the cleanup was skipped, and retries after the usual 24 h window; on Windows, where the stamp cannot be opened without `profile.py`, it adds the line on every start. SessionStart still exits 0 with empty stderr.
- Plugin data discovery reports each failing entry by path instead of one error per root, caps the reports per root, and adds a line with the number of suppressed errors, so a flood of one error cannot hide a later, different one (#28).

- `tests/role-prompts-check.sh` now passes on Markdown checked out with CRLF line endings (for example Windows with `core.autocrlf=true` under WSL bash) by stripping `\r` before matching headings in `delegation.md` (#197).

- Test suites that hash files use a shared helper, `tests/sha256.sh`, that falls back from `shasum` to `sha256sum` and fails when neither exists (#182). `.gitattributes` checks out `*.sh` with LF, so Windows clones with `core.autocrlf=true` no longer fail under WSL bash with `set: -\r: invalid option` (#139). `tests/pane-check.sh` expects the settings path in its on-disk case (#139). An unmapped NTSTATUS on a state directory open names the path once (#156).
- The parent edit guard in Claude Code, Codex, and Antigravity now resolves the primary workspace root with `GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE`, and `GIT_COMMON_DIR` stripped and `-c core.fsmonitor=false` set, so a stray `GIT_WORK_TREE` or `GIT_DIR` no longer turns a workspace edit into an external prompt or silent temp allow. When any of those variables is non-empty, it also resolves the env-derived root (falling back to the stripped root alone when Git reports no work tree) and applies any workspace denial from it, while keeping `odd/tasks/*.md` allowances and conflict-resolution Git lookups scoped to the stripped root (#194).
- `pane.py` no longer splits right on a recorded width after you narrow the parent, for example by resizing the window or opening a sidebar. It now records the parent width before and just after its own right split, and reuses the earlier one only while the narrow parent still measures the post-split width; any other narrow width opens a tab. Records that hold a single width are ignored (#160).
- `tests/launch-guard-check.sh` unsets `CLAUDE_PLUGIN_DATA` and `PLUGIN_DATA`, so a direct run no longer passes them to the hook (#168).
- ODD Flow Orca plugin test and typecheck follow-ups (#166). The ACL table has a new stderr output case that delivers the injected stderr text to the fake PowerShell child, and the non-zero exit case no longer carries text it never delivered. `tests/orca-plugin-typecheck.sh` now skips with a clear message, instead of failing, when `npm ci` cannot install the dependencies (it needs network access or a warm npm cache). Bare `assert.ok` calls in the plugin tests now pass a message, so a failure reports an `AssertionError` under `orca plugin test`.
- Each role text now says that a worker reporting through Orca puts its whole report, in the role's return format, in the `worker_done` body file instead of a short or prose summary. `tests/role-prompts-check.sh` pins the sentence in all five roles (#143).
- ODD Flow Orca plugin tests no longer fail when the temp directory is spelled `/private/tmp`, because the ACL fixture assertions check for the specific private value instead of the word `private` (#158). The expired-queue and panel read tests fail instead of hanging when the behavior regresses, the panel read helper observes post attempts and gates reads explicitly, and tests now prove that later states reach the panel after a failing leading or trailing post (#159).
- `tests/run.sh` unsets `CLAUDE_PLUGIN_DATA` and `PLUGIN_DATA` before running any suite, so a test run no longer lets the hooks write to or clean up a data directory inherited from the caller's environment. The new `tests/plugin-data-env-check.sh` checks this, and the README says to unset or redirect both variables when running a suite or a hook probe directly (#161). The "Still yours" bullet in `docs/permission-prompts.md` now links to the "Goes to the person" list in `skills/odd-flow/references/escalation.md` instead of repeating it, so it cannot drift (#157).
- The ODD Flow Orca plugin's Windows token directory checker now fails a queued owner and DACL check alone when its deadline passed before it was sent, instead of killing the healthy PowerShell process (#154). A synchronous throw from the throttled trailing panel post is now caught and logged instead of escaping the timer. Panel push tests no longer sleep on wall-clock time, and tests now pin the panel's `keepState` branches and the dropped held state on a mutation (#148).

- The Orca dispatch guide's macOS/Linux Antigravity allow rule is now limited to the five lifecycle commands, because the bare `orca orchestration` rule also allowed `dispatch` and redirects. The guide also corrects that `agy --settings` replaces each permission list it names, not the whole `permissions` object.
- The ODD Flow Orca plugin 0.2.3 panel no longer sends a request for each agent status or workspace event, which could exceed Orca's panel message limit. The plugin worker sends it throttled state updates, and the panel keeps the last state when a refresh is rate limited (#141). The plugin also no longer sends a desktop notification for `input` attention alone, because a worker's question goes to its parent session first; the panel and status bar still show it. When `notifications:show` is denied, it logs the failure once per refresh instead of once per worker (#118). Plugin tests now cover empty and whitespace session IDs, which `mockHost` rejects (#117).
- `tests/run.sh` reports suites that exit 77 as skipped and counts them in the summary; `tests/version-check.sh` and `tests/orca-catalog-paths-check.sh` exit 77 when git history is missing (#129). `profile.py` adds a terminal sandbox hint when reading `profiles.json` fails with `EPERM` (#114). The write and verify role texts give mutation evidence to the verify role (#128).
- The Antigravity reinstall hint now includes the checkout path and appears for unreadable installs. The Windows pane docs cover nested Bash launches and the best-effort settle deadline, and the unreadable parent test label is fixed. Wider timing windows keep the Windows pane checks more reliable under load. Explore workers report process spawn failures with sandbox EPERM as blocked and include the error instead of returning no output (#122, #124, #130).
- The Antigravity reinstall hint now quotes the checkout path for the local shell (POSIX or PowerShell) and is skipped when the checkout itself cannot be read (#140).
- Test hardening: a check pins the sha256 helper fallback and its error, `profile-check` rejects empty or failed digests, `pane-check` reruns a placement case from a case-swapped path on Windows, and the hung-list lock case measures its bound from the hung list's start (#198, #140).

- On Windows, SessionStart opens its cleanup stamp in the pinned state directory. Prune errors include the directory path when listing fails and show the file path only once for unmapped NTSTATUS errors. Windows profile tests use a short fixture path when possible, and the verifier guide explains how to run WSL checks from Git Bash (#126, #131, #132).
- On Windows, the Orca plugin uses a warm PowerShell worker-token directory check and refuses to issue tokens on timeout. The plugin and `scripts/prompt-submit.py` reject deny and other non-allow ACEs. The plugin redacts literal SIDs from rejection reasons, asks users to report missing or invalid current-user SID output, and names all three fields if the check returns extra lines (#123, #127).
- `surface.py check` keeps CommonMark fence rules, where a closing fence may be indented at most three spaces; when `## Allowed edit surfaces` is missing and a fence is still open at end of input, the error now names the line of that fence, and the spec template notes the rule (#150). `pane.py open` still prefers a fresh recorded width over a narrow measured width when the parent is alone, because the parent TTY can lag after a split closes; the placement reason now says so and gives the record's age (#145). On macOS and Linux, SessionStart cleanup now prunes through the data directory it already pinned for the stamp, as it does on Windows, so retargeting a symlinked ancestor cannot redirect the prune (#156).
- On Windows, SessionStart cleanup prunes through the pinned data directory handle. "Cannot inspect" errors show the file path only once for unmapped NTSTATUS errors, and only the dedicated error for an unmapped NTSTATUS drops the path suffix. New Windows tests cover directory and junction stamps, and the stamp retarget test no longer depends on the cleanup budget (#138).
- On Windows, `scripts/prompt-submit.py` rejects non-ASCII SIDs in the worker-token owner check. The Orca plugin gives a permissions hint for DACL failures and reads the current-user SID with the owner and DACL in one PowerShell call instead of running `whoami.exe`. SID lookup failures report the cause without exposing the SID. Plugin tests now cover dispatch-list timeouts, direct execution with argument passthrough, non-private token directories via DACL, and junction rejection on Windows (#116, #54).
- The ODD Flow Orca panel keeps cached active runs and runs with worker-loading errors visible, and forgets session sightings for terminals Orca no longer lists (#32).
- On Windows, `profile.py` reports an error when `ODD_FLOW_HOME` points to a file instead of falling back to organic mode.
- On Windows, `agy plugin install` fails with "Access is denied" while an Antigravity session or an editor window holds `%USERPROFILE%\.gemini`. The README reinstall steps and `/odd-flow check` now tell Windows users to close Antigravity sessions and editors that have that folder open before reinstalling (#76).
- On Windows, the Orca plugin replaces its PowerShell worker-token check process at once only if it had answered a check, was retired during one or left checks waiting, so an unanswered process that writes output while idle no longer respawns in a loop; otherwise the next check starts a new one. A queued check that times out now fails alone, without retiring the process serving another check. The plugin README documents the check's known limits, and new tests cover split and oversized reply frames, start, stop and deadline behavior, and run the owner and DACL table on every platform. `tests/orca-plugin-typecheck.sh` tries `npm ci --offline` before the online `npm ci` and prints one `FAIL` line when both fail (#135).
- On Windows, `profile.py` scans and prunes through pinned directory handles and keeps files whose 128-bit identity cannot be verified. It also reports an error when `ODD_FLOW_HOME` is beneath a file or `clear` cannot reach the session directory because an ancestor is a file. The profile tests use a short scratch path for session state to stay below the Windows path limit (#96, #119, #120).
- On Windows, the documented ACL repair commands use the system `icacls.exe` by absolute path, the Python hook and Orca plugin reject non-ASCII trustees in allow ACEs, and the plugin verifies ownership and DACL from a single PowerShell snapshot without creating scratch directories (#112).
- The ODD Flow Orca plugin caps status refreshes at three rounds per cycle, documents Orca's event and restart limits, clarifies the legacy Windows `APPDATA` fallback, and makes the setgid test independent of the temp directory's group (#30, #63).
- On Windows, the worker-token issuer uses Windows PowerShell to verify `worker-tokens` ownership and refuses issuance on a mismatch or error. It reports the underlying `mkdtemp` error and prunes stale `odd-flow-acl-*` directories. The Orca plugin README's ACL repair commands reset explicit ACEs and grant access by `*<SID>` from `whoami /user`. The Python hook uses `re.ASCII` for DACL flags to match Node (#74).
- On Windows, `pane.py open`, `profile.py check`, and `profile.py discover` replace characters the console cannot encode in text output. JSON output is unchanged (#73).
- On Windows, `init.py`, `install_check.py`, `surface.py`, and `context.py` replace characters the console cannot encode in text output when the stream would otherwise raise. JSON output is unchanged (#109).
- `tests/install-check.sh` isolates the Windows user profile so it never tests against real plugin installs or init files (#59).
- The ODD Flow Orca plugin finds `orca.exe` on Windows regardless of how `PATH` is capitalized and ignores empty entries.
- `/odd-flow init` warns when the persistent block's mode comes from a session-only profile selection (#80).
- `/odd-flow check` compares installed init blocks against the persistent default profile's mode when the active profile is selected only for the session (#103).
- The Orca plugin's outdated-script tooltip test passes regardless of checkout path length (#75).
- Tests now resolve the checkout with `CDPATH` set (#97) and run the UTF-8 prompt check on Python 3.9 (#84). The read-only directory check skips as root (#68), and catalog history checks skip when the required commits are missing (#67).
- `/odd-flow init` and `/odd-flow check` reject FIFOs and other non-regular instruction files instead of blocking, and report inaccessible instruction files as unreadable rather than missing (#90, #86).
- On macOS and Linux, pane width detection limits each `ps` lookup to two seconds (#89), and `pane-check.sh` handles symlinked checkout paths (#81).
- `/odd-flow check` now warns when an installed init core block differs from the resolved orchestrator mode or cannot be read, without changing the exit code or advising re-init for a session-only mode (#77), and skips malformed entries in the Orca plugin list (#83).
- On Windows, `profile.py prune`, SessionStart cleanup and the session-state counts of `/odd-flow check` work instead of refusing, doing nothing or reporting `unreadable`. They never follow symlinks, junctions or other reparse points below the configured base, keep state directories open while scanning, delete a file through a Win32 handle only when its file ID still matches, and leave anything they cannot verify (#62).
- The Orca dispatch guide documents platform-specific Antigravity allow rules and explains why broad rules can approve chained commands (#71).
- On macOS and Linux, `pane.py open` measures the outer Orca pane instead of Antigravity CLI's internal 80-column terminal, so workers split right when the pane is wide enough (#87).
- The Orca dispatch guide explains why Antigravity coordinators on macOS must run `pane.py open` outside the sandbox (#88).
- Role prompts, the worker spec template and the Orca dispatch guide require message bodies to be written to a scratch file outside the repository and passed with `--body-file`, so the shell no longer runs backticks in worker reports and Antigravity permission rules keep matching (#82).
- Role prompts, the worker spec template and the Orca dispatch guide require workers to move text containing shell characters or line breaks out of inline arguments and into the body file, so Antigravity's Windows allow rule can match without being loosened (#95).
- `/odd-flow check` now reports every installed ODD Flow Orca plugin, compares folder and catalog installs against their respective versions, flags differing commits when catalog versions match and both commits are known, and warns when multiple copies are enabled (#44).
- `/odd-flow init` installs the core block for the resolved orchestrator mode and prints an apply command that pins that mode (#41).
- Read Orca output and hook input explicitly as UTF-8 in `pane.py`, `profile.py`, `session-start.py`, and `pre-tool-use.py`. Use UTF-8 in the Codex and Antigravity plugin tests instead of the Windows system encoding (#64, #70).
- On Windows, `scripts/prompt-submit.py` validates `worker-tokens` via `ctypes` without spawning a child process, requiring a real directory (not a symlink or junction) owned by the current user whose DACL allows only the current user, `SYSTEM`, and `Administrators`, without modifying ACLs.
- `scripts/prompt-submit.py` reads stdin as strict UTF-8 and decodes `profile.py mode --json` as UTF-8, so prompts containing characters outside `cp1252` such as `U+23F0` no longer fail on Windows; undecodable input records no marker.
- On Windows, the ODD Flow Orca plugin issues worker tokens after checking that `worker-tokens` is a real directory whose DACL allows only the current user, `SYSTEM`, and `Administrators`, without modifying ACLs.
- On Windows, `pane.py open` measures the parent terminal width, so the first worker of a session splits right when the Orca pane is wide enough instead of opening in a tab. Orca reports no pane size, and the agent's shell tool runs in a hidden console with a default width, so `pane.py` walks its ancestor processes and reads the width of the nearest console that has a window. A child process attaches to each console, which leaves `pane.py`'s own console untouched. When no ancestor qualifies, the fallback is unchanged: reason `parent terminal width is unknown`.
- On Windows, `pane.py open` reuses the windowed-console PID during width settling, bounds each sample by the remaining time, and keeps the last width if a sample times out (#69).
- The Windows ancestor walk stops when a parent's creation time is unreadable or later than its child's, so it does not probe that PID or walk past it (#69).
- The Orca dispatch guide documents the MSYS/Cygwin exec stub that can break the Windows parent process chain and the `--cols` override (#69).
- `pane.py open` runs on Windows. It locks with `msvcrt.locking` instead of `fcntl.flock`. When no ancestor console qualifies and the parent terminal width is unknown, a worker splits below when a right column exists, splits right only with `--cols`, and otherwise opens in a tab with reason `parent terminal width is unknown`. Orca CLI output is read through temporary files, so a child that keeps the output pipe open no longer holds up a timeout. `bash tests/pane-check.sh` and `bash tests/codex-launch-check.sh` pass on Windows in Git Bash.
- On Windows, `profile.py resolve` returns a `terminal_command`, and for Codex a `split_command`, that runs in PowerShell: `powershell -NoProfile -ExecutionPolicy Bypass -File '<skill-dir>\scripts\codex-worker.ps1' '<model>' '<effort>'`, quoted by PowerShell single-quote rules. `-ExecutionPolicy Bypass` applies only to that process; a policy set by Group Policy still wins. On Windows, `profile.py resolve` and `codex-worker.ps1` refuse a model or effort that contains a double quote, a backslash or whitespace, and `codex-worker.ps1` also refuses an Orca variable that contains a double quote, because Windows PowerShell 5.1 does not pass those to native programs intact. If `worker-start` still reports `turn_start_unobserved` with an unsent draft in Codex despite the short pointer spec, send only Enter once without resending the text, and use the subagent fallback if no turn starts.
- `tests/profile-commands-check.sh` and `tests/init-check.sh` read file modes with Python instead of BSD `stat -f %Lp`, which reports file system status rather than file permissions on GNU/Linux.
- Orca dispatch passes a short pointer to the full brief for Codex workers on every platform. On Windows, Orca can lose the Enter keystroke after typing a long brief into Codex, leaving the task as an unsent draft. Claude and Antigravity workers still get the full brief.
- The Orca dispatch guide now calls for checking the Codex screen before sending the task because the hook review menu can appear after the readiness wait succeeds. Open a fresh pane if the wait still reports the menu after the user's choice and the screen shows the Codex prompt.
- `tests/install-check.sh` builds the expected checkout path with symlinks resolved, so checkouts under `/tmp`, `/var` or `$TMPDIR` on macOS pass (#144). The new `tests/run-skip-check.sh` tests `tests/run.sh`. The Windows-only suites `tests/win-cp1252-output-check.sh` and `tests/win-state-dir-check.sh`, and `tests/version-check-paths-check.sh` without Python, exit 77 so `tests/run.sh` reports them as skipped (#146).
- `tests/surface-check.sh` and `tests/antigravity-windows-guard-check.sh` unset `CLAUDE_PLUGIN_DATA` and `PLUGIN_DATA`, so a direct run no longer passes them to `python3`, and the new `tests/direct-entrypoint-env-check.sh` runs both suites and `tests/launch-guard-check.sh` directly with both variables set and fails if either reaches `python3` (#168, #180). `tests/plugin-data-env-check.sh` fails unless its fake suite passes (#168). `tests/profile-check.sh` falls back to `sha256sum` and fails when neither `shasum` nor `sha256sum` exists (#156).

### Removed

- Guard diet: removed the worker action guard (and the Bash and PowerShell readers behind it), launch guard shell parsing and "cannot parse, deny" paths (keeping only a literal format check on agent prompts and plain single-command `--spec-file` launches), the worker agent-config and Git-dir guard, the seam-check commit counter, all fail-closed hook paths (including unreadable payloads, unresolved modes, missing paths, and unclassifiable patches), the Codex `onFailure: "block"` setting, and their state files, snapshots, and tests. Older installs may keep the now-unused plugin data folders `worker-surfaces`, `worker-roles`, `worker-action-grants`, and `writer-launches`, which are safe to delete. odd-flow is a personal tool whose workers are cooperating agents; the hooks keep only what full delegation needs, and the agents' own permission systems and sandboxes stay as the safety net. The Added and Fixed entries for the removed guards are dropped from this release.

## [0.5.0] - 2026-11-26

### Added

- ODD Flow Orca plugin 0.2.0: Install and update from GitHub through an Orca catalog without cloning. The catalog install was verified live on Orca 1.4.278. Before switching from a folder install, run `orca plugin uninstall local.odd-flow-profiles --json`.
- `orca-catalog.json` lists the ODD Flow Orca plugin and pins its 0.2.0 release to the commit containing the final plugin folder.
- `bash tests/orca-catalog-check.sh` checks catalog release history offline, compares versions by SemVer precedence, and reports unreleased plugin changes or version bumps without failing. When Orca is available, it also validates the catalog and regenerates the newest entry for comparison.
- `bash tests/orca-catalog-paths-check.sh` tests catalog notices and failures in temporary Git repositories, including a changed release hash when Orca is available.
- `/odd-flow check [--json]` reports which installs match the checkout, including missing, changed, or extra shipped files and older hooks installed alongside the ODD Flow Orca plugin. It includes Orca's error for a non-running plugin when available and marks CLI calls that exceed 30 seconds as unreadable. It does not reinstall anything.
- Run `bash tests/orca-plugin-typecheck.sh` to typecheck the ODD Flow Orca plugin with TypeScript 7.0.2 and `@types/node` 26.6.10 installed in a temporary prefix with `--ignore-scripts`. The prompt-hook test imports `test` from `node:test` so it typechecks cleanly. The check skips if `orca`, `npm`, or `node` is missing and is not part of `tests/run.sh`.
- Test coverage confirms that the first-prompt hook rejects a `worker-tokens` directory owned by another user.
- A docs check keeps the README explicit that the first-prompt hook accepts only a valid, unused token for the marker's role.
- The README compares organic and full delegation side by side. Four mode-check pins tie key rows to their source rules.

### Changed

- Catalog installs now get ODD Flow Orca plugin 0.2.1, which includes the Windows APPDATA fix and the timeout-message fix listed under **Fixed** below.
- Orca worker placement falls back to a tab when the split and its single retry both report the same pending timeout, and reports the orphan leaf so the coordinator can close it.
- Before accepting a worker result, the coordinator re-runs the reported command that proves the main acceptance criterion, or the RED-to-GREEN test when the writer worked test-first.
- When a worker did not report the command that proves the main acceptance criterion, the coordinator runs it from the spec's `## Verification` section and says in the close that the report left it out. The Orca dispatch and full delegation references and the README now name that command instead of any reported command.
- The close includes residual risks workers reported.
- The close counts the items a writer judged missing as residual risks, even when its `risks:` field also says `Risk: none`.
- Writer reports are capped at about 2000 tokens and cite paths, commands, and observed result lines instead of including diffs, file dumps, or full command output. Long output stays in a listed scratch file.
- `/odd-flow check` reports read-only counts of session bindings, prompt-hook records, and mode-notice records in text and JSON without changing its exit codes.
- `profile.py prune --days N` removes expired prompt-hook and mode-notice records from Claude Code, Codex, and Antigravity plugin data directories as well as expired session bindings. The default remains 30 days.
- SessionStart silently removes session bindings and the current runtime's prompt-hook and mode-notice records older than 30 days, at most once a day per plugin data directory.
- ODD Flow Orca plugin: The guide explains the odd-flow dependency and script lookup, shows how to clone from GitHub and install from the checkout, records why the direct folder URL fails in Orca 1.4.277, and keeps development loading in a separate section.
- The Orca dispatch guide explains how dependent specs reference upstream results, how to relay Antigravity's workspace trust prompt to the user, and when to use `--body-file` for messages containing backticks.
- The first-prompt hook accepts only a valid, unused token for the marker's role, issued no more than 15 minutes ago and no more than 60 seconds in the future. The hook removes the record on first use and leaves wrong-role or expired records for pruning.
- Update the ODD Flow Orca plugin and the odd-flow hooks for Claude Code, Codex, and Antigravity together. The tokened marker requires odd-flow 0.4.0 or newer hooks. With mixed versions, worker identification falls back to the Orca preamble or first-line `# Role:` rule, so the plugin still works with odd-flow 0.3.0 hooks. An older hook leaves the record to expire and be pruned.
- Install-check text: Runtime rows print `(odd-flow <installed>` instead of `(version <installed>`, and a mismatch adds `; checkout odd-flow <expected>`. The Orca row prints `(ODD Flow Orca plugin <installed>`, and a mismatch adds `; checkout ODD Flow Orca plugin <expected>`. The older-hooks warning prints `<Runtime label> (odd-flow <version>): the Orca tokened marker requires odd-flow hooks 0.4.0 or newer.` See **Fixed** below for text sanitization and the unreadable session state reason in text and JSON.
- The profiles guide explains how cleanup can reclassify a resumed coordinator as a worker, which plugin data directories and files `prune` and `/odd-flow check` match, and how to set `CLAUDE_PLUGIN_DATA` when running hooks by hand.
- `tests/orca-plugin-typecheck.sh` uses `npm ci` with a committed lockfile to pin direct and transitive dependencies.

### Fixed

- Disable Engram for Claude split and tab workers and for Codex workers, without changing user settings or requiring Engram to be installed.
- The ODD Flow Orca panel hides finished runs after 12 hours without activity. It keeps runs with open tasks, active dispatches, or tasks it could not load.
- When a terminal changes sessions, the ODD Flow Orca panel uses an in-memory cutoff to hide earlier finished runs and dispatches and exclude earlier finished tasks from feature document ownership. Active workers and their attention items remain visible.
- The ODD Flow Orca plugin acknowledges agent and workspace events without waiting for the status refresh, so event bursts no longer pile up behind it.
- The ODD Flow Orca plugin sets `APPDATA` to `<home>\AppData\Roaming` for its child processes on Windows when Orca starts it with `APPDATA` missing or empty, so the Orca CLI can find its data folder and the panel no longer reports `APPDATA is not set`. An existing value is kept, and other platforms are unchanged.
- When an Orca CLI, Python, or Git call made by the ODD Flow Orca plugin times out, the message now reports the limit actually applied, such as `0.25 seconds` near the 60-second dispatch scan cap, instead of always saying 5 seconds.
- `orca plugin test orca-plugin` passes on Windows. Tests that depend on POSIX behavior (0700 token directories, setgid and sticky bits, directory symlinks, the executable bit, shell-script fixtures, and newlines in file names) are skipped on Windows with the reason, and the token-issuance log assertions compare the JSON-escaped directory so they also hold for Windows paths.
- `/odd-flow check` sanitizes paths, file names, reasons, and Orca plugin errors in text output, stripping Unicode format characters and truncating plugin errors longer than 200 characters with `...`. Unreadable session state now includes a reason in text and JSON; other JSON output is unchanged.
- `profile.py` reports an odd-flow error instead of a traceback when `prune` lacks directory descriptor support or when `use` or `session-mode` cannot write session state. `prune` reports an unreadable plugin data root once per root.
- SessionStart treats future-dated cleanup stamps as stale and limits automatic cleanup to 1 second. If it reaches the limit, it leaves the stamp unchanged so cleanup resumes at the next session start.
- The Orca dispatch guide explains why Codex can ask for hook approval again after a reinstall: it hashes the whole plugin bundle, including `.git/`, not just the hooks.
- Before reading worker token records, the first-prompt hook rejects a relative `ODD_FLOW_STATE_DIR` and requires a real `worker-tokens` directory (not a symlink), mode `0700`, owned by the running user.
- The ODD Flow Orca plugin applies the same directory checks before issuing tokens, checking ownership where the platform exposes the user ID. If issuance fails, it leaves the prompt unchanged and logs the role, reason, and directory without including the token.
- Orca terminal calls during worker placement time out after 30 seconds so a hung call does not hold the pane lock indefinitely.
- During worker placement, the initial Orca split and its single retry time out after 40 seconds so Orca can finish its own 30-second wait; other placement calls keep the 30-second limit.
- Orca worker placement timeout errors name the split target and direction or the new tab's worktree, plus the intended title, so coordinators can identify and close late terminals.
- Unparseable Orca placement replies and replies without a handle now include the same placement context as timeouts.
- When Orca reports a split timeout with a pending leaf ID, worker placement waits once for that pane under the same lock instead of starting another split.
- If that split retry fails, the placement error keeps the original leaf ID and Orca message so the late pane can be identified.
- Uncertain Orca tab creation errors include the pre-create terminal handles so late tabs can be recovered without relying on titles.
- Orca lists up to 1,000 terminals in the current worktree before creating a worker tab, reducing incomplete baselines without guessing when the list is unavailable.
- Orca worker placement ignores saved terminal widths with timestamps in the future.
- The Orca terminal dispatch guide explains how to create and reuse an orchestration Run before creating Tasks.
- The Codex plugin check (`tests/codex-plugin-check.sh`) passes when the checkout is reached through a symlinked path, such as a temporary worktree under `/var` on macOS.
- Tests that create scratch directories honor `TMPDIR` and remove those directories on exit.
- `tests/parent-guard-check.sh` prints `SKIP` with the reason when `chmod` cannot set setgid on the worker-token directory, as can happen in the Codex workspace-write sandbox. When setgid is retained, the test still checks that the guard rejects the directory.

## [0.4.0] - 2026-11-25

### Changed

- Orca placement opens a fresh split pane or tab for each Claude, Codex, and Antigravity worker launch, using the current layout and terminal width.
- Orca placement reports the resolved role, agent, model, and effort so coordinators can catch a profile mismatch before dispatching a worker.
- Orca placement can reuse the width measured before a successful right split for up to 10 minutes after that split, when the parent is alone in its tab again but still reports a narrow width.
- Stops and limits apply only to the work they name; independent authorized work continues.
- Writers make only the changes the spec requires, reported bugs are reproduced before fixing, and testable changes need observed local proof before a requested push, pull request or deploy.
- Writers follow the project's conventions, justify additions, use documented build, test and run commands, keep verification proportional, and add only necessary comments. Verifiers use documented commands as written in their probe copy without building a replacement environment.
- The ODD Flow Orca plugin uses `agent.prompt.before` to append a worker marker to orchestration dispatches, so workers can still be identified if the Orca preamble changes. Reinstalling the plugin requires a new approval.
- ODD Flow Orca plugin: Issues worker token records under `~/.odd-flow/worker-tokens/` by default, or under `$ODD_FLOW_STATE_DIR/worker-tokens/` when set and non-empty. The token must match the marker's role. The first-prompt hook in Claude Code, Codex, and Antigravity removes the record on first use, even when another rule already identifies the worker. Bare markers no longer identify workers.
- When Engram `mem_save` or `mem_session_summary` fails, the parent saves the same entry with the `engram` CLI and reports a failed save if the CLI is missing.

## [0.3.0] - 2026-11-25

### Added

- `profile.py list --json` and `profile.py show --json` for tools that read saved profiles and effective session settings.
- A one-time notice on the next coordinator prompt when the effective mode changes, so the previous mode's rules no longer apply.
- [ODD Flow Orca plugin](orca-plugin/README.md): Adds a sidebar panel for switching session profiles and modes, a status bar item, and commands to open the panel or toggle a sole coordinator's mode. Worker rows are read-only and show only their title line.
- ODD Flow Orca plugin: **Reset to defaults** in the Orca panel removes a session's profile and mode overrides.
- ODD Flow Orca plugin: The commands log their outcomes, and the status item keeps its text and tooltip within Orca's length limits.
- ODD Flow Orca plugin: The panel, status tooltip, and **Toggle mode** command explain how to update an installed odd-flow script that lacks the JSON flags.

## [0.2.0] - 2026-11-24

### Added

- Dual review on explicit request: “revisión dual”, “dual review”, “doble revisión”, “sométela a juicio”, or “ponla a juicio”. Two blind generalist reviewers assess the same change. Blockers and critical findings both reviewers identify skip refutation. Re-checks cover only corrected findings, with at most two correction rounds. The close reports `Review: done (dual)`.
- Optional `review-second` profile role to select the second reviewer. It falls back to `review` when unset.

## [0.1.0] - 2026-11-24

### Added

- Native plugins for Claude Code, Codex, and Antigravity, with shared workflow instructions and GitHub installation steps.
- Per-role agent, model, and effort profiles, with commands to create, list, and switch profiles and workflow modes.
- Organic and full-delegation modes, with context-aware delegation, bounded writer scopes, and supported launch and parent edit guards.
- Orca worker dispatch in tabs or split panes, with subagent fallback outside Orca and inline work in organic mode when subagents are unavailable.
- Engram memory rules and role-specific instructions for writing, verification, and review. High-risk verified changes trigger review without a second prompt, and the close reports the review status.

### Fixed

- Apply worker role instructions instead of coordinator rules in dispatched Codex sessions, and run Antigravity's turn hook on its first invocation.
- Wait for Orca pane width to settle before choosing a tab or split.
- Report unreadable profile and session files explicitly, and remove global workflow instructions with an atomic file update.
