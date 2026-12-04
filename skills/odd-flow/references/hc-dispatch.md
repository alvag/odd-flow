# hc dispatch

Load when `profile.py show` or `resolve --json` reports `hc_terminal` and Orca is absent (`orca_terminal` is null and `orca_chat` is absent).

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
   - reads `herdr.space` and `herdr.tab` from `$HC_TERMINAL_ID` so the worker opens as a split pane in the parent's tab (falling back to a new tab in the space when `herdr.tab` is absent, or hidden when `herdr.space` is absent; `--hidden` opts out);
   - starts the resolved agent interactively with its model and effort (`--no-daemon` for Codex) and an initial `# Role: <role>` prompt pointing to `<spec-file>` and the allocated `<report-file>` outside the worktree;
   - returns JSON with `terminal` and `report_file`.
   If `hc_worker.py launch` times out or fails after invoking `hc run`, check `hc ls --all` for `<worker-name>` and release any orphan before retrying.

## Wait for completion

Run `hc wait <terminal> --json` — **one wait per tool call, never sleep or poll in a loop**.

- `reason: "timeout"` (180s check-in): check `report_file` or `hc read <terminal> --lines 40`; call `hc wait <terminal> --json` again if progress continues. After 2 consecutive 180s `timeout` check-ins with no visible screen, turn, or report progress, treat the worker as stalled: inspect with `hc read`, stop the stuck turn once with `hc interrupt <terminal>`, and apply [delegation.md](delegation.md#correction-bounds) correction bounds.
- `reason: "message"`: end the tool call to receive the incoming message, then run `hc wait <terminal> --json` again if the worker is still running.
- `status: "idle"` with `turn == 0` right after launch: inspect briefly and wait again once the worker starts its turn.
- `status: "blocked"`, `status: "error"`, or `reason: "exit"`: read `hc read <terminal> --lines 80` and follow [Blocked prompts and questions](#blocked-prompts-and-questions) and [escalation.md](escalation.md) (only user decisions reach the person).

## Blocked prompts and questions

- **Transient `agy` auth noise**: `agy` emits a transient `blocked (auth)` at startup even with valid credentials (`google-antigravity/antigravity-cli#2227`). Never escalate it; re-read with `hc read` to confirm it is starting or working and wait again.
- **Permission prompts** (`status: "blocked"` or blocked note): run `hc read <terminal> --lines 80` and classify the prompt/command using [escalation.md](escalation.md)'s "The main session settles" and "Goes to the person" lists:
  - Pre-check: right before sending `hc keys`, re-check `hc get <terminal> --json` (still `blocked`, same `turn` and `status_ms`) and abort if the state changed.
  - Person-only (trust/hooks menus, settings, outside worktree/scratch, persist/always-allow): leave unanswered and tell the person the terminal address and exact prompt.
  - In-scope: send the exact allow-once key(s) shown on screen (never always-allow/persist) via `hc keys <terminal> ...` — **never `hc send --force`**; re-read/wait to confirm cleared.
  - Out-of-scope: dismiss/deny once with the exact deny/cancel key shown on screen (e.g. `esc` or deny-once) via `hc keys <terminal> ...`, then re-read/wait; if "what to do instead" guidance is needed once idle, send plain `hc send <terminal>` (no `--force`) with a fresh per-turn `report_file` path if starting a new turn.
  - Record every answered prompt (terminal, command, allow/deny, reason) for the close report.
- **Worker questions** (`status: interaction_required` and closed `question:` options in `report_file`): workers do not run `hc` or interactive ask tools, and end their turn on writing `report_file`. Settle from the spec or user instructions per [escalation.md](escalation.md), or relay to the person if on "Goes to the person"; reply with `hc send <terminal>` carrying the answer and a fresh per-turn `report_file` path, then run `hc wait <terminal> --json`.

## Collect report and verify

- Read `report_file` directly (fallback: `hc read <terminal> --lines 100` if missing). If `status: interaction_required`, handle per [Blocked prompts and questions](#blocked-prompts-and-questions).
- Run the unchanged `worker_done` checks ([delegation.md](delegation.md), Correction bounds): check the role's Return format, spot-check the reported command that proves the main acceptance criterion, compare a writer's `git diff --name-only` against `## Allowed edit surfaces`, then update the feature document.
- Corrections within a worker's bound continue the same live worker: use a fresh per-turn report file via `hc send <terminal> ...`, then run `hc wait <terminal> --json`.

## Release and cleanup

Run `python3 <skill-dir>/scripts/hc_worker.py release <terminal> --json` to kill and remove only that child terminal. Never stop or restart the `hc` core, and never kill or remove terminals you did not start.

## Limits

- Codex runs with `--no-daemon`.
- Antigravity parent on macOS must bypass the terminal sandbox for `hc_worker.py` and `hc` commands.
- Minimum path only: single sequential worker; parallel batches, remote `--on` and Windows `hc` workers are not covered here.
- Visible-pane race: `hc keys` targets the terminal, not a prompt ID, leaving a residual race if the person answers a prompt in the visible pane.
