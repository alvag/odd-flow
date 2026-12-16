# /odd-flow init

Fallback for runtimes without the plugin's SessionStart hook; never install where the hook already injects the block. Writes `assets/core-block.md` or `assets/core-block-full-delegation.md`, per the resolved mode (`profile.py mode --json`) or `--mode organic|full-delegation`, into the agent's global instructions file.

| Runtime | File |
|---|---|
| Claude Code | `$CLAUDE_CONFIG_DIR/CLAUDE.md` (default `~/.claude/CLAUDE.md`) |
| Codex | `$CODEX_HOME/AGENTS.md` (default `~/.codex/AGENTS.md`) |
| Antigravity | `~/.gemini/GEMINI.md` (shared with Gemini CLI; unconfirmed that `agy` reads it) |

The runtime is detected from the session variables; pass `--runtime` or `--target` to override.

## Steps

1. Run `python3 <skill-dir>/scripts/init.py plan` (add `--runtime <name>` when the user names another runtime).
2. Show the user the target file, mode line, any installed-mode line or warning, and the diff exactly as printed.
3. Wait for an explicit yes. Then run the apply command the plan printed, with its `--mode` and any `--runtime` or `--target`. On Windows, run the printed line for your shell (bash for Claude Code in Git Bash; PowerShell for Codex and Orca terminals). Report the backup path it prints.
4. To uninstall, run `init.py remove` with the same runtime or target arguments, without `--mode`.

The installed block is static: re-run init after a lasting mode change (`/odd-flow --profile-mode`, or a new default profile with another mode), not after session-only `/odd-flow --profile` or `--mode`.

## Rules

- The script only changes text between `<!-- odd-flow:core -->` and `<!-- /odd-flow:core -->`. Re-running replaces the block; it never duplicates it.
- It refuses symlinked targets, unbalanced markers and multiple blocks: report the error and never hand-edit around it.
- Personal preferences outside the block belong to the user. Never move, rewrite or delete them.