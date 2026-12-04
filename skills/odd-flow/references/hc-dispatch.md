# hc dispatch

Load when `profile.py show` or `resolve --json` reports `hc_terminal` and Orca is absent (`orca_terminal` and `orca_chat` are null).

## Launch one worker

1. Resolve the role:
   `python3 <skill-dir>/scripts/profile.py resolve <role> --json`
   Print its `notice`. On error, stop and report it; never guess flags or switch agent/model.
2. Write the spec body from `assets/spec-template.md` with the file tool (never heredocs) outside the worktree (e.g. `$TMPDIR/odd-flow/<session>/<task-id>.body.md`), then build the spec:
   `python3 <skill-dir>/scripts/spec.py build --role <role> --body <body-file> --out <spec-file>`
   Pass `--role review` for `review-*` roles.
3. Launch the worker (pass `--role <role>` for `review-*`; on macOS Antigravity, run outside the terminal sandbox):
   `python3 <skill-dir>/scripts/hc_worker.py launch --spec-file <spec-file> --name <worker-name> [--role <role>] --json`
   What `hc_worker.py launch` does:
   - validates writer `## Allowed edit surfaces`;
   - reads `herdr.space` from `$HC_TERMINAL_ID` to show the worker as a tab in the parent's Herdr space (falls back to hidden when absent; `--hidden` opts out);
   - starts the resolved agent interactively with its model and effort (`--no-daemon` for Codex) and an initial `# Role: <role>` prompt pointing to `<spec-file>` and the allocated `<report-file>` outside the worktree;
   - returns JSON with `terminal` and `report_file`.
   If `hc_worker.py launch` times out or fails after invoking `hc run`, check `hc ls --all` for `<worker-name>` and release any orphan before retrying.

## Wait for completion

Run `hc wait <terminal> --json` — **one wait per tool call, never sleep or poll in a loop**.

- `reason: "timeout"` (180s check-in): check whether `report_file` exists and is non-empty, or inspect with `hc read <terminal> --lines 40`; start a new `hc wait <terminal> --json` call if the worker is still working.
- `reason: "message"`: end the tool call to receive the incoming message, then run `hc wait <terminal> --json` again if the worker is still running.
- `status: "idle"` with `turn == 0` right after launch: inspect briefly and wait again once the worker starts its turn.
- `status: "blocked"`, `status: "error"`, or `reason: "exit"`: read `hc read <terminal> --lines 80` and follow [escalation.md](escalation.md) (only user decisions reach the person).

## Collect report and verify

- Read `report_file` directly (fallback: `hc read <terminal> --lines 100` if missing).
- Run the unchanged `worker_done` checks ([delegation.md](delegation.md), Correction bounds): check the role's Return format, spot-check the reported command that proves the main acceptance criterion, compare a writer's `git diff --name-only` against `## Allowed edit surfaces`, then update the feature document.
- Corrections within a worker's bound continue the same live worker: use a fresh per-turn report file via `hc send <terminal> ...`, then run `hc wait <terminal> --json`.

## Release and cleanup

Run `python3 <skill-dir>/scripts/hc_worker.py release <terminal> --json` to kill and remove only that child terminal. Never stop or restart the `hc` core, and never kill or remove terminals you did not start.

## Limits

- Codex runs with `--no-daemon`.
- Antigravity parent on macOS must bypass the terminal sandbox for `hc_worker.py` and `hc` commands.
- Minimum path only: single sequential worker; parallel batches, remote `--on` and Windows `hc` workers are not covered here.
