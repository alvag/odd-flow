#!/usr/bin/env bash
# Behavioral checks for odd-flow scripts/profile.py, run against isolated state.
set -u
. "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/sha256.sh"
P="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/skills/odd-flow/scripts/profile.py"
SS="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/scripts/session-start.py"
EX="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/skills/odd-flow/assets/profiles.example.json"
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT
logical_T=$(CDPATH= cd -L -- "$T" && pwd -L) || exit 1
T=$logical_T
export HOME="$T/home" CLAUDE_CONFIG_DIR="$T/claude" CODEX_HOME="$T/codex"
mkdir -p "$HOME" "$CLAUDE_CONFIG_DIR" "$CODEX_HOME"
platform=$(python3 -I -c 'import sys; print(sys.platform)')
native_path() {
  if [[ "$platform" == win32 ]]; then cygpath -w "$1"; else printf '%s\n' "$1"; fi
}
export USERPROFILE="$(native_path "$HOME")"
pass=0; fail=0
run() (
  set -o pipefail
  env -i HOME="$HOME" USERPROFILE="$USERPROFILE" PATH="$PATH" ODD_FLOW_HOME="$T" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" CODEX_HOME="$CODEX_HOME" "$@" python3 -I "$P" ${ARGS} 2>&1 | sed 's/\r$//'
)
expect() { # name, expected substring, actual, expected exit, actual exit, optional exact
  if [[ "$4" == "$5" && ("$3" == "$2" || ("${6:-}" != exact && "$3" == *"$2"*)) ]]; then pass=$((pass+1)); echo "PASS $1";
  else fail=$((fail+1)); echo "FAIL $1"; echo "  want exit $4 and: $2"; echo "  got  exit $5: $3"; fi
}

if python3 -I - "$P" "$T" "$HOME" "$PATH" <<'PY'
import json
import os
import subprocess
import sys
from pathlib import Path

script, scratch, home, path = sys.argv[1:]
root = Path(scratch) / "json-reads"
sessions = root / "sessions"
sessions.mkdir(parents=True)
profiles = root / "profiles.json"
env = {"HOME": home, "USERPROFILE": home, "PATH": path, "ODD_FLOW_HOME": str(root)}
env.update({key: os.environ[key] for key in ("CLAUDE_CONFIG_DIR", "CODEX_HOME")})


def run(*args, **overrides):
    return subprocess.run([sys.executable, "-I", script, *args],
                          env={**env, **overrides}, capture_output=True)


def payload(command, expected, **overrides):
    result = run(command, "--json", **overrides)
    assert result.returncode == 0 and not result.stderr, (command, result)
    assert json.loads(result.stdout) == expected, (command, result.stdout)


def text(command, expected, **overrides):
    result = run(command, **overrides)
    assert (result.returncode, result.stdout.replace(b"\r\n", b"\n"), result.stderr) == (0, expected, b""), result


payload("list", {"path": None, "default": None, "profiles": []})
roles = {"verify": {"agent": "claude", "model": "example", "effort": "high"}}
minimal = {"write": {"agent": "codex"}}
profiles.write_text(json.dumps({
    "default": "minimal", "profiles": {"minimal": minimal, "bound": roles},
    "workflow": {"bound": {"orchestratorMode": "full-delegation"}},
}))
payload("list", {"path": str(profiles), "default": "minimal", "profiles": [
    {"name": "bound", "default": False, "mode": "full-delegation", "roles": roles},
    {"name": "minimal", "default": True, "mode": "organic", "roles": minimal},
]}, ODD_ORCHESTRATOR_MODE="organic")
text("list", b"bound: verify | mode: full-delegation\nminimal (default): write | mode: organic\n")

(sessions / "thread.json").write_text('{"profile":"bound","mode":"organic"}')
session = {"CODEX_THREAD_ID": "thread", "ORCA_TERMINAL_HANDLE": "term_json"}
fallback = {"agent": "codex", "model": None, "effort": None}
warn = "matches writer (codex / agent default model); role is not independent"
warned_fallback = {**fallback, "independence_warning": warn}
payload("show", {
    "profile": "bound", "source": "session (CODEX_THREAD_ID)", "session_key": "CODEX_THREAD_ID",
    "agent": "codex", "mode": "organic", "mode_source": "session (CODEX_THREAD_ID)",
    "rules": "references/mode-organic.md", "orca_terminal": "term_json",
    "roles": {
        **dict.fromkeys(("explore", "write"), fallback),
        **roles,
        **dict.fromkeys(("review", "refute"), warned_fallback),
    },
}, **session)
text("show", (
    b"profile: bound (session (CODEX_THREAD_ID)); session key: CODEX_THREAD_ID; agent: codex\n"
    b"mode: organic (session (CODEX_THREAD_ID)); rules: references/mode-organic.md\n"
    b"  explore -> codex / agent default model (role not in profile)\n"
    b"  write -> codex / agent default model (role not in profile)\n"
    b"  verify -> claude / example / effort high\n"
    b"  review -> codex / agent default model (role not in profile) - warning: matches writer (codex / agent default model); role is not independent\n"
    b"  refute -> codex / agent default model (role not in profile) - warning: matches writer (codex / agent default model); role is not independent\n"
    b"orca: terminal term_json; workers launch through Orca\n"
), **session)

profiles.write_text('{"profiles":{"invalid":{"write":{"effort":"high"}}}}')
for command in ("list", "show"):
    before, after = run(command), run(command, "--json")
    assert before.returncode == after.returncode == 2, (command, before, after)
    assert not after.stdout and before.stderr == after.stderr, (command, before, after)
PY
then pass=$((pass+1)); echo "PASS list/show JSON contracts and text preservation"
else fail=$((fail+1)); echo "FAIL list/show JSON contracts or text preservation"
fi

ARGS="resolve write --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1); ec=$?
expect "no file: current agent, no model" '"flags": ["--agent", "claude"]' "$out" 0 $ec
settings=$(printf '%s\n' "$out" | python3 -I -c '
import json, shlex, sys
from pathlib import Path

argv = shlex.split(json.load(sys.stdin)["split_command"])
path = Path(sys.argv[1]).with_name("claude-worker-settings.json")
if argv == ["claude", "--settings", str(path)] and json.loads(path.read_text()) == {
    "enabledPlugins": {"engram@engram": False},
    "permissions": {
        "allow": [
            "Bash(orca orchestration brief *)",
            "Bash(orca orchestration send *)",
            "Bash(orca orchestration check *)",
            "Bash(orca orchestration ask *)",
            "Bash(orca orchestration reply *)",
            "Bash(orca orchestration task-update *)",
        ],
        "ask": ["Bash(git push *)"],
    },
}:
    print("isolated")
' "$P")
expect "no Engram installed: Claude command uses settings that disable Engram, allow Orca lifecycle commands and ask on git push" "isolated" "$settings" 0 "$ec" exact

cp "$EX" "$T/profiles.json"
ARGS="resolve verify --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1); ec=$?
expect "file default applies" '"--model", "claude-opus-5-5", "--effort", "high"' "$out" 0 $ec

ARGS="resolve verify --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=claude-codex); ec=$?
expect "env overrides default" '"--agent", "codex", "--model", "gpt-6.2-sol"' "$out" 0 $ec

ARGS="use minimal"; out=$(run CODEX_THREAD_ID=th-1); ec=$?
expect "use binds via codex thread id" "bound to this session via CODEX_THREAD_ID" "$out" 0 $ec

ARGS="resolve verify --json"; out=$(run CODEX_THREAD_ID=th-1 ODD_PROFILE=claude-codex); ec=$?
expect "session binding beats env; model optional" '"profile": "minimal", "profile_source": "session (CODEX_THREAD_ID)"' "$out" 0 $ec

ARGS="resolve write --json"; out=$(run CODEX_THREAD_ID=th-1); ec=$?
expect "role missing from profile uses current agent" '"flags": ["--agent", "codex"]' "$out" 0 $ec

ARGS="resolve verify --json"; out=$(run CODEX_THREAD_ID=th-2); ec=$?
expect "other session not affected by binding" '"profile": "claude", "profile_source": "file default"' "$out" 0 $ec

ARGS="resolve review-readability --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=claude-codex); ec=$?
expect "lens override" '"--agent", "claude", "--model", "claude-sonnet-5-5"' "$out" 0 $ec

ARGS="resolve review-risk --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=claude-codex); ec=$?
expect "lens falls back to review" '"entry_role": "review"' "$out" 0 $ec

ARGS="resolve review-second --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=claude-codex); ec=$?
expect "second reviewer falls back to review" '"entry_role": "review", "agent": "codex", "model": "gpt-6.3-astra", "effort": "high"' "$out" 0 $ec

ARGS="resolve review-unknown --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=claude-codex); ec=$?
expect "unknown review role does not fall back" "unknown role 'review-unknown'" "$out" 2 $ec

printf '%s\n' '{"default":"dual","profiles":{"dual":{"review":{"agent":"codex","model":"gpt-6.2-astra","effort":"high"},"review-second":{"agent":"claude","model":"claude-sonnet-5-5","effort":"medium"}}}}' > "$T/profiles.json"
ARGS="resolve review-second --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1); ec=$?
expect "second reviewer uses its explicit entry" '"entry_role": "review-second", "agent": "claude", "model": "claude-sonnet-5-5", "effort": "medium"' "$out" 0 $ec
cp "$EX" "$T/profiles.json"

printf '%s\n' '{"review":{"agent":"codex","model":"gpt-6.2-astra","effort":"high"},"review-second":{"agent":"claude","model":"claude-sonnet-5-5","effort":"medium"}}' > "$T/roles.json"
ARGS="save DUALS --roles-file $T/roles.json --yes"; out=$(run CLAUDE_CODE_SESSION_ID=s1); ec=$?
expect "save accepts review-second" "profile 'DUALS' saved to" "$out" 0 $ec
ARGS="resolve review-second --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=DUALS); ec=$?
expect "saved review-second resolves its own entry" '"entry_role": "review-second", "agent": "claude", "model": "claude-sonnet-5-5", "effort": "medium"' "$out" 0 $ec
ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=DUALS); ec=$?
expect "show lists base review role" "  review -> codex / gpt-6.2-astra / effort high" "$out" 0 $ec
if grep -q '^  review-second ->' <<<"$out"; then
  fail=$((fail+1)); echo "FAIL show does not list review-second"; echo "$out"
else
  pass=$((pass+1)); echo "PASS show does not list review-second"
fi
expect "show warns on matching review-second override" "  warning: review-second matches writer (claude / agent default model); role is not independent" "$out" 0 $ec
printf '%s\n' '{"review-second":{"effort":"low"}}' > "$T/bad.json"
before=$(sha256 < "$T/profiles.json")
ARGS="save BADS --roles-file $T/bad.json --yes"; out=$(run CLAUDE_CODE_SESSION_ID=s1); ec=$?
expect "review-second effort requires model" "role 'review-second': 'effort' requires 'model'" "$out" 2 $ec
after=$(sha256 < "$T/profiles.json")
expect "rejected save leaves file unchanged" "${before:-no digest}" "$after" 0 0
cp "$EX" "$T/profiles.json"

ARGS="use B"; out=$(run ORCA_PANE_KEY=tab:pane); ec=$?
expect "use unknown profile fails" "profile 'B' is not defined" "$out" 2 $ec

ARGS="resolve write"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=nope); ec=$?
expect "unknown env profile fails, no silent fallback" "profile 'nope' from env ODD_PROFILE is not defined" "$out" 2 $ec

ARGS="use minimal"; out=$(run ORCA_PANE_KEY=tab:pane); ec=$?
expect "pane fallback binding" "via ORCA_PANE_KEY (bound to the Orca pane" "$out" 0 $ec

ARGS="resolve write"; out=$(run ORCA_PANE_KEY=tab:pane); ec=$?
expect "pane only, role absent: no agent known" "cannot determine the agent for role 'write'" "$out" 2 $ec

ARGS="use minimal"; out=$(run); ec=$?
expect "no session id: use fails" "no session id found" "$out" 2 $ec

ARGS="clear"; out=$(run CODEX_THREAD_ID=th-1); ec=$?
expect "clear removes binding" "session binding removed" "$out" 0 $ec
ARGS="resolve verify --json"; out=$(run CODEX_THREAD_ID=th-1); ec=$?
expect "after clear, default again" '"profile_source": "file default"' "$out" 0 $ec

ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ORCA_TERMINAL_HANDLE=term_abc); ec=$?
expect "show: inside an Orca terminal" "orca: terminal term_abc; workers launch through Orca" "$out" 0 $ec

ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1); ec=$?
expect "show: outside Orca" "orca: no Orca terminal (ORCA_TERMINAL_HANDLE unset); workers fall back to subagents or inline" "$out" 0 $ec

ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ORCA_TERMINAL_HANDLE=$'term_abc\n```\ninjected'); ec=$?
expect "show: malformed handle not echoed" "orca: ORCA_TERMINAL_HANDLE is malformed (ignored); workers fall back to subagents or inline" "$out" 0 $ec
if [[ "$out" == *injected* ]]; then fail=$((fail+1)); echo "FAIL show: malformed handle text leaked"; else pass=$((pass+1)); echo "PASS show: malformed handle text not leaked"; fi

ARGS="resolve verify --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ORCA_TERMINAL_HANDLE='term_a`b'); ec=$?
expect "resolve: malformed handle is null" '"orca_terminal": null' "$out" 0 $ec

ARGS="resolve verify --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ORCA_TERMINAL_HANDLE=term_abc); ec=$?
expect "resolve: orca terminal field" '"orca_terminal": "term_abc"' "$out" 0 $ec

ARGS="resolve verify --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=claude-codex ORCA_TERMINAL_HANDLE=term_abc); ec=$?
if [[ "$platform" == win32 ]]; then
  expect "resolve: codex role in an Orca terminal launches through the terminal on Windows" '"launch": "terminal"' "$out" 0 $ec
else
  expect "resolve: codex role in an Orca terminal launches with worker-start" '"launch": "worker-start", "terminal_command": null, "orca_terminal": "term_abc", "split_command": null' "$out" 0 $ec
fi

ARGS="resolve verify --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1); ec=$?
expect "resolve: no orca terminal, launch unchanged" '"launch": "worker-start", "terminal_command": null, "orca_terminal": null' "$out" 0 $ec

ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ORCA_STRUCTURED_SESSION=1 ORCA_AGENT_SESSION_ID=chat_abc); ec=$?
expect "show: inside an Orca chat session" "orca: chat session chat_abc; workers start with worker-start without opening a terminal" "$out" 0 $ec

ARGS="show --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ORCA_STRUCTURED_SESSION=1 ORCA_AGENT_SESSION_ID=chat_abc); ec=$?
expect "show --json: chat session includes orca_chat" '"orca_chat": "chat_abc"' "$out" 0 $ec
expect "show --json: chat session keeps orca_terminal null" '"orca_terminal": null' "$out" 0 $ec

ARGS="resolve verify --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=claude-codex ORCA_STRUCTURED_SESSION=1 ORCA_AGENT_SESSION_ID=chat_abc); ec=$?
expect "resolve: codex role in chat launches with worker-start" '"launch": "worker-start", "terminal_command": null, "orca_terminal": null, "split_command": null, "orca_chat": "chat_abc"' "$out" 0 $ec

ARGS="resolve verify"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=claude-codex ORCA_STRUCTURED_SESSION=1 ORCA_AGENT_SESSION_ID=chat_abc); ec=$?
if [[ "$ec" == 0 && "$out" != *"launch: terminal"* ]]; then pass=$((pass+1)); echo "PASS resolve text: codex in chat omits terminal launch"; else fail=$((fail+1)); echo "FAIL resolve text: codex in chat printed terminal launch: $out"; fi

ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ORCA_STRUCTURED_SESSION=1 ORCA_AGENT_SESSION_ID=$'chat_abc\n```\ninjected'); ec=$?
expect "show: malformed chat id treated as no chat" "orca: no Orca terminal (ORCA_TERMINAL_HANDLE unset); workers fall back to subagents or inline" "$out" 0 $ec
if [[ "$out" == *injected* ]]; then fail=$((fail+1)); echo "FAIL show: malformed chat id text leaked"; else pass=$((pass+1)); echo "PASS show: malformed chat id text not leaked"; fi

ARGS="resolve verify --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=claude-codex ORCA_STRUCTURED_SESSION=1 ORCA_AGENT_SESSION_ID='chat_a`b'); ec=$?
if [[ "$platform" == win32 ]]; then
  expect "resolve: malformed chat id keeps codex terminal launch" '"launch": "terminal"' "$out" 0 $ec
else
  expect "resolve: malformed chat id keeps codex worker-start launch" '"launch": "worker-start", "terminal_command": null, "orca_terminal": null, "split_command": null' "$out" 0 $ec
fi
if [[ "$out" == *orca_chat* ]]; then fail=$((fail+1)); echo "FAIL resolve: malformed chat id emitted orca_chat"; else pass=$((pass+1)); echo "PASS resolve: malformed chat id omits orca_chat"; fi

ARGS="show --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ORCA_STRUCTURED_SESSION=1 ORCA_AGENT_SESSION_ID='chat_a`b'); ec=$?
if [[ "$ec" == 0 && "$out" != *orca_chat* ]]; then pass=$((pass+1)); echo "PASS show --json: malformed chat id omits orca_chat"; else fail=$((fail+1)); echo "FAIL show --json: malformed chat id emitted orca_chat: $out"; fi

ARGS="show --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ORCA_STRUCTURED_SESSION=0 ORCA_AGENT_SESSION_ID=chat_abc); ec=$?
if [[ "$ec" == 0 && "$out" != *orca_chat* ]]; then pass=$((pass+1)); echo "PASS show --json: ORCA_STRUCTURED_SESSION=0 omits orca_chat"; else fail=$((fail+1)); echo "FAIL show --json: ORCA_STRUCTURED_SESSION=0 emitted orca_chat: $out"; fi

for check_args in "show" "show --json" "resolve verify" "resolve verify --json"; do
  ARGS="$check_args"
  base_out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=claude-codex ORCA_TERMINAL_HANDLE=term_abc); base_ec=$?
  chat_out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=claude-codex ORCA_TERMINAL_HANDLE=term_abc ORCA_STRUCTURED_SESSION=1 ORCA_AGENT_SESSION_ID=chat_abc); chat_ec=$?
  expect "terminal wins byte-for-byte over chat vars: $check_args" "$base_out" "$chat_out" "$base_ec" "$chat_ec" exact
  if [[ "$base_out" == *orca_chat* ]]; then fail=$((fail+1)); echo "FAIL terminal $check_args emitted orca_chat"; else pass=$((pass+1)); echo "PASS terminal $check_args omits orca_chat"; fi
  non_orca_out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=claude-codex); non_orca_ec=$?
  if [[ "$non_orca_ec" == 0 && "$non_orca_out" != *orca_chat* ]]; then pass=$((pass+1)); echo "PASS non-Orca $check_args omits orca_chat"; else fail=$((fail+1)); echo "FAIL non-Orca $check_args emitted orca_chat"; fi
done

# Dispatched structured chats carry a synthetic structworker_ terminal handle.
DC="$T/dispatched-chat"; mkdir -p "$DC"
printf '%s\n' '{"default":"with-advise","profiles":{"with-advise":{"explore":{"agent":"antigravity","model":"gemini-4","effort":"low"},"write":{"agent":"claude","model":"claude-opus-5-5","effort":"high"},"verify":{"agent":"codex","model":"gpt-6.2-astra","effort":"high"},"review":{"agent":"claude"},"refute":{"agent":"antigravity"},"advise":{"agent":"claude","model":"claude-fable-5-2","effort":"high"}},"plain":{"write":{"agent":"claude"}}}}' > "$DC/profiles.json"
chat_run() { run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$DC" ORCA_STRUCTURED_SESSION=1 ORCA_AGENT_SESSION_ID=chat_abc "$@"; }
chat_launch='"launch": "worker-start", "terminal_command": null, "orca_terminal": null, "split_command": null, "orca_chat": "chat_abc"'

ARGS="show"; out=$(chat_run ORCA_TERMINAL_HANDLE=structworker_abc); ec=$?
expect "dispatched chat: show reports the chat session" "orca: chat session chat_abc; workers start with worker-start without opening a terminal" "$out" 0 $ec
ARGS="show --json"; out=$(chat_run ORCA_TERMINAL_HANDLE=structworker_abc); ec=$?
expect "dispatched chat: show --json" '"orca_terminal": null, "orca_chat": "chat_abc"' "$out" 0 $ec
for role_flags in \
  'explore|"--agent", "antigravity", "--model", "gemini-4", "--effort", "low"' \
  'write|"--agent", "claude", "--model", "claude-opus-5-5", "--effort", "high"' \
  'verify|"--agent", "codex", "--model", "gpt-6.2-astra", "--effort", "high"' \
  'review|"--agent", "claude"' \
  'refute|"--agent", "antigravity"' \
  'advise|"--agent", "claude", "--model", "claude-fable-5-2", "--effort", "high"'; do
  ARGS="resolve ${role_flags%%|*} --json"; out=$(chat_run ORCA_TERMINAL_HANDLE=structworker_abc); ec=$?
  expect "dispatched chat: resolve ${role_flags%%|*} launches without a terminal" "$chat_launch" "$out" 0 $ec
  expect "dispatched chat: resolve ${role_flags%%|*} keeps flags" "\"flags\": [${role_flags#*|}]" "$out" 0 $ec
done
ARGS="resolve advise --json"; out=$(chat_run ORCA_TERMINAL_HANDLE=structworker_abc ODD_PROFILE=plain); ec=$?
expect "dispatched chat: unconfigured advise stays skipped" '"flags": [], "notice": "profile: plain (env ODD_PROFILE) | advise -> unset (skip)", "launch": null, "terminal_command": null, "orca_terminal": null, "split_command": null, "orca_chat": "chat_abc"' "$out" 0 $ec

ARGS="resolve --help"; out=$(run CLAUDE_CODE_SESSION_ID=s1); ec=$?
expect "resolve --help documents --terminal" "--terminal" "$out" 0 $ec

ARGS="resolve write --terminal --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$DC" ORCA_STRUCTURED_SESSION=1 ORCA_AGENT_SESSION_ID=chat_abc); ec=$?
expect "resolve --terminal rejects claude role" "role 'write' has no terminal launcher command (claude on $platform); only Codex on Windows uses one" "$out" 2 $ec

ARGS="resolve advise --terminal --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$DC" ODD_PROFILE=plain); ec=$?
expect "resolve --terminal rejects unconfigured advise" "role 'advise' has no terminal launcher command" "$out" 2 $ec

ARGS="resolve advise --terminal --fallback --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$DC" ODD_PROFILE=plain); ec=$?
expect "resolve --terminal --fallback keeps advise unconfigured message" "role 'advise' is not configured in profile 'plain'" "$out" 2 $ec

ARGS="resolve verify --terminal --json"; out=$(chat_run ORCA_TERMINAL_HANDLE=structworker_abc); ec=$?
if [[ "$platform" == win32 ]]; then
  expect "resolve --terminal in chat on Windows builds codex launcher" '"launch": "terminal"' "$out" 0 $ec
  expect "resolve --terminal in chat on Windows keeps orca_chat" '"orca_chat": "chat_abc"' "$out" 0 $ec
  expect "resolve --terminal in chat on Windows runs codex-worker.ps1" "codex-worker.ps1' 'gpt-6.2-astra' 'high'" "$out" 0 $ec
else
  expect "resolve --terminal rejects codex outside Windows" "role 'verify' has no terminal launcher command (codex on $platform); only Codex on Windows uses one" "$out" 2 $ec
fi

ARGS="resolve verify --json"; base_chat=$(chat_run ORCA_TERMINAL_HANDLE=structworker_abc); ec=$?
expect "resolve without --terminal in dispatched chat stays worker-start" "$chat_launch" "$base_chat" 0 $ec

for role in write explore; do
  ARGS="resolve $role --json"; out=$(chat_run); ec=$?
  expect "user-opened chat: resolve $role has no split command" "$chat_launch" "$out" 0 $ec
done

ARGS="resolve write --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$DC"); ec=$?
expect "non-Orca: claude keeps its split command" '"split_command": "claude --model ' "$out" 0 $ec
ARGS="resolve explore --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$DC" ORCA_TERMINAL_HANDLE=term_abc); ec=$?
expect "terminal: antigravity keeps its split command" '"orca_terminal": "term_abc", "split_command": "agy --model ' "$out" 0 $ec

check_handle_without_chat() { # label, env assignments...
  local label="$1"; shift
  ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$DC" ORCA_TERMINAL_HANDLE=structworker_abc "$@"); ec=$?
  expect "chat handle $label: show" "orca: no Orca terminal (chat handle without an active chat session); workers fall back to subagents or inline" "$out" 0 $ec
  if [[ "$out" == *injected* ]]; then fail=$((fail+1)); echo "FAIL chat handle $label: untrusted text leaked"; else pass=$((pass+1)); echo "PASS chat handle $label: no untrusted text"; fi
  ARGS="resolve write --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$DC" ORCA_TERMINAL_HANDLE=structworker_abc "$@"); ec=$?
  expect "chat handle $label: no terminal" '"orca_terminal": null' "$out" 0 $ec
  if [[ "$out" == *orca_chat* ]]; then fail=$((fail+1)); echo "FAIL chat handle $label: emitted orca_chat"; else pass=$((pass+1)); echo "PASS chat handle $label: omits orca_chat"; fi
}
check_handle_without_chat "without structured session" ORCA_AGENT_SESSION_ID=chat_abc
check_handle_without_chat "with structured session 0" ORCA_STRUCTURED_SESSION=0 ORCA_AGENT_SESSION_ID=chat_abc
check_handle_without_chat "without session id" ORCA_STRUCTURED_SESSION=1
check_handle_without_chat "with malformed session id" ORCA_STRUCTURED_SESSION=1 ORCA_AGENT_SESSION_ID=$'chat_abc\ninjected'

for bad_handle in structworker_ 'structworker_a`b'; do
  ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$DC" ORCA_TERMINAL_HANDLE="$bad_handle"); ec=$?
  expect "chat handle $bad_handle: malformed" "orca: ORCA_TERMINAL_HANDLE is malformed (ignored); workers fall back to subagents or inline" "$out" 0 $ec
done

printf '{"profiles":{"X":{"write":{"effort":"high"}}}}' > "$T/profiles.json"
ARGS="list"; out=$(run CLAUDE_CODE_SESSION_ID=s1); ec=$?
expect "effort without model rejected" "'effort' requires 'model'" "$out" 2 $ec

printf '{"profiles":{"X":{"writer":{}}}}' > "$T/profiles.json"
ARGS="list"; out=$(run CLAUDE_CODE_SESSION_ID=s1); ec=$?
expect "unknown role rejected" "unknown role" "$out" 2 $ec

printf '{"default":"Y","profiles":{"X":{}}}' > "$T/profiles.json"
ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1); ec=$?
expect "undefined default rejected" "default profile 'Y' is not defined" "$out" 2 $ec

printf '{bad' > "$T/profiles.json"
ARGS="list"; out=$(run CLAUDE_CODE_SESSION_ID=s1); ec=$?
expect "invalid json rejected" "invalid JSON" "$out" 2 $ec

# --- unreadable state must fail explicitly, never degrade to none/organic ---
prune_zero=$'removed 0 session binding(s) older than 30 days\nremoved 0 prompt-hook record(s) older than 30 days\nremoved 0 mode-notice record(s) older than 30 days'
permission_probe() {
  python3 -I - "$T" "$1" <<'PY'
import sys
from pathlib import Path

scratch, mode = sys.argv[1:]
folder = Path(scratch) / ("chmod-" + mode)
folder.mkdir()
child = folder / "child"
child.touch()

def denied(operation):
    try:
        operation()
    except PermissionError:
        return True
    return False

try:
    if mode == "000":
        child.chmod(0o000)
        unreadable = denied(child.read_bytes)
        child.chmod(0o600)
        folder.chmod(0o000)
        supported = unreadable and denied(child.read_bytes) and denied(lambda: list(folder.iterdir())) and denied(child.unlink)
    elif mode == "500":
        folder.chmod(0o500)
        supported = denied((folder / "new").touch) and denied(child.unlink)
    else:
        folder.chmod(0o400)
        supported = list(folder.iterdir()) == [child] and denied(child.stat)
finally:
    folder.chmod(0o700)
sys.exit(0 if supported else 77)
PY
}
skip_permissions() {
  local mode="$1" name
  shift
  for name in "$@"; do echo "SKIP $name: chmod $mode does not enforce the required POSIX access restrictions"; done
}
for mode in 000 500 400; do
  permission_probe "$mode"
  case "$?" in
    0) supported=1 ;;
    77) supported=0 ;;
    *) echo "FAIL chmod $mode permission probe"; exit 1 ;;
  esac
  case "$mode" in
    000) read_restricted=$supported ;;
    500) write_restricted=$supported ;;
    400) search_restricted=$supported ;;
  esac
done
U="$T/unreadable"; mkdir -p "$U/sessions"
cp "$EX" "$U/profiles.json"; printf '{"profile":"minimal"}' > "$U/sessions/s1.json"
if (( read_restricted )); then
  chmod 000 "$U/profiles.json"
  for cmd in "show" "resolve write --json" "mode --json" "list"; do
    ARGS="$cmd"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$U"); ec=$?
    expect "unreadable profiles.json fails: $cmd" "odd-flow: $U/profiles.json:" "$out" 2 $ec
  done
  chmod 600 "$U/profiles.json"
  chmod 000 "$U"
  for cmd in "show" "resolve write --json" "mode --json"; do
    ARGS="$cmd"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$U"); ec=$?
    expect "unreadable ODD_FLOW_HOME fails: $cmd" "odd-flow: $U/" "$out" 2 $ec
  done
  chmod 700 "$U"
  chmod 000 "$U/sessions/s1.json"
  for cmd in "show" "resolve write --json" "mode --json"; do
    ARGS="$cmd"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$U"); ec=$?
    expect "unreadable session binding fails: $cmd" "odd-flow: $U/sessions/" "$out" 2 $ec
  done
  chmod 600 "$U/sessions/s1.json"
  chmod 000 "$U/sessions"
  for cmd in "show" "resolve write --json" "mode --json"; do
    ARGS="$cmd"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$U"); ec=$?
    expect "unreadable sessions dir fails: $cmd" "odd-flow: $U/sessions/" "$out" 2 $ec
  done
  chmod 700 "$U/sessions"
else
  for cmd in "show" "resolve write --json" "mode --json" "list"; do
    skip_permissions 000 "unreadable profiles.json fails: $cmd"
    if [[ "$cmd" != list ]]; then
      skip_permissions 000 "unreadable ODD_FLOW_HOME fails: $cmd" "unreadable session binding fails: $cmd" "unreadable sessions dir fails: $cmd"
    fi
  done
fi

# clear: unreadable and read-only sessions dir
for mode in 000 500; do
  if { [[ "$mode" == 000 ]] && (( ! read_restricted )); } || { [[ "$mode" == 500 ]] && (( ! write_restricted )); }; then
    skip_permissions "$mode" "clear on sessions dir $mode fails explicitly" "clear $mode leaves s1.json"
  else
    chmod 700 "$U/sessions"; printf '{"profile":"minimal"}' > "$U/sessions/s1.json"; chmod "$mode" "$U/sessions"
    ARGS="clear"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$U"); ec=$?
    expect "clear on sessions dir $mode fails explicitly" "odd-flow: $U/sessions/" "$out" 2 $ec
    chmod 700 "$U/sessions"
    [ -f "$U/sessions/s1.json" ] && { pass=$((pass+1)); echo "PASS clear $mode leaves s1.json"; } || { fail=$((fail+1)); echo "FAIL clear $mode removed s1.json"; }
  fi
done

if (( write_restricted )); then
  chmod 500 "$U/sessions"
  ARGS="use minimal"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$U"); ec=$?
  expect "use on read-only sessions dir fails explicitly" "odd-flow: cannot write session binding:" "$out" 2 $ec
  ARGS="session-mode organic"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$U"); ec=$?
  chmod 700 "$U/sessions"
  expect "session-mode on read-only sessions dir fails explicitly" "odd-flow: cannot write session binding:" "$out" 2 $ec

  mode_home="$T/mode-read-only-parent"
  mkdir "$mode_home"
  chmod 500 "$mode_home"
  out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$mode_home"); ec=$?
  chmod 700 "$mode_home"
  expect "session-mode on read-only sessions parent fails explicitly" "odd-flow: cannot write session binding:" "$out" 2 $ec
else
  skip_permissions 500 "use on read-only sessions dir fails explicitly" "session-mode on read-only sessions dir fails explicitly" "session-mode on read-only sessions parent fails explicitly"
fi

if (( search_restricted )); then
  data="$HOME/.claude/plugins/data"
  codex_data="$CODEX_HOME/plugins/data"
  agy_data="$HOME/.gemini/antigravity-cli/plugin_data"
  mkdir -p "$data/other-plugin" "$codex_data/other-plugin" "$agy_data/other-plugin"
  chmod 400 "$data" "$codex_data" "$agy_data"
  ARGS="prune"; out=$(run CLAUDE_CONFIG_DIR="$HOME/.claude"); ec=$?
  chmod 700 "$data" "$codex_data" "$agy_data"
  expect "prune ignores non-searchable data roots without matching entries" "$prune_zero" "$out" 0 $ec exact

  mkdir -p "$data/odd-flow-one" "$data/odd-flow-two"
  chmod 400 "$data"
  ARGS="prune"; out=$(run CLAUDE_CONFIG_DIR="$HOME/.claude"); ec=$?
  chmod 700 "$data"
  expected_one="odd-flow: $data/odd-flow-one: cannot discover plugin data: [Errno 13] Permission denied: '$data/odd-flow-one'"
  expected_two="odd-flow: $data/odd-flow-two: cannot discover plugin data: [Errno 13] Permission denied: '$data/odd-flow-two'"
  expected="$expected_one"$'\n'"$expected_two"
  [[ "$out" == *"$expected_two"$'\n'"$expected_one"* ]] && expected="$expected_two"$'\n'"$expected_one"
  expect "prune reports one error per entry in a non-searchable Claude data root" "$prune_zero"$'\n'"$expected" "$out" 2 $ec exact
else
  skip_permissions 400 "prune ignores non-searchable data roots without matching entries" "prune reports one error per entry in a non-searchable Claude data root"
fi

# prune: unreadable home, unreadable sessions dir, read-only sessions dir with an expired binding
PR="$T/prune"; mkdir -p "$PR/sessions"; touch -t 202001010000 "$PR/sessions/old.json"
if (( read_restricted )); then
  chmod 000 "$PR"
  ARGS="prune"; out=$(run ODD_FLOW_HOME="$PR"); ec=$?
  expect "prune on unreadable home fails explicitly" "$prune_zero"$'\n'"odd-flow: $PR/sessions: cannot read session bindings: [Errno 13] Permission denied: '$PR/sessions'" "$out" 2 $ec exact
  chmod 700 "$PR"
else
  skip_permissions 000 "prune on unreadable home fails explicitly"
fi
for mode in 000 500; do
  if { [[ "$mode" == 000 ]] && (( ! read_restricted )); } || { [[ "$mode" == 500 ]] && (( ! write_restricted )); }; then
    skip_permissions "$mode" "prune on sessions dir $mode fails explicitly" "prune $mode leaves old.json"
  else
    chmod "$mode" "$PR/sessions"
    ARGS="prune"; out=$(run ODD_FLOW_HOME="$PR"); ec=$?
    if [[ "$mode" == 000 ]]; then
      expected="odd-flow: $PR/sessions: cannot read session bindings: [Errno 13] Permission denied: '$PR/sessions'"
    else
      expected="odd-flow: $PR/sessions/old.json: cannot remove session binding: [Errno 13] Permission denied: '$PR/sessions/old.json'"
    fi
    expect "prune on sessions dir $mode fails explicitly" "$prune_zero"$'\n'"$expected" "$out" 2 $ec exact
    chmod 700 "$PR/sessions"
    [ -f "$PR/sessions/old.json" ] && { pass=$((pass+1)); echo "PASS prune $mode leaves old.json"; } || { fail=$((fail+1)); echo "FAIL prune $mode removed old.json"; }
  fi
done

if (( read_restricted )); then
  # session-start must report unresolved mode, never "profile: none", when the home is unreadable
  chmod 000 "$PR"
  for rt in "" "--runtime codex" "--runtime antigravity"; do
    out=$(env -i HOME="$HOME" USERPROFILE="$USERPROFILE" PATH="$PATH" ODD_FLOW_HOME="$PR" python3 -I "$SS" $rt 2>&1 </dev/null); ec=$?
    expect "session-start ($rt) unreadable home: mode unresolved" "mode unresolved (" "$out" 0 $ec
    if [[ "$out" == *"profile: none"* ]]; then fail=$((fail+1)); echo "FAIL session-start ($rt) printed profile: none"; else pass=$((pass+1)); echo "PASS session-start ($rt) no profile: none"; fi
  done
  chmod 700 "$PR"
else
  for rt in "" "--runtime codex" "--runtime antigravity"; do
    skip_permissions 000 "session-start ($rt) unreadable home: mode unresolved" "session-start ($rt) no profile: none"
  done
fi

for capability in O_DIRECTORY dir_fd; do
  if ! python3 -I -c 'import os, sys
sys.exit(not (hasattr(os, "O_DIRECTORY") if sys.argv[1] == "O_DIRECTORY"
              else {os.open, os.stat, os.unlink} <= os.supports_dir_fd and os.listdir in os.supports_fd))' "$capability"; then
    echo "SKIP prune rejects missing $capability support: $capability unavailable for the POSIX prune implementation"
    continue
  fi
  out=$(env -i HOME="$HOME" USERPROFILE="$USERPROFILE" PATH="$PATH" ODD_FLOW_HOME="$T" python3 -I - "$P" "$capability" 2>&1 <<'PY'
import os
import runpy
import sys
from unittest.mock import patch

script, capability = sys.argv[1:]
sys.argv = [script, "prune"]
if capability == "O_DIRECTORY":
    del os.O_DIRECTORY
    runpy.run_path(script, run_name="__main__")
else:
    os.supports_dir_fd.clear()
    with patch.object(os, "lstat", side_effect=NotImplementedError("dir_fd unavailable")):
        runpy.run_path(script, run_name="__main__")
PY
  ); ec=$?
  expect "prune rejects missing $capability support" "odd-flow: prune requires O_DIRECTORY and directory file descriptor support" "$out" 2 $ec exact
done

# not-a-directory / is-a-directory state fails explicitly (no root-sensitive permissions needed)
NF="$T/homefile"; : > "$NF"
ARGS="mode --json"; out=$(run ODD_FLOW_HOME="$(native_path "$NF")"); ec=$?
expect "ODD_FLOW_HOME as file: mode fails" "odd-flow: $(native_path "$NF")" "$out" 2 $ec
sep=/; if [[ "$platform" == win32 ]]; then sep='\'; fi
file_home=$(native_path "$NF")
nested_home="$file_home${sep}nested"
ARGS="mode --json"; out=$(run ODD_FLOW_HOME="$nested_home"); ec=$?
expect "ODD_FLOW_HOME below a file: mode fails" "odd-flow: $nested_home${sep}profiles.json: cannot read profiles:" "$out" 2 $ec
out=$(set -o pipefail; env -u CODEX_THREAD_ID -u CODEX_SESSION_ID -u ANTIGRAVITY_CONVERSATION_ID ODD_FLOW_HOME="$nested_home" CLAUDE_CODE_SESSION_ID=s1 python3 -I - "$P" <<'PY' 2>&1 | sed 's/\r$//'
import runpy
import sys

profile = runpy.run_path(sys.argv[1])
try:
    profile["read_session"]()
except profile["ProfileError"] as exc:
    print(f"odd-flow: {exc}", file=sys.stderr)
    sys.exit(2)
PY
); ec=$?
expect "ODD_FLOW_HOME below a file: session read fails" "odd-flow: $nested_home${sep}sessions${sep}s1.json: unreadable session binding:" "$out" 2 $ec
for read_error in EPERM EACCES; do
  out=$(set -o pipefail; env -i HOME="$HOME" USERPROFILE="$USERPROFILE" PATH="$PATH" ODD_FLOW_HOME="$(native_path "$T")" python3 -I - "$P" "$read_error" <<'PY' 2>&1 | sed 's/\r$//'
import builtins
import errno
import os
import runpy
import sys
from unittest.mock import patch

script, name = sys.argv[1:]
sys.argv = [script, "show"]
real_open = builtins.open


def blocked_open(path, *args, **kwargs):
    if os.path.basename(path) == "profiles.json":
        raise PermissionError(getattr(errno, name), "blocked", "profiles.json")
    return real_open(path, *args, **kwargs)


with patch.object(builtins, "open", blocked_open):
    runpy.run_path(script, run_name="__main__")
PY
  ); ec=$?
  prefix="odd-flow: $(native_path "$T")${sep}profiles.json: cannot read profiles:"
  if [[ "$read_error" == EPERM ]]; then
    expect "EPERM reading profiles: hints at the sandbox" "$prefix [Errno 1] blocked: 'profiles.json'. A terminal sandbox or OS permissions may block reads outside the workspace. Re-run the command outside the sandbox." "$out" 2 $ec exact
  else
    expect "EACCES reading profiles: no hint" "$prefix [Errno 13] blocked: 'profiles.json'" "$out" 2 $ec exact
  fi
done
ARGS="clear"; out=$(run CODEX_THREAD_ID=s1 ODD_FLOW_HOME="$file_home"); ec=$?
expect "ODD_FLOW_HOME as file: clear fails" "odd-flow: $file_home${sep}sessions${sep}s1.json: cannot remove session binding:" "$out" 2 $ec
ARGS="prune"; out=$(run ODD_FLOW_HOME="$NF"); ec=$?
expect "ODD_FLOW_HOME as file: prune fails" "odd-flow: $(native_path "$NF")" "$out" 2 $ec
out=$(run ODD_FLOW_HOME="$nested_home"); ec=$?
expect "ODD_FLOW_HOME below a file: prune fails" "odd-flow: $nested_home${sep}sessions: cannot read session bindings:" "$out" 2 $ec
SF="$T/sessions-as-file"; mkdir -p "$SF"; : > "$SF/sessions"
ARGS="prune --days 30"; out=$(run ODD_FLOW_HOME="$SF"); ec=$?
sessions_path=$(native_path "$SF/sessions")
sessions_errno=$(python3 -I -c 'import errno, sys; print(OSError(errno.ENOTDIR, "Not a directory", sys.argv[1]), end="")' "$sessions_path")
expect "sessions as file: prune keeps full path in errno" "$prune_zero"$'\n'"odd-flow: $sessions_path: cannot read session bindings: $sessions_errno" "$out" 2 $ec exact

python3 -I - "$P" "$T" "$read_restricted" "$write_restricted" "$search_restricted" <<'PY'
import atexit
import errno
import hashlib
import os
import runpy
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

script, scratch, read_restricted, write_restricted, search_restricted = sys.argv[1:]
root = Path(scratch) / "session-state"
if sys.platform == "win32":
    temp = Path(os.environ["TEMP"])
    try:
        root = Path(temp.anchor) / f"odd-{secrets.token_hex(4)}"
        root.mkdir()
    except OSError:
        root = Path(tempfile.mkdtemp(prefix="odd-", dir=temp))
    atexit.register(shutil.rmtree, root)
home, claude, codex, state = (root / name for name in ("h", "c", "x", "s"))
outside = root / "other-plugin"
env = {
    "HOME": str(home), "USERPROFILE": str(home), "CLAUDE_CONFIG_DIR": str(claude), "CODEX_HOME": str(codex),
    "ODD_FLOW_HOME": str(state), "CLAUDE_PLUGIN_DATA": str(outside), "PLUGIN_DATA": str(outside),
}
now = time.time()
old_key = hashlib.sha256(b"old session").hexdigest()
new_key = hashlib.sha256(b"new session").hexdigest()
recent_by_default = now - 15 * 86400
expired_by_default = now - 60 * 86400
removed, kept = [], []


def file(path, mtime, group):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.touch()
    os.utime(path, (mtime, mtime))
    group.append(path)
    return path


def prune(*args, **overrides):
    result = subprocess.run([sys.executable, "-I", script, "prune", *args],
                            env={**env, **overrides}, capture_output=True, text=True)
    assert (result.returncode, result.stderr) == (0, ""), result
    return result.stdout.splitlines()


def symlink(name, link, target, directory=False):
    try:
        link.symlink_to(target, target_is_directory=directory)
    except OSError as exc:
        if getattr(exc, "winerror", None) != 1314:
            raise
        print(f"SKIP {name}: symlinks require elevated privilege on Windows (WinError 1314)")
        return False
    return True


claude_data = claude / "plugins/data"
data_dirs = (
    claude_data / "odd-flow-m",
    home / ".claude/plugins/data/odd-flow-market",
    codex / "plugins/data/odd-flow-one",
    codex / "plugins/data/odd-flow-two",
    home / ".gemini/antigravity-cli/plugin_data/odd-flow",
)
bucket = data_dirs[0] / "prompt-sessions"
nested_record = bucket / ("2" * 64) / old_key
if sys.platform == "win32" and len(str(nested_record).encode("utf-16-le")) // 2 >= 260:
    print("SKIP prune session state: cannot use a short fixture root and TEMP would exceed Windows MAX_PATH")
    sys.exit(77)

for data_dir in data_dirs:
    for record_bucket in ("prompt-sessions", "session-modes"):
        file(data_dir / record_bucket / old_key, recent_by_default, removed)
        file(data_dir / record_bucket / new_key, now, kept)

target = file(outside / "prompt-sessions" / old_key, expired_by_default, kept)
symlink("prune ignores a symlinked plugin data directory", claude_data / "odd-flow-symlink", outside, directory=True)
file(claude_data / "unrelated/prompt-sessions" / old_key, expired_by_default, kept)
file(data_dirs[0] / "worker-tokens" / old_key, expired_by_default, kept)
for name in ("A" * 64, old_key[:-1], old_key + ".json"):
    file(bucket / name, expired_by_default, kept)
link = bucket / ("1" * 64)
if symlink("prune preserves a symlinked prompt-hook record", link, target):
    kept.append(link)
file(nested_record, expired_by_default, kept)
linked_bucket = claude_data / "odd-flow-linked-bucket"
linked_bucket.mkdir()
symlink("prune ignores a symlinked record bucket", linked_bucket / "prompt-sessions", target.parent, directory=True)

lines = prune("--days", "7")
assert not [path for path in removed if path.exists()], lines
assert not [path for path in kept if not path.exists()], lines
assert lines[0] == "no session bindings", lines
assert lines[1:] == [
    "removed 5 prompt-hook record(s) older than 7 days",
    "removed 5 mode-notice record(s) older than 7 days",
], lines

# Both Claude config paths may refer to the same directory.
file(data_dirs[1] / "prompt-sessions" / old_key, expired_by_default, [])
file(data_dirs[1] / "session-modes" / old_key, recent_by_default, kept)
default_lines = prune(CLAUDE_CONFIG_DIR=str(home / ".claude"))
assert default_lines == [
    "no session bindings",
    "removed 1 prompt-hook record(s) older than 30 days",
    "removed 0 mode-notice record(s) older than 30 days",
], default_lines
assert all(path.exists() for path in kept)

bindings = state / "sessions"
old_binding = file(bindings / "old.json", expired_by_default, [])
file(bindings / "recent.json", recent_by_default, kept)
file(bindings / "not-a-binding", expired_by_default, kept)
binding_link = bindings / "link.json"
if symlink("prune preserves a symlinked session binding", binding_link, target):
    kept.append(binding_link)
file(bindings / "directory.json" / "nested.json", expired_by_default, kept)

os.environ.update(env)
helpers = runpy.run_path(script)
discovered = list(helpers["discover_plugin_data_dirs"]())
assert len(discovered) == 6 and set(discovered) == {*data_dirs, linked_bucket}, discovered
os.environ["CLAUDE_CONFIG_DIR"] = str(home / ".claude")
only_default_claude = list(helpers["discover_plugin_data_dirs"]())
assert len(only_default_claude) == 4 and set(only_default_claude) == set(data_dirs[1:]), only_default_claude
listed = helpers["list_session_state"](discovered)
assert {key: len(value) for key, value in listed.items()} == {
    "session_bindings": 2, "prompt_sessions": 5, "session_modes": 6,
}, listed
assert old_binding.exists() and all(path.exists() for path in kept)
no_runtimes = str(root / "no-runtimes")
assert prune(HOME=no_runtimes, USERPROFILE=no_runtimes, CLAUDE_CONFIG_DIR="", CODEX_HOME="")[0] == (
    "removed 1 session binding(s) older than 30 days"
)
assert not old_binding.exists() and all(path.exists() for path in kept)

outside_binding = file(outside / "old.json", expired_by_default, [])
real_home = root / "real-state"
aliased_binding = file(real_home / "sessions" / "old.json", expired_by_default, [])
alias = root / "state-alias"
if symlink("prune follows a symlinked ODD_FLOW_HOME", alias, real_home, directory=True):
    alias_lines = prune(ODD_FLOW_HOME=str(alias))
    assert alias_lines[0] == "removed 1 session binding(s) older than 30 days", alias_lines
    assert not aliased_binding.exists()

linked_home = root / "linked-state"
linked_home.mkdir()
if symlink("prune ignores a symlinked sessions directory", linked_home / "sessions", outside, directory=True):
    assert prune(ODD_FLOW_HOME=str(linked_home))[0] == "no session bindings"
assert outside_binding.exists()

linked_config = root / "linked-config"
linked_config.mkdir()
plugin_parent = root / "plugin-parent"
linked_record = file(plugin_parent / "data/odd-flow-market/prompt-sessions" / old_key,
                     expired_by_default, [])
if symlink("prune follows a symlinked plugin parent", linked_config / "plugins", plugin_parent, directory=True):
    assert prune(CLAUDE_CONFIG_DIR=str(linked_config))[1] == "removed 1 prompt-hook record(s) older than 30 days"
    assert not linked_record.exists()

broken = claude_data / "odd-flow-broken" / "prompt-sessions"
file(broken, expired_by_default, [])
expired = (
    file(bindings / "partial.json", expired_by_default, []),
    file(broken.parent / "session-modes" / old_key, expired_by_default, []),
    file(data_dirs[-1] / "prompt-sessions" / old_key, expired_by_default, []),
)
not_dir = OSError(errno.ENOTDIR, "Not a directory", str(broken))
errors = [f"odd-flow: {broken}: cannot read prompt-hook records: {not_dir}"]
blocks = []
euid = getattr(os, "geteuid", lambda: None)()
if read_restricted == "1":
    codex_root = codex / "plugins/data"
    blocks.append((codex_root, 0o000))
    errors.append(f"odd-flow: {codex_root}: cannot discover plugin data: [Errno 13] Permission denied: '{codex_root}'")
else:
    print("SKIP prune reports an unreadable Codex data root: chmod 000 does not deny directory access"
          + (" as root" if euid == 0 else ""))
if write_restricted == "1":
    stuck = file(data_dirs[0] / "session-modes" / old_key, expired_by_default, [])
    blocks.append((stuck.parent, 0o500))
    errors.append(f"odd-flow: {stuck}: cannot remove mode-notice record: [Errno 13] Permission denied: '{stuck}'")
else:
    print("SKIP prune reports a blocked mode-notice removal: chmod 500 does not deny file removal"
          + (" as root" if euid == 0 else ""))
try:
    for folder, mode in blocks:
        folder.chmod(mode)
    result = subprocess.run([sys.executable, "-I", script, "prune"], env=env,
                            capture_output=True, text=True)
finally:
    for folder, _ in blocks:
        folder.chmod(0o700)
assert result.returncode == 2, result
assert result.stdout.splitlines() == [
    "removed 1 session binding(s) older than 30 days",
    "removed 1 prompt-hook record(s) older than 30 days",
    "removed 1 mode-notice record(s) older than 30 days",
], result
assert sorted(result.stderr.splitlines()) == sorted(errors), result
assert not [path for path in expired if path.exists()]
assert broken.is_file() and (write_restricted != "1" or stuck.is_file())
PY
fixture_status=$?
if [[ "$fixture_status" == 0 ]]; then
  pass=$((pass+1)); echo "PASS prune session state discovery, eligibility and removal"
elif [[ "$fixture_status" != 77 ]]; then
  fail=$((fail+1)); echo "FAIL prune session state discovery, eligibility or removal"
fi

PD="$T/profdir"; mkdir -p "$PD/profiles.json"
ARGS="show"; out=$(run ODD_FLOW_HOME="$(native_path "$PD")"); ec=$?
expect "profiles.json as directory: show fails" "odd-flow: $(native_path "$PD/profiles.json")" "$out" 2 $ec

# preservation: genuinely missing files keep the none/organic fallback
M="$T/missing"; mkdir -p "$M"
ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$M"); ec=$?
expect "missing files: show stays none/organic" "profile: none" "$out" 0 $ec
expect "missing files: show reports organic" "mode: organic (default)" "$out" 0 $ec
ARGS="mode"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$M/absent"); ec=$?
expect "missing home dir: mode stays organic" "organic" "$out" 0 $ec
ARGS="clear"; out=$(run CODEX_THREAD_ID=s1 ODD_FLOW_HOME="$M/absent"); ec=$?
expect "missing home dir: clear stays a no-op" "no session binding for this session" "$out" 0 $ec exact

# --- optional advise role ---
AD="$T/advise"; mkdir -p "$AD"
printf '%s\n' '{"default":"with-advise","profiles":{"with-advise":{"write":{"agent":"claude"},"review":{"agent":"codex","model":"gpt-6.2-astra","effort":"high"},"advise":{"agent":"codex","model":"gpt-6.2-astra","effort":"high"}},"plain":{"write":{"agent":"claude"},"review":{"agent":"codex","model":"gpt-6.2-astra","effort":"high"}},"empty-entries":{"write":{},"review":{},"advise":{}}}}' > "$AD/profiles.json"

ARGS="resolve advise --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$AD"); ec=$?
expect "advise configured: resolve --json returns configured true and entry" '"configured": true' "$out" 0 $ec
expect "advise configured: resolve --json returns codex flags" '"flags": ["--agent", "codex", "--model", "gpt-6.2-astra", "--effort", "high"]' "$out" 0 $ec
for base_role in write verify review review-risk review-second; do
  ARGS="resolve $base_role --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$AD"); ec=$?
  if [[ "$ec" == 0 && "$out" != *'"configured"'* ]]; then
    pass=$((pass+1)); echo "PASS existing role omits configured key: $base_role"
  else
    fail=$((fail+1)); echo "FAIL existing role emitted configured key ($base_role): $out"
  fi
done
ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$AD"); ec=$?
expect "advise configured: show includes advise" "  advise -> codex / gpt-6.2-astra / effort high" "$out" 0 $ec
ARGS="show --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$AD"); ec=$?
expect "advise configured: show --json includes advise" '"advise": {"agent": "codex", "model": "gpt-6.2-astra", "effort": "high"}' "$out" 0 $ec

ARGS="resolve advise --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$AD" ODD_PROFILE=plain); ec=$?
expect "advise unset with review configured: resolve --json exits 0 with configured false" '"configured": false' "$out" 0 $ec
expect "advise unset with review configured: no fallback to review, null agent/launch, empty flags" '"entry_role": null, "agent": null, "model": null, "effort": null, "flags": [], "notice": "profile: plain (env ODD_PROFILE) | advise -> unset (skip)", "launch": null, "terminal_command": null' "$out" 0 $ec
ARGS="resolve advise"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$AD" ODD_PROFILE=plain); ec=$?
expect "advise unset in profile: plain text prints only notice" "profile: plain (env ODD_PROFILE) | advise -> unset (skip)" "$out" 0 $ec exact
line_count=$(env -i HOME="$HOME" USERPROFILE="$USERPROFILE" PATH="$PATH" ODD_FLOW_HOME="$AD" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" CODEX_HOME="$CODEX_HOME" CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=plain python3 -I "$P" resolve advise | wc -l | tr -d ' ')
expect "advise unset in profile: plain text is exactly 1 line" "1" "$line_count" 0 0 exact
ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$AD" ODD_PROFILE=plain); ec=$?
if [[ "$ec" == 0 && "$out" != *advise* ]]; then pass=$((pass+1)); echo "PASS advise unset in profile: show omits advise"; else fail=$((fail+1)); echo "FAIL advise unset in profile: show included advise: $out"; fi
ARGS="show --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$AD" ODD_PROFILE=plain); ec=$?
if [[ "$ec" == 0 && "$out" != *advise* ]]; then pass=$((pass+1)); echo "PASS advise unset in profile: show --json omits advise"; else fail=$((fail+1)); echo "FAIL advise unset in profile: show --json included advise: $out"; fi

ARGS="resolve advise --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$AD" ODD_PROFILE=empty-entries); ec=$?
expect "advise empty object: configured true and entry_role advise" '"configured": true, "entry_role": "advise", "agent": "claude"' "$out" 0 $ec
if [[ "$ec" == 0 && "$out" != *"(role not in profile)"* ]]; then
  pass=$((pass+1)); echo "PASS advise empty object: notice omits (role not in profile)"
else
  fail=$((fail+1)); echo "FAIL advise empty object: notice included (role not in profile): $out"
fi
for base_role in write review; do
  ARGS="resolve $base_role --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$AD" ODD_PROFILE=empty-entries); ec=$?
  expect "$base_role empty object: entry_role null" '"entry_role": null, "agent": "claude"' "$out" 0 $ec
  expect "$base_role empty object: resolve notice keeps (role not in profile)" "(role not in profile)" "$out" 0 $ec
done
ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$AD" ODD_PROFILE=empty-entries); ec=$?
expect "write empty object: show keeps (role not in profile)" "  write -> claude / agent default model (role not in profile)" "$out" 0 $ec
expect "review empty object: show keeps (role not in profile)" "  review -> claude / agent default model (role not in profile)" "$out" 0 $ec
expect "advise empty object: show omits (role not in profile)" "  advise -> claude / agent default model" "$out" 0 $ec
if [[ "$ec" == 0 && "$out" != *"advise -> claude / agent default model (role not in profile)"* ]]; then
  pass=$((pass+1)); echo "PASS advise empty object: show omits (role not in profile) suffix"
else
  fail=$((fail+1)); echo "FAIL advise empty object: show included (role not in profile): $out"
fi

ARGS="resolve advise --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$M"); ec=$?
expect "advise with no profile: resolve --json exits 0 with configured false" '"configured": false' "$out" 0 $ec
expect "advise with no profile: no fallback, null agent/launch, empty flags" '"entry_role": null, "agent": null, "model": null, "effort": null, "flags": [], "notice": "profile: none (none) | advise -> unset (skip)", "launch": null, "terminal_command": null' "$out" 0 $ec
ARGS="resolve advise"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$M"); ec=$?
expect "advise with no profile: plain text prints only notice" "profile: none (none) | advise -> unset (skip)" "$out" 0 $ec exact
line_count=$(env -i HOME="$HOME" USERPROFILE="$USERPROFILE" PATH="$PATH" ODD_FLOW_HOME="$M" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" CODEX_HOME="$CODEX_HOME" CLAUDE_CODE_SESSION_ID=s1 python3 -I "$P" resolve advise | wc -l | tr -d ' ')
expect "advise with no profile: plain text is exactly 1 line" "1" "$line_count" 0 0 exact

printf '%s\n' '{"profiles":{"bad-advise":{"advise":{"effort":"high"}}}}' > "$AD/profiles.json"
ARGS="list"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$AD"); ec=$?
expect "advise effort without model rejected" "role 'advise': 'effort' requires 'model'" "$out" 2 $ec

# --- herdr-core (hc) host detection ---
HC_HOME="$T/hc"; mkdir -p "$HC_HOME" "$T/hc-bin" "$T/hc-empty-path"
cp "$EX" "$HC_HOME/profiles.json"
cat > "$T/hc-bin/hc" <<'SH'
#!/bin/sh
if [ -n "${HC_LOG:-}" ]; then
  printf '%s\n' "$*" >> "$HC_LOG"
fi
if [ "${1:-}" != "get" ] || [ "${2:-}" != "--json" ] || [ "${3:-}" != "--" ] || [ -z "${4:-}" ]; then
  echo "unexpected hc get argv: $*" >&2
  exit 98
fi
case "${HC_FAKE_MODE:-ok}" in
  ok)
    printf '{"id":"%s","address":"%s","state":"working"}\n' "$4" "$4"
    ;;
  finished)
    printf '{"id":"%s","address":"%s","state":"finished"}\n' "$4" "$4"
    ;;
  no_address)
    printf '{"id":"%s","address":"","state":"working"}\n' "$4"
    ;;
  bad_json)
    echo "not-json"
    ;;
  non_object)
    printf '["%s"]\n' "$4"
    ;;
  fail)
    echo "core offline" >&2
    exit 1
    ;;
esac
SH
chmod +x "$T/hc-bin/hc"
hc_cli="$T/hc-bin/hc"
if [[ "$platform" == win32 ]]; then
  printf '@"%s" "%s" %%*\r\n' "$(cygpath -w "$(command -v sh)")" "$(cygpath -w "$T/hc-bin/hc")" > "$T/hc-bin/hc.cmd"
  hc_cli=$(cygpath -w "$T/hc-bin/hc.cmd")
fi
PYEXE=$(python3 -I -c 'import sys; print(sys.executable)')

# HC_TERMINAL_ID unset: zero hc calls, hc_terminal omitted, no hc: line
: > "$T/hc.log"
ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_CLI_COMMAND="$hc_cli" HC_LOG="$T/hc.log"); ec=$?
expect "hc unset: show keeps default orca fallback" "orca: no Orca terminal (ORCA_TERMINAL_HANDLE unset); workers fall back to subagents or inline" "$out" 0 $ec
if [[ "$out" != *"hc:"* && ! -s "$T/hc.log" ]]; then pass=$((pass+1)); echo "PASS hc unset: no hc line and zero hc calls"; else fail=$((fail+1)); echo "FAIL hc unset: unexpected hc line or call: $out"; fi
ARGS="show --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_CLI_COMMAND="$hc_cli" HC_LOG="$T/hc.log"); ec=$?
if [[ "$ec" == 0 && "$out" != *hc_terminal* && ! -s "$T/hc.log" ]]; then pass=$((pass+1)); echo "PASS hc unset: show --json omits hc_terminal with zero hc calls"; else fail=$((fail+1)); echo "FAIL hc unset: show --json: $out"; fi
ARGS="resolve verify --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_CLI_COMMAND="$hc_cli" HC_LOG="$T/hc.log"); ec=$?
if [[ "$ec" == 0 && "$out" != *hc_terminal* && ! -s "$T/hc.log" ]]; then pass=$((pass+1)); echo "PASS hc unset: resolve --json omits hc_terminal with zero hc calls"; else fail=$((fail+1)); echo "FAIL hc unset: resolve --json: $out"; fi

# HC_TERMINAL_ID set + working stub hc + no Orca
: > "$T/hc.log"
ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_TERMINAL_ID=t42 HC_CLI_COMMAND="$hc_cli" HC_LOG="$T/hc.log"); ec=$?
expect "hc active, no Orca: show orca line routes to hc" "orca: no Orca terminal (ORCA_TERMINAL_HANDLE unset); workers launch through hc" "$out" 0 $ec
expect "hc active, no Orca: show prints hc line" "hc: terminal t42; workers launch through hc" "$out" 0 $ec
hc_calls=$(wc -l < "$T/hc.log" | tr -d ' ')
expect "hc active: show probes hc once" "1" "$hc_calls" 0 0 exact
hc_logged=$(cat "$T/hc.log")
expect "hc active: get passes -- before terminal id" "get --json -- t42" "$hc_logged" 0 0 exact

ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" ORCA_TERMINAL_HANDLE='bad`handle' HC_TERMINAL_ID=t42 HC_CLI_COMMAND="$hc_cli"); ec=$?
expect "hc active, malformed Orca: show orca line routes to hc" "orca: ORCA_TERMINAL_HANDLE is malformed (ignored); workers launch through hc" "$out" 0 $ec
expect "hc active, malformed Orca: show prints hc line" "hc: terminal t42; workers launch through hc" "$out" 0 $ec

: > "$T/hc.log"
ARGS="show --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_TERMINAL_ID=t42 HC_CLI_COMMAND="$hc_cli" HC_LOG="$T/hc.log"); ec=$?
expect "hc active: show --json includes hc_terminal" '"hc_terminal": "t42"' "$out" 0 $ec
hc_calls=$(wc -l < "$T/hc.log" | tr -d ' ')
expect "hc active: show --json probes hc once" "1" "$hc_calls" 0 0 exact

ARGS="resolve verify --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_TERMINAL_ID=t42 HC_CLI_COMMAND="$hc_cli"); ec=$?
expect "hc active: resolve --json includes hc_terminal" '"hc_terminal": "t42"' "$out" 0 $ec
expect "hc active: resolve --json keeps orca_terminal null" '"orca_terminal": null' "$out" 0 $ec

ARGS="resolve advise --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_TERMINAL_ID=t42 HC_CLI_COMMAND="$hc_cli"); ec=$?
expect "hc active: resolve unset advise --json includes hc_terminal" '"hc_terminal": "t42"' "$out" 0 $ec

# HC_TERMINAL_ID set + working hc found via PATH (no HC_CLI_COMMAND)
ARGS="show --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" PATH="$T/hc-bin:$PATH" HC_TERMINAL_ID=t42); ec=$?
expect "hc active via PATH: show --json includes hc_terminal" '"hc_terminal": "t42"' "$out" 0 $ec

# HC_TERMINAL_ID set + working stub hc + ORCA_TERMINAL_HANDLE set: Orca wins
ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" ORCA_TERMINAL_HANDLE=term_abc HC_TERMINAL_ID=t42 HC_CLI_COMMAND="$hc_cli"); ec=$?
expect "hc + Orca: show orca line launches through Orca" "orca: terminal term_abc; workers launch through Orca" "$out" 0 $ec
expect "hc + Orca: show hc line defers to Orca" "hc: terminal t42; Orca is active so workers launch through Orca" "$out" 0 $ec

ARGS="show --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" ORCA_TERMINAL_HANDLE=term_abc HC_TERMINAL_ID=t42 HC_CLI_COMMAND="$hc_cli"); ec=$?
expect "hc + Orca: show --json has orca_terminal" '"orca_terminal": "term_abc"' "$out" 0 $ec
expect "hc + Orca: show --json has hc_terminal" '"hc_terminal": "t42"' "$out" 0 $ec

ARGS="resolve verify --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" ORCA_TERMINAL_HANDLE=term_abc HC_TERMINAL_ID=t42 HC_CLI_COMMAND="$hc_cli"); ec=$?
expect "hc + Orca: resolve --json has orca_terminal" '"orca_terminal": "term_abc"' "$out" 0 $ec
expect "hc + Orca: resolve --json has hc_terminal" '"hc_terminal": "t42"' "$out" 0 $ec

# session-start.py embeds profile.py show output for Claude, Codex, and Antigravity
session_start_profile_block() {
  local rt="$1"
  shift
  local payload='{"source":"startup","session_id":"s1"}'
  if [[ "$rt" == "--runtime antigravity" ]]; then
    payload='{"source":"startup","conversationId":"s1"}'
  fi
  local raw ec
  raw=$(set -o pipefail; printf '%s' "$payload" | env -i HOME="$HOME" USERPROFILE="$USERPROFILE" PATH="$T/hc-bin:$PATH" ODD_FLOW_HOME="$HC_HOME" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" CODEX_HOME="$CODEX_HOME" "$@" "$PYEXE" -I "$SS" $rt 2>&1 | tr -d '\r')
  ec=$?
  if [[ "$ec" != 0 ]]; then
    printf '%s\n' "$raw"
    return "$ec"
  fi
  printf '%s' "$raw" | "$PYEXE" -I -c '
import json
import sys

rt, raw = sys.argv[1], sys.stdin.read()
try:
    data = json.loads(raw)
    if rt == "--runtime antigravity":
        steps = data["injectSteps"]
        assert len(steps) == 1, steps
        ctx = steps[0]["systemMessage"]["systemMessage"]
    else:
        output = data["hookSpecificOutput"]
        assert output["hookEventName"] == "SessionStart", output
        ctx = output["additionalContext"]
    marker = "Active odd-flow profile, resolved by `skills/odd-flow/scripts/profile.py show`:\n\n```\n"
    start = ctx.index(marker) + len(marker)
    end = ctx.index("\n```", start)
except (ValueError, KeyError, IndexError, TypeError, AssertionError) as exc:
    print(f"invalid session-start payload ({exc}): {raw}")
    sys.exit(1)
sys.stdout.buffer.write((ctx[start:end] + "\n").encode("utf-8"))
' "$rt"
}

want_hc_block=$'orca: no Orca terminal (ORCA_TERMINAL_HANDLE unset); workers launch through hc\nhc: terminal t42; workers launch through hc'
for rt in "" "--runtime codex" "--runtime antigravity"; do
  out=$(session_start_profile_block "$rt" HC_TERMINAL_ID=t42); ec=$?
  expect "session-start (${rt:-claude}) hc active via PATH: adjacent orca and hc lines" "$want_hc_block" "$out" 0 $ec
done

want_orca_hc_block=$'orca: terminal term_abc; workers launch through Orca\nhc: terminal t42; Orca is active so workers launch through Orca'
out=$(session_start_profile_block "" ORCA_TERMINAL_HANDLE=term_abc HC_TERMINAL_ID=t42); ec=$?
expect "session-start hc + Orca: adjacent orca and hc lines" "$want_orca_hc_block" "$out" 0 $ec

: > "$T/hc.log"
out=$(session_start_profile_block "" HC_LOG="$T/hc.log"); ec=$?
expect "session-start hc unset: keeps default orca fallback" "orca: no Orca terminal (ORCA_TERMINAL_HANDLE unset); workers fall back to subagents or inline" "$out" 0 $ec
if [[ "$ec" == 0 && "$out" != *"hc:"* && ! -s "$T/hc.log" ]]; then
  pass=$((pass+1)); echo "PASS session-start hc unset: omits hc line and zero hc calls"
else
  fail=$((fail+1)); echo "FAIL session-start hc unset: unexpected hc line or call: $out"
fi

# HC_TERMINAL_ID malformed
: > "$T/hc.log"
ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_TERMINAL_ID=$'t42\n```\ninjected' HC_CLI_COMMAND="$hc_cli" HC_LOG="$T/hc.log"); ec=$?
expect "hc malformed: show reports ignored (malformed)" "hc: HC_TERMINAL_ID ignored (malformed); workers fall back to subagents or inline" "$out" 0 $ec
expect "hc malformed: orca line keeps fallback" "orca: no Orca terminal (ORCA_TERMINAL_HANDLE unset); workers fall back to subagents or inline" "$out" 0 $ec
if [[ "$out" != *injected* && ! -s "$T/hc.log" ]]; then pass=$((pass+1)); echo "PASS hc malformed: not leaked and zero hc calls"; else fail=$((fail+1)); echo "FAIL hc malformed: leaked or invoked hc: $out"; fi
: > "$T/hc.log"
ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_TERMINAL_ID=--help HC_CLI_COMMAND="$hc_cli" HC_LOG="$T/hc.log"); ec=$?
expect "hc leading-dash id: show reports ignored (malformed)" "hc: HC_TERMINAL_ID ignored (malformed); workers fall back to subagents or inline" "$out" 0 $ec
if [[ ! -s "$T/hc.log" ]]; then pass=$((pass+1)); echo "PASS hc leading-dash id: zero hc calls"; else fail=$((fail+1)); echo "FAIL hc leading-dash id: invoked hc: $(cat "$T/hc.log")"; fi
ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" ODD_ORCHESTRATOR_MODE=full-delegation HC_TERMINAL_ID='bad`id' HC_CLI_COMMAND="$hc_cli"); ec=$?
expect "hc malformed in full-delegation: falls back to subagents" "hc: HC_TERMINAL_ID ignored (malformed); workers fall back to subagents" "$out" 0 $ec
if [[ "$out" != *"or inline"* ]]; then pass=$((pass+1)); echo "PASS hc malformed in full-delegation: omits or inline"; else fail=$((fail+1)); echo "FAIL hc malformed in full-delegation: printed or inline: $out"; fi
ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" ORCA_TERMINAL_HANDLE=term_abc HC_TERMINAL_ID='bad`id' HC_CLI_COMMAND="$hc_cli"); ec=$?
expect "hc malformed with Orca: workers launch through Orca" "hc: HC_TERMINAL_ID ignored (malformed); workers launch through Orca" "$out" 0 $ec
ARGS="show --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_TERMINAL_ID='bad`id' HC_CLI_COMMAND="$hc_cli"); ec=$?
if [[ "$ec" == 0 && "$out" != *hc_terminal* ]]; then pass=$((pass+1)); echo "PASS hc malformed: show --json omits hc_terminal"; else fail=$((fail+1)); echo "FAIL hc malformed: show --json: $out"; fi
ARGS="resolve verify --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_TERMINAL_ID='bad`id' HC_CLI_COMMAND="$hc_cli"); ec=$?
if [[ "$ec" == 0 && "$out" != *hc_terminal* ]]; then pass=$((pass+1)); echo "PASS hc malformed: resolve --json omits hc_terminal"; else fail=$((fail+1)); echo "FAIL hc malformed: resolve --json: $out"; fi

# HC_TERMINAL_ID set + stub hc failures (distinct reasons for exit_error, finished, invalid, exec_error, timeout)
for case_spec in \
  "fail|exit_error" \
  "finished|finished" \
  "no_address|invalid" \
  "bad_json|invalid" \
  "non_object|invalid"; do
  IFS='|' read -r fake_mode want_reason <<<"$case_spec"
  ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_TERMINAL_ID=t42 HC_CLI_COMMAND="$hc_cli" HC_FAKE_MODE="$fake_mode"); ec=$?
  expect "hc $fake_mode: show reports ignored ($want_reason)" "hc: HC_TERMINAL_ID ignored ($want_reason); workers fall back to subagents or inline" "$out" 0 $ec
  expect "hc $fake_mode: orca line keeps fallback" "orca: no Orca terminal (ORCA_TERMINAL_HANDLE unset); workers fall back to subagents or inline" "$out" 0 $ec
  ARGS="show --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_TERMINAL_ID=t42 HC_CLI_COMMAND="$hc_cli" HC_FAKE_MODE="$fake_mode"); ec=$?
  if [[ "$ec" == 0 && "$out" != *hc_terminal* ]]; then pass=$((pass+1)); echo "PASS hc $fake_mode: show --json omits hc_terminal"; else fail=$((fail+1)); echo "FAIL hc $fake_mode: show --json: $out"; fi
  ARGS="resolve verify --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_TERMINAL_ID=t42 HC_CLI_COMMAND="$hc_cli" HC_FAKE_MODE="$fake_mode"); ec=$?
  if [[ "$ec" == 0 && "$out" != *hc_terminal* ]]; then pass=$((pass+1)); echo "PASS hc $fake_mode: resolve --json omits hc_terminal"; else fail=$((fail+1)); echo "FAIL hc $fake_mode: resolve --json: $out"; fi
done

# HC_TERMINAL_ID set + non-existent HC_CLI_COMMAND (OSError -> exec_error)
ARGS="show"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_TERMINAL_ID=t42 HC_CLI_COMMAND="$T/hc-bin/does-not-exist"); ec=$?
expect "hc exec_error: show reports ignored (exec_error)" "hc: HC_TERMINAL_ID ignored (exec_error); workers fall back to subagents or inline" "$out" 0 $ec
expect "hc exec_error: orca line keeps fallback" "orca: no Orca terminal (ORCA_TERMINAL_HANDLE unset); workers fall back to subagents or inline" "$out" 0 $ec
ARGS="show --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_TERMINAL_ID=t42 HC_CLI_COMMAND="$T/hc-bin/does-not-exist"); ec=$?
if [[ "$ec" == 0 && "$out" != *hc_terminal* ]]; then pass=$((pass+1)); echo "PASS hc exec_error: show --json omits hc_terminal"; else fail=$((fail+1)); echo "FAIL hc exec_error: show --json: $out"; fi
ARGS="resolve verify --json"; out=$(run CLAUDE_CODE_SESSION_ID=s1 ODD_FLOW_HOME="$HC_HOME" HC_TERMINAL_ID=t42 HC_CLI_COMMAND="$T/hc-bin/does-not-exist"); ec=$?
if [[ "$ec" == 0 && "$out" != *hc_terminal* ]]; then pass=$((pass+1)); echo "PASS hc exec_error: resolve --json omits hc_terminal"; else fail=$((fail+1)); echo "FAIL hc exec_error: resolve --json: $out"; fi

# HC_TERMINAL_ID set + hc get TimeoutExpired (timeout)
out=$(set -o pipefail; env -i HOME="$HOME" USERPROFILE="$USERPROFILE" PATH="$PATH" ODD_FLOW_HOME="$HC_HOME" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" CODEX_HOME="$CODEX_HOME" CLAUDE_CODE_SESSION_ID=s1 HC_TERMINAL_ID=t42 HC_CLI_COMMAND="$hc_cli" "$PYEXE" -I - "$P" <<'PY' 2>&1 | tr -d '\r'
import runpy, subprocess, sys
from unittest.mock import patch

script = sys.argv[1]
sys.argv = [script, "show"]
with patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired(["hc", "get"], 3)):
    runpy.run_path(script, run_name="__main__")
PY
); ec=$?
expect "hc timeout: show reports ignored (timeout)" "hc: HC_TERMINAL_ID ignored (timeout); workers fall back to subagents or inline" "$out" 0 $ec
expect "hc timeout: orca line keeps fallback" "orca: no Orca terminal (ORCA_TERMINAL_HANDLE unset); workers fall back to subagents or inline" "$out" 0 $ec
out=$(set -o pipefail; env -i HOME="$HOME" USERPROFILE="$USERPROFILE" PATH="$PATH" ODD_FLOW_HOME="$HC_HOME" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" CODEX_HOME="$CODEX_HOME" CLAUDE_CODE_SESSION_ID=s1 HC_TERMINAL_ID=t42 HC_CLI_COMMAND="$hc_cli" "$PYEXE" -I - "$P" <<'PY' 2>&1 | tr -d '\r'
import runpy, subprocess, sys
from unittest.mock import patch

script = sys.argv[1]
sys.argv = [script, "show", "--json"]
with patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired(["hc", "get"], 3)):
    runpy.run_path(script, run_name="__main__")
PY
); ec=$?
if [[ "$ec" == 0 && "$out" != *hc_terminal* ]]; then pass=$((pass+1)); echo "PASS hc timeout: show --json omits hc_terminal"; else fail=$((fail+1)); echo "FAIL hc timeout: show --json: $out"; fi

# HC_TERMINAL_ID set + missing HC_CLI_COMMAND / empty PATH
out=$(set -o pipefail; env -i HOME="$HOME" USERPROFILE="$USERPROFILE" PATH="$T/hc-empty-path" ODD_FLOW_HOME="$HC_HOME" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" CODEX_HOME="$CODEX_HOME" CLAUDE_CODE_SESSION_ID=s1 HC_TERMINAL_ID=t42 "$PYEXE" -I "$P" show 2>&1 | tr -d '\r'); ec=$?
expect "hc missing: show reports ignored (missing)" "hc: HC_TERMINAL_ID ignored (missing); workers fall back to subagents or inline" "$out" 0 $ec
expect "hc missing: orca line keeps fallback" "orca: no Orca terminal (ORCA_TERMINAL_HANDLE unset); workers fall back to subagents or inline" "$out" 0 $ec
out=$(set -o pipefail; env -i HOME="$HOME" USERPROFILE="$USERPROFILE" PATH="$T/hc-empty-path" ODD_FLOW_HOME="$HC_HOME" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" CODEX_HOME="$CODEX_HOME" CLAUDE_CODE_SESSION_ID=s1 HC_TERMINAL_ID=t42 "$PYEXE" -I "$P" show --json 2>&1 | tr -d '\r'); ec=$?
if [[ "$ec" == 0 && "$out" != *hc_terminal* ]]; then pass=$((pass+1)); echo "PASS hc missing: show --json omits hc_terminal"; else fail=$((fail+1)); echo "FAIL hc missing: show --json: $out"; fi
out=$(set -o pipefail; env -i HOME="$HOME" USERPROFILE="$USERPROFILE" PATH="$T/hc-empty-path" ODD_FLOW_HOME="$HC_HOME" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" CODEX_HOME="$CODEX_HOME" CLAUDE_CODE_SESSION_ID=s1 HC_TERMINAL_ID=t42 "$PYEXE" -I "$P" resolve verify --json 2>&1 | tr -d '\r'); ec=$?
if [[ "$ec" == 0 && "$out" != *hc_terminal* ]]; then pass=$((pass+1)); echo "PASS hc missing: resolve --json omits hc_terminal"; else fail=$((fail+1)); echo "FAIL hc missing: resolve --json: $out"; fi

# --- T3 Code thread detection ---
T3_HOME="$T/t3-code"; mkdir -p "$T3_HOME"
# Windows refuses model names with whitespace; POSIX keeps the only spaced-name coverage.
t3_model="Gemini 3.6 Flash (High)"; if [[ "$platform" == win32 ]]; then t3_model=gemini-4-hydrogen; fi
cat > "$T3_HOME/profiles.json" <<JSON
{"default": "mixed", "profiles": {"mixed": {
  "explore": {"agent": "antigravity", "model": "$t3_model", "effort": "medium"},
  "write": {"agent": "claude", "model": "claude-sonnet-5-5", "effort": "high"},
  "verify": {"agent": "codex", "model": "gpt-6.2-sol", "effort": "xhigh"},
  "review": {"agent": "codex", "model": "gpt-6.2-sol"},
  "refute": {"agent": "codex"},
  "review-risk": {"agent": "grok", "model": "grok-5"}
}}}
JSON
if "$PYEXE" -I - "$P" "$T3_HOME" "$HOME" "$PATH" "$hc_cli" "$T/hc.log" "$t3_model" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest

script, odd_home, home, path, hc_cli, hc_log, t3_model = sys.argv[1:]
THREAD = "3dc98956-07f0-4b3c-ad83-e7378d227fb0"
CHILD = f"thread:delegated-task:command%3Amcp%3A{THREAD}%3Adelegate-task%3A{THREAD}"
CLAUDE = {"CLAUDE_CODE_SESSION_ID": "s1"}
ORCA = {"ORCA_TERMINAL_HANDLE": "term_abc"}
CHAT = {"ORCA_STRUCTURED_SESSION": "1", "ORCA_AGENT_SESSION_ID": "chat_1"}
HC = {"HC_TERMINAL_ID": "t42", "HC_CLI_COMMAND": hc_cli, "HC_LOG": hc_log}
ENV = {"HOME": home, "USERPROFILE": home, "PATH": path, "ODD_FLOW_HOME": odd_home}
ENV.update({key: os.environ[key] for key in ("CLAUDE_CONFIG_DIR", "CODEX_HOME", "SYSTEMROOT") if key in os.environ})
COMMANDS = (("show",), ("show", "--json"), ("resolve", "verify"), ("resolve", "verify", "--json"),
            ("resolve", "advise", "--json"))


def run(args, *envs):
    env = dict(ENV)
    for extra in envs:
        env.update(extra)
    result = subprocess.run([sys.executable, "-I", script, *args], env=env, capture_output=True, encoding="utf-8")
    assert result.returncode == 0 and not result.stderr, (args, result)
    return result.stdout


def resolve(role, *envs):
    return json.loads(run(("resolve", role, "--json"), *envs))


def thread(value=THREAD):
    return {"T3CODE_THREAD_ID": value}


class T3Code(unittest.TestCase):
    def test_show_changes_only_the_orca_line_and_adds_one_line(self):
        for value in (THREAD, CHILD):
            with self.subTest(value=value):
                base = run(("show",), CLAUDE).splitlines()
                self.assertTrue(base[-1].startswith("orca: "), base)
                self.assertEqual(run(("show",), CLAUDE, thread(value)).splitlines(), base[:-1] + [
                    "orca: no Orca terminal (ORCA_TERMINAL_HANDLE unset); workers launch through T3 Code",
                    f"t3: thread {value}; roles on another agent go through delegate_task, "
                    "roles on the session's agent go to native subagents",
                ])

    def test_show_names_t3_code_after_a_malformed_orca_handle(self):
        self.assertIn("orca: ORCA_TERMINAL_HANDLE is malformed (ignored); workers launch through T3 Code\n",
                      run(("show",), CLAUDE, thread(), {"ORCA_TERMINAL_HANDLE": "bad`handle"}))

    def test_json_adds_the_thread_and_keeps_the_other_fields(self):
        for args in (("show", "--json"), ("resolve", "write", "--json"), ("resolve", "advise", "--json")):
            with self.subTest(args=args):
                base = json.loads(run(args, CLAUDE))
                self.assertNotIn("t3_thread", base)
                got = json.loads(run(args, CLAUDE, thread(CHILD)))
                self.assertEqual(list(got.items()), [*base.items(), ("t3_thread", CHILD)])

    def test_active_orca_or_hc_keeps_every_output(self):
        for name, host in (("terminal", ORCA), ("chat", CHAT), ("hc", HC), ("terminal and hc", {**ORCA, **HC})):
            for args in COMMANDS:
                with self.subTest(host=name, args=args):
                    self.assertEqual(run(args, CLAUDE, host, thread()), run(args, CLAUDE, host))

    def test_unusable_hc_falls_through_to_t3_code(self):
        host = {**HC, "HC_FAKE_MODE": "fail"}
        out = run(("show",), CLAUDE, host, thread())
        self.assertIn("orca: no Orca terminal (ORCA_TERMINAL_HANDLE unset); workers launch through T3 Code\n", out)
        self.assertIn("hc: HC_TERMINAL_ID ignored (exit_error); workers launch through T3 Code\n", out)
        self.assertIn(f"t3: thread {THREAD}; ", out)
        self.assertEqual(resolve("verify", CLAUDE, host, thread())["t3_thread"], THREAD)

    def test_each_command_probes_hc_once(self):
        for mode in ("ok", "fail"):
            for args in COMMANDS:
                with self.subTest(mode=mode, args=args):
                    Path(hc_log).write_text("")
                    run(args, CLAUDE, HC, thread(), {"HC_FAKE_MODE": mode})
                    self.assertEqual(len(Path(hc_log).read_text().splitlines()), 1)

    def test_malformed_thread_counts_as_absent(self):
        for value in ("", "bad`id", "t\n```\ninjected", "two words", "a/b", "a" * 201):
            for args in COMMANDS:
                with self.subTest(value=value, args=args):
                    self.assertEqual(run(args, CLAUDE, thread(value)), run(args, CLAUDE))

    def test_target_for_each_agent(self):
        codex = {"CODEX_THREAD_ID": "c1"}
        for role, session, want in (
            ("explore", CLAUDE, {"driverKind": "antigravity", "model": t3_model,
                                 "options": {"thought_level": "medium"}}),
            ("write", codex, {"driverKind": "claudeAgent", "model": "claude-sonnet-5-5",
                              "options": {"effort": "high"}}),
            ("verify", CLAUDE, {"driverKind": "codex", "model": "gpt-6.2-sol",
                                "options": {"reasoningEffort": "xhigh"}}),
            ("review", CLAUDE, {"driverKind": "codex", "model": "gpt-6.2-sol"}),
            ("refute", CLAUDE, {"driverKind": "codex"}),
        ):
            with self.subTest(role=role):
                self.assertEqual(resolve(role, session, thread())["t3_target"], want)

    def test_no_target_for_the_session_agent_or_an_unmapped_agent(self):
        for role, session in (("write", CLAUDE), ("verify", {"CODEX_THREAD_ID": "c1"}),
                              ("explore", {"ANTIGRAVITY_CONVERSATION_ID": "a1"}), ("review-risk", CLAUDE)):
            with self.subTest(role=role):
                got = resolve(role, session, thread())
                self.assertEqual(got["t3_thread"], THREAD)
                self.assertNotIn("t3_target", got)

    def test_unknown_session_agent_needs_a_target(self):
        self.assertEqual(resolve("write", thread())["t3_target"]["driverKind"], "claudeAgent")


unittest.main(argv=["t3-code"])
PY
then pass=$((pass+1)); echo "PASS T3 Code thread detection and delegate target"
else fail=$((fail+1)); echo "FAIL T3 Code thread detection or delegate target"
fi

if python3 -I - "$P" "$T" "$HOME" "$PATH" <<'PY'
import json
import os
import subprocess
import sys
from pathlib import Path

script, scratch, home, path = sys.argv[1:]
root = Path(scratch) / "fallback"
root.mkdir()
profiles = root / "profiles.json"
agents_json = '{"result":{"agents":[{"id":"claude"},{"id":"codex"}]}}'
if sys.platform == "win32":
    stub = root / "orca-stub.cmd"
    stub.write_text(f"@echo off\r\necho {agents_json}\r\n")
else:
    stub = root / "orca-stub"
    stub.write_text(f"#!/bin/sh\necho '{agents_json}'\n")
    stub.chmod(0o755)
base_env = {"HOME": home, "USERPROFILE": home, "PATH": path, "ODD_FLOW_HOME": str(root),
            "ODD_PROFILE": "p", "CLAUDE_CODE_SESSION_ID": "s1", "ORCA_CLI_COMMAND": str(stub)}
base_env.update({key: os.environ[key] for key in ("CLAUDE_CONFIG_DIR", "CODEX_HOME", "SYSTEMROOT", "COMSPEC") if key in os.environ})


def run(*args, **env):
    done = subprocess.run([sys.executable, "-I", script, *args], env={**base_env, **env}, capture_output=True, text=True)
    return done.returncode, done.stdout, done.stderr


def setup(roles):
    profiles.write_text(json.dumps({"profiles": {"p": roles}}))


def resolve(role, *flags, **env):
    code, out, err = run("resolve", role, "--json", *flags, **env)
    return code, (json.loads(out) if code == 0 else None), err


def ok(role, *flags, **env):
    code, data, err = resolve(role, *flags, **env)
    assert code == 0, (role, flags, err)
    return data


def refused(role, *flags, text=None, **env):
    code, out, err = run("resolve", role, "--json", *flags, **env)
    assert code == 2 and not out, (role, flags, code, out, err)
    if text:
        assert text in err, (text, err)


WRITER = {"agent": "claude", "model": "m-write", "effort": "high"}
FB = {"agent": "codex", "model": "g-b", "effort": "low"}
PRIMARY = {"agent": "codex", "model": "g-a", "effort": "high"}

# validation
for bad, text in (
    ("x", "'fallback' must be an object"),
    ({}, "'fallback' must specify 'agent' or 'model'"),
    ({"agent": "codex", "fallback": {"agent": "claude"}}, "'fallback' has unknown fields ['fallback']"),
    ({"agent": "codex", "color": "x"}, "'fallback' has unknown fields ['color']"),
    ({"agent": ""}, "fallback 'agent' must be a non-empty string"),
    ({"model": 3}, "fallback 'model' must be a non-empty string"),
    ({"agent": "codex", "effort": "low"}, "fallback 'effort' requires 'model'"),
):
    setup({"verify": {**PRIMARY, "fallback": bad}})
    code, out, err = run("list")
    assert code == 2 and text in err, (bad, code, err)
setup({"verify": {**PRIMARY, "fallback": FB}})
assert run("list")[0] == 0

# roles without fallback keep their exact payload and text
setup({"write": WRITER, "verify": PRIMARY})
plain = ok("verify")
assert "fallback" not in plain and "used_fallback" not in plain
assert run("show", "--json")[0] == 0 and "fallback" not in run("show", "--json")[1]
assert "fallback" not in run("show")[1] and "fallback" not in run("resolve", "verify")[1]
refused("verify", "--fallback", text="role 'verify' has no fallback configured")
refused("advise", "--fallback", text="role 'advise' is not configured in profile 'p'")

# summary only on the primary, launch fields only with --fallback
setup({"write": WRITER, "verify": {**PRIMARY, "fallback": FB}})
primary = ok("verify")
assert {k: v for k, v in primary.items() if k != "fallback"} == {k: v for k, v in plain.items()}
assert primary["fallback"] == {"agent": "codex", "model": "g-b", "effort": "low", "usable": True}
assert "fallback: codex / g-b / effort low" in run("resolve", "verify")[1]
used = ok("verify", "--fallback")
assert used["used_fallback"] is True and "fallback" not in used
assert used["primary"] == PRIMARY
assert (used["agent"], used["model"], used["effort"]) == ("codex", "g-b", "low")
assert used["flags"] == ["--agent", "codex", "--model", "g-b", "--effort", "low"]
assert used["notice"] == "profile: p (env ODD_PROFILE) | verify role fallback -> codex / g-b / effort low (primary: codex / g-a / effort high)", used["notice"]
if sys.platform == "win32":
    assert used["launch"] == "terminal" and "'g-b'" in used["terminal_command"] and "'low'" in used["terminal_command"], used
else:
    assert used["launch"] == "worker-start"
chat = ok("verify", "--fallback", ORCA_STRUCTURED_SESSION="1", ORCA_AGENT_SESSION_ID="chat_1")
assert chat["orca_chat"] == "chat_1" and chat["split_command"] is None
if sys.platform == "win32":
    term_fb = ok("verify", "--fallback", "--terminal", ORCA_STRUCTURED_SESSION="1", ORCA_AGENT_SESSION_ID="chat_1")
    assert term_fb["launch"] == "terminal" and "'g-b'" in term_fb["terminal_command"] and term_fb["orca_chat"] == "chat_1", term_fb
    assert term_fb["used_fallback"] is True and term_fb["primary"] == PRIMARY
else:
    refused("verify", "--fallback", "--terminal", text=f"role 'verify' has no terminal launcher command (codex on {sys.platform})", ORCA_STRUCTURED_SESSION="1", ORCA_AGENT_SESSION_ID="chat_1")
claude_fb = {"agent": "claude", "model": "m-fb", "effort": "low"}
setup({"write": {"agent": "codex"}, "verify": {**PRIMARY, "fallback": claude_fb}})
split = ok("verify", "--fallback")["split_command"]
assert split.startswith("claude --model 'm-fb' --effort 'low' --settings "), split
refused("verify", "--fallback", "--terminal", text=f"role 'verify' has no terminal launcher command (claude on {sys.platform})")
t3 = ok("verify", "--fallback", T3CODE_THREAD_ID="thread-1", CLAUDE_CODE_SESSION_ID="", CODEX_THREAD_ID="c1")
assert t3["t3_target"] == {"driverKind": "claudeAgent", "model": "m-fb", "options": {"effort": "low"}}, t3["t3_target"]
assert "t3_target" not in t3.get("fallback", {})
assert "split_command" not in primary["fallback"] and "flags" not in primary["fallback"]

# omitted agent inherits the primary agent, never its model
setup({"write": WRITER, "verify": {**PRIMARY, "fallback": {"model": "g-c"}}})
inherited = ok("verify", "--fallback")
assert (inherited["agent"], inherited["model"], inherited["effort"]) == ("codex", "g-c", None)
setup({"write": WRITER, "verify": {"model": "m-x", "fallback": {"model": "m-y"}}})
assert ok("verify", "--fallback")["agent"] == "claude"
setup({"write": WRITER, "verify": {"agent": "codex", "fallback": {"model": "m-y"}}})
assert ok("verify", "--fallback")["flags"] == ["--agent", "codex", "--model", "m-y"]

# same as primary is unusable
setup({"write": WRITER, "verify": {**PRIMARY, "fallback": {"agent": "codex", "model": "g-a", "effort": "low"}}})
fb = ok("verify")["fallback"]
assert fb["usable"] is False and fb["reason"] == "same agent and model as primary", fb
assert "fallback: unavailable (same agent and model as primary)" in run("resolve", "verify")[1]
refused("verify", "--fallback", text="fallback for 'verify' cannot be used: same agent and model as primary")
setup({"write": WRITER, "explore": {"fallback": {"agent": "claude"}}})
assert ok("explore")["fallback"]["usable"] is False

# independence from the writer
INDEPENDENT = ("verify", "review", "review-risk", "review-second", "refute")
cases = {
    "same agent and model, other effort": ({"write": WRITER}, {"agent": "claude", "model": "m-write", "effort": "low"}, False),
    "same agent, fallback model unset": ({"write": WRITER}, {"agent": "claude"}, False),
    "same agent, writer model unset": ({"write": {"agent": "claude"}}, {"agent": "claude", "model": "m-z"}, False),
    "write absent, session agent": ({}, {"agent": "claude", "model": "m-z"}, False),
    "other agent": ({"write": WRITER}, {"agent": "codex", "model": "m-write"}, True),
    "same agent, other models": ({"write": WRITER}, {"agent": "claude", "model": "m-other"}, True),
}
for label, (others, fallback, usable) in cases.items():
    for role in INDEPENDENT:
        primary_entry = {"agent": "codex", "model": "g-a", "fallback": fallback}
        roles = {**others, "verify": primary_entry} if role == "verify" else {**others, "review": primary_entry}
        if role in ("review-risk", "review-second", "refute"):
            roles = {**others, role if role != "review-risk" else "review-risk": primary_entry}
        setup(roles)
        summary = ok(role)["fallback"]
        assert summary["usable"] is usable, (label, role, summary)
        if usable:
            ok(role, "--fallback")
        else:
            assert "reason" in summary
            refused(role, "--fallback", text=f"fallback for '{role}' cannot be used: ")
setup({"verify": {"agent": "codex", "fallback": {"agent": "claude", "model": "m-z"}}})
assert ok("verify")["fallback"]["usable"] is False
code, out, err = run("resolve", "verify", "--json", CLAUDE_CODE_SESSION_ID="", ODD_FLOW_AGENT="")
assert code == 0 and json.loads(out)["fallback"]["reason"] == "writer agent is unknown; cannot verify independence", (code, out, err)
refused("verify", "--fallback", CLAUDE_CODE_SESSION_ID="", ODD_FLOW_AGENT="")
setup({"write": WRITER, "verify": {"agent": "codex", "fallback": {"agent": "claude", "model": "m-write"}}})
assert ok("verify")["fallback"]["reason"] == "matches writer (claude / m-write); independent role cannot use it"
setup({"verify": {"agent": "codex", "fallback": {"agent": "claude"}}})
assert "(claude / agent default model)" in ok("verify")["fallback"]["reason"]

# roles that need no independence may match the writer
for role in ("explore", "write", "advise"):
    setup({"write": WRITER, role: {"agent": "codex", "model": "g-a", "fallback": WRITER} if role != "write" else {**WRITER, "fallback": {"agent": "claude", "model": "other"}}})
    assert ok(role)["fallback"]["usable"] is True, role
    assert ok(role, "--fallback")["used_fallback"] is True

# review-* inheritance is whole-entry
setup({"write": WRITER, "review": {**PRIMARY, "fallback": FB}})
for role in ("review-risk", "review-second"):
    inherited = ok(role)
    assert inherited["entry_role"] == "review" and inherited["fallback"]["usable"] is True
    assert ok(role, "--fallback")["model"] == "g-b"
setup({"write": WRITER, "review": {**PRIMARY, "fallback": FB}, "review-risk": PRIMARY})
assert "fallback" not in ok("review-risk")
refused("review-risk", "--fallback", text="role 'review-risk' has no fallback configured")

# show, list, check
setup({"write": WRITER, "verify": {**PRIMARY, "fallback": FB},
       "review": {**PRIMARY, "fallback": {"agent": "claude", "model": "m-write"}},
       "refute": PRIMARY})
shown = json.loads(run("show", "--json")[1])["roles"]
assert shown["verify"] == {**PRIMARY, "fallback": {**FB, "usable": True}} and shown["write"] == WRITER
assert shown["review"]["fallback"] == {
    "agent": "claude", "model": "m-write", "effort": None, "usable": False,
    "reason": "matches writer (claude / m-write); independent role cannot use it",
}
assert "fallback" not in shown["refute"]
setup({"write": WRITER, "verify": {**PRIMARY, "fallback": {"model": "g-c"}}})
assert json.loads(run("show", "--json")[1])["roles"]["verify"]["fallback"] == {
    "agent": "codex", "model": "g-c", "effort": None, "usable": True}
setup({"write": WRITER, "verify": {**PRIMARY, "fallback": FB},
       "review": {**PRIMARY, "fallback": {"agent": "claude", "model": "m-write"}},
       "refute": PRIMARY})
text = run("show")[1]
assert "  verify -> codex / g-a / effort high (fallback: codex / g-b / effort low)\n" in text, text
assert "  review -> codex / g-a / effort high (fallback: claude / m-write - unusable: matches writer" in text, text
assert "  refute -> codex / g-a / effort high\n" in text
listed = json.loads(run("list", "--json")[1])["profiles"][0]["roles"]
assert listed["verify"]["fallback"] == FB
code, out, _ = run("check")
assert code == 0, out
setup({"verify": {**PRIMARY, "fallback": {"agent": "ghost", "model": "m"}}})
code, out, _ = run("check")
assert code == 1 and "p.verify.fallback: agent 'ghost' is not installed or enabled in Orca" in out, (code, out)

# save round-trip formatting
roles_file = root / "roles.json"
roles_file.write_text(json.dumps({"write": WRITER, "verify": {**PRIMARY, "fallback": FB}}))
profiles.unlink()
assert run("save", "S", "--roles-file", str(roles_file), "--yes")[0] == 0
saved = profiles.read_text()
assert '      "verify": { "agent": "codex", "model": "g-a", "effort": "high", "fallback": { "agent": "codex", "model": "g-b", "effort": "low" } }\n' in saved, saved
assert json.loads(saved)["profiles"]["S"]["verify"]["fallback"] == FB
roles_file.write_text(json.dumps({"write": WRITER}))
profiles.unlink()
assert run("save", "S", "--roles-file", str(roles_file), "--yes")[0] == 0
assert profiles.read_text() == '{\n  "profiles": {\n    "S": {\n      "write": { "agent": "claude", "model": "m-write", "effort": "high" }\n    }\n  }\n}\n'
roles_file.write_text(json.dumps({"verify": {**PRIMARY, "fallback": {}}}))
before = profiles.read_text()
assert run("save", "S2", "--roles-file", str(roles_file), "--yes")[0] == 2 and profiles.read_text() == before
PY
then pass=$((pass+1)); echo "PASS role fallback validation, resolution, independence and display"
else fail=$((fail+1)); echo "FAIL role fallback validation, resolution, independence or display"
fi

. "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/fake-ps.sh"
if [[ $fake_ps_supported == true ]]; then
  fake_ps "$T/fake-bin"; mkdir -p "$T/nested-home"
  nested() { run PATH="$T/fake-bin:$PATH" ODD_FLOW_HOME="$T/nested-home" CLAUDE_CODE_SESSION_ID=c1 "$@"; }
  ARGS="show"
  out=$(nested ANTIGRAVITY_CONVERSATION_ID=a1 FAKE_PS_CHAIN='/Users/u/.local/bin/agy|/Users/u/.local/bin/claude'); ec=$?
  expect "nested: agy launched from Claude uses the Antigravity id" "session key: ANTIGRAVITY_CONVERSATION_ID; agent: antigravity" "$out" 0 $ec
  out=$(nested ANTIGRAVITY_CONVERSATION_ID=a1 FAKE_PS_CHAIN='/Users/u/.local/bin/claude --resume x|/Users/u/.local/bin/agy'); ec=$?
  expect "nested: Claude launched from agy keeps the Claude id" "session key: CLAUDE_CODE_SESSION_ID; agent: claude" "$out" 0 $ec
  out=$(nested CLAUDE_CODE_SESSION_ID= CODEX_THREAD_ID=t1 ANTIGRAVITY_CONVERSATION_ID=a1 FAKE_PS_CHAIN='node /opt/homebrew/bin/codex|/Users/u/.local/bin/agy'); ec=$?
  expect "nested: Codex behind a node wrapper launched from agy keeps the Codex id" "session key: CODEX_THREAD_ID; agent: codex" "$out" 0 $ec
  out=$(nested CODEX_THREAD_ID=t1 FAKE_PS_CHAIN='/opt/homebrew/bin/codex|/Users/u/.local/bin/claude'); ec=$?
  expect "nested: Codex launched from Claude uses the Codex id" "session key: CODEX_THREAD_ID; agent: codex" "$out" 0 $ec
  out=$(nested ANTIGRAVITY_CONVERSATION_ID=a1 CLAUDE_PID=900001 FAKE_PS_CHAIN='node /usr/lib/claude-code/cli.js|/Users/u/.local/bin/agy'); ec=$?
  expect "nested: CLAUDE_PID identifies a Claude process run by node" "session key: CLAUDE_CODE_SESSION_ID; agent: claude" "$out" 0 $ec
  out=$(nested ANTIGRAVITY_CONVERSATION_ID=a1 FAKE_PS_CHAIN='/Applications/Orca.app/Contents/MacOS/orca-provider-exec -- agy|/Users/u/.local/bin/claude'); ec=$?
  expect "nested: a wrapper naming agy as an argument is not Antigravity" "session key: CLAUDE_CODE_SESSION_ID; agent: claude" "$out" 0 $ec
  out=$(nested ANTIGRAVITY_CONVERSATION_ID=a1 FAKE_PS_CHAIN='/bin/zsh'); ec=$?
  expect "nested: no runtime ancestor keeps the fixed order" "session key: CLAUDE_CODE_SESSION_ID; agent: claude" "$out" 0 $ec
  out=$(nested FAKE_PS_LOG="$T/ps.log" ANTIGRAVITY_CONVERSATION_ID= FAKE_PS_CHAIN='/Users/u/.local/bin/agy'); ec=$?
  [[ -e "$T/ps.log" ]] && ec=ps-called
  expect "single runtime: no process lookup" "session key: CLAUDE_CODE_SESSION_ID; agent: claude" "$out" 0 $ec
  agy_in_claude=(ANTIGRAVITY_CONVERSATION_ID=a1 FAKE_PS_CHAIN='/Users/u/.local/bin/agy|/Users/u/.local/bin/claude')
  ARGS="session-mode full-delegation"; out=$(nested "${agy_in_claude[@]}" FAKE_PS_LOG="$T/ps-once.log" FAKE_PS_MAX_CALLS=1); ec=$?
  ARGS="show"; shown=$(nested "${agy_in_claude[@]}")
  expect "nested: one command looks up the process table once and binds the agy session" \
    "mode: full-delegation (session (ANTIGRAVITY_CONVERSATION_ID))" "$out $shown" 0 $ec
  ARGS="show"; out=$(nested ANTIGRAVITY_CONVERSATION_ID=a1 FAKE_PS_CHAIN='/bin/zsh'); ec=$?
  expect "nested: the Claude session keeps its own mode" "mode: organic (default)" "$out" 0 $ec
else
  echo "SKIP nested runtime detection: Windows keeps the fixed order"
fi

echo "passed=$pass failed=$fail scratch=$T"
[ "$fail" -eq 0 ]
