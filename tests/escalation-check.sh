#!/usr/bin/env bash
# Pin how the main session answers worker prompts and what stays with the person.
set -u
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 1
policy="$root/skills/odd-flow/references/escalation.md"
failed=0

fail() {
    printf 'FAIL %s\n' "$1"
    failed=1
}

need() {
    grep -qF -- "$3" <<<"$2" || fail "$1: $3"
}

docs=$(cat "$policy") || exit 1
need "${policy##*/}" "$docs" "never send keystrokes to the worker's pane"

if grep -qiF -- 'terminal send' <<<"$docs"; then
    fail "${policy##*/}: terminal send answers a prompt with keystrokes"
fi

person=$(awk '/^## / { listed = ($0 == "## Goes to the person") } listed' <<<"$docs")
for item in '- Folder or workspace trust prompts' '- Settings edits' \
    '- Pushes and publishing' '- New permissions' \
    '- Destructive actions outside scratch' "- Anything outside the brief's scope" \
    '- Remote execution, file transfer and reusing credentials or authenticated sessions' \
    '- Any write to a file outside the workspace' \
    '- Commits and amends that [commit.md](commit.md) says to confirm' \
    'Rules in other references that send a matter to the person still apply.'; do
    need "${policy##*/} Goes to the person" "$person" "$item"
done

exit "$failed"
