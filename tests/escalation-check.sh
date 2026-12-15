#!/usr/bin/env bash
# Pin how the main session answers worker prompts and what stays with the person.
set -u
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 1
policy="$root/skills/odd-flow/references/escalation.md"
core="$root/skills/odd-flow/assets/core-block-full-delegation.md"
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

settles=$(awk '/^## / { listed = ($0 == "## The main session settles") } listed' <<<"$docs")
need "${policy##*/} The main session settles" "$settles" \
    "in the worker's worktree or its own temp scratch"
need "${policy##*/} The main session settles" "$settles" \
    "Throwaway temp-scratch probes (never the workspace)"
need "${policy##*/} The main session settles" "$settles" \
    "odd-protocol.md#3-resolve-uncertainty"

protocol=$(tr -d '\r' < "$root/skills/odd-flow/references/odd-protocol.md") || exit 1
uncertainty=$(awk '/^## / { listed = ($0 == "## 3. Resolve uncertainty") } listed' <<<"$protocol")
need "odd-protocol.md Resolve uncertainty" "$uncertainty" \
    "At most one scoped read-only challenge of a high-consequence unproven premise; no debate loops."
need "odd-protocol.md Resolve uncertainty" "$uncertainty" \
    "throwaway probe in temp scratch"
need "odd-protocol.md Resolve uncertainty" "$uncertainty" \
    "never the workspace"
need "odd-protocol.md Resolve uncertainty" "$uncertainty" \
    "no settings, no remote operations, no other files outside the workspace"
need "odd-protocol.md Resolve uncertainty" "$uncertainty" \
    "carry the observed result"
need "odd-protocol.md Resolve uncertainty" "$uncertainty" \
    "product, scope or judgment"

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

decide=$(awk '/^## / { prompts = ($0 == "## Worker permission prompts") }
    /^## / || /^[0-9]+\. / { listed = prompts && /^3\. \*\*Decide\*\*/ } listed' <<<"$docs")
need "${policy##*/} Decide step" "$decide" \
    "or that reaches outside the worker's worktree and its own temp scratch"

need "${policy##*/} chat workers" "$docs" "in the worker's terminal or chat"
need "${policy##*/} chat workers" "$docs" \
    'Structured chat workers (`structworker_` handles) take no `orca terminal` verbs'

dispatch=$(cat "$root/skills/odd-flow/references/orca-dispatch.md") || exit 1
need orca-dispatch.md "$dispatch" '`placement: "chat"`'
need orca-dispatch.md "$dispatch" "the role prompts' memory-tool ban is their barrier"

block=$(cat "$core") || exit 1
need "${core##*/}" "$block" \
    '- Operational matters such as in-scope worker prompts, tooling hiccups, retries and which checks run are settled under `references/escalation.md`; only what falls under its “Goes to the person” section reaches the person.'

exit "$failed"
