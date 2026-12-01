# Engram memory

Only the parent orchestrator reads and writes Engram; workers never call memory tools. If Engram tools are missing, skip this file. [Limits](orca-dispatch.md#limits) names the launches that cannot disable the Engram plugin.

Precedence, project resolution, save triggers, session summaries and never delaying the answer: the `### Engram memory` section of [the core block](../assets/core-block.md). Pass the resolved `project` exactly. This file adds the call details.

## When to read

| Moment | Calls |
|---|---|
| Before redesigning something that may already be decided | `mem_review` with `action: list` and the resolved `project`, then `mem_search` for the topic |
| Before repeating an investigation | `mem_search` for the topic |
| Resuming a large feature | `mem_search` for `odd/<feature>/tasks`, `mem_get_observation`, then read the file itself and reconcile; the file wins |
| After compaction or a context reset | `mem_context` before continuing |

Do not read memory for ordinary code tasks.

`mem_review` with `action: list` returns observations past their `review_after` date; run it only before a redesign, not at session start. Never call `mem_review` without the resolved `project`.

Treat a listed or past-date observation as possibly stale: tell the user and verify it against current code or docs before relying on it. Call `mem_review` with `action: mark_reviewed` only after the user confirms the memory still holds.

## When to write

Format: short searchable `title`; `type` (`decision`, `architecture`, `bugfix`, `pattern`, `config`, `discovery`, `learning`; use `decision` or `learning` for preferences); stable `topic_key`; `content` as **What / Why / Where / Learned** with repo-relative paths.

1. Search the topic in the current project and intended scope with `mem_search`, and read plausible hits in full with `mem_get_observation`; snippets cannot establish topic identity.
2. Same topic: `mem_save` with the existing `topic_key` (Engram upserts on project + scope + topic_key), or `mem_update` by ID with the required `expected_project` (load it first if the runtime defers it). Keep every still-valid fact and record superseded facts as history.
3. New topic: `mem_save` with a stable `topic_key`. If the fact is already covered, write nothing.
4. A failed or ambiguous lookup does not establish absence. Do not overwrite blindly or fall back to a new save.

After accepting a worker report, save its `learnings` using this topic workflow. Drop entries without evidence.

Feature-document mirror (see `tracking.md`): pass `capture_prompt: false`. With a code-execution tool, pass the file's text straight to `mem_save` in one script, without retyping it. After an uncertain acknowledgement, check whether the write applied before retrying; never replay an applied write.

A `mem_session_summary` covers goal, discoveries, accomplished, next steps and relevant files.

## When `mem_save` fails

If `mem_save` or `mem_session_summary` fails (e.g. "multiple active runtime sessions match" while a Claude worker with the Engram plugin is live), use the `engram` CLI:

1. Do the topic lookup above (it needs no `session_id`, so it still works); `engram search` prints only previews and cannot replace `mem_get_observation`.
2. Write the full entry to a scratch file outside the workspace. `engram save` on an existing `topic_key` replaces the whole content, so the file holds the merged text with every still-valid fact.
3. Run `engram save "<title>" "$(cat <scratch file>)" --project <project> --type <type> --topic <topic_key>`. Put only the file read inside `$(...)`: an `engram` command there can write the CLI usage text into the record. For a session summary, use `--type session_summary` without `--topic`.
4. The CLI returns no `judgment_required` and records no conflict candidates, so the lookup in step 1 is the only overlap check.
5. If the `engram` CLI is missing or its save fails, report that the save failed; do not try another path.

## Conflicts after a save

A save can return `judgment_required` with possibly overlapping `candidates`. Resolve them before the final message:

- Judge each candidate by its own `candidates[].judgment_id`; never reuse the top-level `judgment_id` for all of them.
- Ask the user, in one question, when unsure of the relation or when it would be `supersedes` or `conflicts_with` on a `decision`, `architecture` or `policy` entry. Otherwise record `related`, `compatible`, `scoped` or `not_conflict` yourself, with a one-line reason.
- When the new entry replaces an old one, update or supersede the old one.

## Failures

- If a mirror write fails, keep the local file, mark the mirror pending in the feature document Log, and retry at the next transition only if the write did not apply.
