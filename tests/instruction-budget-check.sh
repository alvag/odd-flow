#!/usr/bin/env bash
# Cap what the main session loads: every added word costs context in each session and dilutes the other rules.
set -u -o pipefail
root=${1-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)} || exit 1
skill="$root/skills/odd-flow"
failed=0

check() {
    local label=$1 cap=$2 words
    shift 2
    if ! words=$(wc -w "$@" | awk 'END { print $1 }'); then
        printf 'FAIL %s: cannot count every listed file\n' "$label"
        failed=1
    elif [ "$words" -gt "$cap" ]; then
        printf 'FAIL %s: %s words, cap %s\n' "$label" "$words" "$cap"
        failed=1
    else
        printf 'PASS %s: %s words, cap %s\n' "$label" "$words" "$cap"
    fi
}

always=(
    "$skill/assets/core-block-full-delegation.md"
    "$skill/SKILL.md"
    "$skill/references/mode-full-delegation.md"
    "$skill/references/odd-protocol.md"
)
check 'always-read set' 2560 "${always[@]}"
check 'low-risk path' 5060 "${always[@]}" \
    "$skill/references/delegation.md" \
    "$skill/references/orca-dispatch.md"

exit "$failed"
