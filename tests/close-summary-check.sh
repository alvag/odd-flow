#!/usr/bin/env bash
# Pin the sectioned close contract in odd-protocol.md and its README summary row.
set -u
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 1
protocol="$root/skills/odd-flow/references/odd-protocol.md"
readme="$root/README.md"
failed=0

fail() {
    printf 'FAIL %s\n' "$1"
    failed=1
}

need_in() {
    grep -qF -- "$2" <<< "$1"
}

close=$(tr -d '\r' < "$protocol" | sed -n '/^## 7\. Close$/,$p')
[ -n "$close" ] || fail 'odd-protocol.md must define ## 7. Close'

need_in "$close" 'Small inline tasks: short unsectioned close covering the verified outcome and applicable items' ||
    fail 'close must keep a short unsectioned close for small inline tasks'

need_in "$close" 'Large tasks (with a feature document) or requests where role workers ran:' &&
    need_in "$close" "in the user's language" &&
    need_in "$close" 'omitting empty sections' &&
    need_in "$close" 'without padding' ||
    fail 'close must require sectioned summary for large tasks or worker runs, in user language, omitting empty sections without padding'

order=$(printf '%s\n' "$close" | sed -n 's/^  \([1-5]\. [^:.]*\).*/\1/p' | tr '\n' '|')
[ "$order" = '1. What changed|2. What was verified|3. Pending and risks|4. New issues|5. Next step|' ] ||
    fail "close must list the five sections in exact order (got: $order)"

s1=$(grep -F '1. What changed:' <<< "$close")
need_in "$s1" 'behavior before and after in plain words' &&
    need_in "$s1" 'files and commits' ||
    fail 'section 1 (What changed) must require before/after behavior, files and commits'

need_in "$s1" 'key decisions, if non-trivial, with the driving constraint and the ruled-out alternative' ||
    fail 'section 1 (What changed) must explain non-trivial key decisions with the driving constraint and the ruled-out alternative'

need_in "$s1" 'a reading guide: a one-line flow if the change spans components' &&
    need_in "$s1" '3-6 `path::symbol — role` entries in execution or data-flow order' &&
    need_in "$s1" 'symbols checked against the diff' &&
    need_in "$s1" 'no code blocks' ||
    fail 'section 1 (What changed) must give a flow-ordered reading guide of 3-6 verified path::symbol entries without code blocks'

s2=$(grep -F '2. What was verified:' <<< "$close")
need_in "$s2" 'each check with its observed result' &&
    need_in "$s2" 'when workers ran, name the profile and roles used' ||
    fail 'section 2 (What was verified) must require observed results and profile/roles when workers ran'

s3=$(grep -F '3. Pending and risks:' <<< "$close")
need_in "$s3" 'failed, skipped or pending checks' &&
    need_in "$s3" 'residual risks (writer `risks:`, verifier `advisories`/`unverified`, and items the writer judged missing even when `risks:` says `Risk: none`)' &&
    need_in "$s3" 'worker prompts answered (`escalation.md`)' &&
    need_in "$s3" 'for code changes, `Risk: item N (reason)` or `Risk: none`' &&
    need_in "$s3" 'before `Risk: none`, check whether the diff changes code unrequested behavior also uses' &&
    need_in "$s3" 'item 3' &&
    need_in "$s3" 'if `Risk:` names a high-risk item, add `Review: done | declined | skipped (<reason>)` (`review.md`), omitted with `Risk: none`' ||
    fail 'section 3 (Pending and risks) must preserve all checks, residual risks, worker prompts, Risk and Review items'

s4=$(grep -F '4. New issues:' <<< "$close")
need_in "$s4" 'reported out-of-scope bugs, unfixed in-branch (follow-ups for the person)' ||
    fail 'section 4 (New issues) must require unfixed out-of-scope bugs as follow-ups'

grep -qF '5. Next step.' <<< "$close" ||
    fail 'section 5 (Next step) must be present'

readme_row=$(tr -d '\r' < "$readme" | grep '^| Commits, tracking, close |')
[ -n "$readme_row" ] || fail 'README.md must have a Commits, tracking, close row'
need_in "$readme_row" 'small inline tasks' &&
    need_in "$readme_row" 'large tasks or worker runs' &&
    need_in "$readme_row" 'omitting empty ones' &&
    need_in "$readme_row" 'What changed, What was verified, Pending and risks, New issues, Next step' &&
    need_in "$readme_row" '| Same; routes:' ||
    fail 'README.md Commits, tracking, close row must match the close contract'

exit "$failed"
