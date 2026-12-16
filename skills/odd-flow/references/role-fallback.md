# Role fallback

Load when a primary launch fails for model availability and the role has a `fallback` in the profile. A role fallback is distinct from the Without Orca subagent fallback, from `review-second` falling back to `review`, and from an absent `advise`.

It behaves the same when a person opens the session by hand, and it never assumes a role runs on a given agent or model: the profile decides.

## When it applies

Only when the primary launch fails before any work starts, for one of three reasons:

1. The agent does not know the model.
2. No access or entitlement to the model.
3. A usage, rate or quota limit is reached before work begins.

Classify by an explicit availability error, never by exit code alone. Unknown-model signals were observed live; access and usage limits usually fail on turn 1, before work.

Before any work: a writer's `git status --porcelain` (or [shadow `surface.py changed --ignored`](no-git-folders.md#shadow-snapshots)) shows no edits from the failed attempt; a read-only role produced no report or partial work. If edits already exist, never re-run silently on the fallback: report under hard rule 3.

Signals per path:

- Orca `worker-start` (terminal or chat): a non-zero exit with `providerRejected`, `modelUnavailable` or an unknown model (such as `failedStage: "dispatch_input"`), or `state: "ready"` followed at once by a turn-1 escalation (`turnOutcome: "failure"`, `failureKind: "modelUnavailable"` or `"providerRejected"`, or an access or usage-limit error).
- Orca split or tab (`pane.py`): the CLI exits before `tui-idle` or fails on turn 1, and `ORCA terminal read --screen` shows an availability error (`invalid model selection`, `There's an issue with the selected model`, `The model ... does not exist`, no access, usage limit).
- `hc` (`hc_worker.py`): `hc wait` returns `reason: "exit"` or `status: "error"` with no `report_file`, and `hc read` shows an availability error.
- T3 Code (`delegate_task`): a synchronous provider or model rejection, or a child-thread turn-1 availability failure before work.
- Without Orca (native subagent): the subagent tool rejects the primary model for an availability reason before work.

Never role fallback: config or install errors (`agent_unconfigured`, `invalid_argument` such as unsupported effort), auth or login failures, Orca, hc or T3 outages (use Without Orca), network or VPN failures, trust, hook or permission prompts, spec or surface guard denials, and failures or refusals after work began. Report an unrecognized error under hard rule 3 without fallback.

## Policy

- Reactive and per launch: no switching from usage readings. Every new launch tries the primary first; a correction continues the existing fallback worker.
- One attempt: run `python3 <skill-dir>/scripts/profile.py resolve <role> --fallback --json` once. If none is configured, it is unusable, or the fallback launch also fails, report role, profile, primary error and fallback error under hard rule 3.
- Independence: for `verify`, `review` (every lens and `review-second`) and `refute`, never use a fallback matching the writer's agent and model, or the same agent when either model is unset. `--fallback` checks this against `write` in the profile; if `write` ran on its role fallback, or the parent wrote inline in organic mode, check against that actual author's agent and model instead: pass `--author <agent>[/<model>]` to `resolve <role> --fallback` and to the `pane.py` or `hc_worker.py` fallback launch (`--author` replaces `write` in this check), and report instead on a match. In dual review, if a fallback leaves `review` and `review-second` on one model, say so in the close ([review.md](review.md)).

## Clean up, then launch once

- Orca (`worker-start` or `pane.py`): every role-fallback relaunch first cleans up the failed attempt: `worker-stop` if the dispatch stayed open, `worker-release` for any residual terminal or session, and `ORCA terminal close --terminal <handle>` if a pane or tab opened. Then re-run placement for the fallback with `pane.py open --spec-file <spec> --title "<title>" [--role <role>] --fallback [--author <agent>[/<model>]] --json` (except in folders without Git) and follow `handle` versus `worker-start` as usual, reusing `--task <taskId>` when a task already exists. Never skip `pane.py` or run `worker-start --agent codex` on Windows when the fallback switches agents.
- `hc`: `hc_worker.py release <terminal>`, a fresh `report_file`, then `hc_worker.py launch ... --fallback [--author <agent>[/<model>]] --json` (or `"fallback": true` and optional `"author"` (same `<agent>[/<model>]` string; requires `"fallback": true`) in the batch manifest).
- T3 Code: rebuild the spec with a fresh `--worker-token` (`spec.py build ... --worker-token`) and route from `resolve <role> --fallback --json`: `t3_target` goes to `delegate_task` as `t3:<role>`; without it, route to a native subagent as `subagent:<role>` only when the fallback's agent matches the session agent, the tool accepts its model and effort, and the effective target still satisfies writer independence; if the fallback agent has no T3 driver or would violate independence, report under hard rule 3.
- Without Orca (native subagent): retry once on the session agent with the fallback's model and effort when its agent matches and the tool accepts them; otherwise report under hard rule 3.

## Never silent

- Print the `notice` line of `resolve <role> --fallback` (hard rule 2).
- Record the route as `<route> (role fallback: <primary> -> <fallback>)` in the feature document `Route` column; for a small task without one, in the close under `What was verified`.
