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
need "${guide##*/}" "$docs" '"command(regex:orca orchestration (brief|send|check|ask|reply|task-update) [^;&|`$\\r\\n]*)"'

exit "$failed"
