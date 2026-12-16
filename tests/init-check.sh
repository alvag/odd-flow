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
  # ps answers for plan and fails for the replayed apply, which then detects Claude by the fixed order.
  nested_home="$T/nested-home"
  mkdir -p "$nested_home"
  nested_plan=$(isolated HOME="$nested_home" USERPROFILE="$nested_home" PATH="$T/fake-bin:$PATH" \
    CLAUDE_CODE_SESSION_ID=c ANTIGRAVITY_CONVERSATION_ID=a FAKE_PS_LOG="$T/nested-ps.log" FAKE_PS_MAX_CALLS=1 \
    FAKE_PS_CHAIN='/Users/u/.local/bin/agy|/Users/u/.local/bin/claude' python3 -I "$I" plan --mode organic); ec=$?
  nested_apply=$(printf '%s\n' "$nested_plan" | bash_apply_line)
  if [[ $ec == 0 && "$nested_plan" == "target: $nested_home/.gemini/GEMINI.md "* && "$nested_apply" == *"--target "* ]] &&
      isolated HOME="$nested_home" USERPROFILE="$nested_home" PATH="$T/fake-bin:$PATH" \
        CLAUDE_CODE_SESSION_ID=c ANTIGRAVITY_CONVERSATION_ID=a FAKE_PS_LOG="$T/nested-ps.log" FAKE_PS_MAX_CALLS=1 \
        FAKE_PS_CHAIN='/Users/u/.local/bin/agy|/Users/u/.local/bin/claude' bash -c "$nested_apply" >/dev/null &&
      cmp -s "$nested_home/.gemini/GEMINI.md" "$T/organic" && [[ ! -e "$nested_home/.claude" ]]; then
    ok "apply replays the detected target when ps fails after plan"
  else
    ko "apply replays the detected target when ps fails after plan" "ec=$ec plan=$nested_plan apply=$nested_apply"
  fi
  # exec keeps the stub's pid on sleep, so the timeout kill closes the pipes.
  mkdir -p "$T/hung-bin"
  printf '#!/bin/sh\nexec sleep 30\n' > "$T/hung-bin/ps"
  chmod +x "$T/hung-bin/ps"
  out=$(isolated PATH="$T/hung-bin:$PATH" CLAUDE_CODE_SESSION_ID=c ANTIGRAVITY_CONVERSATION_ID=a \
    python3 -I "$I" plan --target "$T/hung-ps.md"); ec=$?
  [[ $ec == 0 && "$out" == *$'\n'"mode: organic ("* ]] && ok "a hung ps falls back within the mode deadline" || ko "hung ps mode deadline" "ec=$ec $out"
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

# Config-dir env overrides (CLAUDE_CONFIG_DIR and CODEX_HOME) and fallback when unset or empty.
env_home="$T/env-home"
mkdir -p "$env_home"
custom_claude="$T/custom-claude"
out=$(isolated HOME="$env_home" USERPROFILE="$env_home" CLAUDE_CONFIG_DIR="$custom_claude" python3 -I "$I" plan --runtime claude --mode organic); ec=$?
[[ $ec == 0 ]] && target_is "$custom_claude/CLAUDE.md" "$out" && ok "CLAUDE_CONFIG_DIR sets Claude target in plan" || ko "CLAUDE_CONFIG_DIR plan" "$out"
out=$(isolated HOME="$env_home" USERPROFILE="$env_home" CLAUDE_CONFIG_DIR="$custom_claude" python3 -I "$I" apply --runtime claude --mode organic); ec=$?
[[ $ec == 0 && -f "$custom_claude/CLAUDE.md" && ! -e "$env_home/.claude/CLAUDE.md" ]] && ok "CLAUDE_CONFIG_DIR writes Claude target without touching ~/.claude" || ko "CLAUDE_CONFIG_DIR apply" "$out"
out=$(isolated HOME="$env_home" USERPROFILE="$env_home" CLAUDE_CONFIG_DIR="" python3 -I "$I" plan --runtime claude --mode organic); ec=$?
[[ $ec == 0 ]] && target_is "$env_home/.claude/CLAUDE.md" "$out" && [[ "$(printf '%s\n' "$out" | bash_apply_line)" == *"--target "*".claude/CLAUDE.md" ]] && ok "empty CLAUDE_CONFIG_DIR falls back to ~/.claude/CLAUDE.md, pinned in apply" || ko "empty CLAUDE_CONFIG_DIR" "$out"

custom_codex="$T/custom-codex"
out=$(isolated HOME="$env_home" USERPROFILE="$env_home" CODEX_HOME="$custom_codex" python3 -I "$I" plan --runtime codex --mode organic); ec=$?
[[ $ec == 0 ]] && target_is "$custom_codex/AGENTS.md" "$out" && ok "CODEX_HOME sets Codex target in plan" || ko "CODEX_HOME plan" "$out"
out=$(isolated HOME="$env_home" USERPROFILE="$env_home" CODEX_HOME="$custom_codex" python3 -I "$I" apply --runtime codex --mode organic); ec=$?
[[ $ec == 0 && -f "$custom_codex/AGENTS.md" && ! -e "$env_home/.codex/AGENTS.md" ]] && ok "CODEX_HOME writes Codex target without touching ~/.codex" || ko "CODEX_HOME apply" "$out"
out=$(isolated HOME="$env_home" USERPROFILE="$env_home" CODEX_HOME="" python3 -I "$I" plan --runtime codex --mode organic); ec=$?
[[ $ec == 0 ]] && target_is "$env_home/.codex/AGENTS.md" "$out" && [[ "$(printf '%s\n' "$out" | bash_apply_line)" == *"--target "*".codex/AGENTS.md" ]] && ok "empty CODEX_HOME falls back to ~/.codex/AGENTS.md, pinned in apply" || ko "empty CODEX_HOME" "$out"

mkdir -p "$T/env-plan-a" "$T/env-apply-b"
env_plan_a=$(cd "$T/env-plan-a" && pwd -P)
env_apply_b=$(cd "$T/env-apply-b" && pwd -P)
for env_case in "CODEX_HOME:codex:rel-codex:AGENTS.md" "CLAUDE_CONFIG_DIR:claude:rel-claude:CLAUDE.md"; do
    IFS=: read -r var_name rt rel_dir file_name <<< "$env_case"
    rel_plan=$(cd "$env_plan_a" && isolated HOME="$env_home" USERPROFILE="$env_home" env "$var_name=$rel_dir" python3 -I "$I" plan --runtime "$rt" --mode organic); ec=$?
    rel_apply=$(printf '%s\n' "$rel_plan" | bash_apply_line)
    if [[ $ec == 0 ]] && target_is "$env_plan_a/$rel_dir/$file_name" "$rel_plan" && [[ "$rel_apply" == *"--target "* ]] &&
        (cd "$env_apply_b" && isolated HOME="$env_home" USERPROFILE="$env_home" env "$var_name=$rel_dir" bash -c "$rel_apply" >/dev/null) &&
        cmp -s "$env_plan_a/$rel_dir/$file_name" "$T/organic" &&
        [[ ! -e "$env_apply_b/$rel_dir" ]]; then
        ok "relative $var_name pins absolute target across directories"
    else
        ko "relative $var_name pins absolute target across directories" "ec=$ec plan=$rel_plan apply=$rel_apply"
    fi
done

mkdir -p "$T/sym-env/work" "$T/sym-env/private/sub"
python3 -I -c 'import os, sys
try:
    os.symlink(sys.argv[1], sys.argv[2], target_is_directory=True)
except OSError as exc:
    if getattr(exc, "winerror", None) == 1314:
        sys.exit(77)
    raise' "$T/sym-env/private/sub" "$T/sym-env/work/link"; sym_ec=$?
if [[ $sym_ec == 77 ]]; then
    echo "SKIP env symlink+parent target: symlinks require elevated privilege on Windows"
elif [[ $sym_ec == 0 ]]; then
    sym_plan=$(isolated HOME="$env_home" USERPROFILE="$env_home" CODEX_HOME="$T/sym-env/work/link/.." python3 -I "$I" plan --runtime codex --mode organic); ec=$?
    sym_apply=$(printf '%s\n' "$sym_plan" | bash_apply_line)
    if [[ $ec == 0 ]] && [[ "$sym_apply" == *"--target "* ]] &&
        isolated HOME="$env_home" USERPROFILE="$env_home" bash -c "$sym_apply" >/dev/null &&
        cmp -s "$T/sym-env/private/AGENTS.md" "$T/organic" &&
        [[ ! -e "$T/sym-env/work/AGENTS.md" ]]; then
        ok "CODEX_HOME symlink+parent pins physical target in apply"
    else
        ko "CODEX_HOME symlink+parent pins physical target in apply" "ec=$ec plan=$sym_plan apply=$sym_apply"
    fi
else
    ko "CODEX_HOME symlink+parent pins physical target in apply" "could not create symlink"
fi

mkdir -p "$T/env-cwd"
out=$(cd "$T/env-cwd" && isolated HOME="$env_home" USERPROFILE="$env_home" CLAUDE_CONFIG_DIR="rel-claude" python3 -I "$I" apply --runtime claude --mode organic); ec=$?
[[ $ec == 0 && -f "$T/env-cwd/rel-claude/CLAUDE.md" ]] && ok "relative CLAUDE_CONFIG_DIR resolves relative to cwd" || ko "relative CLAUDE_CONFIG_DIR" "$out"
out=$(cd "$T/env-cwd" && isolated HOME="$env_home" USERPROFILE="$env_home" CLAUDE_CONFIG_DIR="~/tilde-claude" python3 -I "$I" apply --runtime claude --mode organic); ec=$?
[[ $ec == 0 && -f "$T/env-cwd/~/tilde-claude/CLAUDE.md" && ! -e "$env_home/tilde-claude/CLAUDE.md" ]] && ok "CLAUDE_CONFIG_DIR does not expand tilde" || ko "tilde CLAUDE_CONFIG_DIR" "$out"
out=$(isolated HOME="$env_home" USERPROFILE="$env_home" CLAUDE_CONFIG_DIR="$custom_claude" python3 -I "$I" plan --runtime claude --mode organic --target "$T/override.md"); ec=$?
[[ $ec == 0 ]] && target_is "$T/override.md" "$out" && ok "--target overrides CLAUDE_CONFIG_DIR" || ko "target override env" "$out"

# Line ending preservation: CRLF and LF across plan, apply, and remove.
crlf_round="$T/crlf-round.md"
python3 -I -c 'import pathlib, sys; pathlib.Path(sys.argv[1]).write_bytes(b"foo\r\n")' "$crlf_round"
out=$(run apply --mode organic --target "$crlf_round"); ec=$?
crlf_plan=$(run plan --mode organic --target "$crlf_round"); crlf_plan_ec=$?
crlf_check=$(python3 -I -c 'import pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_bytes()
expected = b"foo\r\n\r\n" + pathlib.Path(sys.argv[2]).read_bytes().replace(b"\n", b"\r\n")
assert raw == expected, (raw[:80], expected[:80])
assert b"\n" not in raw.replace(b"\r\n", b"")
' "$crlf_round" "$T/organic" 2>&1); cmp_ec=$?
[[ $ec == 0 && $cmp_ec == 0 && $crlf_plan_ec == 0 && "$crlf_plan" == *"status: up to date, nothing to write"* ]] &&
    ok "apply writes CRLF block on CRLF file and plan detects up to date" ||
    ko "CRLF apply/plan" "ec=$ec cmp=$cmp_ec plan_ec=$crlf_plan_ec $crlf_check"
out=$(run remove --target "$crlf_round"); ec=$?
raw_after=$(python3 -I -c 'import pathlib, sys; sys.stdout.buffer.write(pathlib.Path(sys.argv[1]).read_bytes())' "$crlf_round")
[[ $ec == 0 ]] && python3 -I -c 'import pathlib, sys; assert pathlib.Path(sys.argv[1]).read_bytes() == b"foo\r\n"' "$crlf_round" 2>/dev/null &&
    ok "remove round-trip restores exact CRLF file" || ko "CRLF remove round-trip" "$out"

crlf_surround="$T/crlf-surround.md"
python3 -I -c 'import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_bytes(b"# Top\r\n\r\nKeep.\r\n\r\n<!-- odd-flow:core -->\r\nold\r\n<!-- /odd-flow:core -->\r\n\r\nTail.\r\n")
' "$crlf_surround"
out=$(run apply --mode organic --target "$crlf_surround"); ec=$?
surround_check=$(python3 -I -c 'import pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_bytes()
expected = b"# Top\r\n\r\nKeep.\r\n\r\n" + pathlib.Path(sys.argv[2]).read_bytes().replace(b"\n", b"\r\n") + b"\r\nTail.\r\n"
assert raw == expected
' "$crlf_surround" "$T/organic" 2>&1); surround_ec=$?
[[ $ec == 0 && $surround_ec == 0 ]] && ok "apply on CRLF file with surrounding text preserves every surrounding byte" || ko "CRLF surrounding" "$surround_check"

crlf_extra="$T/crlf-extra.md"
python3 -I -c 'import pathlib, sys
block = pathlib.Path(sys.argv[2]).read_bytes().replace(b"\n", b"\r\n")
pathlib.Path(sys.argv[1]).write_bytes(b"foo\r\n\r\n\r\n" + block)
' "$crlf_extra" "$T/organic"
out=$(run remove --target "$crlf_extra"); ec=$?
[[ $ec == 0 ]] && python3 -I -c 'import pathlib, sys; raw = pathlib.Path(sys.argv[1]).read_bytes(); assert raw == b"foo\r\n\r\n", repr(raw)' "$crlf_extra" &&
    ok "remove drops only one CRLF separator and preserves extra blank line" || ko "CRLF remove extra blank" "$out"

lf_extra="$T/lf-extra.md"
python3 -I -c 'import pathlib, sys
block = pathlib.Path(sys.argv[2]).read_bytes()
pathlib.Path(sys.argv[1]).write_bytes(b"foo\n\n\n" + block)
' "$lf_extra" "$T/organic"
out=$(run remove --target "$lf_extra"); ec=$?
[[ $ec == 0 ]] && python3 -I -c 'import pathlib, sys; raw = pathlib.Path(sys.argv[1]).read_bytes(); assert raw == b"foo\n\n", repr(raw)' "$lf_extra" &&
    ok "remove drops only one LF separator and preserves extra blank line" || ko "LF remove extra blank" "$out"

lf_round="$T/lf-round.md"
python3 -I -c 'import pathlib, sys; pathlib.Path(sys.argv[1]).write_bytes(b"foo\n")' "$lf_round"
out=$(run apply --mode organic --target "$lf_round"); ec=$?
lf_plan=$(run plan --mode organic --target "$lf_round"); lf_plan_ec=$?
lf_check=$(python3 -I -c 'import pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_bytes()
expected = b"foo\n\n" + pathlib.Path(sys.argv[2]).read_bytes()
assert raw == expected and b"\r" not in raw
' "$lf_round" "$T/organic" 2>&1); lf_ec=$?
out=$(run remove --target "$lf_round"); rem_ec=$?
[[ $ec == 0 && $lf_ec == 0 && $lf_plan_ec == 0 && "$lf_plan" == *"status: up to date, nothing to write"* && $rem_ec == 0 ]] &&
    python3 -I -c 'import pathlib, sys; assert pathlib.Path(sys.argv[1]).read_bytes() == b"foo\n"' "$lf_round" 2>/dev/null &&
    ok "LF file preserved across apply, plan, and remove round-trip" || ko "LF round-trip" "$lf_check"

echo "passed=$pass failed=$fail"
[[ $fail == 0 ]]
