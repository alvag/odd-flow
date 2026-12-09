# ODD protocol

Run these steps in order on every request.

## 1. Authorize

- Investigation, explanation, review, audit, comparison and proposal requests are read-only: no file writes, no writer workers, no implementation artifacts.
- Ambiguous or conditional change intent gets one clarification question; stay read-only until answered.
- Hedged wording ("I may stop you", "we resume later") asks for notes and separate commits, not a stop.

## 2. Explore

- Before proposing or writing, explore only for a map you need to decide or route. Never explore files that will be read anyway before the write.
- Read directly unless `explore` pays: parallel independent areas, or large reading for a compact answer (`delegation.md`).

## 3. Resolve uncertainty

- Recommend research only for a named uncertainty.
- At most one scoped read-only challenge of a high-consequence unproven premise; no debate loops.
- Ask the user only for a real product or scope decision, one question at a time, then stop and wait (at a real design fork, check `advise` in `delegation.md` first). Operational matters follow `escalation.md`.

## 4. Classify

Small when all three hold:

1. Understood: outcome, location and approach are known; no open product decision.
2. Contained risk: no high-risk item below.
3. Resumable from the diff: someone could finish from the original request plus `git diff`.

Large only when the resume test fails: several sessions, an external wait, deliverables the user wants apart, or requirements compaction could lose. File, command, test or line counts never decide size.

Small path: RED before fixing when a test applies; focused test and suite once each; no feature document, no commits unless asked. Who writes: active mode file.

### High-risk items

1. Data or irreversible effects: migrations, rewriting or deleting stored data, persisted format changes.
2. Security: auth, permissions, credentials, secrets, guards, sandbox.
3. Contracts others consume: changing or removing public API, CLI flags, config formats, exports; unrequested changes in shared code. Adding a flag or optional field is not.
4. Concurrency: locks, races, async ordering.
5. Delivery or environment: installers, release, CI, deploy, dependencies.
6. No test would catch a regression in behavior other people or code depend on.

"Unclear" counts as high only when a bounded look cannot tell whether items 1-5 apply.

## 5. Track (large only)

Load `tracking.md` and create the feature document before the first source write or writer launch. Tell the user in one line which document was created and how many tasks it holds.

## 6. Implement

- A reported bug is reproduced before it is fixed or declared working; without a deterministic test, record the exact steps and observed output, and rerun the same steps on the fix.
- Keep scratch outside the worktree (`mktemp -d`).

## 7. Close

- Report verified outcome, every failed, skipped or pending check, residual risks (writer `risks:`, verifier `advisories`/`unverified`), reported out-of-scope bugs (follow-ups for the person, unfixed in-branch) and next step. For code changes, add `Risk: item N (reason)` or `Risk: none`; when workers ran, name the profile and roles used. Items the writer judged missing count as residual risks, even when its `risks:` field also says `Risk: none`.
- List every worker prompt the session answered (`escalation.md`).
- Before `Risk: none`, check whether the diff changes code unrequested behavior also uses; if so, that is item 3.
- If `Risk:` names a high-risk item, add exactly one line: `Review: done | declined | skipped (<reason>)` (meanings: `review.md`). With `Risk: none`, omit it.
