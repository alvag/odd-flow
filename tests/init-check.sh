#!/usr/bin/env bash
# Behavioral checks for odd-flow scripts/init.py against scratch files only.
set -u
I="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/skills/odd-flow/scripts/init.py"
tmp=${TMPDIR:-/tmp}
T=$(mktemp -d "${tmp%/}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT
pass=0; fail=0
ok() { pass=$((pass+1)); echo "PASS $1"; }
ko() { fail=$((fail+1)); echo "FAIL $1: $2"; }
isolated() { env -i HOME="$T/home" USERPROFILE="$T/home" PATH="$PATH" ODD_FLOW_HOME="$T/profiles" "$@" 2>&1; }
run() { isolated python3 -I "$I" "$@"; }

assets="$(dirname "$I")/../assets"
expected_block() {
    python3 -I -X utf8 -c 'import pathlib, sys
print("<!-- odd-flow:core -->")
print(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").strip("\n"))
print("<!-- /odd-flow:core -->")' "$assets/$1"
}
expected_block core-block.md > "$T/organic"
expected_block core-block-full-delegation.md > "$T/full-delegation"

windows_plan() {
    isolated python3 -I -B -X utf8 -c '
import os, sys
from unittest.mock import patch
sys.path.insert(0, os.path.dirname(sys.argv[1]))
import init
sys.stdout.reconfigure(newline="\n")
with patch.object(init.os, "name", "nt"):
    sys.exit(init.main(["plan", "--mode", "organic", "--target", sys.argv[2]]))' "$I" "$1"
}

windows_output=$(windows_plan "$T/O'Brien AGENTS.md"); ec=$?
[[ $ec == 0 && "$windows_output" == *"apply (PowerShell): & "*" 'apply' '--mode' 'organic' '--target' '"*"O''Brien AGENTS.md'"$'\n'"apply (bash): "*" apply --mode organic --target "*"O'\"'\"'Brien AGENTS.md'"$'\n'* ]] &&
    ok "Windows plan prints labeled PowerShell and bash apply commands" ||
    ko "Windows plan prints labeled PowerShell and bash apply commands" "exit $ec or wrong labels and quoting"

# Check the escaping independently of the line label so missing quote doubling is its own RED.
windows_output=$(windows_plan "$T/O’Brien a‘b‚c‛d.md"); ec=$?
[[ $ec == 0 && "$windows_output" == *": & "*"O’’Brien a‘‘b‚‚c‛‛d.md'"$'\n'* ]] &&
    ok "Windows plan doubles typographic single quotes in PowerShell" ||
    ko "Windows plan doubles typographic single quotes in PowerShell" "exit $ec or wrong typographic quoting"

bash_apply_line() { sed -n -e $'s/\r$//' -e 's/^apply: //p' -e 's/^apply (bash): //p'; }

m="$T/mode target.md"
out=$(isolated ODD_ORCHESTRATOR_MODE=full-delegation python3 -I "$I" plan --runtime codex --target "$m"); ec=$?
[[ $ec == 0 && "$out" == *"mode: full-delegation (env ODD_ORCHESTRATOR_MODE); block: assets/core-block-full-delegation.md"* ]] && ok "plan names resolved mode, source and asset" || ko "plan names resolved mode, source and asset" "exit $ec or missing mode line"

apply_cmd=$(printf '%s\n' "$out" | bash_apply_line)
if [[ "$apply_cmd" == *"--runtime codex"* && "$apply_cmd" == *"--mode full-delegation"* && "$apply_cmd" == *"--target "* ]] &&
    isolated ODD_ORCHESTRATOR_MODE=organic bash -c "$apply_cmd" >/dev/null &&
    cmp -s "$m" "$T/full-delegation"; then
    ok "plan prints a runnable apply command pinned to its mode and arguments"
else
    ko "plan prints a runnable apply command pinned to its mode and arguments" "command: $apply_cmd"
fi

mkdir "$T/plan-cwd" "$T/apply-cwd"
plan_cwd=$(cd "$T/plan-cwd" && pwd -P)
relative_target=$(cd "$plan_cwd" && isolated python3 -I -c 'import os, sys; sys.stdout.write(os.path.abspath("relative target.md"))')
relative_plan=$(cd "$plan_cwd" && run plan --mode organic --target 'relative target.md'); ec=$?
relative_apply=$(printf '%s\n' "$relative_plan" | bash_apply_line)
if [[ $ec == 0 && -n "$relative_target" && "$relative_plan" == "target: $relative_target (will be created)"* && -n "$relative_apply" ]] &&
    (cd "$T/apply-cwd" && isolated bash -c "$relative_apply" >/dev/null) &&
    cmp -s "$T/plan-cwd/relative target.md" "$T/organic" &&
    [[ ! -e "$T/apply-cwd/relative target.md" ]]; then
    ok "a relative target is pinned to the plan directory"
else
    ko "a relative target is pinned to the plan directory" "plan exit $ec or replay did not write the planned file"
fi

if isolated ODD_ORCHESTRATOR_MODE=invalid python3 -I "$I" apply --mode organic --target "$T/explicit.md" >/dev/null &&
    cmp -s "$T/explicit.md" "$T/organic" &&
    isolated ODD_ORCHESTRATOR_MODE=full-delegation python3 -I "$I" apply --target "$T/resolved.md" >/dev/null &&
    cmp -s "$T/resolved.md" "$T/full-delegation"; then
    ok "apply uses an explicit mode without resolving, or resolves when omitted"
else
    ko "apply uses an explicit mode without resolving, or resolves when omitted" "apply failed or installed a different block"
fi

session_plan=$(isolated CLAUDE_CODE_SESSION_ID=init-test python3 -I "$(dirname "$I")/profile.py" session-mode full-delegation &&
    isolated CLAUDE_CODE_SESSION_ID=init-test python3 -I "$I" plan --target "$T/session.md"); ec=$?
[[ "$out" == *"warning:"*"session-only"*"persistent"* && $ec == 0 &&
    "$session_plan" == *"session (CLAUDE_CODE_SESSION_ID)"*"warning:"*"session-only"*"persistent"* ]] &&
    ok "plan warns when persisting a mode from the environment or session" ||
    ko "plan warns when persisting a mode from the environment or session" "session exit $ec or missing warning"

warning=$(printf '%s\n' "$session_plan" | sed -n '/^warning: /p')
env_apply=$(isolated ODD_ORCHESTRATOR_MODE=full-delegation python3 -I "$I" apply --target "$T/apply-env.md"); env_ec=$?
session_apply=$(isolated CLAUDE_CODE_SESSION_ID=init-test python3 -I "$I" apply --target "$T/session.md"); session_ec=$?
current_apply=$(isolated CLAUDE_CODE_SESSION_ID=init-test python3 -I "$I" apply --target "$T/session.md"); current_ec=$?
explicit_apply=$(isolated ODD_ORCHESTRATOR_MODE=full-delegation python3 -I "$I" apply --mode organic --target "$T/apply-explicit.md"); explicit_ec=$?
if [[ -n "$warning" && $env_ec == 0 && $session_ec == 0 && $current_ec == 0 && $explicit_ec == 0 &&
    "$env_apply" == *"odd-flow block written"*"mode: full-delegation"*"assets/core-block-full-delegation.md"*"$warning"* &&
    "$session_apply" == *"odd-flow block written"*"mode: full-delegation"*"assets/core-block-full-delegation.md"*"$warning"* &&
    "$current_apply" == *"up to date, nothing written"*"mode: full-delegation"*"$warning"* &&
    "$explicit_apply" == *"odd-flow block written"*"mode: organic"*"assets/core-block.md"* && "$explicit_apply" != *"warning:"* ]]; then
    ok "apply reports the mode and asset and warns only on session-only resolution"
else
    ko "apply reports the mode and asset and warns only on session-only resolution" "missing mode, asset or expected warning"
fi

selection="$T/profile-selection"
mkdir "$selection"
printf '%s\n' '{"default":"B","profiles":{"A":{},"B":{}},"workflow":{"B":{"orchestratorMode":"full-delegation"}}}' > "$selection/profiles.json"
P="$(dirname "$I")/profile.py"
profile_session() { isolated ODD_FLOW_HOME="$selection" CLAUDE_CODE_SESSION_ID=init-profile-test python3 -I "$@"; }

out=$(profile_session "$P" use B &&
    profile_session "$I" plan --target "$T/profile-plan.md"); ec=$?
[[ -n "$warning" && $ec == 0 && "$out" == *"mode: full-delegation (profile B); block:"*"$warning"* ]] &&
    ok "plan warns for a session profile with an explicit workflow mode" || ko "plan warns for a session profile with an explicit workflow mode" "$out"

out=$(profile_session "$I" apply --target "$T/profile-apply.md"); ec=$?
[[ -n "$warning" && $ec == 0 && "$out" == *"mode: full-delegation; block:"*"$warning"* ]] &&
    cmp -s "$T/profile-apply.md" "$T/full-delegation" &&
    ok "apply warns when installing the session profile's block" || ko "apply warns when installing the session profile's block" "$out"

out=$(profile_session "$P" use A &&
    profile_session "$I" plan --target "$T/profile-plan.md"); ec=$?
[[ -n "$warning" && $ec == 0 && "$out" == *"mode: organic (default); block:"*"$warning"* ]] &&
    ok "plan warns for a session profile with implicit organic mode" || ko "plan warns for a session profile with implicit organic mode" "$out"

out=$(isolated ODD_FLOW_HOME="$selection" ODD_PROFILE=A python3 -I "$I" plan --target "$T/profile-plan.md"); ec=$?
[[ -n "$warning" && $ec == 0 && "$out" == *"mode: organic (default); block:"*"$warning"* ]] &&
    ok "plan warns for a profile selected by ODD_PROFILE" || ko "plan warns for a profile selected by ODD_PROFILE" "$out"

out=$(isolated ODD_FLOW_HOME="$selection" python3 -I "$I" plan --target "$T/profile-plan.md"); ec=$?
[[ $ec == 0 && "$out" == *"mode: full-delegation (profile B); block:"* && "$out" != *"warning:"* ]] &&
    ok "plan does not warn for the file default profile" || ko "plan does not warn for the file default profile" "$out"

out=$(profile_session "$I" plan --mode full-delegation --target "$T/profile-plan.md"); ec=$?
[[ $ec == 0 && "$out" == *"mode: full-delegation (--mode); block:"* && "$out" != *"warning:"* ]] &&
    ok "plan does not warn when explicit mode bypasses a session profile" || ko "plan does not warn when explicit mode bypasses a session profile" "$out"

refuses=1
for command in plan apply; do
    refused=$(isolated ODD_ORCHESTRATOR_MODE=invalid python3 -I "$I" "$command" --target "$T/refused.md"); ec=$?
    unknown=$(isolated python3 -I -c 'import os, subprocess, sys
from unittest.mock import patch
sys.path.insert(0, os.path.dirname(sys.argv[1]))
import init
result = subprocess.CompletedProcess([], 0, b"{\"mode\": \"invalid\", \"source\": \"default\"}", b"")
with patch("subprocess.run", return_value=result):
    sys.exit(init.main(sys.argv[2:]))' "$I" "$command" --target "$T/refused.md"); unknown_ec=$?
    [[ $ec == 2 && "$refused" == *"--mode"* && $unknown_ec == 2 && "$unknown" == *"--mode"* && ! -e "$T/refused.md" ]] || refuses=0
done
[[ $refuses == 1 ]] && ok "plan and apply refuse failed resolution and unknown modes" || ko "plan and apply refuse failed resolution and unknown modes" "expected exit 2, --mode guidance and no write"

profile_source_state=$(isolated python3 -I -c 'import json, runpy, subprocess, sys
from unittest.mock import patch
init = runpy.run_path(sys.argv[1])
for extra in ({}, {"profile_source": None}, {"profile_source": ""}, {"profile_source": 1}):
    state = {"mode": "organic", "source": "default", **extra}
    result = subprocess.CompletedProcess([], 0, json.dumps(state).encode("utf-8"), b"")
    with patch("subprocess.run", return_value=result):
        try:
            resolved = init["resolve_mode"](None)
        except init["InitError"]:
            assert extra.get("profile_source") in ("", 1), state
        else:
            assert extra.get("profile_source") is None and resolved == ("organic", "default"), state
' "$I"); ec=$?
[[ $ec == 0 ]] && ok "resolution accepts absent or null profile sources but rejects invalid values" ||
    ko "resolution accepts absent or null profile sources but rejects invalid values" "$profile_source_state"

cp "$T/organic" "$T/stale.md"
stale=$(isolated ODD_ORCHESTRATOR_MODE=full-delegation python3 -I "$I" plan --target "$T/stale.md"); ec=$?
printf '<!-- odd-flow:core -->\nold\n<!-- /odd-flow:core -->\n' > "$T/old.md"
old=$(run plan --target "$T/old.md"); old_ec=$?
[[ $ec == 0 && "$stale" == *"installed mode: organic"*"status: changes pending"* &&
    $old_ec == 0 && "$old" == *"installed mode: unknown"*"status: changes pending"* ]] &&
    ok "plan identifies a different or unrecognized installed block" ||
    ko "plan identifies a different or unrecognized installed block" "missing installed mode or pending status"

f="$T/new/CLAUDE.md"
out=$(run plan --target "$f"); [[ $? == 0 && "$out" == *"will be created"* && ! -e "$f" ]] && ok "plan writes nothing" || ko "plan writes nothing" "$out"
out=$(run apply --target "$f"); [[ $? == 0 && "$out" == *"(new file)"* && $(grep -c '<!-- odd-flow:core -->' "$f") == 1 ]] && ok "apply creates file with one block" || ko "apply creates" "$out"
out=$(run apply --target "$f"); [[ "$out" == *"up to date"* ]] && ok "apply is idempotent" || ko "idempotent" "$out"

g="$T/user.md"; printf '# Mine\n\nKeep this line.\n' > "$g"; cp "$g" "$T/user.orig"
run apply --target "$g" >/dev/null
head -3 "$g" | tr -d '\r' | cmp -s - "$T/user.orig" && ok "user text above block preserved byte for byte" || ko "preserve prefix" "$(head -3 "$g")"
ls "$T"/user.md.bak-odd-flow-* >/dev/null 2>&1 && ok "backup created before write" || ko "backup" "none"

printf '\nTrailing user text.\n' >> "$g"
python3 -I -c 'import sys
from pathlib import Path
p = Path(sys.argv[1])
text = p.read_text(encoding="utf-8")
with p.open("w", encoding="utf-8", newline="\n") as handle:
    handle.write(text.replace("## ODD workflow (odd-flow)", "## OLD BLOCK"))' "$g" &&
grep -q '## OLD BLOCK' "$g" &&
run apply --target "$g" >/dev/null &&
[[ $(grep -c '<!-- odd-flow:core -->' "$g") == 1 && $(grep -c 'OLD BLOCK' "$g") == 0 && $(grep -c 'Trailing user text.' "$g") == 1 && $(grep -c 'Keep this line.' "$g") == 1 ]] && ok "stale block replaced in place, text after it kept" || ko "replace" "$(grep -n 'odd-flow\|OLD\|Trailing\|Keep' "$g")"

d="$T/dup.md"; cat "$g" "$g" > "$d"
out=$(run apply --target "$d"); [[ $? == 2 && "$out" == *"more than one odd-flow block"* ]] && ok "two blocks refused" || ko "dup" "$out"
u="$T/unbal.md"; printf 'x\n<!-- odd-flow:core -->\nbody\n' > "$u"
out=$(run apply --target "$u"); [[ $? == 2 && "$out" == *"unbalanced"* ]] && ok "unbalanced marker refused" || ko "unbal" "$out"
windows=false
if python3 -I -c 'import os, sys; sys.exit(os.name != "nt")'; then windows=true; fi
native_path() { python3 -I -c 'import os, sys; sys.stdout.write(os.path.abspath(sys.argv[1]))' "$1"; }

link="$T/link.md"
python3 -I -c 'import os, sys
try:
    os.symlink(sys.argv[1], sys.argv[2])
except OSError as exc:
    if getattr(exc, "winerror", None) == 1314:
        sys.exit(77)
    raise' "$g" "$link"; ec=$?
if [[ $ec == 77 ]]; then
    echo "SKIP symlink: symlinks require elevated privilege on Windows"
elif [[ $ec == 0 ]]; then
    out=$(run apply --target "$link")
    [[ $? == 2 && "${out%$'\r'}" == "odd-flow init: $(native_path "$link") is a symlink; pass --target with the real file" ]] &&
        ok "symlink target refused" || ko "symlink" "$out"
else
    ko "symlink" "could not create a symlink"
fi

mkdir -p "$T/home/.claude" || exit 1
fifo="$T/home/.claude/CLAUDE.md"
if mkfifo "$fifo" 2>/dev/null &&
    python3 -I -c 'import os, stat, sys; sys.exit(not stat.S_ISFIFO(os.lstat(sys.argv[1]).st_mode))' "$fifo"; then
    out=$(isolated python3 -I -c '
import subprocess, sys
try:
    sys.exit(subprocess.run([sys.executable, "-I", *sys.argv[1:]], timeout=5).returncode)
except subprocess.TimeoutExpired:
    sys.exit("init timed out opening a FIFO")
' "$I" plan --runtime claude --mode organic); ec=$?
    [[ $ec == 2 && "${out%$'\r'}" == "odd-flow init: $(native_path "$fifo") is not a regular file" ]] &&
        ok "FIFO target refused without blocking" ||
        ko "FIFO target refused without blocking" "exit $ec: $out"
elif $windows; then
    echo "SKIP FIFO target refused without blocking: mkfifo is not supported on Windows"
else
    ko "FIFO target refused without blocking" "could not create FIFO"
fi
rm -f -- "$fifo"

inaccessible="inaccessible instructions directory is not treated as absent"
if ! $windows && [[ $(id -u) == 0 ]]; then
    echo "SKIP $inaccessible: running as root"
else
    printf 'Personal rules.\n' > "$fifo"
    trap 'chmod 700 "$T/home/.claude"; rm -rf -- "$T"' EXIT
    chmod 000 "$T/home/.claude"
    if $windows && python3 -I -c 'import os, sys; os.listdir(sys.argv[1])' "$T/home/.claude" 2>/dev/null; then
        echo "SKIP $inaccessible: POSIX chmod 000 does not restrict access on Windows"
    else
        out=$(isolated LC_ALL=C python3 -I "$I" plan --runtime claude --mode organic); ec=$?
        [[ $ec == 2 && "$out" == "odd-flow init: "*"Permission denied"* && "$out" != *Traceback* ]] &&
            ok "$inaccessible" || ko "$inaccessible" "exit $ec: $out"
    fi
    chmod 700 "$T/home/.claude"
fi

file_mode() {
    python3 -I -c 'import os, stat, sys; sys.stdout.write(format(stat.S_IMODE(os.stat(sys.argv[1]).st_mode), "o"))' "$1"
}
mode_skip=false
if $windows && touch "$T/mode-probe" && chmod 640 "$T/mode-probe" &&
    [[ $(file_mode "$T/mode-probe") == 666 ]]; then
    mode_skip=true
fi

chmod 600 "$g"
cp "$g" "$T/before-remove"
ln "$g" "$T/remove-link"
out=$(run remove --target "$g"); [[ $? == 0 && $(grep -c 'odd-flow:core' "$g") == 0 && $(grep -c 'Keep this line.' "$g") == 1 && $(grep -c 'Trailing user text.' "$g") == 1 ]] && ok "remove deletes only the block" || ko "remove" "$out"
if ! cmp -s "$T/before-remove" "$T/remove-link"; then
    ko "remove uses atomic replacement" "the hard link's content changed"
elif [[ $(grep -c 'odd-flow:core' "$g") != 0 ]]; then
    ko "remove uses atomic replacement" "the target still has the block"
elif [[ -n $(find "$T" -name '.odd-flow-*' -print) ]]; then
    ko "remove uses atomic replacement" "a temporary file remains"
elif $mode_skip; then
    ok "remove replaces the inode and leaves no temporary files"
    echo "SKIP remove uses atomic replacement mode check: POSIX file mode 640 is not supported on Windows"
elif [[ $(file_mode "$g") != 600 ]]; then
    ko "remove uses atomic replacement" "the target mode changed"
else
    ok "remove replaces the inode, preserves mode and leaves no temporary files"
fi

out=$(run plan); [[ $? == 2 && "$out" == *"cannot detect the agent runtime"* ]] && ok "no runtime detected: refuses" || ko "detect" "$out"
target_is() {
    local line expected
    line="${2%%$'\n'*}"
    line="${line%$'\r'}"
    expected=$(native_path "$1")
    [[ "${line//\\//}" == "target: ${expected//\\//} (will be created)" ]]
}
out=$(isolated CODEX_THREAD_ID=x python3 -I "$I" plan)
[[ $? == 0 ]] && target_is "$T/home/.codex/AGENTS.md" "$out" && ok "codex detected from session var" || ko "codex detect" "$out"
out=$(isolated ANTIGRAVITY_CONVERSATION_ID=x python3 -I "$I" plan)
[[ $? == 0 ]] && target_is "$T/home/.gemini/GEMINI.md" "$out" && ok "antigravity detected from session var" || ko "agy detect" "$out"

. "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/fake-ps.sh"
if [[ $fake_ps_supported == true ]]; then
  fake_ps "$T/fake-bin"
  out=$(isolated PATH="$T/fake-bin:$PATH" CLAUDE_CODE_SESSION_ID=c ANTIGRAVITY_CONVERSATION_ID=a \
    FAKE_PS_CHAIN='/Users/u/.local/bin/agy|/Users/u/.local/bin/claude' python3 -I "$I" plan)
  [[ $? == 0 && "$out" == "target: $T/home/.gemini/GEMINI.md "* ]] && ok "agy launched from Claude: antigravity detected" || ko "nested agy detect" "$out"
  out=$(isolated PATH="$T/fake-bin:$PATH" CLAUDE_CODE_SESSION_ID=c ANTIGRAVITY_CONVERSATION_ID=a \
    FAKE_PS_CHAIN='/Users/u/.local/bin/claude|/Users/u/.local/bin/agy' python3 -I "$I" plan)
  [[ $? == 0 && "$out" == "target: $T/home/.claude/CLAUDE.md "* ]] && ok "Claude launched from agy: claude detected" || ko "nested claude detect" "$out"
else
  echo "SKIP nested runtime detection: Windows keeps the fixed order"
fi

# failure during the atomic write must leave the target intact and no temp
h="$T/fail.md"; printf 'x\n<!-- odd-flow:core -->\nold\n<!-- /odd-flow:core -->\n' > "$h"; cp "$h" "$T/fail.orig"
out=$(python3 -I -c 'import sys,os; sys.path.insert(0,os.path.dirname(sys.argv[1])); import init
def boom(*a,**k): raise OSError(28,"injected")
init.os.replace=boom; sys.exit(init.main(["remove","--target",sys.argv[2]]))' "$I" "$h" 2>&1)
[[ $? == 2 && "$out" == *"injected"* ]] && cmp -s "$h" "$T/fail.orig" && [[ -z $(find "$T" -name '.odd-flow-*' -print) ]] && ok "failed write keeps the target and leaves no temp" || ko "failed write" "$out"
# a block-only file is emptied, mode kept
o="$T/only.md"; run apply --target "$o" >/dev/null; chmod 640 "$o"
out=$(run remove --target "$o")
if [[ $? != 0 || ! -f "$o" || -s "$o" ]]; then
    ko "block-only" "$out"
elif $mode_skip; then
    ok "block-only file emptied"
    echo "SKIP block-only file emptied, mode kept mode check: POSIX file mode 640 is not supported on Windows"
elif [[ $(file_mode "$o") == 640 ]]; then
    ok "block-only file emptied, mode kept"
else
    ko "block-only" "the target mode changed"
fi

echo "passed=$pass failed=$fail"
[[ $fail == 0 ]]
