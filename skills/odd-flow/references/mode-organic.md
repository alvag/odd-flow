# Organic mode

## Who writes

- Work inline by default. Launch a worker only when a trigger in this file or in `delegation.md` names its reason; never one worker per role by habit.
- No trigger holds by default. When in doubt, work inline. Each trigger is mandatory only when its condition truly holds; record the reason in one line before launching.
- Never delegate for size, file count, a large task alone, or price. Units of ~100 changed lines or less run inline.
- Small path: inline; no write workers (other triggers in `delegation.md` still apply). This and the ~100-line rule win over `Writer: context`.
- The parent writes a file outside the workspace only after the user names it and confirms the exact diff (see `delegation.md`, Files outside the workspace).

## Writing code

- When a change could break an existing guarantee, identify what establishes it (a caller, documented behavior, an invariant, a reproduced fault or a safety boundary) and reuse the rule that already enforces it.
- Test-first when a runnable deterministic test and a clear expected outcome exist: RED, GREEN with the minimum change, refactor. One RED test per requested rule; one preservation test per existing command or option the change touches; no other cases except the smallest regression test for an at-risk guarantee with no covering test. Otherwise state the exception and run proportionate checks.
- Differential check when the diff changes shared code that an unrequested command also uses: run that command against a base copy in `mktemp -d` and against the change; compare stdout, stderr, exit code. Any unrequested difference is a regression to fix and pin.
- Before writing, state the observable evidence of done (consumer-side effect and state that must stay unchanged). Name a concrete domain-matched artifact (a live UI screenshot or user-flow check for UI changes, a golden input/output fixture for parsers and pipelines, a real loopback response or CLI output for services and CLIs); passing unit tests alone are not proof when such an artifact applies. Tests assert every observable effect through the public interface. A success signal alone is not proof: check the effect from the consumer's side (can the intended recipient use the result?) and that rejection leaves protected state intact; if the effect cannot be observed, say what remains unverified.
- Update help text and docs when a command, option or message changes.

## Writer triggers

| Trigger | Condition | Role |
|---|---|---|
| Writer: parallel | Two or more independent units with disjoint edit surfaces, each several minutes of work (several files or ~100+ changed lines), launched together in one turn | `write`, one per unit |
| Writer: context | `scripts/context.py` reports `holds` (the parent context has reached the threshold below); delegate the next bounded unit over ~100 changed lines outside the small path | `write` |

## Measuring context

Run `python3 <skill-dir>/scripts/context.py` before the first write of each implementation unit that `Writer: context` can cover, and quote its line in the one-line reason. Never estimate the context from the conversation's length when the script reports a number.

- Measured: Claude Code, the last main-thread reply in the session transcript (input, cache creation and cache read); Codex, input tokens of the last `token_count` event in the session rollout, with the model's context window; Antigravity, the last `PLANNER_RESPONSE` in the conversation transcript (input, cache read and cache creation).
- `unknown` (a missing file, no usage yet, no session id): judge the trigger yourself and say that the number was unavailable.

The trigger threshold is `min(150000, max(1, floor(0.15 × window)))` tokens, or 150k when the model window is unknown. Set `ODD_FLOW_CONTEXT_WINDOW` to a positive integer to override the runtime window.

## Without Orca

When no worker can run (`orca-dispatch.md`, Without Orca):

- Inline otherwise: the parent runs the role itself, one unit at a time. A `verify`, `review` or `refute` run inline is not independent; say so in the close.

For a subagent or inline run, print the notice with `fallback: subagent` or `fallback: inline`, and record the route as `subagent:<role>` or `inline` in the feature document. A `delegate_task` worker is no fallback: record `t3:<role>`.

## Feature-document routes

A task's route is `inline`, `orca:<role>`, `t3:<role>` or `subagent:<role>`; a run on a role fallback appends `(role fallback: <primary> -> <fallback>)`.

## After a worker exhausts its bound

Name the cause (the diagnosis names the premise the failed attempts shared and the observation that confirmed or refuted it before the next writer launches); fix inline when small and understood, otherwise relaunch once with the diagnosis and a new hypothesis. A repeated cause blocks the unit.

## Review correction

Write it inline or with one `write` worker.

## Switching mode

The user switches with `/odd-flow --mode full-delegation` (this session only) or `/odd-flow --profile-mode <p> full-delegation` (saved in the profile). On the next prompt, the hook sends the parent a one-time notice that the previous rules no longer apply. Load `mode-full-delegation.md` instead of this file; no new session is needed.
