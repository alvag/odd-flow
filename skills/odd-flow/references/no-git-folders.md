# Folders without Git

Load before launching a writer for a folder without Git, in either mode, inside or outside Orca.

## Project folders without Git

Get the folder's real path (`pwd -P` in the folder) and take the [shadow snapshot](#shadow-snapshots) before launch; subagent fallbacks skip the Orca terminal steps below.

Orca-only terminal steps (skip pane placement, which uses the parent's workspace): if unregistered, run `orca repo add --path "$folder" --kind folder`. Replace [terminal step 2](orca-dispatch.md#launch-one-worker):

- Codex on Windows: in one chained command, resolve `CMD=$(python3 <skill-dir>/scripts/profile.py resolve <role> --terminal --json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["terminal_command"])') && ORCA terminal create --worktree "path:$folder" --title "<T# role: short title>" --command "$CMD" --json` and keep the terminal `handle`. For a role-fallback relaunch, add `--fallback` (and `--author <agent>[/<model>]` when [role-fallback.md](role-fallback.md) calls for it). `--terminal` exits non-zero instead of yielding a null command, so `&&` skips `ORCA terminal create` if resolve fails; never paste the command text inside quotes, where the parent's shell would expand `$`, backticks or `"`.
- Other agents, including Codex on macOS and Linux: run `ORCA agent launch --surface terminal --worktree "path:$folder" <flags> --json` and keep `outcome.handle`.

Other Orca terminal steps run unchanged.

At task close, if you registered the folder for this task, wait until the writer's terminal is closed, then run `orca project setup-delete --setup <id> --force` using the setup whose `path` in `orca project setups --json` matches the folder's real path. Leave any pre-existing entry in place.

## Shadow snapshots

Set `folder` to the real path, create `G=$(mktemp -d)` outside the folder, and run `git --git-dir="$G/.git" --work-tree="$folder" init -q`. Take the baseline with `GIT_DIR="$G/.git" GIT_WORK_TREE="$folder" python3 -I <skill-dir>/scripts/surface.py baseline --ignored`; this commit is the writer's base (in a shadow dir it has no parent, so `pin` uses it as the base).

The forced baseline hashes and stores every ignored file, including dependency and build files, which can be slow and take up substantial space; it also copies ignored secrets such as `.env` into the scratch Git directory that the parent removes at close.

A folder containing nested Git repositories is out of scope for shadow checks; dispatch each nested repository as its own Git workspace.

On return, run `surface.py changed <baseline> <spec-file>... --ignored` and pin the candidate with `surface.py pin <baseline> <spec-file>... --ignored` under the same `GIT_DIR` and `GIT_WORK_TREE` variables. Give `verify` the shadow Git directory with both commit pins. At close, run `python3 -I <skill-dir>/scripts/verify_delta.py --working-copy --ignored --git-dir "$G/.git" --work-tree "$folder" <candidate>...` to list uncovered changes against the live folder (since `HEAD` is unborn; clean filters such as Git LFS may still run). The parent removes `G` at close.
