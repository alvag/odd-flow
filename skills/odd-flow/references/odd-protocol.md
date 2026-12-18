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
- Probe before asking: before a design question goes to the person, settle a fork an experiment can decide (what a tool does, timing, whether an approach works) with a throwaway probe in temp scratch—never the workspace (stays read-only), no settings, no remote operations, no other files outside the workspace (`escalation.md`); if a question is still needed, carry the observed result.
- Ask the user only for a real product, scope or judgment decision, one question at a time, then stop and wait (at a real design fork, check `advise` in `delegation.md` first). Operational matters follow `escalation.md`.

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
6. No test would catch a regression in what changes.

"Unclear" counts as high only when a bounded look cannot tell whether items 1-5 apply.

## 5. Track (large only)

Load `tracking.md` and create the feature document before the first source write or writer launch. Tell the user in one line which document was created and how many tasks it holds.

## 6. Implement

- A reported bug is reproduced before it is fixed or declared working; without a deterministic test, record the exact steps and observed output, and rerun the same steps on the fix.
- Keep scratch outside the worktree (`mktemp -d`).

## 7. Close

- Small inline tasks: short unsectioned close covering the verified outcome and applicable items below.
- Large tasks (with a feature document) or requests where role workers ran: use these five sections in order, in the user's language, omitting empty sections and without padding:
  1. What changed: behavior before and after in plain words, then files and commits; key decisions, if non-trivial, with the driving constraint and the ruled-out alternative; a reading guide: a one-line flow if the change spans components (`entry -> service -> persistence`), then 3-6 `path::symbol — role` entries in execution or data-flow order, symbols checked against the diff, no code blocks.
  2. What was verified: each check with its observed result; when workers ran, name the profile and roles used.
  3. Pending and risks: failed, skipped or pending checks; residual risks (writer `risks:`, verifier `advisories`/`unverified`, and items the writer judged missing even when `risks:` says `Risk: none`); worker prompts answered (`escalation.md`); for code changes, `Risk: item N (reason)` or `Risk: none` (before `Risk: none`, check whether the diff changes code unrequested behavior also uses—that is item 3); if `Risk:` names a high-risk item, add `Review: done | declined | skipped (<reason>)` (`review.md`), omitted with `Risk: none`.
  4. New issues: reported out-of-scope bugs, unfixed in-branch (follow-ups for the person).
  5. Next step.
