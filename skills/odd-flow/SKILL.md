---
name: odd-flow
description: "Trigger: /odd-flow, ODD, Orca workers, role profiles. Run Organic Driven Development and dispatch role workers to Orca with per-role agent, model and effort."
license: Apache-2.0
metadata:
  author: "max"
  version: "0.1.0-draft"
---

## Activation Contract

- Load on `/odd-flow` (in Claude Code, `/odd-flow:odd-flow`) with no argument, `--profile <p>`, `--profile-default <p>`, `--profiles`, `--create-profile <p>`, `--mode <m>`, `--profile-mode <p> <m>`, `init`, `check [--json]` or `status [--json]`, or to work in ODD, manage profiles or run Orca role workers.
- Once loaded, ODD governs every later request.

## Hard Rules

1. Follow the active mode file named by `scripts/profile.py show`'s `mode:` line: `references/mode-organic.md` or `references/mode-full-delegation.md`. Load only that one; a later `mode:` line for the other replaces earlier rules, including the session-start core block.
2. Before every launch, run `scripts/profile.py resolve <role>` (never reuse flags from memory) and print its `notice`.
3. On agent/model launch failure, report role, profile and error. Never switch model or agent on your own; only the Without Orca fallback or a configured role fallback on availability failure (`references/role-fallback.md`) may switch, named by `notice`.
4. Quote user requirements verbatim (redact secrets: `references/delegation.md`); hand work to workers by reference, never paraphrase.
5. The parent owns git, commits and scratch cleanup. Workers never commit, stage, delete scratch or launch workers.
6. `/odd-flow init`, `--profile-default`, `--profile-mode` and `--create-profile` write only after the user confirms the shown diff. Only `scripts/profile.py` writes the profiles file.

## Execution Steps

1. For profile/mode commands (`--profile`, `--profile-default`, `--profiles`, `--create-profile`, `--mode`, `--profile-mode`), load `references/profiles.md` (Commands). Otherwise run `python3 <skill-dir>/scripts/profile.py show`, report the profile and mode lines in one sentence, and load the mode file its `mode:` line names.
2. Run each request through ODD: Authorize, Explore, Resolve uncertainty, Classify, Track (large only), Implement, Close.
3. For `/odd-flow check [--json]`, run `python3 -I <skill-dir>/scripts/install_check.py [--json]`; for `/odd-flow status [--json]`, run `python3 -I <skill-dir>/scripts/status.py [--json]`. Relay output; never reinstall on the user's behalf.

## Output Contract

Close every request per [the ODD protocol's Close step](references/odd-protocol.md#7-close).

## References

Load a reference only when its step starts.

| Load when | Reference |
|---|---|
| Any request in an active session | `references/odd-protocol.md`, the active mode file |
| A delegation trigger may hold, or any writer launch | `references/delegation.md` |
| Launching a worker, and on every wake | `references/orca-dispatch.md` (outside Orca: Without Orca section) |
| Launching a worker in an hc terminal (no Orca) | `references/hc-dispatch.md` |
| Primary launch fails for availability, role has fallback | `references/role-fallback.md` |
| `resolve --json` reports `t3_thread` | `references/t3-dispatch.md` |
| Launching a worker | `assets/spec-template.md` |
| Resolved agent is codex | `references/orca-codex.md` |
| Parent or worker is antigravity | `references/orca-antigravity.md` |
| `pane.py` fails, split timeout, Windows parent | `references/orca-recovery.md` |
| Writer in a folder without Git | `references/no-git-folders.md` |
| A guard denies or blocks a launch or edit | `references/guards.md` |
| Task classified large | `references/tracking.md` |
| Risk line names an item, or the user asks for review | `references/review.md` |
| About to commit, amend or propose a commit | `references/commit.md` |
| A worker waits on a prompt or asks a question, or something might need the person | `references/escalation.md` |
| Profile or mode command, unknown profile, resolve error | `references/profiles.md` |
| Past work, resume, compaction, large-task memory mirror | `references/memory.md` |
| `/odd-flow init` | `references/init.md` |
