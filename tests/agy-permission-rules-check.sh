#!/usr/bin/env bash
set -u
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 1
guide="$root/skills/odd-flow/references/orca-antigravity.md"
page="$root/docs/permission-prompts.md"
failed=0

fail() {
    printf 'FAIL %s\n' "$1"
    failed=1
}

need() {
    grep -qF -- "$3" <<<"$2" || fail "$1: $3"
}

forbid() {
    grep -qF -- "$3" <<<"$2" && fail "$1: stale text: $3"
}

for file in "$guide" "$page"; do
    docs=$(cat "$file") || exit 1
    need "${file##*/}" "$docs" '"command(regex:orca orchestration (brief|send|check|ask|reply|task-update))"'

    if grep -qE 'command\(orca\)|command\((regex:)?orca[^"`]*\.\*' <<<"$docs"; then
        fail "${file##*/}: overbroad Orca permission rule"
    fi

    if grep -qF -- '"command(orca orchestration)"' <<<"$docs"; then
        fail "${file##*/}: bare orchestration rule allows dispatch and redirects"
    fi
done

docs=$(cat "$guide") || exit 1
need "${guide##*/}" "$docs" '"command(regex:orca orchestration (brief|send|check|ask|reply|task-update) [^;&|`$<>()\\r\\n]*)"'
forbid "${guide##*/}" "$docs" 'is not verified'
forbid "${guide##*/}" "$docs" 'allowed a redirect'
forbid "${guide##*/}" "$docs" '--gemini_dir'
need "${guide##*/}" "$docs" 'personal account'
need "${guide##*/}" "$docs" '1.5.25'
need "${guide##*/}" "$docs" 'is verified'
need "${guide##*/}" "$docs" 'Windows'

page_docs=$(cat "$page") || exit 1
forbid "${page##*/}" "$page_docs" 'this pattern is not yet verified on one'
forbid "${page##*/}" "$page_docs" 'neither rule is probed with them yet'
forbid "${page##*/}" "$page_docs" 'was not probed with'
forbid "${page##*/}" "$page_docs" 'is not yet probed with'
forbid "${page##*/}" "$page_docs" 'allowed a redirect'
forbid "${page##*/}" "$page_docs" '--gemini_dir'
need "${page##*/}" "$page_docs" '"command(regex:orca orchestration (brief|send|check|ask|reply|task-update) [^;&|`$<>()\\r\\n]*)"'
need "${page##*/}" "$page_docs" '--mode plan'
need "${page##*/}" "$page_docs" '--mode accept-edits'
need "${page##*/}" "$page_docs" '--settings'
need "${page##*/}" "$page_docs" 'ODD_FLOW_DISABLE=1'
need "${page##*/}" "$page_docs" 'personal account'
need "${page##*/}" "$page_docs" '1.5.25'
need "${page##*/}" "$page_docs" 'Windows 11'

exit "$failed"
