# ODD Flow Orca plugin

Use the ODD Flow panel to view and switch profiles and modes for agent sessions
in Orca's focused workspace without sending an agent prompt.

The ODD Flow Orca plugin requires odd-flow and does not work on its own.
Install odd-flow for Claude Code, Codex, or Antigravity.

The ODD Flow Orca plugin is versioned separately from odd-flow. See the
[compatibility table](../docs/compatibility.md) for tested combinations.

## Install the plugin

First install odd-flow 0.3.0 or newer for
[Claude Code](../README.md#install-claude-code),
[Codex](../README.md#install-codex), or
[Antigravity](../README.md#install-antigravity). The Orca plugin cannot
work without it. Use Orca 1.4.259 or newer and make `python3` available to Orca.

### Install from the GitHub catalog

No clone is needed. If you already installed from a folder, uninstall that
copy before installing from the catalog:

```sh
orca plugin uninstall local.odd-flow-profiles --json
```

Folder installs use `local.odd-flow-profiles`; catalog installs use
`alvag.odd-flow-profiles`. Orca keeps both because the keys differ. With both
copies enabled, the panel cannot detect which key to use and asks for the
`pluginKey` setting. The status bar item and shortcut are also duplicated.

1. Add the catalog:

   ```sh
   orca plugin catalog add alvag/odd-flow --json
   ```

   Orca exits with code 3 (`approval_required`) and returns a fingerprint
   for that URL and branch (`main`). Approving lets Orca install and
   auto-update plugins from the catalog. Only if you trust it, rerun with
   the returned fingerprint:

   ```sh
   orca plugin catalog add alvag/odd-flow --json --approve <fingerprint>
   ```

2. Install the plugin:

   ```sh
   orca plugin install alvag.odd-flow-profiles --json
   ```

   Review the requested access below. If you approve it, rerun with the
   fingerprint from this install request, not the catalog fingerprint:

   ```sh
   orca plugin install alvag.odd-flow-profiles --json --approve <fingerprint>
   ```

The catalog install was verified live on Orca 1.4.278 with plugin 0.2.0.
After approval, Orca added the catalog and installed the release using the
catalog's content hash. The plugin ran with no restarts or log errors, and
the panel showed the session, profile, and mode. A manual update check
reported that the plugin was up to date. The tester then uninstalled the
plugin, removed the catalog, and returned to the folder install.
The live check did not exercise an auto-update to a newer release or the
Settings toggle for manual updates.

By default, Orca automatically installs new plugin code from the catalog,
including new worker code and `agent.prompt.before` hook code, without asking
as long as the release comes from the same repository and requests no new
access. Orca treats new or broader capabilities, a higher execution level,
and new or expanded non-data contributions as new access: panels, commands,
events, hooks, keyboard shortcuts, VM recipes, custom editors, settings,
status bar items, and MCP servers. For non-official catalogs, Orca waits at
least 12 hours after it first sees a release before installing it automatically.
If a release requests new access, Orca waits for approval and leaves the
running version untouched.

To opt out, open Orca **Settings → Plugins → Plugin settings** and turn off
**Update plugins automatically**. This sets Orca's plugin update policy to
`manual`. The UI path was checked in Orca's shipped code, not verified live.
A CLI command to change this policy was not verified. To check for and apply
an update manually:

```sh
orca plugin update alvag.odd-flow-profiles --json
```

To remove the plugin, run `orca plugin uninstall alvag.odd-flow-profiles --json`.
To stop updates from the catalog without uninstalling the plugin, find the
catalog ID with `orca plugin catalog list --json` and run
`orca plugin catalog rm <id> --json`.

### Install from a folder (verified)

To install from GitHub, clone the repository on the Orca host and enter it:

```sh
git clone https://github.com/alvag/odd-flow.git
cd odd-flow
```

From the root of that clone or an existing checkout, run:

```sh
orca plugin install ./orca-plugin --json
```

Review the access Orca reports. Only if you trust the plugin code and the
Python script it will run, repeat the command below, replacing
`<fingerprint>` with the fingerprint Orca returned:

```sh
orca plugin install ./orca-plugin --json --approve <fingerprint>
```

A regular folder install uses the plugin key `local.odd-flow-profiles`.
On 2026-11-26, `orca plugin list --json` showed that key with `isDev` set to
`false` and source kind `local-path`.

Installing directly from a GitHub URL to the `orca-plugin/` folder
does not work in Orca 1.4.277. The observed command was:

```sh
orca plugin install https://github.com/alvag/odd-flow/tree/main/orca-plugin --json
```

It exited with code 1 and error code `plugin_not_found`:

> https://github.com/alvag/odd-flow has no tag or branch named main/orca-plugin.

### Requested access

The manifest requests `agent:read` for agent status events and
`workspace:read` to list agents in the focused workspace and receive
workspace change events. `settings:own` allows the plugin to read and
change its own settings; the plugin uses it to read the values below.
Desktop worker alerts use `notifications:show`.
It uses `trusted-worker` execution: Node, the Orca CLI, and the selected Python
script run with your account's access on the Orca host. The status item and
commands add no capability grants.

## Develop the plugin from a checkout

When editing the plugin, use a development folder instead of a regular
install so Orca can reload it as files change. From this repository's root
on the Orca host, run:

```sh
orca plugin dev load orca-plugin --json
```

Review the access Orca reports. If you approve it, rerun with the returned
fingerprint:

```sh
orca plugin dev load orca-plugin --json --approve <fingerprint>
```

Even a change to worker code alone can return the development plugin to
pending approval (`needsReconsent`). If that happens, review the access again
and use the new fingerprint.

## Worker dispatch prompts

For Orca orchestration prompts, the `agent.prompt.before` hook takes the first
matching `# Role: <role>` line and appends `odd-flow-worker: <role> <token>` on
its own line. The role is lowercase and the token is 32 lowercase hexadecimal
characters. Appending leaves the start of the prompt intact, and the trailing
marker lets odd-flow still recognize a worker if the Orca preamble or role
line changes. The hook adds no marker when the first non-empty line after the
first `=== TASK ===` line is `# odd-flow: main`, even if a later line quotes a
`# Role:` line. A `# Role:` line before that header still gets the marker.

Before adding the marker, the hook writes a private record under
`$ODD_FLOW_STATE_DIR/worker-tokens/` (default: `~/.odd-flow/worker-tokens/`).
The plugin reads `ODD_FLOW_STATE_DIR` from the Orca app's environment; the
hooks read it from the agent process's environment, not necessarily a shell.
Set the same absolute directory in both environments or leave it unset in both
to use `~/.odd-flow`.
When issuing a new token, the plugin makes a best-effort attempt to remove
digest-named records whose numeric `issuedAt` is older than 15 minutes. Records
it cannot read or parse, records without a numeric `issuedAt`, and other files
stay.

Both the ODD Flow Orca plugin and the odd-flow prompt hook reject a
relative `ODD_FLOW_STATE_DIR`. The `worker-tokens` directory must be a real
directory (not a symlink), mode `0700`, and owned by the running user.
The ODD Flow Orca plugin checks ownership on platforms that expose the user ID.
On Windows, `worker-tokens` must be a real directory (not a symlink or
junction), be owned by the current user, and have a DACL containing only allow
ACEs for the current user, `SYSTEM` (`S-1-5-18`), and `Administrators`
(`S-1-5-32-544`). The plugin rejects deny ACEs and all other non-allow ACEs
without modifying ACLs.

The check runs in one prewarmed hidden PowerShell process, within the hook's
1500 ms budget. The plugin replaces that process at once if it had already
answered a check, was retired during a check, or left checks waiting; otherwise
the next check starts a new one. Known limits:

- A cold first prompt is tested only with a fake process, because the tests
  that use real PowerShell prewarm it. The measured real cold start is
  429-510 ms.
- Under heavy load, a first prompt right after activation can fail closed if
  PowerShell takes longer than the 1500 ms budget to start. The process is
  replaced in the background, so later prompts are warm.
- `SystemRoot` from the environment selects the `powershell.exe` path.

To fix ownership and reset permissions, replace the example path with your
existing `worker-tokens` directory. Run the commands as the account that issues
tokens; if access is denied, open an elevated shell as that same account. In
interactive `cmd.exe`:

```cmd
set "TOKEN_DIR=C:\path\to\worker-tokens"
for /f "tokens=2 delims=," %S in ('"%SystemRoot%\System32\whoami.exe" /user /fo csv /nh') do (
    "%SystemRoot%\System32\icacls.exe" "%TOKEN_DIR%" /setowner "*%~S" && "%SystemRoot%\System32\icacls.exe" "%TOKEN_DIR%" /reset && "%SystemRoot%\System32\icacls.exe" "%TOKEN_DIR%" /inheritance:r /grant:r "*%~S:(OI)(CI)F" "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F"
)
```

Or in PowerShell:

```powershell
$dir = 'C:\path\to\worker-tokens'
$sid = (& "$env:SystemRoot\System32\whoami.exe" /user /fo csv /nh | ConvertFrom-Csv -Header Account,SID).SID
if ($sid -notmatch '^S-1-[0-9-]+$') { throw 'Could not determine the current user SID.' }
& "$env:SystemRoot\System32\icacls.exe" $dir /setowner "*$sid"
if ($LASTEXITCODE -ne 0) { throw 'Could not set worker-tokens ownership.' }
& "$env:SystemRoot\System32\icacls.exe" $dir /reset
if ($LASTEXITCODE -ne 0) { throw 'Could not reset worker-tokens permissions.' }
& "$env:SystemRoot\System32\icacls.exe" $dir /inheritance:r /grant:r "*${sid}:(OI)(CI)F" "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F"
if ($LASTEXITCODE -ne 0) { throw 'Could not grant worker-tokens permissions.' }
```

If the plugin cannot issue a token, it leaves the prompt unchanged and logs
the role, reason, and directory, but not the token.

The plugin also leaves prompts unchanged outside orchestration, without a
matching role, or when the last non-empty line already has a tokened marker.
A bare marker does not stop issuance. If the hook fails or times out, Orca
passes the original prompt through (the default `onError`, `"pass"`).

The tokened marker requires odd-flow 0.4.0 or newer hooks.
Update the ODD Flow Orca plugin and the odd-flow hooks together
for Claude Code, Codex, and Antigravity. With mixed versions, the marker is
not recognized and worker identification
falls back to the Orca preamble or first-line `# Role:` rule.
An older hook leaves the record to expire and be pruned. The plugin still
works with odd-flow 0.3.0 hooks because those fallback rules remain in place.

Orca may ask for approval again when the plugin's code changes. Get the
user's approval before reloading or reinstalling the plugin.

## Worker launches

For terminal `worker-start` launches of Claude Code and Codex, the
`agent.launch.before` hook checks `orca orchestration worker-list --environment local --json`
for a matching `starting` dispatch in the same workspace—and, when a `starting`
row has not yet reported its agent, checks
`orca orchestration worker-show --environment local --dispatch <id> --json --full`
within an 1800 ms total budget. Before rewriting the command, it resolves the
matched dispatch's Run and task IDs (reusing the `worker-show` payload when
already fetched, or calling `worker-show --environment local --dispatch <id> --json`
when the row omitted them) and fetches
`orca orchestration task-list --environment local --run <runId> --json --full`
within the same 1800 ms budget to check whether `task.spec` starts with
`# odd-flow: main` (using the same first non-empty line rule as
`agent.prompt.before`). Dispatched `# odd-flow: main` sessions are left
untouched, while role workers and ordinary Orca workers keep Engram disabled by
rewriting the launch command. Once a dispatch has matched, any `worker-show` or
`task-list` failure, timeout, ID mismatch, or missing task keeps Engram
disabled too:

- **Claude Code**: appends `--settings <claude-worker-settings.json>` (bundled
  with this plugin) when `--settings` is not already in the command.
- **Codex**: appends `-c plugins.engram@engram.enabled=false`, and also appends
  `-c mcp_servers.engram.enabled=false` when `CODEX_HOME/config.toml` (or
  `~/.codex/config.toml`) or the workspace's `.codex/config.toml` defines
  `mcp_servers.engram`.

Non-dispatched main sessions (no matching `starting` dispatch), dispatched
`# odd-flow: main` sessions, Antigravity, and other agents are left untouched.
The hook fails open on any initial `worker-list` error or timeout, leaving the
original command unchanged. A failed `worker-show --full` for a row that has not
reported its agent matches nothing, so on its own it also leaves the command
unchanged. If the only other match is a `# odd-flow: main` dispatch that has no
terminal yet, that failed lookup disables Engram, whichever row is listed
first. The hook logs a diagnostic line if the bundled Claude settings file is
missing or its path is unsafe. Upgrading from an earlier plugin release asks
for approval again because `agent.launch.before` is a new hook contribution.

## Settings

Both settings are optional.

- **`profileScript`**: Leave blank to find `skills/odd-flow/scripts/profile.py`
  in this order:
  1. The newest semantic-version directory in the Claude Code cache
     (`CLAUDE_CONFIG_DIR/plugins/cache/odd-flow/odd-flow`, or
     `~/.claude/plugins/cache/odd-flow/odd-flow` when `CLAUDE_CONFIG_DIR` is
     unset or empty).
  2. The newest semantic-version directory in the Codex cache
     (`CODEX_HOME/plugins/cache/odd-flow/odd-flow`, or
     `~/.codex/plugins/cache/odd-flow/odd-flow` when `CODEX_HOME` is unset or
     empty).
  3. The Antigravity installation (`~/.gemini/config/plugins/odd-flow`).

  The plugin picks the newest version across these locations. Within each
  cache it skips version directories marked with `.orphaned_at` unless every
  version directory in that cache is marked, and then considers only the
  newest remaining version directory, so a directory without a script yields no
  candidate rather than an older directory.
  Antigravity's version comes from
  `.antigravity-plugin/plugin.json`; without a valid one it ranks last.
  On equal versions the copy whose `profile.py` has the newest modification
  time wins, and the order above breaks any remaining tie. The panel shows the selected path and source. To
  override the choice, set the absolute path to a trusted
  `profile.py` that supports `list --json`, `show --json`, `use`,
  `session-mode`, and `clear`.
- **`pluginKey`**: Set this to the installed key to use when opening the
  ODD Flow panel. When blank, the command looks for exactly one installed entry
  whose key ends in `.odd-flow-profiles` and whose status is a string other than
  `disabled`. If there are no matches or several, find the intended key
  with `orca plugin list --json` and set it explicitly. A local load uses
  `local.odd-flow-profiles`.

## Use the panel

Run **ODD Flow: Open panel** from the command palette, press
**Mod+Alt+Shift+O** (Mod is Cmd on macOS and Ctrl elsewhere), or click the
odd-flow status item. All three open the same sidebar panel without
changing a binding.

When multiple coordinator sessions are open in the focused workspace, the
panel shows one session at a time with a selector at the top. By default
it follows the session whose agent most recently became `working`, and
you can pin a specific session until you switch back to **Follow active
session** or that session closes. **Needs you** still lists attention
items across all sessions so blocked agents in other tabs remain visible.

Each coordinator's dashboard starts with **Needs you** when the session is
blocked or an active worker is waiting, blocked, has a pending question, or
has escalated. Clicking a **Needs you** item for a waiting or blocked terminal
worker switches Orca to that worker's terminal with `orca terminal switch`.
Before running the command, the plugin re-checks on every click against a
strict allow-list: only a valid terminal ID currently reported in the focused
workspace as a worker in `waiting` or `blocked` state is accepted, and an
unavailable worker check refuses without switching. Chat workers and flag-only
items stay non-clickable. If loading Orca runs, tasks, or workers fails for the shown
session, **Needs you** shows an error line warning that attention items may be
incomplete. An idle or turn-finished session instead shows **waiting for you** on its session
card. The card also shows the effective profile, role routing, and mode, with
their sources (`Profile: <label> · Mode: <label>`, mapping sources to
`Session choice`, `Environment override`, `Default profile` for profile or
`Profile setting` for mode, `Built-in defaults`, or the raw source string when
unrecognized). Role routing lists each resolved role route, any `review-*`
overrides, and a compact `fallback → …` or `fallback unusable: <reason>` summary
when configured. The panel reads this state when it loads. On agent status
and workspace changes, the plugin worker refreshes it and sends the panel at
most one update every 250 ms. Use **Refresh** to re-read values on demand.
If Orca rate limits a refresh, the panel keeps showing the last state.

**Feature tasks** shows progress for the feature document owned by the
session (whose tasks most recently cite it), or an unowned document on the
current branch as a fallback, with completed tasks folded. Hidden runs do not
establish document ownership, but the branch fallback can still show their
documents. When there is no matching feature document, the panel leaves that
space empty. A run is finished when its tasks and workers have loaded, every
task has a completion timestamp, and there are no active dispatches. The panel
hides finished runs when the newest of the run's creation time and its tasks'
creation and completion times is more than 12 hours old.
When Orca reports a different session ID on the same terminal, the panel uses
the last sighting of the old ID as the cutoff. Earlier tasks no longer claim
feature documents once they finish and have no active dispatch; **Needs you**
still surfaces active workers regardless of when they started. Work created in
the same second stays eligible. The plugin keeps the cutoff only in memory: a
restart clears it, but the 12-hour rule still applies. If the workspace path is
unavailable, the panel shows a note rather than guessing.

The controls below require a non-worker session with a session ID. A live
check confirmed only for Claude that Orca reports the same session ID that
`profile.py` uses. Codex and Antigravity rows are expected to work but have
not been tested live.

| Control | What changes | When it applies |
|---|---|---|
| **Profile** | Binds a saved profile and drops any session mode override, so the new profile's mode applies. | The next worker launch uses the new profile. If the effective mode changes, the agent picks it up on its next prompt. |
| **Mode toggle** | Sets a session-only override to `organic` or `full-delegation` without changing the profile. | The agent picks it up on its next prompt. |
| **Reset to defaults** | Removes both session overrides. The panel shows the file default, or odd-flow's fallback if no default is configured. | The next worker launch uses the resolved profile; any effective mode change reaches the agent on its next prompt. |

An agent launched with `ODD_PROFILE` or `ODD_ORCHESTRATOR_MODE` keeps using
those values after a reset, even though the panel shows the file default.

With the updated odd-flow runtime hooks, the next prompt in a coordinator
session gets a one-time notice when the effective mode differs from the last
recorded mode. The notice tells the agent that the previous mode's rules no
longer apply. Switching does not interrupt a running turn or change an
already launched worker.

Without a dispatch dashboard, worker agent rows fall back to a title line
using the task title or, when absent, the terminal title. Orca can leave
`agents.list`'s `task` field null for terminal workers, and can also launch
non-worker main sessions (both terminal and chat) with `worker-start`, so the
plugin classifies dispatches by their task spec: it reads
`orca orchestration worker-list --environment local --json`, resolves each
relevant dispatch's Run with `orca orchestration worker-show --environment local --dispatch <id> --json`,
and checks every task in that Run with `orca orchestration task-list --environment local --run <runId> --json --full`
for a `# odd-flow: main` first non-empty line, matching `scripts/prompt-submit.py`
(case-sensitive, surrounding whitespace allowed, CRLF/LF and leading blank
lines allowed, UTF-8 BOM rejected). Dispatched terminal and chat sessions whose
spec starts with `# odd-flow: main` are treated as sessions—showing profile
and mode controls, status bar state, **ODD Flow: Toggle mode**, and
dashboards. When a dispatched chat coordinator resolves to a unique active
`# odd-flow: main` chat dispatch in the focused workspace, its dashboard
tracks workers created by that dispatch's `structworker_*` handle and its
cited or branch-matched feature tasks (without listing its own dispatch under
**Needs you**). Top-level chat coordinators (without a task) and chat
coordinators whose dispatch join is unresolved or ambiguous show only their
own blocked state under **Needs you** and branch-matched **Feature tasks**
(skipping documents owned by other open coordinators), because Orca does not
record which runs those chat sessions own; their workers that need you still
raise desktop alerts. Ordinary Orca workers and
role workers without `# odd-flow: main` stay hidden and immutable. Terminal
dispatches require every dispatch on that terminal to start with
`# odd-flow: main`, failing closed across all dispatches on that terminal for
missing IDs, `run_not_found`, missing or non-string-spec tasks, or CLI lookup
errors without exposing task spec text in state, errors, or logs. Active chat
rows with a `task` title match by task title against resolved active chat
dispatches and show only when at least one active chat dispatch matches and
every match starts with `# odd-flow: main` (so failed lookups, missing or
non-string specs, and task-bearing chats whose dispatch is settled or absent
stay hidden). Once Orca clears `task` to `null` after a chat dispatch settles,
a settled chat worker that stays open is indistinguishable from a user-opened
chat and can still appear as a session card. In narrow edge cases, a chat
worker whose lookup is unresolved can appear as a session card if an active
`# odd-flow: main` chat shares its title, and a task-bearing `# odd-flow: main`
chat stays hidden if its lookup fails, its dispatch is no longer active while
`task` is still populated, or an active worker chat shares its title. In
Windows terminals for agents other than Codex, the panel
reads `task.spec` directly and can still show a `# odd-flow: main` terminal
session even though the odd-flow prompt hook sees only a pointer prompt and
treats the session as a worker. Lookups are cached in memory (resolved
classifications and permanent negative errors such as missing runs or
dispatches are never retried, while missing or non-string-spec tasks and
transient lookup errors are retried up to a small cap with backoff). Orca CLI
output is read with a 32 MiB buffer; a `task-list` lookup that overflows it or
exhausts its retries logs a static diagnostic line without Run IDs or spec
text. If the `worker-list` check fails, the panel shows the error and
leaves only the title lines; the worker blocks profile reads and binding
changes rather than guessing.

The plugin revalidates the target session and dispatches before a write.
It changes odd-flow bindings only through `profile.py use`,
`profile.py session-mode`, and `profile.py clear`. It never edits
`profiles.json`, creates or changes saved profiles, sets the file default,
sends a prompt, or launches an agent.

## Worker desktop alerts

In the focused workspace, ODD Flow sends a desktop notification when an active
worker enters `waiting` or `blocked`, or when its dispatch reports
`escalation`. Active local worker dispatches without a focused terminal row—such
as structured chat workers (`structworker_*` or no terminal) and workers running
in another workspace, including child worktrees—also send desktop notifications
on `escalation` even when no coordinator row is in focus, and appear in the
`odd: ⚠ needs you` status item when a coordinator is in focus. Dispatches
classified as `# odd-flow: main` sessions are skipped, and titles come from the
resolved task lookup with `Worker` as a fallback. Without a coordinator row in
focus, the status item stays hidden. Each wait episode alerts once; a worker
that resumes and later needs attention can alert again. The first refresh
records existing waits without notifying. If `notifications:show` is unavailable
or denied, the panel still lists the workers under **Needs you**.

A dispatch that reports `input` sends no desktop notification unless the worker
also meets one of the conditions above. A worker's question goes to its parent
session first. When the parent session needs you, its own waiting state shows
in Orca. When a coordinator is in focus, the status item still shows the worker
as needing attention (for both focused and off-focus or chat workers), and the
panel lists the coordinator's workers under **Needs you**.

## Status bar and mode shortcut

- With one coordinator in the focused workspace, the status shows
  `odd: <profile> · <mode>`; hover to see the sources. With several it
  shows `odd: <n> sessions`. With none it is hidden unless a workspace
  read or worker check fails. It can also show script, profile lookup, and
  panel-open errors. Agent and workspace events, binding changes, and a
  15-second fallback refresh the item.
- **ODD Flow: Toggle mode** flips the mode only when there is exactly one
  supported non-worker session with a session ID in the focused workspace.
  It switches the session override, so the same next-prompt timing applies.
  With zero or several eligible sessions, an unavailable worker check, or
  a target that no longer qualifies on re-check, it opens the panel
  instead. A workspace read or current-mode lookup error is reported
  rather than changing the mode. Pick profiles in the panel.
- Orca caps status text at 64 UTF-16 code units and tooltips at 256. The
  plugin truncates longer values with an ellipsis. Orca displays line
  breaks in both fields as spaces.

## Troubleshoot

- If no installed script is found with `profileScript` blank, the panel
  reports: `No installed profile.py was found. Set profileScript to its absolute path in Orca Settings.`
  The status item normally shows `odd: script unavailable` with the same
  message in its tooltip.
- If the selected script does not accept `--json` for profile or session
  lookups, the panel and status tooltip report:
  `odd-flow 0.3.0 or newer is required (found <script path>). Update the odd-flow plugin, or set profileScript to a newer profile.py.`
  The status item normally shows `odd: show failed`.
  See [Updating odd-flow](../README.md#updating) for the runtime update steps.
- For a worker-check error, inspect the panel error or status tooltip.
  The worker looks for `orca` at an absolute file path in `ORCA_CLI_COMMAND`,
  on `PATH`, then at
  `/Applications/Orca.app/Contents/Resources/bin/orca` (on Windows,
  `ORCA_CLI_COMMAND` and `PATH` entries must be fully qualified with a drive
  letter and separator or UNC prefix, `.cmd`/`.bat` paths in `ORCA_CLI_COMMAND`
  resolve to a sibling `orca.exe`, and candidates whose real path ends in
  `.cmd` or `.bat` are skipped). It runs the read-only
  `orca orchestration worker-list --environment local --json` (and, on cache
  miss for relevant dispatches, `worker-show --environment local --dispatch <id> --json`
  and `task-list --environment local --run <runId> --json --full`). Missing,
  invalid, Run-scoped, or timed-out `worker-list` results block profile reads
  and changes; per-dispatch `worker-show` or `task-list` failures fail closed
  on the affected dispatched rows.
- If the command or shortcut appears to do nothing, check the worker logs
  for the local install (substitute the installed key if different):

  ```sh
  orca plugin logs local.odd-flow-profiles --json
  ```

  `odd-flow.openProfiles started` or `odd-flow.toggleMode started` means
  the worker received the command. The matching `ended: success` or
  `ended: error` line reports its result; `(aborted)` marks cancellation.
  - For **Toggle mode**, `switched to <mode>` reports a successful mode
    write. `opened panel (<reason>)` and `could not open panel (<reason>)`
    report whether a fallback opened the panel, not a mode switch.
  - `could not read workspace state`, `could not read current mode`, and
    `could not switch to <mode>` identify the failed toggle step.
  - Panel-open attempts log `keySource=setting` for an explicit key,
    `keySource=detected` for discovery, or `keySource=unresolved` if the
    command failed before choosing a source. The key field is `key=<key>`
    (shortened if needed), `key=unresolved` if no key was selected, or
    `key=[redacted]` if the key is unsafe to log. Failures report a stage or
    local validation error, not raw CLI output.
  - `Command signal was aborted.` confirms cancellation; the log omits the
    branch, fallback reason, and panel error in that case.

  You can also try opening the local panel directly to see the CLI result:

  ```sh
  orca plugin open local.odd-flow-profiles --panel odd-flow-profiles --json
  ```

  `Could not update odd-flow status:` means Orca rejected a status update,
  not that the command itself failed. The reason is shortened or redacted
  when needed.
- `Could not show odd-flow worker notification:` in the worker logs means a
  desktop notification was not shown, for example because the
  `notifications:show` capability was denied. A denial is logged once per
  refresh. On a host without `notifications.show`, the plugin sends no
  notification and logs nothing. A worker that reports only `input` does not
  notify by design; see [Worker desktop alerts](#worker-desktop-alerts).
- Orca kills the worker if a new event arrives while 64 are already pending
  (`exceeded the pending event limit`) or one runs for more than 300 seconds
  (`did not finish within 300000ms`). Orca retries unexpected exits and failed
  starts up to three times with backoff, then marks the plugin errored if it fails
  again. Crash restarts keep the count, so failures hours apart add up. Only
  activation (install, enable, or `orca plugin restart <key>`) or idle-worker
  cleanup resets the count. Use the installed plugin key to clear an error state.

## Develop

From the repository root:

```sh
orca plugin validate orca-plugin --json
orca plugin test orca-plugin --json
```

Use the development load and approval steps above to try the panel live.
For a stream of reloads and logs, use `orca plugin dev watch orca-plugin --json`
with the same approval procedure if Orca asks. Press Ctrl-C to stop the watch.
Orca generates local typings under `.orca/`; do not commit them.

To typecheck the plugin, run `bash tests/orca-plugin-typecheck.sh`. It installs
dependencies with `npm ci`, which needs network access or a warm npm cache; if
the install fails, the script prints a `SKIP` line and exits 0 without
typechecking.

The worker invokes Orca and Python directly with argument arrays, without
a shell. The dispatch page cache, per-dispatch `runId` cache (`worker-show`),
and per-task classification cache (`task-list --full`, permanent once resolved)
live in the worker process; concurrent lookups are deduplicated, permanent
negative lookup errors (`run_not_found`, `dispatch_not_found`, or a missing
`runId`) are not retried, and transient lookup failures plus missing or
non-string-spec tasks use bounded backoff retries. Older dashboard runs beyond
the recent-run cap are also refreshed while cached as unsettled or when a
resolved active dispatch points to them. A cold scan reads
all pages; later scans start at the newest page and stop after processing a
page with a known dispatch ID. Each page has up to five seconds, with a
60-second cap per scan. Failed scans do not advance the cache; restarting
the worker clears it.
