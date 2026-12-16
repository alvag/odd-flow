# Tracking a large task

## Feature document

Create `odd/tasks/<feature-name>.md` from `assets/feature-doc-template.md` before the first source write or writer launch; never overwrite another feature's document.

Fixed section order:

1. Header, 2-5 lines: objective, branch, test runner, `Profile: <name>`, `Candidates:` line.
2. `## Specs`: numbered `S1..Sn`, quoting the user's strings, messages, commands and examples verbatim in their language (redact secrets: `delegation.md#what-the-parent-passes`). No unrequested requirement; mark assumptions as such.
3. `## Tasks`: one line per task: stable ID, linked `S#`, route (one the active mode file names, plus trigger reason), status (`pending`, `in_progress`, `done`, `blocked`, `dropped`), commit or RED/GREEN evidence.
4. `## Log`, last: `L1` is the original request verbatim; append dated verbatim corrections, evidence, decisions and next step (redact secrets: `delegation.md#what-the-parent-passes`).

## Changes

- A requirement change appends its verbatim Log entry, rewrites only the affected `S#`, and reopens only its task.
- Edit the document with targeted edits, never whole-file rewrites.
- Mark a task `done` only after its outcome and checks were observed, never a dropped one.

## Engram mirror

Mirror the full document and its repo-relative path to Engram (`topic_key: odd/<feature-name>/tasks`) at close and when work stops unfinished (handoff or blocked); other changes stay in the file. Call details: `memory.md`.

## Commits

- Work on a feature branch; create one first when on the default branch.
- Commit reviewable work units of about 400 authored changed lines with their tests and docs, as Conventional Commits that follow the repository's own rules. This is a heuristic, not a gate.
- A unit whose Risk line names a high-risk item gets its own commit.
- Record each task's commit in the document.
- Commit procedure: `commit.md`.
