# Pane placement recovery

Load when `pane.py open` exits non-zero, reports a split timeout or an `orphan_leaf` or returns an unusable reply, or on a Windows parent. It adds to [orca-dispatch.md](orca-dispatch.md#launch-one-worker).

## Windows width

On Windows, `pane.py` reads the parent terminal width from the nearest ancestor process whose console has a window, which is the Orca pane, and places the worker by the same rule as on macOS. If no ancestor qualifies, the width is unknown: it splits below when a right column exists, splits right only with `--cols <n>`, and otherwise opens a tab with reason `parent terminal width is unknown`.

An MSYS/Cygwin exec stub (for example, `env ... python3 pane.py` or a nested non-interactive `bash script.sh`) can break the Windows parent process chain and leave the width unknown. Launch `pane.py` directly from the agent's shell or pass `--cols <n>`.

## Split timeout

If Orca reports a split timeout with a pending leaf ID, `pane.py` waits once with `--retry-split <leafId>` under the same pane lock; it does not request a new split. If the wait returns a handle, continue as usual.

If Orca reports the same pending timeout on retry, `pane.py` opens a tab and returns its `handle` and the split's `orphan_leaf`. If tab creation fails, the error names the orphan split leaf instead. In either case, run `ORCA terminal list --worktree current --limit 1000 --json` and match the orphan ID exactly against `result.terminals[].leafId`. On a complete list, close only the unique matching row's `handle` with `ORCA terminal close --terminal <handle>`, not the returned tab handle. If the list is truncated or the match is missing or ambiguous, report it without closing anything by guesswork.

## Failed placement

If a split or create times out, the split retry fails, or the placement reply cannot be parsed or has no handle, check for a terminal that may still open:

- **Create:** Run `ORCA terminal list --worktree current --limit 1000 --json`. Take the handles in `result.terminals` and subtract the `Pre-create handles` from the error. Keep that same baseline for later checks. Do not match by title. If the baseline is unavailable or the later list is incomplete (`result.truncated`), report that the diff cannot identify the terminal; do not guess.
- **Split:** Run `ORCA terminal list --worktree current --include-visual-layouts --json`. In `visualLayouts`, match by position relative to the reported target and direction (right for vertical, below for horizontal), even if the intended title is missing. If the target was split again, the nearest sibling may belong to that later split. For each same-direction split whose first subtree starts with the target, consider the first pane of its second subtree; do not pick the nearest sibling by default.

In either case, exclude handles from your own earlier placements. If nothing matches, report no match and check again before the next launch. If multiple unknown handles match, report them instead of guessing. Close only a uniquely identified terminal of yours with `ORCA terminal close --terminal <handle>`.
