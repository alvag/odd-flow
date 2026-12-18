# Profiles

A profile maps roles to an Orca agent, model and effort in `~/.config/odd-flow/profiles.json`, shared across runtimes (override directory with `ODD_FLOW_HOME`).

Template: `assets/profiles.example.json`. The user may edit the file by hand; the skill writes it only when asked, and only through `scripts/profile.py`.

## Format

```json
{
  "default": "A",
  "profiles": {
    "A": {
      "write":  { "agent": "claude", "model": "claude-sonnet-5-5", "effort": "medium" },
      "verify": { "agent": "codex",  "model": "gpt-6.2-sol",       "effort": "high",
                  "fallback": { "model": "gpt-6.2-astra", "effort": "high" } }
    }
  },
  "workflow": {
    "A": { "orchestratorMode": "full-delegation" }
  }
}
```

- Roles: `explore`, `write`, `verify`, `review`, `refute`, plus optional `advise` (no fallback when absent; `resolve advise` exits 0 with `configured: false`). `review-<lens>` (`risk`, `resilience`, `readability`, `reliability`) overrides `review` per lens; `review-second` (dual review) falls back to `review`.
- Every field is optional. `effort` requires `model`.
- A role may carry an optional `fallback` (`agent`, `model`, `effort`; at least `agent` or `model`; `effort` requires `model`; no nested `fallback`). An omitted `agent` inherits the primary's resolved agent; `model` and `effort` never inherit. An absent `review-<lens>` or `review-second` inherits `review` whole, `fallback` included; an explicit entry without `fallback` has none.
- A fallback equal to the primary's agent and model is unusable. For `verify`, `review*` and `refute` it is also unusable when it matches the writer's agent and model, when the same agent has either model unset, or when the writer's agent is unknown.
- `resolve <role>` adds a `fallback` summary (with `usable` and, if not, `reason`); `resolve <role> --fallback` returns the fallback's launch fields, `used_fallback` and `primary`, and exits 2 when none is configured or usable. `resolve <role> --terminal` builds the terminal launcher even in an Orca chat and exits 2 when the role has none. `check` also checks fallback agents and warns on unusable fallbacks.
- When a profile is selected (or `--author <agent>[/<model>]` is passed), `resolve` and `show` emit a non-blocking `independence_warning` (`warning:` in text, exit 0; plus top-level `independence_warnings` in `show --json` for configured `review-*` overrides that warn) if `verify`, `review*` or `refute` matches the writer (`write`, or `--author` when `write` ran on fallback or the parent wrote inline); `--author` also governs `--fallback` independence.
- Any non-optional role missing from the profile (or all when no file exists) uses the current session's agent with its own configured model (no `--model`/`--effort`); optional `advise` has no fallback.

## Orchestrator mode

Each profile's parent mode is `organic` (default, `mode-organic.md`) or `full-delegation` (`mode-full-delegation.md`), set in the top-level `workflow` map because profile keys are roles only. A `workflow` entry for an undefined profile, an unknown field or an unknown mode makes the file invalid.

`profile.py` resolves the mode on every call, in this order:

1. `ODD_ORCHESTRATOR_MODE` (`organic` or `full-delegation`; any other value is an error).
2. Session mode from `/odd-flow --mode <m>` (`profile.py session-mode`).
3. The selected profile's `workflow` entry.
4. `organic`.

`show`, `use`, `session-mode` and `mode` print `mode: <mode> (<source>); rules: references/mode-<mode>.md`; `list` shows each profile's saved mode. `use` drops a session mode, so the bound profile's mode applies; `clear` removes binding and session mode. `list` and `show` accept `--json` (read-only; a profile error goes to stderr with exit status 2).

When `T3CODE_THREAD_ID` holds a valid thread id and neither Orca nor `hc` is active, `show` adds a `t3:` line, and `show --json` and `resolve --json` add `t3_thread`. `resolve --json` also adds `t3_target`, the `target` for T3 Code's `delegate_task` (`driverKind`, plus `model` and `options` when the profile sets a model and an effort), if the role's agent is Claude, Codex or Antigravity and is not the session's agent.

A switch applies from the next request, with no new session: load the mode file the latest `mode:` line names.

## Which profile applies

`profile.py` resolves it again on every call, in this order:

1. Session binding written by `/odd-flow --profile <p>`.
2. `ODD_PROFILE` in the environment.
3. `default` in the file.
4. None: every role uses the current agent and its own model.

The session binding is keyed by the first variable present: `CLAUDE_CODE_SESSION_ID`, `CODEX_THREAD_ID`, `CODEX_SESSION_ID`, `ANTIGRAVITY_CONVERSATION_ID`, `ORCA_PANE_KEY` (any agent in an Orca pane; binds the pane, not the conversation). When ids of two runtimes are present (one launched from the other's shell), the nearest runtime ancestor process wins; on Windows, or with no such process, the order above. With none present, `use` fails; pass `ODD_PROFILE` at launch instead.

## Commands

| User says | Do |
|---|---|
| `/odd-flow --profile B` | `profile.py use B`; report the bound line and the `mode:` line, and load the mode file it names |
| `/odd-flow --profile-default B` | `profile.py default B` (dry run), show its diff, ask to confirm; on yes, `profile.py default B --yes` |
| `/odd-flow --profiles` | `profile.py list` and `show`; then ask one question: which profile, for this session (`use`), as default (the `--profile-default` flow), or neither |
| `/odd-flow --create-profile B` | the creation flow below |
| `/odd-flow --mode full-delegation` | `profile.py session-mode full-delegation`; report its lines and load the mode file it names. Session only; the file is untouched |
| `/odd-flow --profile-mode B full-delegation` | `profile.py set-mode B full-delegation` (dry run), show its diff, ask to confirm; on yes, add `--yes`, run `profile.py mode` and load the mode file it names |
| "back to the default profile" | `profile.py clear` |
| check agents (Orca or PATH) and host readiness | `profile.py check` |
| remove old session bindings, prompt-hook, and mode-notice records | `profile.py prune --days 30` |

- `prune` removes session bindings and plugin-data hook records older than 30 days by default (file modification time); SessionStart also prunes them automatically.
- A resumed pruned session uses the default profile and mode unless another override applies.
- If cleanup prunes a coordinator's prompt-hook record, the next prompt marks the session as a worker if it starts with an Orca dispatch preamble or a first-line `# Role:` header, or has a valid worker token marker on any line; in full delegation that session is then exempt from the parent edit guard and receives the worker reminder.

A bare profile name (`/odd-flow B`) is not a command: ask whether the user meant `--profile B`.

In Claude Code the plugin skill is invoked as `/odd-flow:odd-flow <command>`; if a plain `/odd-flow <command>` reaches you as text, treat it as the matching command.

## Creating a profile

1. Run `profile.py discover --json` (uses Orca, or falls back to `PATH` CLIs and local metadata when Orca is unavailable, labeled by `"discovery"`). Use only reported agents and models; flag `verified: false` models as suggestions. Agents without listed models use their own configured model (omit `model`/`effort`). For a model whose `efforts` is empty, omit `effort`.
2. Ask one question per role in order (`explore`, `write`, `verify`, `review`, `refute`), listing discovered agent/model/effort options with one recommended: `explore` fast/low-cost (low/medium effort); `write` capable mid-cost (medium); `verify`, `review`, `refute` strongest (high). Prefer a `verify` agent that differs from `write`, so the verifier is independent. Offer `advise`, `review-<lens>`, and `review-second` only if asked; recommend `review-second` on a different agent or model than `review`.
3. Never write a model the discovery did not list without saying it is unverified. Before saving, show the accepted roles in one table.
4. Write the accepted roles with the file tool to a scratch file outside the worktree, as a JSON object of role -> `{ "agent", "model", "effort" }`.
5. Run `profile.py save B --roles-file <file>` (dry run) and show the diff. If the profile exists, ask before adding `--replace`.
6. On confirmation, run the same command with `--yes`.
7. Ask the orchestrator mode last, `organic` (recommended, the default) or `full-delegation`, with one line on each. For `full-delegation`, run `profile.py set-mode B full-delegation` (dry run), show the diff, and on confirmation add `--yes`.
8. Offer `--profile B` for this session or `--profile-default B`.

## Errors

- Unknown profile name, invalid file, unknown mode, or `effort` without `model`: the script exits non-zero. Report the message and stop; never fall back to another profile silently.
- For a large task, also write `Profile: <name>` in the feature document header, and run `use <name>` again when the feature resumes in a new session.
