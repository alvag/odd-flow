# hc dispatch

Load when `profile.py show` or `resolve --json` reports `hc_terminal` and Orca is absent (`orca_terminal` is null and `orca_chat` is absent).

## Launch workers

1. Resolve role: `python3 <skill-dir>/scripts/profile.py resolve <role> --json`; print `notice`, stop and report error, never guess flags. Switch agent/model only by [role-fallback.md](role-fallback.md) (`--fallback`, manifest `fallback`) on availability failure.
2. Write spec body from `assets/spec-template.md` (file tool, no heredocs) outside worktree (`$TMPDIR/odd-flow/<session>/<task-id>.body.md`); `python3 <skill-dir>/scripts/spec.py build --role <role> --body <body-file> --out <spec-file>` (`--role review` for `review-*`).
3. Launch (macOS Antigravity: bypass the terminal sandbox):
   - Single: `python3 <skill-dir>/scripts/hc_worker.py launch --spec-file <spec-file> --name <worker-name> [--role <role>] --json` (pass `--role <role>` for `review-*` so `review-second` avoids `review`'s model).
   - Batch: write JSON manifest (set `role` for `review-*`) and run `python3 <skill-dir>/scripts/hc_worker.py batch --manifest <manifest.json> --json` (checks specs, live names, disjoint writer surfaces per Git repo root via `surface.py overlap`—one writer batch per repo).
   They check `## Allowed edit surfaces`, read `herdr.space`/`herdr.tab` from `$HC_TERMINAL_ID`, and place each worker as a split pane in the parent's tab up to 4 panes (`--max-tab-panes` / `ODD_FLOW_HC_MAX_TAB_PANES`, default 4)—stacking right then down via `herdr-app`, falling back to `hc` labels—before overflowing to `odd-workers-<parent>-<k>` in `herdr.space` (same cap; new tab in the space when `herdr.tab` is absent, hidden when `herdr.space` is absent; `--hidden` opts out), spawning the resolved agent (Codex `--no-daemon`) with `# Role: <role>`, `<spec-file>`, `<report-file>`, returning `terminal`/`report_file`.

## Dependent units

Record dependencies as `(after T#)` in feature doc `## Tasks` `Route` column (no new state files) plus `in_progress` `terminal`/`report_file`. Start dependents once dependencies are `done` and surfaces stay disjoint from running writers; cite feature doc/commits in spec. Mark failed-dependency dependents `blocked (depends on T#)` unless relaunching; otherwise run sequentially.

## Wait for completion

Run `hc wait <terminal> --json` or `hc wait --children any --json` — one wait per tool call, never sleep or poll. `hc` delivers child news once and argv workers lack launch tasks, so key completion on `report_file`: handle `children` and check outstanding `report_file`s on every return.

- `reason: "timeout"` (180s): check `report_file` or `hc read <terminal> --lines 40`; re-wait on screen/turn/report progress. After 2 consecutive 180s `timeout` check-ins without progress: `hc read`, stop once with `hc interrupt <terminal>`, and apply [delegation.md](delegation.md#correction-bounds) correction bounds.
- `reason: "message"`: end only the shell tool call — never end your turn idle while workers remain active (unless waiting on the person); handle the delivered message, check outstanding `report_file`s and live children with `hc get <terminal> --json`, and start a fresh `hc wait` if any remains.
- `status: "idle"` or `status: null` at `turn == 0` right after launch: check `report_file` first (complete means done); then inspect briefly, re-wait once started.
- `status: "blocked"`, `"error"`, or `reason: "exit"`: `hc read <terminal> --lines 80`; see [Blocked prompts and questions](#blocked-prompts-and-questions) and [escalation.md](escalation.md) (user decisions to person only).

## Blocked prompts and questions

- **Transient `agy` auth noise**: `agy` emits `blocked (auth)` at startup (`google-antigravity/antigravity-cli#2227`). Never escalate it on sight: ignore while `hc read` shows progress (up to 2 consecutive hits per terminal); escalate on real auth prompt or past bound.
- **Permission prompts** (`status: "blocked"` / note): `hc read <terminal> --lines 80` and classify via [escalation.md](escalation.md) ("The main session settles" / "Goes to the person"):
  - Pre-check: right before `hc keys`, re-check `hc get <terminal> --json` (still `blocked`, same `turn` and `status_ms`); abort if changed.
  - Person-only (trust/hooks, settings, outside worktree/scratch, persist/always-allow): leave unanswered; give person terminal address and exact prompt.
  - In-scope: send exact on-screen allow-once key(s) via `hc keys <terminal> ...` (never always-allow/persist; never `hc send --force`, which types even into a blocked program and may answer its dialog); re-read/wait.
  - Out-of-scope: send exact on-screen deny/cancel key(s) via `hc keys <terminal> ...`, re-read/wait; if guidance is needed once idle, send plain `hc send <terminal>` (fresh per-turn `report_file`).
  - Record every answered prompt (terminal, command, allow/deny, reason).
- **Worker questions** (`status: interaction_required`, closed `question:` options in `report_file`): workers never run `hc` or interactive ask tools, ending turns via `report_file`. Settle via [escalation.md](escalation.md) or relay to person; reply via `hc send <terminal>` with fresh per-turn `report_file`, then `hc wait <terminal> --json` / `--children any`.

## Collect report and verify

- Read `report_file` (fallback: `hc read <terminal> --lines 100`); handle `status: interaction_required` above.
- Run `worker_done` checks ([delegation.md](delegation.md), Correction bounds): Return format, proof command, [`surface.py changed`](delegation.md#allowed-edit-surfaces), update feature doc. For parallel writers in one worktree, pass one pre-batch baseline and all specs (union) to `surface.py changed`, and re-run proofs after the batch completes before marking `done`.
- Corrections (within a worker's bound) continue the worker via `hc send <terminal>` (fresh per-turn `report_file`), then re-wait.

## Release and cleanup

Run `python3 <skill-dir>/scripts/hc_worker.py release <terminal> --json` (resolves address) to kill/remove it. Never stop/restart `hc` core and never kill or remove non-children. After failed/timed-out `launch`/`batch` or interrupted `release`, check `hc ls --all` for `parent` == `$HC_TERMINAL_ID` and its name or launched address, then `hc_worker.py release <address>` before retrying.

## Limits

- Codex: `--no-daemon`; Engram disabled.
- macOS Antigravity parent: bypass the terminal sandbox for `hc_worker.py`/`hc`.
- Remote `--on` workers are not covered here.
- Visible-pane race: `hc keys` targets the terminal, not a prompt ID (residual race in visible pane).
- Focus flash: `herdr-app` right-then-down placement briefly shifts active-tab focus before restoring.
