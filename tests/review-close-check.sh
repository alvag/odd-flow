#!/usr/bin/env bash
# Pin the Review close line and the forecast gates.
set -u
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 1
skill="$root/skills/odd-flow"
refs="$skill/references"
failed=0

fail() {
    printf 'FAIL %s\n' "$1"
    failed=1
}

need() {
    grep -qF -- "$2" "$1"
}

format='Review: done | declined | skipped (<reason>)'
need "$skill/SKILL.md" '(references/odd-protocol.md#7-close)' &&
    need "$refs/odd-protocol.md" "$format" &&
    need "$refs/review.md" "$format" ||
    fail 'S1: Review status format in both close contracts, and SKILL.md links the Close step'

when=$(sed -n '/^## When$/,/^## Candidate$/p' "$refs/review.md")
review_row=$(grep '^| Review |' "$refs/delegation.md")
verify_row=$(grep '^| Verification |' "$refs/delegation.md")
grep -qE '^- If the user asks for review, give the one-line forecast .* as a notice, then launch\.$' <<< "$when" &&
    ! grep -qF 'yes' <<< "$when" ||
    fail 'S2: a requested review launches after a notice, without waiting for a yes'

grep -qF 'verification passed' <<< "$when" &&
    grep -qF 'as a notice, then launch' <<< "$(grep 'names a high-risk item' <<< "$when")" &&
    grep -qF 'verification passed on a change that names a high-risk item' <<< "$review_row" ||
    fail 'S3: after verification passes on a high-risk change, review workers launch after a notice'

grep -qF 'high-risk' <<< "$verify_row" &&
    ! grep -qF 'lenses' <<< "$verify_row" ||
    fail 'S4: a high-risk change gets an independent verify that does not sweep the review lenses'

! grep -qF '## Completion check' "$refs/review.md" &&
    ! grep -qiF 'completion check' "$refs/review.md" ||
    fail 'S5: review.md has no separate completion check path'

close=$(sed -n '/^## Close$/,$p' "$refs/review.md")
grep -qF '`declined`: The user stopped the review after the notice.' <<< "$close" ||
    fail 'S6: declined means the user stopped the review after the forecast notice'
grep -qF 'same agent and model' <<< "$close" &&
    grep -qF 'resolve review' <<< "$close" ||
    fail 'S7: Close notes when the reviewer resolves to the same agent and model as the writer or verify'

! grep -qF 'review lenses' "$skill/assets/roles/verify.md" &&
    ! grep -qF 'findings:' "$skill/assets/roles/verify.md" ||
    fail 'S8: the verify role covers requirements only, with no lens sweep or findings'

grep -qF 'independent `verify`' "$refs/mode-full-delegation.md" ||
    fail 'S9: mode-full-delegation adds an independent verify for a high-risk item'

exit "$failed"
