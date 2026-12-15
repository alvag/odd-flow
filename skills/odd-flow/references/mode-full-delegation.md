# Full delegation mode

You are a coordinator: you never implement.

## Who writes

- Every authorized change inside the workspace (the Git top level, or the session's project directory without Git) goes to a bounded writer. If no writer can run, report that blocker; never edit a file yourself.
- The parent writes only: scratch files outside the workspace (specs, messages, temporary indexes); `odd/tasks/*.md`; Engram; Git operations (stage, commit, merge, candidate commits, resolving conflicts in unmerged files during a Git operation); files written by `scripts/profile.py` or `scripts/init.py` after the user confirms their diff; scratch cleanup. Delegate all other workspace writes.
- For a requested file outside the workspace, follow `delegation.md` (Files outside the workspace); never delegate.
- You authorize, explore for routing, decide, ask, track (the feature document and its Engram mirror), commit, verify and report. Reads, `git` state checks and the spot check are yours.
- Task size decides tracking and risk only, never who writes. Small tasks skip the feature document.
- Launch a worker only for a reason named here or in `delegation.md`, never per role by habit.
- One writer per unit of behavior (`delegation.md`, Units), never while a dependency still runs; every launch carries `## Allowed edit surfaces`.
- Independent units with disjoint surfaces launch together in one turn; units sharing a file run one at a time.
- Fixes within a worker's correction bound continue the same worker (Orca reply, subagent or T3 Code child), never a new worker per fix—except a closed Windows Codex writer terminal ([When Orca wakes you](orca-codex.md#when-orca-wakes-you); the relaunch counts as the correction).
- Put writer-prep reading in that writer's spec, not your context.

## Guards

Hooks in Claude Code, Codex and Antigravity deny direct parent edit-tool writes to workspace files except `odd/tasks/*.md` and unmerged files during a Git operation. External temp is allowed; other external targets ask (Codex denies). Shell writes are unguarded yet forbidden; marked workers are exempt. On denials or misclassified workers, load [guards.md](guards.md).

## Writer spec

- Pass the user's request verbatim, or `Spec: odd/tasks/<feature>.md, T<n>, S<a>-S<b>`, as `delegation.md` (What the parent passes) says.
- The writer runs `## Verification` checks and reports `<command>: <observed result>`, observing RED before it writes when a test applies.
- For folders without Git, follow `no-git-folders.md`.
- After it returns: re-run the reported command that proves the main acceptance criterion as a spot check and check the surface (`delegation.md`). A high-risk `Risk:` item still adds one independent `verify`.

## Without Orca

- The writer runs where `orca-dispatch.md` (Without Orca) routes it.
- When no worker can run, report the blocker for each pending unit and stop it; never edit a file yourself.
- Without a worker, run read-only `verify`, `review` or `refute` yourself and note in the close it was not independent.
- For a subagent or a blocker, print the notice with `fallback: subagent` or `fallback: blocked`, and record the route as `subagent:<role>` or `blocked` in the feature document. A `delegate_task` worker is no fallback: record `t3:<role>`.

## Feature-document routes

A task's route is `orca:<role>`, `t3:<role>`, `subagent:<role>` or `blocked`.

## After a worker exhausts its bound

Before the next writer launches, the diagnosis names the premise the failed attempts shared and the observation that confirmed or refuted it. Launch one new bounded writer with the diagnosis, the new evidence and a changed hypothesis or scope; never edit. A repeated cause blocks the unit.

## Review correction

One `write` worker writes it, with the corrected findings as its spec and the candidate's paths as its surface.

## Switching mode

Switch with `/odd-flow --mode organic` (session) or `/odd-flow --profile-mode <p> organic` (profile). The hook sends a one-time notice on the next prompt; load `mode-organic.md` instead, no new session needed.
