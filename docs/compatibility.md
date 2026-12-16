# Compatibility

The odd-flow plugin for Claude Code, Codex, and Antigravity is versioned
separately from the ODD Flow Orca plugin. The table records specific checks,
not supported version ranges. “Verified live” applies only to the behavior
named in the evidence. “Tests only” means checks passed but no live worker
run was recorded.

| odd-flow | ODD Flow Orca plugin | Orca | Claude Code | Codex | Antigravity (agy) | Status | Evidence |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **Current checkout** 0.7.0 | 0.2.15 | 1.4.311 | not recorded | not recorded | not recorded | tests only | 2026-12-16: `orca plugin test ./orca-plugin` passed 334 of 339 tests with 0 failures and 5 skipped (Windows-only); `orca plugin validate ./orca-plugin --json`, `bash tests/orca-plugin-typecheck.sh`, `bash tests/orca-plugin-docs-check.sh`, and `bash tests/orca-catalog-check.sh` passed. |
| 0.6.0 | 0.2.5 | 1.4.299 | 2.1.340 | not recorded | 1.5.27 | verified live | 2026-12-08, permission probes on macOS. Claude Code, headless: with `acceptEdits`, a plain `mv` in the working directory needed approval until `Bash(mv *)` was allowed; moves to or from outside it and into `.git` stayed refused. The rule also let `mv` run in manual mode, so the worker settings do not add it. Antigravity, with the installed odd-flow plugin 0.6.0: hook `deny` held on `write_file`, `run_command` and `invoke_subagent` in headless and interactive runs; `force_ask` on an outside `write_file` prompted interactively and ended as a denial headless (also denied there with the hook off). The hook is unchanged. See [Claude Code](permission-prompts.md#claude-code) and [Antigravity](permission-prompts.md#antigravity). |
| 0.6.0 | not needed | not needed | 2.1.341 | 0.175.0 | 1.5.27 | verified live | 2026-12-09, T3 Code 0.1.15, unreleased checkout at `4ee7061`. Live probes showed that T3 Code adds text before and after the task it sends to a child, and that Antigravity reaches `delegate_task` through `call_mcp_tool`. With the three CLIs against a local mock model, the writer launch check denied `delegate_task` briefs with missing or invalid surfaces, with the real Codex CLI hook receiving `mcp__t3_code_direct__delegate_task`. `bash tests/run.sh` reported 48 passed, 0 failed, 2 skipped (Windows only). Live run on 2026-12-09 in T3 Code: Claude and Antigravity coordinators were denied their own edit and a writer brief without surfaces; Claude launched Antigravity and Codex writers, Antigravity launched a Codex writer, and Codex launched a Claude writer through `delegate_task`; each writer created its file, and Claude, Codex, and Antigravity writer sessions were marked as workers. Limits: in Codex, the two coordinator denials were not attempted live in T3 Code (the model declined to try), and after the update, Codex ran no odd-flow hook until the changed hooks were approved with `/hooks`; Windows was not tested. |
| 0.6.0 | 0.2.5 | 1.4.299 | not recorded | not recorded | 1.5.26 | verified live | 2026-12-08, live interrupt probes with Antigravity terminal workers on macOS (Windows not probed): `orca orchestration send --environment local --interrupt` to a busy Antigravity worker started via `worker-start` and to one in a `pane.py` pane both returned `interrupt: "stop requested"` (alongside a queued-delivery warning), stopped the active turn mid-loop, kept the worker alive, and delivered the queued mail as its next turn (within 2-3s, waking `orca orchestration check`). Sending `--interrupt` while the `pane.py` worker waited at a permission prompt returned `interrupt: "not available for this agent (delivered as normal mail)"` and held delivery. `worker-stop` on the `pane.py` pane answered `stop_unknown` and required `orca terminal close`. |
| 0.6.0 | 0.2.5 | 1.4.295 | 2.1.337 | 0.174.0 | 1.5.25 | verified live | 2026-12-07: `orca plugin validate orca-plugin --json` reported valid. `orca plugin test orca-plugin` passed 286 tests with 0 failures and skipped 5 tests. `bash tests/orca-plugin-typecheck.sh` and `bash tests/orca-plugin-docs-check.sh` passed. 2026-12-07, live mail probes with Claude Code, Codex, and Antigravity terminal workers on macOS: `worker-stop` of a Codex worker with unread mail sent the coordinator “Mail did not reach the stopped worker”, and closing an Antigravity worker's terminal sent “Mail did not reach the ended worker”. `send --delivery immediate` failed with `recipient_busy` (hold `busy`, or `detached` before the first turn) and, to a completed or stopped dispatch, with `dispatch_inactive`. An Antigravity worker with queued mail that failed to start produced only “Worker never became ready”, with no separate mail bounce. A queued status send to an ended dispatch reopened it in a new Orca terminal. `send --interrupt` to a busy Claude Code terminal worker was delivered as normal mail. `worker-stop` on a `pane.py` pane answered `stop_unknown` and left the worker running. `recipient_unreachable` was not reproduced. |
| 0.5.0 | 0.2.2 | 1.4.284 | 2.1.332 | 0.172.0 | 1.5.20 | verified live | 2026-11-30, installed code at `bfff307`: `/odd-flow check` reported Claude Code, Codex, Antigravity, and the ODD Flow Orca plugin 0.2.2 in sync. Claude Code, Codex (through `scripts/codex-worker.sh`), and Antigravity write workers dispatched through Orca each created a file in the worktree with their file-edit tool and reported `worker_done`. The ODD Flow Orca plugin appended the tokened `odd-flow-worker: write` marker, the prompt hook removed each token record on first use and recorded each session as a worker, and the parent edit guard allowed each worker's edit and denied the parent's own `Write`. Antigravity asked to trust the new worktree before its first prompt. Native `worker-start --agent codex` returned and its worker started, but its first `orca orchestration send` from the Codex sandbox failed with `runtime_access_denied`; the report arrived only after the worker retried it as an escalated command, which completed with no human prompt answered. Codex workers still start through `scripts/codex-worker.sh`. `orca plugin test orca-plugin` passed 235 tests with 0 failures and skipped 20 Windows-only tests. `bash tests/run.sh` reported 37 passed, 0 failed. |
| 0.5.0 | 0.2.2 | 1.4.278 | 2.1.332 | 0.172.0 | 1.5.18 | tests only | 2026-11-26: installed CLI versions from `orca --version`, `claude --version`, `codex --version`, and `agy --version`. `orca plugin validate orca-plugin --json` reported valid. `orca plugin test orca-plugin --json` passed 159/159. `bash tests/orca-plugin-typecheck.sh`, `bash tests/orca-plugin-docs-check.sh`, and `bash tests/version-check.sh` passed. `bash tests/run.sh` reported 25 passed, 0 failed. `bash tests/orca-catalog-check.sh` and `orca plugin validate orca-catalog.json --json` passed. |
| 0.5.0 | 0.2.1 | 1.4.278 | not recorded | not recorded | not recorded | tests only | 2026-11-26: Published through `orca-catalog.json` from release commit `7a75e48` (`contentHash` starts with `e39e292fd9a2`); not yet installed live. The catalog entry matched the clean-clone output. `bash tests/orca-catalog-check.sh` passed with no NOTE, and `bash tests/orca-catalog-paths-check.sh` passed. `orca plugin validate orca-catalog.json --json` and `orca plugin validate orca-plugin --json` reported valid. `orca plugin test orca-plugin` exited 0 and reported 159 tests, 159 pass, 0 fail. `bash tests/orca-plugin-typecheck.sh`, `bash tests/orca-plugin-docs-check.sh`, and `bash tests/version-check.sh` passed. `bash tests/run.sh` exited 0 and reported “Summary: 25 passed, 0 failed”. |
| 0.4.0 | 0.2.0 | 1.4.278 | not recorded | not recorded | not recorded | verified live | 2026-11-26, after merging `273b1b3`: `orca plugin catalog add alvag/odd-flow` and `orca plugin install alvag.odd-flow-profiles` succeeded after approval. The install used release commit `6e12f88` and the catalog's `contentHash`. The plugin ran with 0 restarts and no log errors, and the panel opened and showed the session, profile, and mode. `orca plugin update alvag.odd-flow-profiles` reported up to date. Uninstall and `orca plugin catalog rm` succeeded, and the tester returned to the folder install ([live check, issue #8](https://github.com/alvag/odd-flow/issues/8)). Not exercised: auto-update to a newer release (none existed) or the Settings toggle for manual updates. |
| 0.4.0 | 0.1.0 | 1.4.278 | 2.1.332 | 0.172.0 | 1.5.17 | verified live | 2026-11-26, installed code at `9801950`: Claude Code, Codex, and Antigravity write workers dispatched through Orca reported `worker_done`; the ODD Flow Orca plugin appended the tokened marker, the prompt hook removed each token record on first use and recorded each session as a worker, and the parent edit guard allowed each worker's edit and denied the parent. Native `worker-start --agent codex` returned, but its worker could not reach Orca from the Codex sandbox (`runtime_access_denied`), so Codex workers still start through `scripts/codex-worker.sh`. `/odd-flow check` reported in sync; `orca plugin test orca-plugin` passed 140/140. |
| 0.4.0 | 0.1.0 | 1.4.274 | not recorded | not recorded | 1.5.17 | verified live | 2026-11-25, installed code at `04130c5`: the worker prompt hook ran live with Claude Code, Codex, and Antigravity workers. The [parent edit guard reference](../skills/odd-flow/references/guards.md#parent-edit-guard) names the Antigravity and Orca versions for live worker marking. |
| 0.3.0 | 0.1.0 | not recorded | not recorded | not recorded | not recorded | verified live | 2026-11-25: the live panel found the installed Claude Code copy of odd-flow with no `profileScript` override. The ODD Flow Orca plugin shipped in this release (`6167aea`, `8a7c4d7`). |
| 0.2.0 | not shipped | not recorded | not recorded | not recorded | 1.5.16 | verified live | 2026-11-24, `edcf3e0`: [Antigravity parent edit guard and first-line worker role](../README.md#install-antigravity) checked live in Orca. |
| 0.1.0 | not shipped | not recorded | not recorded | 0.171.0 | not recorded | verified live | 2026-11-23: [Codex install refresh and live hooks](../README.md#install-codex). 2026-11-24, `bc59916`: [Claude Code install](../README.md#install-claude-code) and [Codex install](../README.md#install-codex) checked. |
| not recorded | not needed | not installed | not recorded | not recorded | not recorded | not verified | Documented [native subagent fallback](../skills/odd-flow/references/orca-dispatch.md#without-orca); no versioned live check of this setup recorded here. |
| not recorded | not installed | not recorded | not recorded | not recorded | not recorded | not verified | Documented [worker prompt fallback](../skills/odd-flow/references/guards.md#worker-prompt-context); no versioned live check of this setup recorded here. |
| not recorded | not needed | not needed | not recorded | not installed | not installed | not verified | Documented [profile defaults](../skills/odd-flow/references/profiles.md#format) let a Claude Code session use Claude Code for every role; no versioned live check of this setup recorded here. |

ODD Flow Orca plugin 0.1.0 covered different code in different odd-flow
releases. It first shipped with odd-flow 0.3.0 (`6167aea`, `8a7c4d7`).
It gained the worker prompt hook in odd-flow 0.4.0 (`699b0ec`, `a471ef7`).
The code changed again (for example, `4f471f3`) without a plugin version
bump, so compare the shipped files when checking a 0.1.0 install. ODD Flow
Orca plugin 0.2.0 is the first version published through the catalog and
identifies the plugin code at its catalog release commit.

The `0.1.0-draft` value in [SKILL.md](../skills/odd-flow/SKILL.md) is skill
metadata, not an odd-flow or ODD Flow Orca plugin release version.

## Publishing an ODD Flow Orca plugin release

1. Bump the version in `orca-plugin/orca-plugin.json` and commit the final
   `orca-plugin/` folder.
2. Check out that commit in a clean clone. Run
   `orca plugin release-entry <clone>/orca-plugin --json`.
3. Copy the output's `entry` object to the front of `releases` in
   `orca-catalog.json`, keeping previous releases after it, and commit the
   catalog. The plugin commit must remain an ancestor of the catalog on `main`.

`bash tests/orca-catalog-check.sh` prints one notice and passes when the
working tree's `orca-plugin/` folder differs from the newest release. A higher
manifest version without an entry also gives a notice: the procedure commits
the version bump first, so that intermediate commit should still pass.

The check still fails for an invalid catalog shape, plugin ID or source;
malformed, repeated, or out-of-order release versions (releases must be listed
newest first); missing release commits, commits that are not ancestors of HEAD,
or release versions that do not match their committed manifests; and an invalid
working-tree manifest version or one lower than the newest release. Versions
must follow SemVer 2.0.0, including optional prerelease and build metadata. A
final release ranks above its prereleases; build metadata does not affect
precedence. Releases with equal precedence count as duplicates. When Orca is on
PATH, the check also fails if Orca rejects the catalog or regenerates a
different newest entry for its commit.

## Without optional components

- **Without Orca:** Delegated roles run as native subagents of the current
  runtime. See [Without Orca](../skills/odd-flow/references/orca-dispatch.md#without-orca).
- **In T3 Code, without Orca or `hc`:** Roles on another agent run through T3
  Code's `delegate_task`; the rest stay native subagents. See
  [T3 Code dispatch](../skills/odd-flow/references/t3-dispatch.md).
- **Without the ODD Flow Orca plugin:** The odd-flow prompt hook identifies
  workers by the recognized Orca preamble or a first-line `# Role:` header.
  See [Worker prompt context](../skills/odd-flow/references/guards.md#worker-prompt-context).
- **Without Codex or Antigravity:** Start in Claude Code and use a Claude-only
  profile with no role assigned to Codex or Antigravity. Roles omitted from
  the profile use the current agent, so they also use Claude Code.
  See [Profiles](../skills/odd-flow/references/profiles.md#format).
