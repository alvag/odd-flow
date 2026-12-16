#!/usr/bin/env bash
# Pin the role-fallback doc contract: the reference, the hard rule, every dispatch path and the user-facing docs.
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
    grep -qF -- "$3" <<<"$2" || fail "$1: $3"
}

forbid() {
    ! grep -qF -- "$3" <<<"$2" || fail "$1: must not say $3"
}

read_doc() {
    [ -f "$1" ] || { fail "${1#"$root"/}: missing"; return 1; }
    cat "$1"
}

fallback=$(read_doc "$refs/role-fallback.md") || fallback=
n=role-fallback.md
need $n "$fallback" 'role fallback'
need $n "$fallback" 'The agent does not know the model.'
need $n "$fallback" 'No access or entitlement to the model.'
need $n "$fallback" 'A usage, rate or quota limit is reached before work begins.'
need $n "$fallback" 'never by exit code alone'
need $n "$fallback" 'Before any work'
need $n "$fallback" 'git status --porcelain'
need $n "$fallback" 'never re-run silently on the fallback'
need $n "$fallback" '`agent_unconfigured`'
need $n "$fallback" '`invalid_argument`'
need $n "$fallback" 'outages'
need $n "$fallback" 'failures or refusals after work began'
need $n "$fallback" 'One attempt'
need $n "$fallback" 'resolve <role> --fallback --json'
need $n "$fallback" 'report role, profile, primary error and fallback error under hard rule 3'
need $n "$fallback" 'Reactive and per launch'
need $n "$fallback" 'a correction continues the existing fallback worker'
for role in '`verify`' '`review`' '`review-second`' '`refute`'; do
    need $n "$fallback" "$role"
done
need $n "$fallback" 'if `write` ran on its role fallback, or the parent wrote inline in organic mode, check against that actual author'"'"'s agent and model instead'
need $n "$fallback" '`--author` replaces `write` in this check'
need $n "$fallback" 'Orca `worker-start`'
need $n "$fallback" '`worker-stop`'
need $n "$fallback" '`worker-release`'
need $n "$fallback" '`pane.py`'
need $n "$fallback" 'every role-fallback relaunch first cleans up the failed attempt'
need $n "$fallback" 'pane.py open --spec-file <spec> --title "<title>" [--role <role>] --fallback [--author <agent>[/<model>]] --json'
need $n "$fallback" 'hc_worker.py launch ... --fallback [--author <agent>[/<model>]] --json'
need $n "$fallback" 'to the `pane.py` or `hc_worker.py` fallback launch'
need $n "$fallback" 'optional `"author"` (same `<agent>[/<model>]` string; requires `"fallback": true`)'
need $n "$fallback" '(except in folders without Git)'
need $n "$fallback" 'reusing `--task <taskId>` when a task already exists'
need $n "$fallback" 'Never skip `pane.py` or run `worker-start --agent codex` on Windows'
need $n "$fallback" 'ORCA terminal close --terminal <handle>'
need $n "$fallback" '`hc`'
need $n "$fallback" 'hc_worker.py release <terminal>'
need $n "$fallback" 'fresh `report_file`'
need $n "$fallback" '"fallback": true'
need $n "$fallback" 'T3 Code'
need $n "$fallback" 'fresh `--worker-token`'
need $n "$fallback" '`subagent:<role>`'
need $n "$fallback" 'only when the fallback'"'"'s agent matches the session agent'
need $n "$fallback" 'the effective target still satisfies writer independence'
need $n "$fallback" 'has no T3 driver or would violate independence, report under hard rule 3'
need $n "$fallback" 'Without Orca (native subagent)'
need $n "$fallback" 'Print the `notice` line'
need $n "$fallback" '<route> (role fallback: <primary> -> <fallback>)'
need $n "$fallback" '`Route` column'
need $n "$fallback" '`What was verified`'
need $n "$fallback" 'when a person opens the session by hand'
need $n "$fallback" 'the profile decides'

skill_md=$(read_doc "$skill/SKILL.md") || skill_md=
need SKILL.md "$skill_md" '| Primary launch fails for availability, role has fallback | `references/role-fallback.md` |'
need SKILL.md "$skill_md" 'Never switch model or agent on your own'
forbid SKILL.md "$skill_md" 'the Without Orca fallback is the only sanctioned switch'

orca=$(read_doc "$refs/orca-dispatch.md") || orca=
forbid orca-dispatch.md "$orca" 'without fallback'
need orca-dispatch.md "$orca" '[role-fallback.md](role-fallback.md)'

hc=$(read_doc "$refs/hc-dispatch.md") || hc=
need hc-dispatch.md "$hc" '[role-fallback.md](role-fallback.md)'
need hc-dispatch.md "$hc" '`--fallback`'
need hc-dispatch.md "$hc" 'manifest `fallback`'
forbid hc-dispatch.md "$hc" 'or switch agent/model'

t3=$(read_doc "$refs/t3-dispatch.md") || t3=
need t3-dispatch.md "$t3" '[role-fallback.md](role-fallback.md)'
need t3-dispatch.md "$t3" 'resolve <role> --fallback --json'
need t3-dispatch.md "$t3" 'fresh `--worker-token`'
need t3-dispatch.md "$t3" 'subagent:<role>'
need t3-dispatch.md "$t3" 'only when the fallback matches the session agent and keeps writer independence'
need t3-dispatch.md "$t3" 'otherwise report under hard rule 3'
forbid t3-dispatch.md "$t3" 'never switch.'

delegation=$(read_doc "$refs/delegation.md") || delegation=
need delegation.md "$delegation" 'no default-agent fallback'
need delegation.md "$delegation" '[role fallback](role-fallback.md)'

for mode in mode-full-delegation mode-organic; do
    need "$mode.md" "$(read_doc "$refs/$mode.md")" '(role fallback: <primary> -> <fallback>)'
done

profiles=$(read_doc "$refs/profiles.md") || profiles=
need profiles.md "$profiles" 'optional `fallback`'
need profiles.md "$profiles" '`resolve <role> --fallback`'

need README.md "$(read_doc "$root/README.md")" 'skills/odd-flow/references/role-fallback.md'

unreleased=$(read_doc "$root/CHANGELOG.md" | awk '/^## \[Unreleased\]/ { on = 1; next } /^## \[/ { on = 0 } on')
need 'CHANGELOG.md [Unreleased]' "$unreleased" 'references/role-fallback.md'
need 'CHANGELOG.md [Unreleased]' "$unreleased" '(#311)'

[ "$failed" -eq 0 ] && printf 'PASS role-fallback docs\n'
exit "$failed"
