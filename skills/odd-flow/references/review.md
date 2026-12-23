# Review

Verification checks the request; review is an adversarial outside view of an already verified change, never a spec re-check.

## When

- Choose the review type first. Run dual review only on these requests: "revisión dual", "dual review", "doble revisión", "sométela a juicio", or "ponla a juicio"; "haz una segunda revisión" stays an ordinary review; if the request is unclear, ask "¿review normal o dual?" before launching either review. High risk alone does not trigger dual review. The forecast below applies only to ordinary review. For a dual request, use the forecast and steps in [Dual review](#dual-review).
- If the user asks for review, give the one-line forecast (lenses, roles, at most one correction) as a notice, then launch.
- Otherwise, if the change names a high-risk item and verification passed, give the same forecast as a notice, then launch.

## Candidate

Pin `base commit`, `candidate commit` and changed paths before launching; reviewers read `git diff <base>..<candidate>`, never the live worktree. The one exception is an untracked or Git-ignored feature document under `odd/tasks/` named by `Spec:`: reviewers and refuters may read it from disk for context and decisions only. Reviewers also apply a root `REVIEW.md` read from `<base>`, never the candidate's copy, so a change cannot rewrite its own review rules; a standalone review of uncommitted changes uses the `HEAD` copy. Branch on the request type:

- **Standalone read-only review** (review asked without authorizing changes; `odd-protocol.md` step 1 keeps it read-only): run no formatter or other mutating command; pin what exists (committed range, or for uncommitted changes snapshot only the requested paths with `GIT_INDEX_FILE=<scratch file>` outside the repo—`git read-tree HEAD`; only when tracked paths were requested, `git --literal-pathspecs add -u -- <tracked paths>` (tracked changes only, so a directory never pulls in its untracked files; with no paths it would stage every tracked change); `git --literal-pathspecs add -- <file>` for each requested file absent from `HEAD`, including additions already staged in the real index under a requested directory (list them before setting `GIT_INDEX_FILE`: `git --literal-pathspecs diff --cached --no-renames --name-only --diff-filter=A -- <paths>`), with `-f` only for a gitignored file the person named; `git write-tree`, `git commit-tree <tree> -p HEAD`, base `HEAD`—leaving the real index, worktree and refs unchanged; never snapshot the whole worktree, and ask which paths if scope is unclear). Apply only steps 1-2 of [Reducing findings](#reducing-findings) and return the reduced findings to the person: skip correction and validation `verify` (steps 3-4), and in dual review skip correction rounds and re-checks ([Dual review](#dual-review) steps 1-3). Any fix needs the person's authorization first.
- **Authorized implementation**: formatters run before the `verify` pin (in full delegation, ask the writer in its spec to run the project's formatters before returning, since the parent does not edit), and `review` reads that verified pin; never reformat after `verify`. When review runs without a prior `verify` (ordinary review requested on an authorized change), formatters run before pinning once.

## Lenses

Pick only the lenses the change's consequences touch, one per concern.

| Lens | Choose when |
|---|---|
| `risk` | A mistake could expose, lose or irreversibly change data, credentials, permissions, guards, consumed contracts |
| `resilience` | Behavior under failure changes: errors, retries, timeouts, partial writes, load, concurrency |
| `readability` | What others read or depend on changes: public APIs, messages, docs, structure |
| `reliability` | Logic or observable behavior changes that tests should pin |

Launch one `review` worker per lens together via `scripts/spec.py` (`review`) and the lens name.

## Reducing findings

1. Only candidate-caused `BLOCKER` or `CRITICAL` findings (`causal_disposition` introduced, behavior-activated or worsened) block. Pre-existing and base-only findings become follow-ups. `unknown` causality escalates to the user.
2. Send every blocking finding in one batch to a `refute` worker. `corroborated` stays; `refuted` becomes advisory; `inconclusive` or missing escalates to the user. A parent-run `refute` (`orca-dispatch.md`, Without Orca) is not independent and never demotes: a finding it would refute goes to the user unchanged, refutation attached.
3. One bounded correction: one batch fixing every corroborated finding and nothing else, only in the candidate's paths, at most `min(200, ceil(candidate_changed_lines / 2))` lines. Writer: the active mode file (Review correction).
4. Validate once with a `verify` worker scoped to the original specs plus corrected findings. A regression or unfixed finding escalates to the user; no second correction or review round.

## Dual review

Triggers: [When](#when). Give a one-line forecast as a notice, then launch: both reviewers' agents and models from `resolve review` and `resolve review-second`, note if they share one model (same resolved agent and model), and at most two correction rounds.

Pin the change as in [Candidate](#candidate). Launch both reviewers concurrently via `scripts/spec.py` (`review`) with `Mode: dual`, the pinned candidate, criteria, and assigned ID prefix (`D1` for `review`, `D2` for `review-second`). Each covers all four lenses in one sweep and reports once without seeing the other's output.

Merge the reports. Apply step 1 of [Reducing findings](#reducing-findings). A candidate-caused `BLOCKER` or `CRITICAL` is corroborated if both reviewers report the same defect at the same location. Corroborated findings skip `refute`. Send single-source blocking findings to one `refute` batch and apply step 2 of Reducing findings to that batch, including its outcome rules and its limit on parent-run `refute`. The dual steps below replace only steps 3 and 4 (correction and validation). Skip steps 1-3 on a standalone read-only review ([Candidate](#candidate)).

1. If a correction is needed, round 1 is the ordinary bounded correction, with the active mode's writer route and line bound. Then launch both reviewers as new workers in `Mode: re-check` with only the corrected finding rows and the correction diff. They return `verified | corroborated | regression` for each corrected ID and add no findings.
2. A missing or `unavailable` re-check result escalates to the user. `corroborated` or `regression` allows one more bounded correction and scoped re-check. At most two correction rounds; escalate survivors to the user.
3. Finally validate once with a `verify` worker scoped to the original specs plus the corrected findings. Escalate a regression or unfixed finding.

Follow the dual close rule in [Close](#close).

## Close

If dual review ran, report `Review: done (dual)` regardless of the `Risk:` line. State whether the outcome is `approved` or `escalated`. Report per reviewer: findings kept, refuted, follow-ups, rounds used, correction commits, and final validation.

Otherwise, if `Risk:` names a high-risk item, add exactly one line: `Review: done | declined | skipped (<reason>)`. With `Risk: none`, omit it.

- `done`: Review ran. Report per lens: findings kept, refuted, follow-ups, correction commit, validation result.
- `declined`: The user stopped the review after the notice.
- `skipped (<reason>)`: Review did not run for another reason (failed verification, user stop, worker launch failure).

When `resolve review` gives the same agent and model as the writer or `verify`, say so in the close: the review added no second model.
