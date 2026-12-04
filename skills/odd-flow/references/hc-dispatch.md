# hc dispatch

Load when `profile.py show` or `resolve --json` reports `hc_terminal` and Orca is absent (`orca_terminal` is null and `orca_chat` is absent).

## Launch workers

1. Resolve role: `python3 <skill-dir>/scripts/profile.py resolve <role> --json`; print `notice`, stop on error, never guess flags or switch agent/model.
2. Write spec body from `assets/spec-template.md` with file tool (never heredocs) outside worktree (e.g. `$TMPDIR/odd-flow/<session>/<task-id>.body.md`), then `python3 <skill-dir>/scripts/spec.py build --role <role> --body <body-file> --out <spec-file>` (`--role review` for `review-*`).
3. Launch (macOS Antigravity: bypass the terminal sandbox):
   - Single: `python3 <skill-dir>/scripts/hc_worker.py launch --spec-file <spec-file> --name <worker-name> [--role <role>] --json`
   - Batch: write JSON manifest and run `python3 <skill-dir>/scripts/hc_worker.py batch --manifest <manifest.json> --json` (validates specs, live names, and disjoint writer surfaces per Git repo root—one writer batch per repo at a time).
   Both validate writer `## Allowed edit surfaces`, read `herdr.space`/`herdr.tab` from `$HC_TERMINAL_ID`, and place each worker as a split pane in the parent's tab up to 4 panes (`--max-tab-panes` / `ODD_FLOW_HC_MAX_TAB_PANES`, default 4: parent + 3 workers)—stacking right then down via `herdr-app` when that tab is active, falling back to `hc` labels otherwise—before overflowing past 4 panes to `odd-workers-<parent>-<k>` tabs in `herdr.space` (same cap; new tab in the space when `herdr.tab` is absent, hidden when `herdr.space` is absent; `--hidden` opts out). Both spawn the resolved agent (`--no-daemon`, Codex) with `# Role: <role>`, `<spec-file>`, and `<report-file>`, returning `terminal` and `report_file`.

## Dependent units

Record dependencies inline as `(after T#)` in the feature doc's `## Tasks` `Route` column (no new state files) plus each `in_progress` `terminal` and `report_file`. Start dependents only once dependencies are `done` and surfaces stay disjoint from running writers; cite the feature doc or commits in the spec. Mark failed-dependency dependents `blocked (depends on T#)` unless relaunching. Without a feature doc, run sequentially.

## Wait for completion

Run `hc wait <terminal> --json` (single) or `hc wait --children any --json` (batch) — **one wait per tool call, never sleep or poll in a loop**. Since `hc` delivers child news once and argv workers lack launch tasks, key completion on `report_file`: on every return (including `timeout`), handle `children` and check outstanding `report_file`s.

- `reason: "timeout"` (180s): check `report_file` or `hc read <terminal> --lines 40`; re-wait while progressing. After 2 consecutive 180s `timeout` check-ins without screen, turn, or report progress: `hc read`, `hc interrupt <terminal>`, and apply [delegation.md](delegation.md#correction-bounds) correction bounds.
- `reason: "message"`: end the tool call to receive the message; re-wait while active.
- `status: "idle"` or `status: null` at `turn == 0`: inspect briefly and re-wait once started.
- `status: "blocked"`, `"error"`, or `reason: "exit"`: `hc read <terminal> --lines 80`, then follow [Blocked prompts and questions](#blocked-prompts-and-questions) and [escalation.md](escalation.md) (user decisions only to person).

## Blocked prompts and questions

- **Transient `agy` auth noise**: `agy` emits `blocked (auth)` at startup (`google-antigravity/antigravity-cli#2227`). Never escalate it on sight: ignore while `hc read` confirms progress, up to 2 consecutive hits per terminal; escalate on a real auth prompt or past the bound.
- **Permission prompts** (`status: "blocked"` / note): run `hc read <terminal> --lines 80` and classify via [escalation.md](escalation.md) ("The main session settles" / "Goes to the person"):
  - Pre-check: before `hc keys`, re-check `hc get <terminal> --json` (still `blocked`, same `turn` and `status_ms`); abort if changed.
  - Person-only (trust/hooks, settings, outside worktree/scratch, persist/always-allow): leave unanswered; give person terminal address and prompt.
  - In-scope: send on-screen allow-once key(s) via `hc keys <terminal> ...` (never always-allow; **never `hc send --force`**); re-read/wait.
  - Out-of-scope: deny/cancel once via `hc keys <terminal> ...`, re-read/wait; if idle and guidance needed, send plain `hc send <terminal>` (fresh per-turn `report_file` if starting a turn).
  - Record every answered prompt (terminal, command, allow/deny, reason).
- **Worker questions** (`status: interaction_required`, closed `question:` options in `report_file`): workers never run `hc` or interactive ask tools and end turns writing `report_file`. Settle per [escalation.md](escalation.md) or relay to person; reply via `hc send <terminal>` with answer and fresh per-turn `report_file`, then `hc wait <terminal> --json` (or `--children any`).

## Collect report and verify

- Read `report_file` (fallback: `hc read <terminal> --lines 100`); handle `status: interaction_required` above.
- Run `worker_done` checks ([delegation.md](delegation.md), Correction bounds): Return format, proof command, `git diff --name-only` vs `## Allowed edit surfaces`, update feature doc. For parallel writers in one worktree, check `git diff --name-only` union vs running writers' surfaces union; re-run proof command after the batch completes before marking any writer `done`.
- Corrections continue the live worker via `hc send <terminal>` with a fresh per-turn `report_file`, then re-wait.

## Release and cleanup

Run `python3 <skill-dir>/scripts/hc_worker.py release <terminal> --json` (resolves address, refuses non-children) to kill and remove only that child. Never stop/restart `hc` core or kill/remove non-children. After failed/timed-out `launch`/`batch` (check partial-batch `launched` JSON) or interrupted `release`, inspect `hc ls --all` for `parent` == `$HC_TERMINAL_ID` and release via `hc_worker.py release <address>`.

## Limits

- Codex: `--no-daemon`.
- macOS Antigravity parent: bypass the terminal sandbox for `hc_worker.py`/`hc`.
- Remote `--on` and Windows `hc` workers are not covered here.
- Visible-pane race: `hc keys` targets the terminal, not a prompt ID, leaving a residual race in the visible pane.
- Focus flash: `herdr-app` right-then-down placement briefly shifts pane focus in the active parent tab before restoring it.
