#!/usr/bin/env bash
# Behavioral checks for the Codex worker launch path: the launch fields of `profile.py resolve`
# and the Windows launcher codex-worker.ps1. A fake `codex` on PATH records its argv.
set -u
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
P="$ROOT/skills/odd-flow/scripts/profile.py"
PLATFORM=$(python3 -I -c 'import sys; print(sys.platform)')
# Git Bash passes a path containing a quote to native programs unconverted, so a
# Windows Python would read /tmp/... as C:\tmp\...
native() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s\n' "$1"; fi; }
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT
pass=0; fail=0
expect() { # name, expected substring, actual, expected exit, actual exit, [exact]
  if [[ "$4" == "$5" && ( "$3" == "$2" || ( "${6:-}" != exact && "$3" == *"$2"* ) ) ]]; then pass=$((pass+1)); echo "PASS $1";
  else fail=$((fail+1)); echo "FAIL $1"; echo "  want exit $4 and: $2"; echo "  got  exit $5: $3"; fi
}
refute() { # name, unexpected substring, actual
  if [[ "$3" != *"$2"* ]]; then pass=$((pass+1)); echo "PASS $1";
  else fail=$((fail+1)); echo "FAIL $1"; echo "  did not want: $2"; echo "  got: $3"; fi
}

# profile.py resolve announces the launch path without changing existing fields.
cat >"$T/profiles.json" <<'JSON'
{"profiles": {"p": {
  "explore": {"agent": "codex", "model": "gpt-6-luna", "effort": "medium"},
  "verify": {"agent": "claude", "model": "claude-opus-5-5", "effort": "high"},
  "write": {"agent": "codex"},
  "review": {"agent": "antigravity", "model": "gemini-4", "effort": "low"},
  "refute": {"agent": "antigravity"}
}}}
JSON
resolve() { env -i HOME="$T" PATH="$PATH" ODD_FLOW_HOME="$T" CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=p python3 -I "$P" resolve "$@" 2>&1; }

launch_fields() { printf '%s\n' "$1" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d["launch"], d["terminal_command"], d["split_command"])'; }
out=$(resolve explore --json); ec=$?
expect "codex role: flags unchanged" '"flags": ["--agent", "codex", "--model", "gpt-6-luna", "--effort", "medium"]' "$out" 0 $ec
if [[ "$PLATFORM" == win32 ]]; then
  expect "codex role: launch is terminal" '"launch": "terminal"' "$out" 0 $ec
  expect "codex role: terminal command runs the launcher with model and effort" "codex-worker.ps1' 'gpt-6-luna' 'medium'\"" "$out" 0 $ec
  same=$(printf '%s\n' "$out" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d.get("split_command") == d["terminal_command"])')
  expect "codex role: split command equals terminal command" "True" "$same" 0 $ec
  out=$(resolve write --json); ec=$?
  expect "codex role without model: launcher without arguments" "codex-worker.ps1'\"" "$out" 0 $ec
else
  expect "codex role: launches with worker-start and no terminal or split command" "worker-start None None" "$(launch_fields "$out")" 0 $ec exact
  out=$(resolve write --json); ec=$?
  expect "codex role without model: launches with worker-start and no terminal or split command" "worker-start None None" "$(launch_fields "$out")" 0 $ec exact
fi

out=$(resolve verify --json); ec=$?
expect "claude role: launch is worker-start" '"launch": "worker-start"' "$out" 0 $ec
expect "claude role: no terminal command" '"terminal_command": null' "$out" 0 $ec
argv=$(printf '%s\n' "$out" | python3 -I -c 'import json,shlex,sys; print("\n".join(shlex.split(json.load(sys.stdin)["split_command"])))' | tr -d '\r')
expect "claude role: split command preserves model and effort, then adds settings" \
  $'claude\n--model\nclaude-opus-5-5\n--effort\nhigh\n--settings\n'"$(native "$ROOT/skills/odd-flow/scripts/claude-worker-settings.json")" "$argv" 0 "$ec" exact

out=$(resolve review --json); ec=$?
expect "antigravity role: launch is worker-start" '"launch": "worker-start"' "$out" 0 $ec
expect "antigravity role: no terminal command" '"terminal_command": null' "$out" 0 $ec
expect "antigravity role: split command includes model and effort" "\"split_command\": \"agy --model 'gemini-4' --effort 'low'\"" "$out" 0 $ec

out=$(resolve refute --json); ec=$?
expect "antigravity role without model: split command is agy" '"split_command": "agy"' "$out" 0 $ec

out=$(resolve explore); ec=$?
if [[ "$PLATFORM" == win32 ]]; then
  expect "text mode: names the terminal path" "launch: terminal" "$out" 0 $ec
else
  refute "text mode: codex role names no terminal path" "launch:" "$out"
fi
out=$(resolve verify); ec=$?
refute "text mode, claude role: output unchanged" "launch:" "$out"

D="$T/plug in/it's"; mkdir -p "$D"; cp -R "$ROOT/skills" "$D/"
DP=$(native "$D/skills/odd-flow/scripts/profile.py")

# Each platform's command shape, checked on any host by forcing sys.platform.
forced() { # platform, Python expression over the loaded `profile` module; reads FORCED_HOME
  env -i HOME="$T" PATH="$PATH" ODD_FLOW_HOME="${FORCED_HOME:-$T}" CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=p python3 -I -c '
import importlib.util, sys
platform, path, expression = sys.argv[1:]
spec = importlib.util.spec_from_file_location("odd_flow_profile", path)
profile = importlib.util.module_from_spec(spec)
spec.loader.exec_module(profile)
# Forced only after the stdlib has loaded under the real platform; profile.py reads it at call time.
sys.platform = platform
print(eval(expression))
' "$1" "$DP" "$2" 2>&1
}
field() { printf 'profile.resolve_role(profile.load_profiles(), "%s")["%s"]' "$1" "$2"; }
ps_quote() { local v=${1//\'/\'\'}; printf "'%s'" "$v"; }
sh_quote() { local v=${1//\'/\'\\\'\'}; printf "'%s'" "$v"; }
ps1=$(forced win32 profile.CODEX_LAUNCHER_WINDOWS)
settings=$(forced win32 profile.CLAUDE_WORKER_SETTINGS)
pscmd="powershell -NoProfile -ExecutionPolicy Bypass -File $(ps_quote "$ps1")"

out=$(forced win32 "$(field explore terminal_command)"); ec=$?
expect "win32: codex terminal command runs the PowerShell launcher, quoted for PowerShell" "$pscmd 'gpt-6-luna' 'medium'" "$out" 0 $ec exact
out=$(forced win32 "$(field explore split_command)"); ec=$?
expect "win32: codex split command equals terminal command" "$pscmd 'gpt-6-luna' 'medium'" "$out" 0 $ec exact
out=$(forced win32 "$(field write terminal_command)"); ec=$?
expect "win32: codex role without model: launcher without arguments" "$pscmd" "$out" 0 $ec exact
out=$(forced win32 "$(field verify split_command)"); ec=$?
expect "win32: claude split command quotes the settings path for PowerShell" \
  "claude --model 'claude-opus-5-5' --effort 'high' --settings $(ps_quote "$settings")" "$out" 0 $ec exact
out=$(forced win32 "$(field review split_command)"); ec=$?
expect "win32: antigravity split command includes model and effort" "agy --model 'gemini-4' --effort 'low'" "$out" 0 $ec exact
out=$(forced win32 'profile.shell_quote("a\u2019b\u2018c").encode("unicode_escape").decode()'); ec=$?
expect "win32: typographic single quotes are doubled" "'a\u2019\u2019b\u2018\u2018c'" "$out" 0 $ec exact

out=$(forced linux "$(field explore terminal_command)"); ec=$?
expect "posix: codex has no terminal command" "None" "$out" 0 $ec exact
out=$(forced linux "$(field explore split_command)"); ec=$?
expect "posix: codex has no split command" "None" "$out" 0 $ec exact
out=$(forced linux "$(field explore launch)"); ec=$?
expect "posix: codex launches with worker-start" "worker-start" "$out" 0 $ec exact
out=$(forced linux "$(field verify split_command)"); ec=$?
expect "posix: claude split command quotes the settings path for POSIX" \
  "claude --model 'claude-opus-5-5' --effort 'high' --settings $(sh_quote "$settings")" "$out" 0 $ec exact

# Windows rebuilds a command line for each native program, so these values could
# add Codex flags or swallow the ones after them; sh passes them intact.
FLAG_MODEL='gpt\" --dangerously-bypass-approvals-and-sandbox'
SLASH_MODEL='gpt x\'
mkdir -p "$T/unsafe"
python3 -I -c '
import json, sys
flag, slash = sys.argv[1:3]
print(json.dumps({"profiles": {"p": {
    "explore": {"agent": "codex", "model": flag, "effort": "medium"},
    "write": {"agent": "codex", "model": slash},
    "refute": {"agent": "codex", "model": "gpt-6-luna", "effort": "medium\\"},
    "verify": {"agent": "claude", "model": flag, "effort": "high"},
    "review": {"agent": "antigravity", "model": slash}}}}))
' "$FLAG_MODEL" "$SLASH_MODEL" >"$T/unsafe/profiles.json"
unsafe_resolve() { FORCED_HOME=$T/unsafe forced "$1" "sys.exit(profile.main([\"resolve\", \"$2\", \"--json\"]))"; }
for role in explore write refute verify review; do
  out=$(unsafe_resolve win32 "$role"); ec=$?
  expect "win32: resolve $role refuses a model or effort with a double quote, backslash or whitespace" \
    "must not contain a double quote, a backslash or whitespace" "$out" 2 $ec
done
out=$(FORCED_HOME=$T/unsafe forced linux "$(field explore launch)"); ec=$?
expect "posix: codex with a double quote and whitespace still launches with worker-start" "worker-start" "$out" 0 $ec exact
out=$(FORCED_HOME=$T/unsafe forced linux "$(field write launch)"); ec=$?
expect "posix: codex with a trailing backslash still launches with worker-start" "worker-start" "$out" 0 $ec exact
out=$(FORCED_HOME=$T/unsafe forced linux "$(field verify split_command)"); ec=$?
expect "posix: claude split command still passes a double quote and whitespace" \
  "claude --model $(sh_quote "$FLAG_MODEL") --effort 'high' --settings $(sh_quote "$settings")" "$out" 0 $ec exact
out=$(FORCED_HOME=$T/unsafe forced linux "$(field review split_command)"); ec=$?
expect "posix: antigravity split command still passes a trailing backslash" \
  "agy --model $(sh_quote "$SLASH_MODEL")" "$out" 0 $ec exact

PS_HOSTS=()
candidates=(pwsh); [[ "$PLATFORM" == win32 ]] && candidates=(powershell.exe pwsh.exe)
for host in "${candidates[@]}"; do
  if command -v "$host" >/dev/null 2>&1; then PS_HOSTS+=("$host"); fi
done
if [[ ${#PS_HOSTS[@]} -gt 0 ]]; then
  # The fake hands its argv to a native program, as Codex's own launcher does.
  mkdir -p "$T/psbin" "$T/ps-engram" "$T/empty-codex"
  cat >"$T/psbin/argv.py" <<'PY'
import os, sys
args = sys.argv[1:]
if args == ["mcp", "get", "engram"]:
    home = os.environ["CODEX_HOME"]
    try:
        with open(os.path.join(home, "mcp-get-exit")) as f:
            found = os.path.isfile(os.path.join(home, "config.toml")) and f.read().strip() == "0"
    except OSError:
        found = False
    sys.exit(0 if found else 1)
sys.stdout.buffer.write("".join(arg + "\n" for arg in args).encode())
sys.exit(int(os.environ.get("CODEX_FAKE_EXIT", "0")))
PY
  cat >"$T/psbin/codex.ps1" <<'PS1'
& $env:CODEX_FAKE_PYTHON -I (Join-Path $PSScriptRoot 'argv.py') @args
exit $LASTEXITCODE
PS1
  printf '%s\n' '[mcp_servers.engram]' 'command = "engram"' >"$T/ps-engram/config.toml"
  printf '0\n' >"$T/ps-engram/mcp-get-exit"
  PYEXE=$(python3 -I -c 'import sys; print(sys.executable)')
  PS1_PATH=$(native "$ROOT/skills/odd-flow/scripts/codex-worker.ps1")
  # No value starts with '/': Git Bash would rewrite it for a native PowerShell.
  PS_ENV=(ORCA_USER_DATA_PATH='C:\Users\u\AppData\Roaming\Orca Data' ORCA_WORKSPACE_ID='ws-1::C:\repo'
    ORCA_WORKTREE_ID='ws-1::C:\repo' ORCA_PANE_KEY='tab-1:pane-1' ORCA_TERMINAL_HANDLE='term_1')
  NO_ORCA=(-u ORCA_USER_DATA_PATH -u ORCA_WORKSPACE_ID -u ORCA_WORKTREE_ID -u ORCA_PANE_KEY -u ORCA_TERMINAL_HANDLE)
  run_ps() { # host, PowerShell arguments; reads RUN_ENV and CH (Codex home)
    local host=$1; shift
    env "${NO_ORCA[@]}" PATH="$T/psbin:$PATH" CODEX_FAKE_PYTHON="$PYEXE" CODEX_HOME="$(native "$CH")" \
      ${RUN_ENV[@]+"${RUN_ENV[@]}"} "$host" -NoProfile "$@" 2>&1 | tr -d '\r'
    return "${PIPESTATUS[0]}"
  }
  ps_argv() { # the Codex arguments after the launcher's own: -m and -c options for the model and effort, if any
    printf '%s\n' --no-daemon --approve-for-me \
      -c "shell_environment_policy.set.ORCA_USER_DATA_PATH='C:\Users\u\AppData\Roaming\Orca Data'" \
      -c "shell_environment_policy.set.ORCA_WORKSPACE_ID='ws-1::C:\repo'" \
      -c "shell_environment_policy.set.ORCA_WORKTREE_ID='ws-1::C:\repo'" \
      -c "shell_environment_policy.set.ORCA_PANE_KEY='tab-1:pane-1'" \
      -c "shell_environment_policy.set.ORCA_TERMINAL_HANDLE='term_1'" \
      -c check_for_update_on_startup=false -c disable_paste_burst=true \
      "$@" -c sandbox_workspace_write.network_access=true -c plugins.engram@engram.enabled=false
  }
  expect_ps() { # name, expected output, expected exit, [exact]; runs the launcher with RUN_ARGS under RUN_ENV and CH
    local host out ec
    for host in "${PS_HOSTS[@]}"; do
      out=$(run_ps "$host" -ExecutionPolicy Bypass -File "$PS1_PATH" ${RUN_ARGS[@]+"${RUN_ARGS[@]}"}); ec=$?
      expect "$host: codex-worker.ps1 $1" "$2" "$out" "$3" "$ec" ${4:-}
    done
  }
  CH=$T/empty-codex
  RUN_ENV=("${PS_ENV[@]}"); RUN_ARGS=(gpt-6-luna medium)
  for host in "${PS_HOSTS[@]}"; do
    out=$(run_ps "$host" -ExecutionPolicy Bypass -File "$PS1_PATH" "${RUN_ARGS[@]}"); ec=$?
    expect "$host: PowerShell argv includes --approve-for-me and no --sandbox" --approve-for-me \
      "$(printf '%s\n' "$out" | grep -E '^--(approve-for-me|sandbox)(=|$)')" 0 "$ec" exact
  done
  expect_ps "passes the model and effort" "$(ps_argv -m gpt-6-luna -c model_reasoning_effort=medium)" 0 exact
  CH=$T/ps-engram
  expect_ps "disables Engram when it is configured" "$(ps_argv -m gpt-6-luna -c model_reasoning_effort=medium)"$'\n-c\nmcp_servers.engram.enabled=false' 0 exact
  CH=$T/empty-codex
  RUN_ARGS=(); expect_ps "passes no model without arguments" "$(ps_argv)" 0 exact
  RUN_ARGS=(gpt-6-luna); expect_ps "passes a model without an effort" "$(ps_argv -m gpt-6-luna)" 0 exact
  RUN_ENV=("${PS_ENV[@]}" CODEX_FAKE_EXIT=3); RUN_ARGS=(gpt-6-luna medium); expect_ps "returns the Codex exit code" "$(ps_argv -m gpt-6-luna -c model_reasoning_effort=medium)" 3 exact
  RUN_ENV=("${PS_ENV[@]:0:4}"); expect_ps "refuses a missing variable" "ORCA_TERMINAL_HANDLE is not set" 2
  RUN_ENV=("${PS_ENV[@]}" ORCA_PANE_KEY="it's"); expect_ps "refuses a single quote in a variable" "ORCA_PANE_KEY contains a single quote" 2
  RUN_ENV=("${PS_ENV[@]}"); RUN_ARGS=(gpt-6-luna medium extra); expect_ps "refuses too many arguments" "usage: codex-worker.ps1" 2
  RUN_ARGS=("" high); expect_ps "refuses an empty model" "must not be empty" 2
  RUN_ARGS=(-- high); expect_ps "refuses an option-like argument" "must not start with '-'" 2
  refuse_ps() { # name, expected message
    local host
    for host in "${PS_HOSTS[@]}"; do
      out=$(run_ps "$host" -ExecutionPolicy Bypass -File "$PS1_PATH" ${RUN_ARGS[@]+"${RUN_ARGS[@]}"}); ec=$?
      expect "$host: codex-worker.ps1 refuses $1" "$2" "$out" 2 $ec
    done
  }
  unsafe="must not contain a double quote, a backslash or whitespace"
  RUN_ENV=("${PS_ENV[@]}")
  RUN_ARGS=("$FLAG_MODEL" medium); refuse_ps "a model with a double quote and whitespace" "$unsafe"
  RUN_ARGS=("$SLASH_MODEL"); refuse_ps "a model with whitespace and a trailing backslash" "$unsafe"
  RUN_ARGS=(gpt-6-luna 'medium\'); refuse_ps "an effort with a backslash" "$unsafe"
  RUN_ARGS=(gpt-6-luna medium)
  RUN_ENV=("${PS_ENV[@]}" ORCA_PANE_KEY='tab"1'); refuse_ps "an Orca value with a double quote" "ORCA_PANE_KEY contains a double quote"
else
  echo "SKIP codex-worker.ps1 checks: PowerShell is not installed"
fi

# terminal_command, run by the terminal's shell, survives a plugin path with a space and a quote.
if [[ "$PLATFORM" == win32 ]]; then
  cmd=$(env -i HOME="$T" PATH="$PATH" ODD_FLOW_HOME="$T" CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=p \
    python3 -I "$DP" resolve explore --json \
    | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["terminal_command"])')
  if [[ ${#PS_HOSTS[@]} -gt 0 ]]; then
    CH=$T/empty-codex; RUN_ENV=("${PS_ENV[@]}")
    for host in "${PS_HOSTS[@]}"; do
      out=$(run_ps "$host" -Command "$cmd"); ec=$?
      expect "$host: terminal_command runs from a path with spaces and a quote" $'-m\ngpt-6-luna\n-c\nmodel_reasoning_effort=medium' "$out" 0 $ec
    done
  else
    echo "SKIP terminal_command runs from a path with spaces and a quote: PowerShell is not installed"
  fi
fi

# --terminal in an Orca structured chat: resolves Windows Codex launcher, rejects non-Codex/non-win32, composes with --fallback and --author.
cat >"$T/chat-fb.json" <<'JSON'
{"profiles": {"p": {
  "write": {"agent": "claude", "model": "m-write", "effort": "high"},
  "explore": {"agent": "codex", "model": "gpt-6-luna", "effort": "medium"},
  "verify": {"agent": "claude", "model": "m-v", "fallback": {"agent": "codex", "model": "gpt-6-astra", "effort": "high"}},
  "review": {"agent": "codex", "model": "gpt-6-luna", "fallback": {"agent": "claude", "model": "m-fb"}},
  "refute": {"agent": "codex", "model": "gpt-6-luna", "fallback": {"agent": "codex", "model": "gpt-6-astra"}}
}}}
JSON
if env -i HOME="$T" PATH="$PATH" ODD_FLOW_HOME="$T" CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=p \
  python3 -I - "$DP" "$T" <<'PY'
import contextlib
import importlib.util
import io
import json
import os
import sys
from pathlib import Path

dp, scratch = sys.argv[1:]
spec = importlib.util.spec_from_file_location("odd_flow_profile", dp)
profile = importlib.util.module_from_spec(spec)
spec.loader.exec_module(profile)
pscmd = "powershell -NoProfile -ExecutionPolicy Bypass -File " + (
    "'" + profile.CODEX_LAUNCHER_WINDOWS.replace("'", "''") + "'"
)

def call(platform, argv, **env_extra):
    old_plat = sys.platform
    old_env = os.environ.copy()
    out, err = io.StringIO(), io.StringIO()
    try:
        sys.platform = platform
        os.environ.update({"ORCA_STRUCTURED_SESSION": "1", "ORCA_AGENT_SESSION_ID": "chat_abc", **env_extra})
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            ec = profile.main(argv)
    finally:
        sys.platform = old_plat
        os.environ.clear()
        os.environ.update(old_env)
    return ec, out.getvalue(), err.getvalue()

# Default chat resolve without --terminal stays worker-start with null commands even on win32.
ec, out, err = call("win32", ["resolve", "explore", "--json"])
assert ec == 0 and not err, (ec, out, err)
d = json.loads(out)
assert d["launch"] == "worker-start" and d["terminal_command"] is None and d["split_command"] is None and d["orca_chat"] == "chat_abc", d

# --terminal in win32 chat resolves codex launcher and preserves chat fields.
ec, out, err = call("win32", ["resolve", "explore", "--terminal", "--json"])
assert ec == 0 and not err, (ec, out, err)
d = json.loads(out)
want_cmd = f"{pscmd} 'gpt-6-luna' 'medium'"
assert d["launch"] == "terminal" and d["terminal_command"] == want_cmd and d["split_command"] == want_cmd, d
assert d["orca_chat"] == "chat_abc" and d["flags"] == ["--agent", "codex", "--model", "gpt-6-luna", "--effort", "medium"], d

ec, out, err = call("win32", ["resolve", "write", "--terminal", "--json"])
assert ec == 0 and not err, (ec, out, err)
d = json.loads(out)
assert d["launch"] == "terminal" and d["terminal_command"] == pscmd and d["orca_chat"] == "chat_abc", d

# --terminal in dispatched chat (synthetic structworker_ handle) on win32 also resolves launcher.
ec, out, err = call("win32", ["resolve", "explore", "--terminal", "--json"], ORCA_TERMINAL_HANDLE="structworker_1")
assert ec == 0 and not err, (ec, out, err)
d = json.loads(out)
assert d["launch"] == "terminal" and d["terminal_command"] == want_cmd and d["orca_chat"] == "chat_abc" and d["orca_terminal"] is None, d

# --terminal outside win32 or on non-Codex exits 2 with empty stdout and clear error.
for plat, role, agent in (
    ("darwin", "explore", "codex"),
    ("linux", "explore", "codex"),
    ("win32", "verify", "claude"),
    ("win32", "review", "antigravity"),
):
    ec, out, err = call(plat, ["resolve", role, "--terminal", "--json"])
    assert ec == 2 and out == "", (plat, role, ec, out, err)
    assert role in err and agent in err and plat in err and "terminal launcher command" in err, (plat, role, err)

# --terminal + --fallback + --author composition on win32.
fb_home = Path(scratch) / "chat-fb-home"
fb_home.mkdir(exist_ok=True)
fb_home.joinpath("profiles.json").write_text(Path(scratch, "chat-fb.json").read_text())

ec, out, err = call("win32", ["resolve", "verify", "--terminal", "--fallback", "--json"], ODD_FLOW_HOME=str(fb_home))
assert ec == 0 and not err, (ec, out, err)
d = json.loads(out)
want_fb = f"{pscmd} 'gpt-6-astra' 'high'"
assert d["launch"] == "terminal" and d["terminal_command"] == want_fb and d["used_fallback"] is True, d
assert d["primary"] == {"agent": "claude", "model": "m-v", "effort": None} and d["orca_chat"] == "chat_abc", d

ec, out, err = call("win32", ["resolve", "refute", "--terminal", "--fallback", "--author", "claude/m-write", "--json"], ODD_FLOW_HOME=str(fb_home))
assert ec == 0 and not err, (ec, out, err)
d = json.loads(out)
assert d["launch"] == "terminal" and d["terminal_command"] == f"{pscmd} 'gpt-6-astra'", d

# --fallback errors keep precedence over --terminal errors.
ec, out, err = call("win32", ["resolve", "explore", "--terminal", "--fallback", "--json"], ODD_FLOW_HOME=str(fb_home))
assert ec == 2 and out == "" and "role 'explore' has no fallback configured" in err, (ec, out, err)

ec, out, err = call("win32", ["resolve", "verify", "--terminal", "--fallback", "--author", "codex/gpt-6-astra", "--json"], ODD_FLOW_HOME=str(fb_home))
assert ec == 2 and out == "" and "fallback for 'verify' cannot be used: matches writer" in err, (ec, out, err)

# Non-Codex fallback with --terminal exits 2 naming role and fallback agent.
ec, out, err = call("win32", ["resolve", "review", "--terminal", "--fallback", "--json"], ODD_FLOW_HOME=str(fb_home))
assert ec == 2 and out == "" and "review" in err and "claude" in err and "terminal launcher command" in err, (ec, out, err)
PY
then pass=$((pass+1)); echo "PASS --terminal launcher resolution in chat, fallback, author and rejection"
else fail=$((fail+1)); echo "FAIL --terminal launcher resolution in chat, fallback, author or rejection"
fi

# Documented CMD=$(...) && ORCA terminal create chain never runs the create step when resolve --terminal fails.
rm -f "$T/created-marker" "$T/cmd-err"
env -i HOME="$T" PATH="$PATH" ODD_FLOW_HOME="$T" CLAUDE_CODE_SESSION_ID=s1 ODD_PROFILE=p \
  ORCA_STRUCTURED_SESSION=1 ORCA_AGENT_SESSION_ID=chat_abc \
  bash -c 'CMD=$(python3 -I "$1" resolve verify --terminal --json 2>"$3" | python3 -I -c "import json,sys; print(json.load(sys.stdin)[\"terminal_command\"])") && printf "created\n" > "$2"' _ "$P" "$T/created-marker" "$T/cmd-err" 2>/dev/null
ec=$?
cmd_err=$(cat "$T/cmd-err" 2>/dev/null)
if [[ $ec -ne 0 && ! -e "$T/created-marker" && "$cmd_err" == *"terminal launcher command"* ]]; then
  pass=$((pass+1)); echo "PASS CMD=resolve --terminal && create skips create on failure"
else
  fail=$((fail+1)); echo "FAIL CMD=resolve --terminal && create ran create or wrong error (ec=$ec err=$cmd_err)"
fi

echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
