#!/usr/bin/env bash
# Codex runtime binding of the hook scripts.
set -u
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$root/tests/sha256.sh"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$tmp"' EXIT
fail=0
check() { if eval "$2"; then echo "ok $1"; else echo "FAIL $1"; fail=1; fi; }
export HOME="$tmp/home" TMPDIR="$tmp"
windows=$(python3 -I -c 'import os; print(os.name)') || exit 1
if [ "$windows" = nt ]; then
  USERPROFILE=$(cygpath -w "$HOME") || exit 1
  export USERPROFILE
fi
unset CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID CODEX_SESSION_ID ANTIGRAVITY_CONVERSATION_ID ORCA_PANE_KEY ODD_FLOW_HOME ODD_ORCHESTRATOR_MODE ODD_PROFILE PLUGIN_ROOT PLUGIN_DATA CLAUDE_PLUGIN_ROOT CLAUDE_PLUGIN_DATA
mkdir -p "$HOME/.config/odd-flow"
cat > "$HOME/.config/odd-flow/profiles.json" <<'EOF'
{"default":"org","profiles":{"org":{"verify":{"agent":"claude"}},"fd":{"write":{"agent":"codex"}}},"workflow":{"fd":{"orchestratorMode":"full-delegation"}}}
EOF
CLAUDE_CODE_SESSION_ID=s1 python3 -I "$root/skills/odd-flow/scripts/profile.py" use fd >/dev/null
sha() { printf %s "$1" | sha256; }
# Run a hook on stdin and print its additional context. Without context, a Claude hook prints nothing and a
# Codex hook prints an empty one. A failed hook or any other output prints text that no check expects,
# because an exit status is lost inside "$(...)".
hook_context() {
  local runtime=$1 script=$2 event=UserPromptSubmit output
  if [ "$script" = session-start.py ]; then event=SessionStart; fi
  set --
  if [ "$runtime" = codex ]; then set -- --runtime codex; fi
  if ! output=$(python3 -I "$root/scripts/$script" "$@"); then echo "hook failed"; return; fi
  if [ "$runtime" = claude ] && [ -z "$output" ]; then return; fi
  printf '%s' "$output" | python3 -I -X utf8 -c '
import json, sys
runtime, event = sys.argv[1:]
output = json.load(sys.stdin)
context = output["hookSpecificOutput"]["additionalContext"]
assert output == {"hookSpecificOutput": {"hookEventName": event, "additionalContext": context}}, output
assert isinstance(context, str) and (context or runtime == "codex"), output
print(context)' "$runtime" "$event" || echo "invalid hook output"
}
out=$(echo '{"session_id":"c2","source":"startup"}' | CLAUDE_CODE_SESSION_ID=s1 PLUGIN_ROOT="$root" CLAUDE_PLUGIN_ROOT=/nonexistent hook_context codex session-start.py)
check "codex ignores inherited Claude session" '[[ "$out" == *"profile: org (file default); session key: CODEX_THREAD_ID; agent: codex"* ]]'
out=$(echo '{"session_id":"c2","prompt":"# Role: verify"}' | CLAUDE_CODE_SESSION_ID=s1 PLUGIN_ROOT="$root" PLUGIN_DATA="$tmp/pd" CLAUDE_PLUGIN_DATA="$tmp/cpd" hook_context codex prompt-submit.py)
check "codex marker under PLUGIN_DATA" '[ "$(cat "$tmp/pd/prompt-sessions/$(sha c2)")" = worker ] && [ ! -e "$tmp/cpd" ]'
worker_line="You are a dispatched worker. Follow your spec's role rules, not the coordinator rules from session start."
worker_reminder="You are a dispatched worker. Re-read your spec and follow its role rules."
check "codex organic worker gets role context" '[ "$out" = "$worker_line" ]'
for mode in organic full-delegation; do
  for source in resume compact; do
    out=$(printf '{"session_id":"c2","source":"%s"}\n' "$source" | ODD_ORCHESTRATOR_MODE=$mode PLUGIN_ROOT="$root" PLUGIN_DATA="$tmp/pd" hook_context codex session-start.py)
    check "codex $mode $source of a marked worker gives only the worker reminder" '[ "$out" = "$worker_reminder" ]'
  done
done
out=$(echo '{"session_id":"s3","source":"startup"}' | PLUGIN_ROOT=/nonexistent CODEX_THREAD_ID=c9 hook_context claude session-start.py)
check "claude mode keeps CLAUDE key" '[[ "$out" == *"session key: CLAUDE_CODE_SESSION_ID; agent: claude"* ]]'
out=$(echo '{"session_id":"s3","prompt":"# Role: write"}' | ODD_ORCHESTRATOR_MODE=full-delegation PLUGIN_DATA="$tmp/pd2" CLAUDE_PLUGIN_DATA="$tmp/cpd2" hook_context claude prompt-submit.py)
check "claude marker under CLAUDE_PLUGIN_DATA" '[ "$(cat "$tmp/cpd2/prompt-sessions/$(sha s3)")" = worker ] && [ ! -e "$tmp/pd2" ]'
check "claude full delegation worker gets role context" '[ "$out" = "$worker_line" ]'

switch_hook() {
  printf '{"session_id":"codex-switch","source":"resume","prompt":"hello"}\n' |
    PLUGIN_ROOT="$root" PLUGIN_DATA="$tmp/switch" CLAUDE_PLUGIN_DATA="$tmp/wrong" hook_context codex "$1"
}
mode_marker="$tmp/switch/session-modes/$(sha codex-switch)"
out=$(ODD_ORCHESTRATOR_MODE=full-delegation switch_hook session-start.py)
check "Codex SessionStart gives full-delegation context" '[[ "$out" == *"mode: full-delegation"* ]]'
check "Codex SessionStart records under PLUGIN_DATA" '[[ -f "$mode_marker" && "$(cat "$mode_marker")" == full-delegation && ! -e "$tmp/wrong" ]]'
out=$(switch_hook prompt-submit.py)
check "Codex organic switch emits exactly the notice" '[ "$out" = "odd-flow mode changed to organic (default); the session-start full-delegation rules no longer apply. Rules: skills/odd-flow/references/mode-organic.md." ]'
out=$(switch_hook prompt-submit.py)
check "Codex organic notice does not repeat" '[ -z "$out" ]'
seed="$tmp/seed"
out=$(printf '{"session_id":"codex-seed","prompt":"hello"}\n' | PLUGIN_DATA="$seed" hook_context codex prompt-submit.py)
mode_marker="$seed/session-modes/$(sha codex-seed)"
check "first Codex prompt seeds missing mode without a notice" '[[ -z "$out" && -f "$mode_marker" && "$(cat "$mode_marker")" == organic ]]'

run_ps() {
  local session=$1 prompt=$2 runtime=$3
  printf '{"session_id":"%s","prompt":%s}\n' "$session" "$prompt" |
    ODD_ORCHESTRATOR_MODE=full-delegation PLUGIN_ROOT="$root" PLUGIN_DATA="$tmp/$runtime" CLAUDE_PLUGIN_DATA="$tmp/$runtime" \
    hook_context "$runtime" prompt-submit.py
}
for rt in claude codex; do
  o2='"Please carry out this task from my Orca coordinator by following the brief I pasted below.\n\nx"'
  check "orca2 worker first prompt [$rt]" '[ "$(run_ps w9 "$o2" "$rt")" = "$worker_line" ]'
  check "worker line persists [$rt]" '[ "$(run_ps w9 "\"hello\"" "$rt")" = "$worker_line" ]'
  check "advise role marks worker [$rt]" '[ "$(run_ps a9 "\"# Role: advise\"" "$rt")" = "$worker_line" ]'
  check "first prompt without a mode change emits nothing [$rt]" '[ -z "$(run_ps p9 "\"hello\"" "$rt")" ]'
  check "parent gets no worker line [$rt]" '[[ "$(run_ps p9 "\"# Role: write\"" "$rt")" == "" ]]'
  check "repeat prompt without a mode change emits nothing [$rt]" '[ -z "$(run_ps p9 "\"again\"" "$rt")" ]'
  check "role must be whole first line [$rt]" '[[ "$(run_ps x9 "\"# Role: write extra\"" "$rt")" == "" ]]'
  check "no data dir keeps coordinator [$rt]" '[[ "$(printf "%s\n" "{\"session_id\":\"n9\",\"prompt\":\"# Role: write\"}" | ODD_ORCHESTRATOR_MODE=full-delegation PLUGIN_ROOT="$root" hook_context "$rt" prompt-submit.py)" == "" ]]'
  check "dispatched main session gets no worker line [$rt]" '[[ "$(run_ps m9 "\"You are working inside Orca, a multi-agent IDE.\nDispatch data\n\n=== TASK ===\r\n# odd-flow: main\r\nTask\"" "$rt")" == "" ]]'
  check "dispatched role worker keeps the worker line [$rt]" '[ "$(run_ps r9 "\"You are working inside Orca, a multi-agent IDE.\nDispatch data\n\n=== TASK ===\n# Role: write\nTask\"" "$rt")" = "$worker_line" ]'
done
export ODD_FLOW_STATE_DIR="$tmp"
windows_token_acl() {
  python3 -I - "$1" "$2" <<'PYTHON'
import os
from pathlib import Path
import subprocess
import sys

action, state = sys.argv[1:]
tokens = Path(state) / "worker-tokens"
system32 = Path(os.environ["SystemRoot"]) / "System32"
if action == "private":
    tokens.mkdir(parents=True)
    whoami = subprocess.run(
        [str(system32 / "whoami.exe"), "/user", "/fo", "csv", "/nh"],
        capture_output=True, timeout=10, check=True,
    )
    current_sid = whoami.stdout.strip().split(b'","')[1].rstrip(b'"').decode("ascii")
    args = ["/inheritance:r", "/grant:r", "*S-1-5-18:(OI)(CI)F",
            "*S-1-5-32-544:(OI)(CI)F", f"*{current_sid}:(OI)(CI)F"]
else:
    args = ["/grant", "*S-1-1-0:R"]
subprocess.run([str(system32 / "icacls.exe"), str(tokens), *args],
               capture_output=True, timeout=10, check=True)
PYTHON
}
if [ "$windows" = nt ]; then
  windows_token_acl private "$ODD_FLOW_STATE_DIR" || exit 1
else
  mkdir -m 700 "$ODD_FLOW_STATE_DIR/worker-tokens"
fi

issue() {
  python3 -I - "$1" "$2" "$3" <<'PYTHON'
import hashlib
import json
import os
from pathlib import Path
import sys
import time

token, role, age = sys.argv[1:]
record = Path(os.environ["ODD_FLOW_STATE_DIR"]) / "worker-tokens" / hashlib.sha256(token.encode("ascii")).hexdigest()
with os.fdopen(os.open(record, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as stream:
    json.dump({"role": role, "issuedAt": time.time_ns() // 1_000_000 - int(age)}, stream)
PYTHON
}
marker_prompt() {
  run_ps "$1" "\"Updated Orca dispatch\\n$2\"" codex
}
token=11111111111111111111111111111111
issue "$token" verify 0
out=$(marker_prompt trailing-worker "\\n  ODD-Flow-Worker: VeRiFy $token  \\n \\t\\n")
check "trailing token gives Codex worker context" '[ "$out" = "$worker_line" ]'
check "accepted Codex token record is removed" '[ ! -e "$ODD_FLOW_STATE_DIR/worker-tokens/$(sha "$token")" ]'
out=$(marker_prompt reused-token "odd-flow-worker: verify $token")
check "reused token leaves Codex coordinator context" '[[ "$out" == "" ]]'

token=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
issue "$token" write 0
dispatch="\"You are working inside Orca, a multi-agent IDE.\n# Role: write\n\nodd-flow-worker: write $token\""
for session in tokened-dispatch reused-tokened-dispatch; do
  out=$(run_ps "$session" "$dispatch" codex)
  check "$session gives Codex worker context" '[ "$out" = "$worker_line" ]'
  check "$session leaves no Codex token record" '[ ! -e "$ODD_FLOW_STATE_DIR/worker-tokens/$(sha "$token")" ]'
done
out=$(run_ps copied-dispatch-marker "\"odd-flow-worker: write $token\"" codex)
check "copied dispatch marker leaves the new Codex session in coordinator context" '[[ "$out" == "" ]]'

out=$(marker_prompt bare-marker "odd-flow-worker: verify")
check "bare marker leaves Codex coordinator context" '[[ "$out" == "" ]]'

for scenario in wrong-role expired-token future-token malformed-token missing-record; do
  case "$scenario" in
    wrong-role) token=22222222222222222222222222222222; issue "$token" write 0 ;;
    expired-token) token=33333333333333333333333333333333; issue "$token" verify 960000 ;;
    future-token) token=44444444444444444444444444444444; issue "$token" verify -120000 ;;
    malformed-token) token=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA; issue "$token" verify 0 ;;
    missing-record) token=55555555555555555555555555555555 ;;
  esac
  out=$(marker_prompt "$scenario" "odd-flow-worker: verify $token")
  check "$scenario leaves Codex coordinator context" '[[ "$out" == "" ]]'
done

quoted='\"Brief_9-a\"'
for scenario in quoted-worker unquoted-worker wrapped-parent double-closing-worker; do
  tag_id=$quoted
  case "$scenario" in
    quoted-worker) token=66666666666666666666666666666666 ;;
    unquoted-worker) token=77777777777777777777777777777777; tag_id=Brief_9-a ;;
    double-closing-worker) token=88888888888888888888888888888888 ;;
  esac
  closing="</pasted_content id=$tag_id>"
  tail=$closing
  if [ "$scenario" != wrapped-parent ]; then
    issue "$token" verify 0
    tail="odd-flow-worker: verify $token\\n \\t\\n$closing"
  fi
  if [ "$scenario" = double-closing-worker ]; then tail="$tail\\n$closing"; fi
  out=$(marker_prompt "$scenario" "\\n<pasted_content id=$tag_id>\\nTask text\\n$tail")
  case "$scenario" in
    *-worker) check "$scenario gives Codex worker context" '[ "$out" = "$worker_line" ]' ;;
    *) check "$scenario leaves Codex coordinator context" '[[ "$out" == "" ]]' ;;
  esac
done

token=99999999999999999999999999999999
issue "$token" verify 0
out=$(run_ps t3-wrapped "\"[T3 Code: the agent in T3 thread \\\"x\\\" sent this message, not the user.]\n\n# Role: verify\n\nodd-flow-worker: verify $token\n\n## Task\n\nCheck it.\"" codex)
check "marker inside a T3 message gives Codex worker context" '[ "$out" = "$worker_line" ]'

token=00000000000000000000000000000000
issue "$token" verify 0
if [ "$windows" = nt ]; then
  windows_token_acl loose "$ODD_FLOW_STATE_DIR" || exit 1
else
  chmod 755 "$ODD_FLOW_STATE_DIR/worker-tokens"
fi
out=$(marker_prompt loose-worker-tokens "odd-flow-worker: verify $token")
check "loose worker-tokens directory leaves Codex coordinator context" '[[ "$out" == "" ]]'
check "loose worker-tokens directory keeps the Codex token record" '[ -f "$ODD_FLOW_STATE_DIR/worker-tokens/$(sha "$token")" ]'

printf 'export const value: number = 1;\n' > "$tmp/type-strip-probe.ts"
if node --input-type=module -e 'import { pathToFileURL } from "node:url"; await import(pathToFileURL(process.argv[1]))' "$tmp/type-strip-probe.ts" >/dev/null 2>&1; then
  if [ "$windows" = nt ]; then
    for runtime in claude codex antigravity; do
      windows_token_acl private "$tmp/cross-side-$runtime" || exit 1
    done
  fi
  python3 -I - "$root" "$tmp" <<'PYTHON'
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

root, scratch = map(Path, sys.argv[1:])
plugin = (root / "orca-plugin/src/prompt-hook.ts").as_uri()
for runtime in ("claude", "codex", "antigravity"):
    state = scratch / f"cross-side-{runtime}"
    data = state / "hook-data"
    for role in ("write", "advise"):
        dispatch = subprocess.run(
            ["node", "--input-type=module", "-e", r"""
                const { promptWithWorkerMarker, windowsTokenDirectoryChecker } = await import(process.argv[1]);
                if (process.platform === 'win32') windowsTokenDirectoryChecker.start();
                try {
                    const out = await promptWithWorkerMarker({
                        inputKind: 'orchestration', prompt: `Task\n\n# Role: ${process.argv[3]}`
                    }, { stateDir: process.argv[2] });
                    if (typeof out !== 'string') process.exit(2);
                    process.stdout.write(out);
                } finally {
                    await windowsTokenDirectoryChecker.stop();
                }
            """, plugin, str(state), role],
            check=True, capture_output=True, text=True,
        ).stdout
        marker_line = dispatch.rstrip().splitlines()[-1]
        assert marker_line.startswith(f"odd-flow-worker: {role} "), (runtime, role, marker_line)
        token = marker_line.split()[-1]
        token_dir = state / "worker-tokens"
        record = token_dir / hashlib.sha256(token.encode("ascii")).hexdigest()
        assert record.is_file(), (runtime, role)

        tokens_before = sorted(p.name for p in token_dir.iterdir())
        second = subprocess.run(
            ["node", "--input-type=module", "-e", r"""
                const { promptWithWorkerMarker, windowsTokenDirectoryChecker } = await import(process.argv[1]);
                if (process.platform === 'win32') windowsTokenDirectoryChecker.start();
                try {
                    const out = await promptWithWorkerMarker({
                        inputKind: 'orchestration', prompt: process.argv[3]
                    }, { stateDir: process.argv[2] });
                    if (out !== undefined) process.exit(2);
                } finally {
                    await windowsTokenDirectoryChecker.stop();
                }
            """, plugin, str(state), dispatch],
            check=True, capture_output=True, text=True,
        )
        assert second.stdout == "", (runtime, role, second.stdout)
        assert sorted(p.name for p in token_dir.iterdir()) == tokens_before, (runtime, role)

        for session, value, expected in ((f"first-{role}", dispatch, "worker"), (f"second-{role}", marker_line, "parent")):
            if runtime == "antigravity":
                payload = {"conversationId": session, "invocationNum": 0, "lastUserInput": value}
            else:
                payload = {"session_id": session, "prompt": value}
            args = [] if runtime == "claude" else ["--runtime", runtime]
            subprocess.run(
                [sys.executable, "-I", str(root / "scripts/prompt-submit.py"), *args],
                env=dict(os.environ, ODD_FLOW_STATE_DIR=str(state), PLUGIN_DATA=str(data),
                         CLAUDE_PLUGIN_DATA=str(data)),
                input=json.dumps(payload), check=True, capture_output=True, text=True,
            )
            session_marker = data / "prompt-sessions" / hashlib.sha256(session.encode("ascii")).hexdigest()
            assert session_marker.read_text() == expected, (runtime, role, session, expected)
            assert not record.exists(), (runtime, role, session)
    print(f"ok plugin-issued token consumed once [{runtime}]")
PYTHON
  cross_side_status=$?
  check "plugin and runtime hooks share the token contract" '[ "$cross_side_status" -eq 0 ]'
else
  echo "SKIP plugin-to-hook worker marker test: node cannot strip TypeScript"
fi
exit $fail
