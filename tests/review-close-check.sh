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
    ! grep -qF 'yes' <<< "$when" &&
    ! grep -qF 'verification passed' <<< "$when" &&
    ! grep -qF 'high-risk' <<< "$review_row" &&
    ! grep -qF 'verification passed' <<< "$review_row" &&
    ! grep -qF 'accepted the review forecast' <<< "$review_row" ||
    fail 'S2: only a user-requested review launches review workers; a high-risk change never auto-launches them'

check=$(sed -n '/^## Completion check$/,/^## Dual review$/p' "$refs/review.md")
grep -qF 'one `verify` worker' <<< "$check" &&
    grep -qF 'the lenses' <<< "$check" &&
    grep -qF 'judges each blocking finding from its repro' <<< "$check" &&
    grep -qF '`refute` runs only for a finding the parent disputes' <<< "$check" &&
    grep -qF 'the same `verify` worker' <<< "$check" &&
    grep -qF 'only the corrected findings' <<< "$check" &&
    grep -qF 'escalates to the user' <<< "$check" &&
    grep -qF 'high-risk' <<< "$verify_row" &&
    grep -qF 'lenses' <<< "$verify_row" ||
    fail 'S3: a high-risk change gets one verify worker covering the lenses, parent-judged findings, one correction and a same-worker re-check'

close=$(sed -n '/^## Close$/,$p' "$refs/review.md")
grep -qF '`declined`: The user stopped the review after the notice.' <<< "$close" ||
    fail 'S5: declined means the user stopped the review after the forecast notice'
grep -qF 'not cross-family' <<< "$close" &&
    grep -qF 'completion check' <<< "$close" ||
    fail 'S4: Close names the completion check under done and the not cross-family note'

! grep -qF 'independent `verify`' "$refs/mode-full-delegation.md" ||
    fail 'S5: mode-full-delegation keeps no separate high-risk verify rule'

exit "$failed"
