# Folders without Git

Load before launching a writer for a folder without Git, in either mode, inside or outside Orca.

## Project folders without Git

Get the folder's real path (`pwd -P` in the folder) and take the [shadow snapshot](#shadow-snapshots) before launch; subagent fallbacks skip the Orca terminal steps below.

Orca-only terminal steps (skip pane placement, which uses the parent's workspace): if unregistered, run `orca repo add --path "$folder" --kind folder`. Replace [terminal step 2](orca-dispatch.md#launch-one-worker):

- Codex on Windows: run `ORCA terminal create --worktree "path:$folder" --title "<T# role: short title>" --command "$CMD" --json` and keep the terminal `handle`. Set `CMD` in the same shell command straight from the resolve JSON (`CMD=$(python3 <skill-dir>/scripts/profile.py resolve <role> --json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["terminal_command"])')`); never paste its text inside the quotes, where the parent's shell would expand `$`, backticks or `"`.
- Other agents, including Codex on macOS and Linux: run `ORCA agent launch --surface terminal --worktree "path:$folder" <flags> --json` and keep `outcome.handle`.

Other Orca terminal steps run unchanged.

At task close, if you registered the folder for this task, wait until the writer's terminal is closed, then run `orca project setup-delete --setup <id> --force` using the setup whose `path` in `orca project setups --json` matches the folder's real path. Leave any pre-existing entry in place.

## Shadow snapshots

Set `folder` to the real path and create `G=$(mktemp -d)` outside the folder. Run `git --git-dir="$G/.git" --work-tree="$folder" init -q`, then with the same Git options run `add -A -f` and `commit --allow-empty -m "Writer baseline"` (add `-c user.name=... -c user.email=...` before `commit` if identity is missing). Use that commit as the writer's base.

The forced baseline hashes and stores every ignored file, including dependency and build files, which can be slow and take up substantial space; it also copies ignored secrets such as `.env` into the scratch Git directory that the parent removes at close.

A folder containing nested Git repositories is out of scope for shadow checks; dispatch each nested repository as its own Git workspace.

On return, compare `git --git-dir="$G/.git" --work-tree="$folder" status --porcelain --untracked-files=all --ignored` with the writer's surface; every listed path counts against the surface. A file ignored at baseline now shows as ` M` if modified, ` D` if deleted, or ` T` if its type changes (for example, if a symlink replaces the file); `!!` lists only ignored files created after the baseline.

Build the candidate commit as [What the parent passes](delegation.md#what-the-parent-passes) says, with the same Git options. For a shadow candidate, the parent adds the writer's paths to the temporary index with `git add -A -f -- <paths>` because plain `git add` exits 1 for a deletion inside an ignored directory and for a new `!!` file. Give `verify` the shadow Git directory with both commit pins. The parent removes `G` at close.
