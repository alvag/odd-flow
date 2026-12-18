#!/usr/bin/env bash
# Behavioral checks for odd-flow scripts/hc_worker.py without a live hc core.
set -u
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)" || exit 1
W="$ROOT/skills/odd-flow/scripts/hc_worker.py"
SETTINGS="$ROOT/skills/odd-flow/scripts/claude-worker-settings.json"
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT

PYEXE=$(python3 -I -c 'import sys; print(sys.executable)') || exit 1
platform=$(python3 -I -c 'import sys; print(sys.platform)') || exit 1
if [[ "$platform" == win32 ]]; then
  SETTINGS=$(python3 -I -c 'import sys; from pathlib import Path; sys.stdout.write(str(Path(sys.argv[1]).resolve()))' "$(cygpath -w "$SETTINGS")")
fi

mkdir -p "$T/home" "$T/tmp" "$T/odd" "$T/work" "$T/specs" "$T/hc-bin" "$T/empty-path" "$T/manifests"

cat >"$T/odd/profiles.json" <<'JSON'
{
  "default": "test",
  "profiles": {
    "test": {
      "explore": {"agent": "antigravity", "model": "gemini-4-hydrogen", "effort": "low"},
      "write": {"agent": "claude", "model": "claude-opus-5-5", "effort": "high"},
      "verify": {"agent": "claude"},
      "review": {"agent": "codex", "model": "gpt-6.2-astra", "effort": "high"},
      "review-second": {"agent": "codex", "model": "gpt-6.2-sol", "effort": "medium"},
      "refute": {"agent": "pi", "model": "pi-fast", "effort": "low"}
    },
    "fb": {
      "write": {"agent": "claude", "model": "claude-opus-5-5", "effort": "high"},
      "verify": {"agent": "codex", "model": "g-a", "effort": "high", "fallback": {"agent": "pi", "model": "pi-b", "effort": "low"}},
      "explore": {"agent": "antigravity"}
    },
    "fb-same-writer": {
      "write": {"agent": "claude", "model": "m-w"},
      "verify": {"agent": "codex", "fallback": {"agent": "claude", "model": "m-w", "effort": "low"}}
    },
    "custom-plain": {"explore": {"agent": "my-agent"}},
    "custom-flags": {"explore": {"agent": "my-agent", "model": "m1", "effort": "high"}}
  }
}
JSON

mkspec() { # mkspec <file> <role> [surface]
  printf '# Role: %s\n\n## Task\nDo the work.\n' "$2" >"$T/specs/$1.md"
  if [[ $# -ge 3 ]]; then printf '\n## Allowed edit surfaces\n%s\n' "$3" >>"$T/specs/$1.md"; fi
}
for role in explore review verify refute; do mkspec "$role" "$role"; done
mkspec write-valid write "skills/odd-flow/scripts/hc_worker.py"
mkspec write-missing-surface write
mkspec write-bad-surface write "../outside.py"
mkspec w-a write "skills/a.py"
mkspec w-b write "skills/b.py"
mkspec w-dir write "skills"
mkspec w-glob-py write "skills/*.py"
mkspec w-glob-md write "skills/*.md"
mkspec w-sub-a write "skills/a/*.py"
mkspec w-sub-b write "skills/b/*.py"
mkspec w-case write "Skills/A.py"
mkspec w-bslash write 'skills\a.py'
mkspec w-dyn-id write 'app/users/[id]/page.tsx'
mkspec w-dyn-list write 'app/users/list/page.tsx'
mkspec w-dyn-i write 'app/users/i/page.tsx'
mkspec w-ext-py write 'skills/a.py'
mkspec w-ext-md write 'skills/a.md'
mkspec w-linked-py write 'linked-skills/a.py'

cat >"$T/hc-bin/hc" <<'SH'
#!/bin/sh
if [ -n "${HC_LOG:-}" ]; then
  "$HC_PYEXE" -I -c 'import json, sys; open(sys.argv[1], "a", encoding="utf-8").write(json.dumps(sys.argv[2:]) + "\n")' "$HC_LOG" "$@"
fi
sub="${1:-}"
case "$sub" in
  get)
    case "${HC_GET_MODE:-space}" in
      space) printf '{"id":"%s","address":"%s","state":"working","labels":{"herdr.space":"space-alpha","herdr.tab":"tab-9"}}\n' "$4" "$4" ;;
      space-no-tab) printf '{"id":"%s","address":"%s","state":"working","labels":{"herdr.space":"space-alpha"}}\n' "$4" "$4" ;;
      empty-tab) printf '{"id":"%s","address":"%s","state":"working","labels":{"herdr.space":"space-alpha","herdr.tab":"   "}}\n' "$4" "$4" ;;
      no-space) printf '{"id":"%s","address":"%s","state":"working","labels":{}}\n' "$4" "$4" ;;
      child) printf '{"id":"%s","address":"%s","state":"working","parent":"t37"}\n' "$4" "$4" ;;
      child-finished) printf '{"id":"%s","address":"%s","state":"finished","parent":"t37"}\n' "$4" "$4" ;;
      child-alias) printf '{"id":"t99","address":"t99","state":"working","parent":"t37"}\n' ;;
      bad-address) printf '{"id":"t99","address":"bad$addr","state":"working","parent":"t37"}\n' ;;
      other-parent) printf '{"id":"%s","address":"%s","state":"working","parent":"t999"}\n' "$4" "$4" ;;
      no-parent) printf '{"id":"%s","address":"%s","state":"working"}\n' "$4" "$4" ;;
      alias-self) printf '{"id":"t37","address":"t37","state":"working","parent":"t0"}\n' ;;
      finished) printf '{"id":"%s","address":"%s","state":"finished"}\n' "$4" "$4" ;;
      no-address) printf '{"id":"%s","address":"","state":"working"}\n' "$4" ;;
      bad-json) echo "not-json" ;;
      fail) echo "core offline" >&2; exit 1 ;;
    esac
    ;;
  run)
    run_mode=$("$HC_PYEXE" -I - "${HC_LOG:-}" "${HC_RUN_MODE:-ok}" "${HC_RUN_FAIL_AT:-}" <<'PY'
import sys
log_path, mode, fail_at = sys.argv[1], sys.argv[2], sys.argv[3]
run_idx = 1
if log_path:
    with open(log_path, encoding="utf-8") as fh:
        run_idx = sum(1 for line in fh if line.startswith('["run"'))
if fail_at and str(run_idx) != fail_at:
    mode = "ok"
print(f"{mode}|{run_idx}")
PY
)
    case "${run_mode%|*}" in
      ok) addr_num=$((98 + ${run_mode#*|})); printf '{"id":"t%s","address":"t%s","state":"running"}\n' "$addr_num" "$addr_num" ;;
      fail) echo "spawn rejected by core" >&2; exit 1 ;;
      bad-json) echo "not-json" ;;
    esac
    ;;
  ls)
    shift
    "$HC_PYEXE" -I - "$@" <<'PY'
import json, os, sys
args = sys.argv[1:]
mode = os.environ.get("HC_LS_MODE", "ok")
tab = None
for i, arg in enumerate(args[:-1]):
    if arg == "--label" and args[i + 1].startswith("herdr.tab="):
        tab = args[i + 1].split("=", 1)[1]
if mode == "fail":
    sys.stderr.write("ls failed\n")
    sys.exit(1)
if mode == "no-terminals":
    print('{"items":[]}')
    sys.exit(0)
if tab is not None:
    counts = json.loads(os.environ.get("HC_LS_COUNTS", "{}"))
    n = counts.get(tab, 1 if tab == "tab-9" else 0)
    terms = [{"id": f"p{idx}", "address": f"p{idx}", "name": f"pane-{idx}"} for idx in range(n)]
else:
    names = json.loads(os.environ.get("HC_LS_NAMES", "[]"))
    terms = [{"id": f"live-{idx}", "address": f"live-{idx}", "name": nm} for idx, nm in enumerate(names)]
print(json.dumps({"terminals": terms}))
PY
    ;;
  kill)
    case "${HC_KILL_MODE:-ok}" in
      ok) printf '{"address":"%s","state":"finished"}\n' "$4" ;;
      finished) echo '{"error":"already finished"}' >&2; exit 11 ;;
      error) echo "permission denied" >&2; exit 3 ;;
    esac
    ;;
  rm)
    if [ "${HC_RM_MODE:-ok}" = "error" ]; then echo "cannot remove" >&2; exit 1; fi
    printf '{"address":"%s","removed":true}\n' "$4"
    ;;
  label)
    if [ "${HC_LABEL_MODE:-ok}" = "fail" ]; then echo "label rejected" >&2; exit 1; fi
    printf '{"address":"%s"}\n' "$4"
    ;;
  *) echo "unexpected hc subcommand: $sub" >&2; exit 99 ;;
esac
SH
chmod +x "$T/hc-bin/hc"

cat >"$T/hc-bin/herdr-app" <<'SH'
#!/bin/sh
exec "$HC_PYEXE" -I - "$@" <<'PY'
import json, os, sys

args = sys.argv[1:]
if os.environ.get("HERDR_APP_LOG"):
    with open(os.environ["HERDR_APP_LOG"], "a", encoding="utf-8") as fh:
        fh.write(json.dumps(args) + "\n")
sub = args[0]
if sub == "status":
    mode = os.environ.get("HERDR_APP_STATUS_MODE", "ok")
    seen = sum('"status"' in line for line in open(os.environ["HERDR_APP_LOG"], encoding="utf-8"))
    if mode == "fail" or (mode == "fail-late" and seen > 1):
        sys.stderr.write("status failed\n")
        sys.exit(1)
    print(json.dumps({
        "space": "space-alpha",
        "tab": "tab-other" if mode == "other-tab" else "tab-9",
        "focused_pane": None if mode == "null-pane" else "p-orig",
    }))
elif sub == "ls":
    mode = os.environ.get("HERDR_APP_LS_MODE", "parent-only")
    if mode == "fail":
        sys.stderr.write("ls failed\n")
        sys.exit(1)
    terms = [{"terminal": "t37", "pane": "p-orig", "sub_agents": []}]
    if mode == "with-worker":
        terms.append({"terminal": "t50", "pane": "p-50"})
    print(json.dumps({"spaces": [{"id": "space-alpha", "tabs": [{"id": "tab-9", "terminals": terms}]}]}))
elif sub == "do":
    keep_mode = os.environ.get("HERDR_APP_KEEP_MODE", "")
    if args[1] == "terminal.keep" and keep_mode == "error":
        print(json.dumps({"error": "keep failed"}))
        sys.exit(1)
    if args[1] == "terminal.keep" and keep_mode.startswith("unregistered:"):
        keeps = sum('"terminal.keep"' in line for line in open(os.environ["HERDR_APP_LOG"], encoding="utf-8"))
        if keeps <= int(keep_mode.split(":")[1]):
            print(json.dumps({"error": f'no running terminal "{args[3]}"'}))
            sys.exit(1)
    if args[1:3] == ["pane.focus", "--pane"] and os.environ.get("HERDR_APP_RESTORE_MODE") == "fail":
        sys.stderr.write("restore failed\n")
        sys.exit(1)
    print("{}")
else:
    sys.stderr.write(f"unexpected herdr-app subcommand: {sub}\n")
    sys.exit(99)
PY
SH
chmod +x "$T/hc-bin/herdr-app"

hc_cli="$T/hc-bin/hc"
herdr_app_cli="$T/hc-bin/herdr-app"
skip_multiline_argv=0
if [[ "$platform" == win32 ]]; then
  printf '@"%s" "%s" %%*\r\n' "$(cygpath -w "$(command -v sh)")" "$(cygpath -w "$T/hc-bin/hc")" >"$T/hc-bin/hc.cmd"
  hc_cli=$(cygpath -w "$T/hc-bin/hc.cmd")
  # A .cmd shim truncates argv at the first newline, so the multi-line worker prompt needs a real exe.
  csc="$(cygpath -u "${WINDIR:-C:\\Windows}")/Microsoft.NET/Framework64/v4.0.30319/csc.exe"
  if [[ -x "$csc" ]]; then
    cat >"$T/hc-launcher.cs" <<'CS'
using System; using System.Diagnostics; using System.Linq; using System.Text;
class L {
  static string Q(string a) {
    var s = new StringBuilder("\""); int b = 0;
    foreach (char c in a) {
      if (c == '\\') { b++; continue; }
      if (c == '"') s.Append('\\', b * 2 + 1).Append('"'); else s.Append('\\', b).Append(c);
      b = 0;
    }
    return s.Append('\\', b * 2).Append('"').ToString();
  }
  static int Main(string[] a) {
    var p = Process.Start(new ProcessStartInfo(@"@SH@", string.Join(" ", new[] { @"@HC@" }.Concat(a).Select(Q))) { UseShellExecute = false });
    p.WaitForExit();
    return p.ExitCode;
  }
}
CS
    cs=$(<"$T/hc-launcher.cs")
    cs=${cs//@SH@/"$(cygpath -w "$(command -v sh)")"}
    cs=${cs//@HC@/"$(cygpath -w "$T/hc-bin/hc")"}
    printf '%s\n' "$cs" >"$T/hc-launcher.cs"
    if "$csc" -nologo -out:"$(cygpath -w "$T/hc-bin/hc.exe")" "$(cygpath -w "$T/hc-launcher.cs")" >/dev/null; then
      hc_cli=$(cygpath -w "$T/hc-bin/hc.exe")
    fi
  fi
  [[ "$hc_cli" == *.exe ]] || skip_multiline_argv=1
  printf '@"%s" "%s" %%*\r\n' "$(cygpath -w "$(command -v sh)")" "$(cygpath -w "$T/hc-bin/herdr-app")" >"$T/hc-bin/herdr-app.cmd"
  herdr_app_cli=$(cygpath -w "$T/hc-bin/herdr-app.cmd")
fi

pass=0
fail=0

env_run() {
  : >"$T/hc.log"
  : >"$T/herdr-app.log"
  env -i \
    HOME="$T/home" \
    USERPROFILE="$T/home" \
    PATH="${override_path-$PATH}" \
    TMPDIR="$T/tmp" \
    TEMP="$T/tmp" \
    TMP="$T/tmp" \
    ODD_FLOW_HOME="$T/odd" \
    ANTIGRAVITY_CONVERSATION_ID="conv-test" \
    HC_PYEXE="$PYEXE" \
    HC_LOG="$T/hc.log" \
    HERDR_APP_LOG="$T/herdr-app.log" \
    HERDR_APP_CLI_COMMAND="${override_herdr_app_cli-}" \
    ${override_profile+ODD_PROFILE="$override_profile"} \
    ${override_hc_cli+HC_CLI_COMMAND="$override_hc_cli"} \
    ${override_tid+HC_TERMINAL_ID="$override_tid"} \
    ${hc_get_mode+HC_GET_MODE="$hc_get_mode"} \
    ${hc_run_mode+HC_RUN_MODE="$hc_run_mode"} \
    ${hc_run_fail_at+HC_RUN_FAIL_AT="$hc_run_fail_at"} \
    ${hc_kill_mode+HC_KILL_MODE="$hc_kill_mode"} \
    ${hc_rm_mode+HC_RM_MODE="$hc_rm_mode"} \
    ${hc_label_mode+HC_LABEL_MODE="$hc_label_mode"} \
    ${hc_ls_mode+HC_LS_MODE="$hc_ls_mode"} \
    ${hc_ls_counts+HC_LS_COUNTS="$hc_ls_counts"} \
    ${hc_ls_names+HC_LS_NAMES="$hc_ls_names"} \
    ${herdr_app_status_mode+HERDR_APP_STATUS_MODE="$herdr_app_status_mode"} \
    ${herdr_app_ls_mode+HERDR_APP_LS_MODE="$herdr_app_ls_mode"} \
    ${herdr_app_keep_mode+HERDR_APP_KEEP_MODE="$herdr_app_keep_mode"} \
    ${herdr_app_restore_mode+HERDR_APP_RESTORE_MODE="$herdr_app_restore_mode"} \
    ${override_max_tab_panes+ODD_FLOW_HC_MAX_TAB_PANES="$override_max_tab_panes"} \
    ${override_codex_home+CODEX_HOME="$override_codex_home"} \
    "$PYEXE" -I "$W" "$@"
}
run_hc() { env_run "$@" 2>&1; }
run_hc_split() { env_run "$@" >"$T/stdout.log" 2>"$T/stderr.log"; }
# Run as the parent terminal t37 with the mock hc CLI.
rt() { override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="${hc_get_mode-space}" run_hc "$@"; }
# Same, with the mock herdr-app enabled.
rta() { override_herdr_app_cli="$herdr_app_cli" rt "$@"; }

CHECK_PRE='
import json, os, re, sys
def calls(path, sub=None):
    rows = [json.loads(line) for line in open(path, encoding="utf-8") if line.strip()]
    return [c for c in rows if sub is None or c[:1] == [sub]]
def child(path, n=0):
    rc = calls(path, "run")[n]
    return rc[:rc.index("--")], rc[rc.index("--") + 1:]
'
check_py() {
  local name="$1"
  shift
  if "$PYEXE" -I - "$@" <<<"$CHECK_PRE$CHECK_CODE"; then
    pass=$((pass + 1))
    echo "PASS $name"
  else
    fail=$((fail + 1))
    echo "FAIL $name"
  fi
}

assert_exit_and_contains() {
  local name="$1" want_ec="$2" got_ec="$3" want_sub="$4" got_out="$5"
  if [[ "$want_ec" == "$got_ec" && "$got_out" == *"$want_sub"* ]]; then
    pass=$((pass + 1))
    echo "PASS $name"
  else
    fail=$((fail + 1))
    echo "FAIL $name"
    echo "  want exit $want_ec and substring: $want_sub"
    echo "  got  exit $got_ec: $got_out"
  fi
}

assert_zero_run_calls() {
  local count
  count=$(grep -c '^\["run"' "$T/hc.log")
  if [[ "$count" == "0" ]]; then
    pass=$((pass + 1))
    echo "PASS $1"
  else
    fail=$((fail + 1))
    echo "FAIL $1: expected 0 hc run calls, got $count"
    cat "$T/hc.log"
  fi
}

# reject <name> <exit> <substring> <hc_worker args...>: the command fails as described and spawns nothing.
reject() {
  local name="$1" want_ec="$2" want_sub="$3" out ec
  shift 3
  out=$(rt "$@")
  ec=$?
  assert_exit_and_contains "$name" "$want_ec" "$ec" "$want_sub" "$out"
  assert_zero_run_calls "$name makes zero hc run calls"
}

# Launch: JSON contract, hc run argv with labels, report file and prompt for the default antigravity role
out=$(rt launch --spec-file "$T/specs/explore.md" --name "exp-1" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
ec, out, log_path, spec_path, cwd_path, tmp_dir = int(sys.argv[1]), sys.argv[2], *sys.argv[3:7]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
for key, want in {"terminal": "t99", "name": "exp-1", "parent": "t37", "role": "explore", "agent": "antigravity",
                  "model": "gemini-4-hydrogen", "effort": "low", "visible": True, "space": "space-alpha",
                  "tab": "tab-9", "spec_file": os.path.abspath(spec_path)}.items():
    assert data[key] == want, (key, data)
assert "layout_warning" not in data, data
rf = data["report_file"]
assert re.fullmatch(r"exp-1-[0-9a-f]{8}-report\.md", os.path.basename(rf)), rf
assert os.path.dirname(rf) == os.path.abspath(os.path.join(tmp_dir, "odd-flow", "hc-t37")), rf
assert os.path.isdir(os.path.dirname(rf)), rf
assert os.path.commonpath([os.path.realpath(cwd_path), os.path.realpath(rf)]) != os.path.realpath(cwd_path), rf
assert len(calls(log_path, "run")) == 1, calls(log_path)
hc_part, child_part = child(log_path)
assert hc_part == ["run", "--bg", "--json", "--name", "exp-1", "--cwd", os.path.abspath(cwd_path),
                   "--label", "herdr.space=space-alpha", "--label", "herdr.tab=tab-9"], hc_part
assert child_part[:-1] == ["agy", "--model", "gemini-4-hydrogen", "--effort", "low", "-i"], child_part
prompt = child_part[-1]
assert prompt.splitlines()[0] == "# Role: explore", prompt
assert os.path.abspath(spec_path) in prompt and rf in prompt, prompt
assert "status: interaction_required" in prompt and "question:" in prompt and "interactive ask tools" in prompt, prompt
assert data["argv"] == child_part, (data["argv"], child_part)
'
if ((skip_multiline_argv)); then
  echo "SKIP launch antigravity JSON contract: csc.exe is missing, so the mock hc cannot pass a multi-line prompt"
else
  check_py "launch antigravity: JSON contract, hc run argv with labels, report file and prompt" "$ec" "$out" "$T/hc.log" "$T/specs/explore.md" "$T/work" "$T/tmp"
fi

# Launch: child argv per agent and profile
while IFS='|' read -r label spec extra profile want_argv want_role; do
  want_argv=$(python3 -I -c 'import json, sys; print(json.dumps([sys.argv[2] if a == "@SETTINGS@" else a for a in json.loads(sys.argv[1])]))' "$want_argv" "$SETTINGS")
  out=$(override_profile="$profile" rt launch --spec-file "$T/specs/$spec.md" $extra --name "ag-$label" --cwd "$T/work" --json)
  ec=$?
  CHECK_CODE='
ec, out, log_path, want_argv, want_role = int(sys.argv[1]), sys.argv[2], sys.argv[3], json.loads(sys.argv[4]), sys.argv[5]
assert ec == 0, f"ec={ec} out={out}"
_, child_part = child(log_path)
assert child_part[:-1] == want_argv, child_part
if want_role:
    assert child_part[-1].splitlines()[0] == want_role, child_part[-1]
    assert "status: interaction_required" in child_part[-1] and "interactive ask tools" in child_part[-1]
'
  if ((skip_multiline_argv)) && [[ -n "$want_role" ]]; then
    echo "SKIP launch $label builds the agent argv: csc.exe is missing, so the mock hc cannot pass a multi-line prompt"
    continue
  fi
  check_py "launch $label builds the agent argv" "$ec" "$out" "$T/hc.log" "$want_argv" "$want_role"
done <<'CASES'
claude-writer|write-valid||test|["claude","--model","claude-opus-5-5","--effort","high","--settings","@SETTINGS@"]|# Role: write
claude-plain|verify||test|["claude","--settings","@SETTINGS@"]|# Role: verify
codex-second|review|--role review-second|test|["codex","--no-daemon","-m","gpt-6.2-sol","-c","model_reasoning_effort=medium","-c","check_for_update_on_startup=false","-c","plugins.engram@engram.enabled=false"]|# Role: review
pi|refute||test|["pi","--model","pi-fast","--thinking","low"]|# Role: refute
custom-agent|explore||custom-plain|["my-agent"]|
CASES


# Launch: Codex workers disable the Engram plugin, and the engram MCP server only where Codex config declares it
engram_table=$'[mcp_servers.engram]\ncommand = "engram"'
engram_key=$'mcp_servers.engram.command = "engram"\n[other]'
engram_late_key=$'[profiles.x]\nmcp_servers.engram.command = "engram"'
engram_other=$'[mcp_servers.engram2]\ncommand = "engram"'
while IFS='|' read -r label codex_home home_cfg codex_home_cfg proj_cfg cwd_rel want_mcp; do
  rm -rf "$T/home/.codex" "$T/codex-home" "$T/proj"
  mkdir -p "$T/codex-home" "$T/proj/.git" "$T/proj/sub"
  [[ -n "$home_cfg" ]] && mkdir -p "$T/home/.codex" && printf '%s\n' "${!home_cfg}" >"$T/home/.codex/config.toml"
  [[ -n "$codex_home_cfg" ]] && printf '%s\n' "${!codex_home_cfg}" >"$T/codex-home/config.toml"
  [[ -n "$proj_cfg" ]] && mkdir -p "$T/proj/.codex" && printf '%s\n' "${!proj_cfg}" >"$T/proj/.codex/config.toml"
  case "$codex_home" in
    unset) unset override_codex_home ;;
    blank) override_codex_home=" " ;;
    set) override_codex_home="$T/codex-home" ;;
  esac
  out=$(override_profile=test rt launch --spec-file "$T/specs/review.md" --name "eg-$label" --cwd "$T/proj/$cwd_rel" --json)
  ec=$?
  unset override_codex_home
  CHECK_CODE='
ec, out, log_path, want_mcp = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4] == "yes"
assert ec == 0, f"ec={ec} out={out}"
_, child_part = child(log_path)
argv = child_part[:-1]
want = ["-c", "check_for_update_on_startup=false", "-c", "plugins.engram@engram.enabled=false"]
if want_mcp:
    want += ["-c", "mcp_servers.engram.enabled=false"]
assert argv[-len(want):] == want, argv
assert ("mcp_servers.engram.enabled=false" in argv) == want_mcp, argv
'
  if ((skip_multiline_argv)); then
    echo "SKIP launch codex engram $label: csc.exe is missing, so the mock hc cannot pass a multi-line prompt"
    continue
  fi
  check_py "launch codex engram overrides: $label" "$ec" "$out" "$T/hc.log" "$want_mcp"
done <<'CASES'
no-config|unset|||||no
default-home-table|unset|engram_table||||yes
codex-home-table|set||engram_table|||yes
codex-home-wins-over-default|set|engram_table||||no
blank-codex-home-default|blank|engram_table||||yes
codex-home-top-level-key|set||engram_key|||yes
codex-home-key-in-table|set||engram_late_key|||no
codex-home-other-server|set||engram_other|||no
project-config-at-cwd|unset|||engram_table||yes
project-config-above-cwd|unset|||engram_table|sub|yes
CASES
rm -rf "$T/home/.codex" "$T/codex-home" "$T/proj"

# Launch: text output
out=$(rt launch --spec-file "$T/specs/explore.md" --name "txt-1" --cwd "$T/work")
ec=$?
CHECK_CODE='
ec, out = int(sys.argv[1]), sys.argv[2]
assert ec == 0, f"ec={ec} out={out}"
lines = out.splitlines()
assert "terminal: t99 (name: txt-1, visible: yes)" in lines, lines
assert ", tab:" not in out, out
assert any(line.startswith("report_file: ") for line in lines), lines
'
check_py "launch text output shows the terminal line and report_file" "$ec" "$out"

# Launch: placement labels when the parent lacks space or tab, and --hidden; herdr-app is never used for these
while IFS='|' read -r gmode flag; do
  out=$(hc_get_mode="$gmode" rta launch --spec-file "$T/specs/explore.md" --name "vis-$gmode" --cwd "$T/work" $flag --json)
  ec=$?
  CHECK_CODE='
ec, out, log_path, ha_log, gmode, flag, cwd_path = int(sys.argv[1]), sys.argv[2], *sys.argv[3:8]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
hc_part, _ = child(log_path)
assert [c for c in calls(log_path, "ls") if "--label" in c] == [], calls(log_path)
assert open(ha_log, encoding="utf-8").read() == "", "herdr-app must not be used"
if gmode == "no-space" or flag:
    assert data["visible"] is False and data["space"] is None and data["tab"] is None, data
    assert "--label" not in hc_part, hc_part
else:
    assert data["visible"] is True and data["space"] == "space-alpha" and data["tab"] is None, data
    assert hc_part == ["run", "--bg", "--json", "--name", data["name"], "--cwd", os.path.abspath(cwd_path),
                       "--label", "herdr.space=space-alpha"], hc_part
'
  check_py "launch placement for parent $gmode $flag" "$ec" "$out" "$T/hc.log" "$T/herdr-app.log" "$gmode" "$flag" "$T/work"
done <<'CASES'
no-space|
space-no-tab|
empty-tab|
space|--hidden
CASES

# Launch: explicit --report-file outside --cwd creates its parent directory
explicit_report="$T/reports/nested/custom-report.md"
out=$(rt launch --spec-file "$T/specs/explore.md" --name "rep-ok" --cwd "$T/work" --report-file "$explicit_report" --json)
ec=$?
CHECK_CODE='
ec, out, want = int(sys.argv[1]), sys.argv[2], os.path.abspath(sys.argv[3])
assert ec == 0, f"ec={ec} out={out}"
assert json.loads(out)["report_file"] == want, out
assert os.path.isdir(os.path.dirname(want)), want
'
check_py "launch accepts explicit --report-file outside --cwd and creates its parent dir" "$ec" "$out" "$explicit_report"

# Launch: validation failures exit 2 and spawn nothing
reject "launch rejects writer missing Allowed edit surfaces" 2 "missing ## Allowed edit surfaces" \
  launch --spec-file "$T/specs/write-missing-surface.md" --name "bad-w1" --cwd "$T/work" --json
reject "launch rejects writer traversal surface" 2 "parent segment" \
  launch --spec-file "$T/specs/write-bad-surface.md" --name "bad-w2" --cwd "$T/work" --json
for bad_name in "Upper" "a12345678901234567890123456789012"; do
  reject "launch rejects invalid --name ($bad_name)" 2 "invalid worker --name" \
    launch --spec-file "$T/specs/explore.md" --name="$bad_name" --cwd "$T/work" --json
done
reject "launch rejects mismatched --role vs spec" 2 "does not match spec role" \
  launch --spec-file "$T/specs/explore.md" --role write --name "bad-role" --cwd "$T/work" --json
override_profile="custom-flags" reject "launch rejects unknown agent with model/effort" 2 \
  "unsupported hc agent 'my-agent' with model/effort" \
  launch --spec-file "$T/specs/explore.md" --name "cust-2" --cwd "$T/work" --json
reject "launch rejects --report-file inside --cwd" 2 "outside" \
  launch --spec-file "$T/specs/explore.md" --name "rep-in" --cwd "$T/work" --report-file "$T/work/sub/report.md" --json
if [[ ! -e "$T/work/sub" ]]; then
  pass=$((pass + 1)); echo "PASS rejected --report-file does not create dir inside --cwd"
else
  fail=$((fail + 1)); echo "FAIL rejected --report-file created $T/work/sub"
fi
if [[ "$platform" != win32 ]]; then
  ln -s "$T/work" "$T/work-link"
  reject "launch rejects symlinked --report-file pointing inside --cwd" 2 "outside" \
    launch --spec-file "$T/specs/explore.md" --name "rep-sym" --cwd "$T/work" --report-file "$T/work-link/report.md" --json
fi
mkdir -p "$T/reports"
printf 'prior turn report\n' >"$T/reports/pre-existing-report.md"
reject "launch rejects pre-existing --report-file" 2 "already exists" \
  launch --spec-file "$T/specs/explore.md" --name "rep-exist" --cwd "$T/work" --report-file "$T/reports/pre-existing-report.md" --json
for bad_cap in "0" "abc"; do
  reject "launch rejects invalid --max-tab-panes ($bad_cap)" 2 "positive integer" \
    launch --spec-file "$T/specs/explore.md" --name "bad-cap" --max-tab-panes "$bad_cap" --cwd "$T/work" --json
done

# Launch: parent terminal and hc failures exit 1 and spawn nothing
out=$(override_hc_cli="$hc_cli" run_hc launch --spec-file "$T/specs/explore.md" --name "no-tid" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "launch fails when HC_TERMINAL_ID is unset" 1 "$ec" "unset" "$out"
assert_zero_run_calls "launch unset HC_TERMINAL_ID makes zero hc run calls"
out=$(override_hc_cli="$hc_cli" override_tid='bad$id' run_hc launch --spec-file "$T/specs/explore.md" --name "bad-tid" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "launch fails when HC_TERMINAL_ID is malformed" 1 "$ec" "malformed" "$out"
assert_zero_run_calls "launch malformed HC_TERMINAL_ID makes zero hc run calls"
for get_case in \
  "finished|finished: hc terminal is already finished" \
  "fail|exit_error: hc get exited non-zero" \
  "bad-json|invalid: hc get returned an invalid response"; do
  IFS='|' read -r gmode want_msg <<<"$get_case"
  hc_get_mode="$gmode" reject "launch fails cleanly when hc get returns $gmode" 1 "$want_msg" \
    launch --spec-file "$T/specs/explore.md" --name "bad-$gmode" --cwd "$T/work" --json
done
out=$(override_hc_cli="$T/hc-bin/does-not-exist" override_tid="t37" run_hc launch --spec-file "$T/specs/explore.md" --name "exec-tid" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "launch fails when hc CLI cannot be executed" 1 "$ec" "exec_error: failed to execute hc CLI" "$out"
assert_zero_run_calls "launch exec_error makes zero hc run calls"

out=$(hc_run_mode="fail" rt launch --spec-file "$T/specs/explore.md" --name "run-fail" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "launch fails cleanly when hc run fails" 1 "$ec" "spawn rejected by core" "$out"
CHECK_CODE='
assert len(calls(sys.argv[1], "run")) == 1, calls(sys.argv[1])
'
check_py "launch does not retry hc run after a failure" "$T/hc.log"
out=$(hc_run_mode="bad-json" rt launch --spec-file "$T/specs/explore.md" --name "run-badjson" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "launch bad hc run output points at orphan cleanup" 1 "$ec" "hc ls --all" "$out"

# Release: hc get, kill and rm sequence, ownership and failure handling
while IFS='|' read -r label gmode kmode rmode rargs want_ec want_sub want_calls; do
  out=$(hc_get_mode="$gmode" hc_kill_mode="$kmode" hc_rm_mode="$rmode" rt release $rargs)
  ec=$?
  assert_exit_and_contains "release $label" "$want_ec" "$ec" "$want_sub" "$out"
  CHECK_CODE='
want = [[sub, "--json", "--", term] for sub, term in (c.split(":") for c in sys.argv[2].split(",") if c)]
assert calls(sys.argv[1]) == want, (calls(sys.argv[1]), want)
'
  check_py "release $label runs the expected hc calls" "$T/hc.log" "$want_calls"
done <<'CASES'
kills and removes an active child|child|ok|ok|t99 --json|0|"terminal": "t99", "killed": true, "removed": true|get:t99,kill:t99,rm:t99
removes an already finished child (kill exit 11)|child-finished|finished|ok|t99 --json|0|"killed": false, "removed": true|get:t99,kill:t99,rm:t99
text output|child|ok|ok|t99|0|released: t99 (killed, removed)|get:t99,kill:t99,rm:t99
kills the resolved address of an alias|child-alias|ok|ok|my-worker --json|0|"terminal": "t99"|get:my-worker,kill:t99,rm:t99
fails on an unexpected kill error without rm|child|error|ok|t99 --json|1|permission denied|get:t99,kill:t99
fails on an rm error|child|ok|error|t99 --json|1|cannot remove|get:t99,kill:t99,rm:t99
fails when hc get fails|fail|ok|ok|t99 --json|1|core offline|get:t99
fails when hc get output is not JSON|bad-json|ok|ok|t99 --json|1|invalid response|get:t99
rejects an invalid resolved address|bad-address|ok|ok|my-worker --json|1|invalid address|get:my-worker
refuses a parent alias resolved by hc get|alias-self|ok|ok|parent-alias --json|2|refusing to release parent terminal 't37'|get:parent-alias
refuses a terminal owned by another parent|other-parent|ok|ok|t99 --json|2|not a child of 't37'|get:t99
refuses a terminal without a parent|no-parent|ok|ok|t99 --json|2|not a child of 't37'|get:t99
refuses releasing the parent itself|child|ok|ok|t37 --json|2|refusing to release parent terminal 't37'|
rejects an invalid terminal id|child|ok|ok|bad$tid --json|2|invalid hc terminal id|
rejects a leading-dash terminal id|child|ok|ok|--json -- --all|2|invalid hc terminal id|
CASES
out=$(override_hc_cli="$hc_cli" run_hc release t99 --json)
ec=$?
assert_exit_and_contains "release rejects unset HC_TERMINAL_ID" 2 "$ec" "HC_TERMINAL_ID is unset" "$out"
out=$(override_hc_cli="$hc_cli" override_tid='bad$id' run_hc release t99 --json)
ec=$?
assert_exit_and_contains "release rejects malformed HC_TERMINAL_ID" 2 "$ec" "HC_TERMINAL_ID is malformed" "$out"
out=$(override_path="$T/empty-path" override_tid="t37" run_hc release t99 --json)
ec=$?
assert_exit_and_contains "release fails when hc CLI is missing" 1 "$ec" "hc CLI is missing" "$out"


# Batch manifests
"$PYEXE" -I - "$T/manifests" "$T/specs" "$T/reports" <<'PY'
import json, os, sys
mdir, sdir, rdir = sys.argv[1:4]

def w(spec, name, **extra):
    return {"spec_file": os.path.join(sdir, spec + ".md"), "name": name, **extra}

def mf(name, workers, wrap=False):
    with open(os.path.join(mdir, name + ".json"), "w", encoding="utf-8") as fh:
        json.dump({"workers": workers} if wrap else workers, fh)

mf("two-explore", [w("explore", "b2-1"), w("explore", "b2-2")])
mf("three-explore", [w("explore", f"b3-{i}") for i in (1, 2, 3)])
mf("four-explore", [w("explore", f"b4-{i}") for i in (1, 2, 3, 4)])
mf("five-explore", [w("explore", f"b5-{i}") for i in range(1, 6)], wrap=True)
mf("mixed-ok", [w("explore", "mix-exp"), w("w-a", "mix-wa"), w("w-b", "mix-wb", hidden=True),
                w("review", "mix-rev", role="review-second")], wrap=True)
mf("empty-arr", [])
mf("bad-key", [w("explore", "bk-1", extra=1)])
mf("bad-hidden", [w("explore", "bh-1", hidden="yes")])
mf("dup-name", [w("explore", "same-n"), w("verify", "same-n")])
mf("dup-report", [w("explore", "dr-1", report_file=os.path.join(rdir, "shared.md")),
                  w("verify", "dr-2", report_file=os.path.join(rdir, ".", "shared.md"))])
mf("nested-report", [w("explore", "nr-1", report_file=os.path.join(rdir, "nest")),
                    w("verify", "nr-2", report_file=os.path.join(rdir, "nest", "b.md"))])
mf("mixed-invalid", [w("explore", "mi-ok"), w("write-missing-surface", "mi-bad")])
mf("non-writer-and-writer", [w("explore", "nw-1"), w("w-a", "nw-2")])
mf("disjoint-globs", [w("w-sub-a", "dg-1"), w("w-sub-b", "dg-2")])
mf("overlap-dir", [w("w-dir", "ov-d1"), w("w-a", "ov-d2")])
mf("overlap-glob", [w("w-glob-py", "ov-g1"), w("w-glob-md", "ov-g2")])
mf("overlap-case", [w("w-a", "ov-c1"), w("w-case", "ov-c2")])
mf("overlap-bslash", [w("w-a", "ov-b1"), w("w-bslash", "ov-b2")])
mf("dyn-route-list", [w("w-dyn-id", "dr-1"), w("w-dyn-list", "dr-2")])
mf("dyn-route-i", [w("w-dyn-id", "dri-1"), w("w-dyn-i", "dri-2")])
mf("disjoint-ext-glob", [w("w-glob-py", "eg-1"), w("w-ext-md", "eg-2")])
mf("overlap-glob-file", [w("w-glob-py", "ogf-1"), w("w-ext-py", "ogf-2")])
mf("overlap-symlink", [w("w-linked-py", "os-1"), w("w-ext-py", "os-2")])
PY

# Tab layout: parent tab cap, overflow tabs, ODD_FLOW_HC_MAX_TAB_PANES and --max-tab-panes
out=$(rt batch --manifest "$T/manifests/five-explore.json" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["parent"] == "t37" and data["max_tab_panes"] == 4, data
assert [w["tab"] for w in data["workers"]] == ["tab-9"] * 3 + ["odd-workers-t37-1"] * 2, data
assert [w["terminal"] for w in data["workers"]] == ["t99", "t100", "t101", "t102", "t103"], data
assert all("layout_warning" not in w for w in data["workers"]), data
tab_ls = lambda tab: ["ls", "--json", "--label", "herdr.space=space-alpha", "--label", "herdr.tab=" + tab]
assert calls(log_path, "ls") == [["ls", "--json"], tab_ls("tab-9"), tab_ls("odd-workers-t37-1")], calls(log_path, "ls")
'
check_py "batch of 5 fills the parent tab then odd-workers-t37-1, probing each tab once" "$ec" "$out" "$T/hc.log"

while IFS='|' read -r label manifest counts envcap clicap want_tabs want_max; do
  out=$(hc_ls_counts="$counts" override_max_tab_panes="$envcap" rt batch --manifest "$T/manifests/$manifest.json" $clicap --cwd "$T/work" --json)
  ec=$?
  CHECK_CODE='
ec, out, want_tabs, want_max = int(sys.argv[1]), sys.argv[2], sys.argv[3].split(","), int(sys.argv[4])
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert [w["tab"] for w in data["workers"]] == want_tabs and data["max_tab_panes"] == want_max, data
'
  check_py "tab layout: $label" "$ec" "$out" "$want_tabs" "$want_max"
done <<'CASES'
a full overflow tab advances to the next one|two-explore|{"tab-9":4,"odd-workers-t37-1":3}|||odd-workers-t37-1,odd-workers-t37-2|4
existing panes reduce the parent tab slots|two-explore|{"tab-9":3}|||tab-9,odd-workers-t37-1|4
ODD_FLOW_HC_MAX_TAB_PANES lowers the cap|three-explore|{}|2||tab-9,odd-workers-t37-1,odd-workers-t37-1|2
--max-tab-panes wins over the env var|three-explore|{}|2|--max-tab-panes 5|tab-9,tab-9,tab-9|5
CASES
override_max_tab_panes="abc" reject "batch rejects non-numeric ODD_FLOW_HC_MAX_TAB_PANES" 2 "positive integer" \
  batch --manifest "$T/manifests/two-explore.json" --cwd "$T/work" --json

out=$(hc_ls_counts='{"tab-9":4}' rt launch --spec-file "$T/specs/explore.md" --name "ovf-single" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
ec, out = int(sys.argv[1]), sys.argv[2]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["tab"] == "odd-workers-t37-1" and "layout_warning" not in data, data
'
check_py "single launch overflows to odd-workers-t37-1 when the parent tab is full" "$ec" "$out"

full_counts='{"tab-9":4'
for k in $(seq 1 16); do full_counts="$full_counts,\"odd-workers-t37-$k\":4"; done
out=$(hc_ls_counts="$full_counts}" rt launch --spec-file "$T/specs/explore.md" --name "ovf-max" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["visible"] is True and data["space"] == "space-alpha" and data["tab"] is None, data
assert "16" in data.get("layout_warning", ""), data
hc_part, _ = child(log_path)
assert "herdr.space=space-alpha" in hc_part and all(not a.startswith("herdr.tab=") for a in hc_part), hc_part
'
check_py "all 16 overflow tabs full falls back to a space-only worker with layout_warning" "$ec" "$out" "$T/hc.log"

for lmode in "fail" "no-terminals"; do
  out=$(hc_ls_mode="$lmode" rt launch --spec-file "$T/specs/explore.md" --name "ls-$lmode" --cwd "$T/work" --json)
  ec=$?
  CHECK_CODE='
ec, out = int(sys.argv[1]), sys.argv[2]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["tab"] == "tab-9" and data.get("layout_warning"), data
'
  check_py "launch degrades to the parent tab with layout_warning when hc ls $lmode" "$ec" "$out"
done

# Batch: happy paths
out=$(rt batch --manifest "$T/manifests/mixed-ok.json" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
ec, out = int(sys.argv[1]), sys.argv[2]
assert ec == 0, f"ec={ec} out={out}"
workers = json.loads(out)["workers"]
assert [w["role"] for w in workers] == ["explore", "write", "write", "review-second"], workers
assert [w["visible"] for w in workers] == [True, True, False, True], workers
assert [w["tab"] for w in workers] == ["tab-9", "tab-9", None, "tab-9"], workers
'
check_py "batch mixed roles supports per-worker hidden and review-* role" "$ec" "$out"

out=$(rt batch --manifest "$T/manifests/two-explore.json" --cwd "$T/work")
ec=$?
CHECK_CODE='
ec, out = int(sys.argv[1]), sys.argv[2]
assert ec == 0, f"ec={ec} out={out}"
lines = out.splitlines()
assert "terminal: t99 (name: b2-1, visible: yes)" in lines and "terminal: t100 (name: b2-2, visible: yes)" in lines, lines
assert sum(1 for line in lines if line.startswith("report_file: ")) == 2, lines
'
check_py "batch text output lists every worker" "$ec" "$out"

out=$(run_hc batch --help)
ec=$?
CHECK_CODE='
ec, out = int(sys.argv[1]), " ".join(sys.argv[2].split())
assert ec == 0, f"ec={ec} out={out}"
want = "JSON manifest file (array or {\"workers\": [...]}; keys: spec_file, name, optional role, cwd, report_file, hidden, fallback, author)"
assert want in out, out
'
check_py "batch --help documents manifest schema keys" "$ec" "$out"

# Batch: validation failures exit 2 and spawn nothing
for vcase in \
  "empty-arr|empty" \
  "bad-key|unknown" \
  "bad-hidden|hidden" \
  "dup-name|duplicate worker name" \
  "dup-report|equal or nested" \
  "nested-report|equal or nested" \
  "mixed-invalid|missing ## Allowed edit surfaces"; do
  IFS='|' read -r mfile want_sub <<<"$vcase"
  reject "batch rejects $mfile" 2 "$want_sub" batch --manifest "$T/manifests/$mfile.json" --cwd "$T/work" --json
done
hc_ls_names='["b2-2"]' reject "batch rejects a live terminal name collision" 2 "b2-2" \
  batch --manifest "$T/manifests/two-explore.json" --cwd "$T/work" --json

# Batch: writer surfaces must be disjoint per Git root
for ok_case in "non-writer-and-writer|nw-2" "disjoint-globs|dg-2" "dyn-route-list|dr-2" "dyn-route-i|dri-2" "disjoint-ext-glob|eg-2"; do
  IFS='|' read -r mfile want_sub <<<"$ok_case"
  out=$(rt batch --manifest "$T/manifests/$mfile.json" --cwd "$T/work" --json)
  ec=$?
  assert_exit_and_contains "batch allows $mfile" 0 "$ec" "\"$want_sub\"" "$out"
done
for ocase in \
  "overlap-dir|ov-d1|ov-d2|skills" \
  "overlap-glob|ov-g1|ov-g2|skills/*.py" \
  "overlap-case|ov-c1|ov-c2|Skills/A.py" \
  'overlap-bslash|ov-b1|ov-b2|skills\\a.py' \
  "overlap-glob-file|ogf-1|ogf-2|skills/*.py"; do
  IFS='|' read -r mfile n1 n2 e1 <<<"$ocase"
  out=$(rt batch --manifest "$T/manifests/$mfile.json" --cwd "$T/work" --json)
  ec=$?
  for want_sub in "$n1" "$n2" "$e1"; do
    assert_exit_and_contains "batch rejects $mfile (names $want_sub)" 2 "$ec" "$want_sub" "$out"
  done
  assert_zero_run_calls "batch $mfile makes zero hc run calls"
done
if [[ "$platform" != win32 ]]; then
  mkdir -p "$T/symwork/skills"
  ln -s skills "$T/symwork/linked-skills"
  out=$(rt batch --manifest "$T/manifests/overlap-symlink.json" --cwd "$T/symwork" --json)
  ec=$?
  for want_sub in "os-1" "os-2" "linked-skills/a.py"; do
    assert_exit_and_contains "batch rejects overlap-symlink (names $want_sub)" 2 "$ec" "$want_sub" "$out"
  done
  assert_zero_run_calls "batch overlap-symlink makes zero hc run calls"
fi

run_isolated_git() {
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
    git -c commit.gpgsign=false -c tag.gpgsign=false -c core.hooksPath=/dev/null "$@"
}
mkdir -p "$T/git-main/sub1" "$T/git-main/sub2" "$T/non-git-a" "$T/non-git-b"
if run_isolated_git -C "$T/git-main" init -q \
  && run_isolated_git -C "$T/git-main" config user.email "test@example.com" \
  && run_isolated_git -C "$T/git-main" config user.name "Test" \
  && printf 'init\n' >"$T/git-main/README.md" \
  && run_isolated_git -C "$T/git-main" add README.md \
  && run_isolated_git -C "$T/git-main" commit -q -m "init" \
  && run_isolated_git -C "$T/git-main" worktree add -q -b wt-branch "$T/git-wt" \
  && [[ -e "$T/git-wt/.git" ]] \
  && wt_top=$(run_isolated_git -C "$T/git-wt" rev-parse --show-toplevel) \
  && main_top=$(run_isolated_git -C "$T/git-main" rev-parse --show-toplevel) \
  && [[ -n "$wt_top" && -n "$main_top" && "$wt_top" != "$main_top" ]]; then
  pass=$((pass + 1))
  echo "PASS git worktree fixture setup creates distinct worktree root"
else
  fail=$((fail + 1))
  echo "FAIL git worktree fixture setup creates distinct worktree root"
fi
"$PYEXE" -I - "$T/manifests" "$T/specs" "$T/git-main" "$T/git-wt" "$T/non-git-a" "$T/non-git-b" <<'PY'
import json, os, sys
mdir, sdir, gmain, gwt, dir_a, dir_b = sys.argv[1:7]
spec = os.path.join(sdir, "w-a.md")
for name, cwds in {
    "same-repo-subdirs": (os.path.join(gmain, "sub1"), os.path.join(gmain, "sub2")),
    "diff-worktrees": (gmain, gwt),
    "non-git-siblings": (dir_a, dir_b),
}.items():
    with open(os.path.join(mdir, name + ".json"), "w", encoding="utf-8") as fh:
        json.dump([{"spec_file": spec, "name": f"{name[:2]}-{i}", "cwd": cwd} for i, cwd in enumerate(cwds, 1)], fh)
PY
mkdir -p "$T/bad-git-bin"
printf '#!/bin/sh\necho "simulated git failure" >&2\nexit 1\n' >"$T/bad-git-bin/git"
chmod +x "$T/bad-git-bin/git"
if [[ "$platform" == win32 ]]; then
  cp "$(type -P false)" "$T/bad-git-bin/git.exe"
fi

out=$(rt batch --manifest "$T/manifests/same-repo-subdirs.json" --json)
ec=$?
assert_exit_and_contains "batch catches overlapping writers in different subdirs of one Git repo" 2 "$ec" "sa-1" "$out"
assert_exit_and_contains "batch names the second overlapping writer" 2 "$ec" "sa-2" "$out"
assert_zero_run_calls "batch same-repo-subdirs makes zero hc run calls"
out=$(rt batch --manifest "$T/manifests/diff-worktrees.json" --json)
ec=$?
assert_exit_and_contains "batch allows identical relative surfaces across separate Git worktrees" 0 "$ec" '"di-2"' "$out"
override_path="$T/bad-git-bin:$PATH" reject "batch fails closed when git rev-parse exits non-zero" 2 "cannot determine git repository root" \
  batch --manifest "$T/manifests/same-repo-subdirs.json" --json
override_path="$T/empty-path" reject "batch fails closed when git is missing inside a repo" 2 "git executable is missing" \
  batch --manifest "$T/manifests/same-repo-subdirs.json" --json
out=$(override_path="$T/empty-path" rt batch --manifest "$T/manifests/non-git-siblings.json" --json)
ec=$?
assert_exit_and_contains "batch allows separate non-git dirs when git is missing" 0 "$ec" '"no-2"' "$out"

# _git_toplevel: git runs with a C locale; only exit 128 with "not a git repository" means "not in a repo"
mkdir -p "$T/loc-git-bin"
printf '#!/bin/sh\necho "$LC_ALL $LANGUAGE" >>"%s/git-env.log"\necho "fatal: not a git repository" >&2\nexit "$(cat "%s/git-exit")"\n' "$T" "$T" >"$T/loc-git-bin/git"
chmod +x "$T/loc-git-bin/git"
if [[ "$platform" != win32 ]]; then
  echo 128 >"$T/git-exit"
  out=$(override_path="$T/loc-git-bin:$PATH" rt batch --manifest "$T/manifests/non-git-siblings.json" --json)
  ec=$?
  assert_exit_and_contains "batch falls back to cwd on exit 128 with not-a-repository stderr" 0 "$ec" '"no-2"' "$out"
  assert_exit_and_contains "git rev-parse runs with LC_ALL=C and LANGUAGE=C" 0 "$([[ "$(sort -u "$T/git-env.log")" == "C C" ]] && echo 0 || echo 1)" "" ""
  echo 1 >"$T/git-exit"
  override_path="$T/loc-git-bin:$PATH" reject "batch fails closed on a non-128 git exit even with not-a-repository stderr" 2 "cannot determine git repository root" \
    batch --manifest "$T/manifests/non-git-siblings.json" --json
fi

# Batch: a spawn failure stops the remaining workers and reports structured JSON plus stderr
override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" hc_run_mode="fail" hc_run_fail_at="2" \
  run_hc_split batch --manifest "$T/manifests/three-explore.json" --cwd "$T/work" --json
ec=$?
CHECK_CODE='
ec, out_path, err_path, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
assert ec == 1, f"ec={ec}"
data = json.loads(open(out_path, encoding="utf-8").read())
err = open(err_path, encoding="utf-8").read()
assert "spawn rejected by core" in data["error"], data
assert len(data["launched"]) == 1 and data["launched"][0]["terminal"] == "t99", data
assert data["failed"]["name"] == "b3-2" and data["failed"]["role"] == "explore", data
assert "spec_file" in data["failed"] and "report_file" in data["failed"], data
assert data["not_started"] == ["b3-3"], data
assert "odd-flow:" in err and "b3-2" in err and "t99" in err, err
assert len(calls(log_path, "run")) == 2, calls(log_path)
'
check_py "batch partial failure stops remaining spawns and emits structured JSON plus stderr" "$ec" "$T/stdout.log" "$T/stderr.log" "$T/hc.log"


# herdr-app: right-then-down placement in the active parent tab
out=$(herdr_app_ls_mode="parent-only" rta launch --spec-file "$T/specs/explore.md" --name "ha-1" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
ec, out, hc_log, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["terminal"] == "t99" and data["visible"] is True, data
assert data["space"] == "space-alpha" and data["tab"] == "tab-9" and "layout_warning" not in data, data
assert "--label" not in child(hc_log)[0], child(hc_log)[0]
assert calls(hc_log, "label") == [], calls(hc_log)
assert calls(ha_log) == [
    ["status"],
    ["ls"],
    ["do", "pane.focus", "--terminal", "t37"],
    ["do", "terminal.keep", "--terminal", "t99", "--place", "right"],
    ["status"],
    ["do", "pane.focus", "--pane", "p-orig"],
], calls(ha_log)
'
check_py "herdr-app places the first worker right of the parent and restores focus" "$ec" "$out" "$T/hc.log" "$T/herdr-app.log"

out=$(herdr_app_ls_mode="with-worker" rta launch --spec-file "$T/specs/explore.md" --name "ha-2" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
ec, out, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
assert "layout_warning" not in json.loads(out), out
do_calls = calls(ha_log, "do")
assert do_calls == [
    ["do", "pane.focus", "--terminal", "t50"],
    ["do", "terminal.keep", "--terminal", "t99", "--place", "down"],
    ["do", "pane.focus", "--pane", "p-orig"],
], do_calls
'
check_py "herdr-app places a worker down below the existing worker in the tab" "$ec" "$out" "$T/herdr-app.log"

out=$(rta batch --manifest "$T/manifests/four-explore.json" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
ec, out, hc_log, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert [w["tab"] for w in data["workers"]] == ["tab-9"] * 3 + ["odd-workers-t37-1"], data
assert all("layout_warning" not in w for w in data["workers"]), data
for n in range(3):
    assert "--label" not in child(hc_log, n)[0], child(hc_log, n)
assert child(hc_log, 3)[0][-4:] == ["--label", "herdr.space=space-alpha", "--label", "herdr.tab=odd-workers-t37-1"], child(hc_log, 3)
assert calls(ha_log, "do") == [
    ["do", "pane.focus", "--terminal", "t37"],
    ["do", "terminal.keep", "--terminal", "t99", "--place", "right"],
    ["do", "pane.focus", "--pane", "p-orig"],
    ["do", "pane.focus", "--terminal", "t99"],
    ["do", "terminal.keep", "--terminal", "t100", "--place", "down"],
    ["do", "pane.focus", "--pane", "p-orig"],
    ["do", "pane.focus", "--terminal", "t100"],
    ["do", "terminal.keep", "--terminal", "t101", "--place", "down"],
    ["do", "pane.focus", "--pane", "p-orig"],
], calls(ha_log, "do")
assert len(calls(ha_log, "ls")) == 1, calls(ha_log)
'
check_py "herdr-app batch of 4 stacks right then down then down, and the overflow worker uses hc labels" "$ec" "$out" "$T/hc.log" "$T/herdr-app.log"

for label_mode in ok fail; do
  out=$(herdr_app_keep_mode="error" hc_label_mode="$label_mode" rta launch --spec-file "$T/specs/explore.md" --name "ha-keep-$label_mode" --cwd "$T/work" --json)
  ec=$?
  CHECK_CODE='
ec, out, hc_log, ha_log, label_mode = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert "keep failed" in data["layout_warning"], data
assert calls(hc_log, "label") == [["label", "--json", "--", "t99", "herdr.space=space-alpha", "herdr.tab=tab-9"]], calls(hc_log)
if label_mode == "ok":
    assert data["visible"] is True and data["space"] == "space-alpha" and data["tab"] == "tab-9", data
else:
    assert data["visible"] is False and data["space"] is None and data["tab"] is None, data
    assert "label rejected" in data["layout_warning"], data
assert calls(ha_log)[-1] == ["do", "pane.focus", "--pane", "p-orig"], calls(ha_log)
'
  check_py "herdr-app keep failure falls back to hc label (label $label_mode) and restores focus" "$ec" "$out" "$T/hc.log" "$T/herdr-app.log" "$label_mode"
done

out=$(herdr_app_keep_mode="unregistered:3" rta launch --spec-file "$T/specs/explore.md" --name "ha-unregistered" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
ec, out, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["visible"] is True and data["tab"] == "tab-9" and "layout_warning" not in data, data
keeps = [c for c in calls(ha_log) if c[:2] == ["do", "terminal.keep"]]
assert len(keeps) == 4, keeps
'
check_py "herdr-app retries terminal.keep while the new terminal is not registered yet" "$ec" "$out" "$T/herdr-app.log"

out=$(herdr_app_keep_mode="unregistered:99999" hc_label_mode="ok" rta launch --spec-file "$T/specs/explore.md" --name "ha-never" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
ec, out, hc_log, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert "no running terminal" in data["layout_warning"], data
assert calls(hc_log, "label") == [["label", "--json", "--", "t99", "herdr.space=space-alpha", "herdr.tab=tab-9"]], calls(hc_log)
assert calls(ha_log)[-1] == ["do", "pane.focus", "--pane", "p-orig"], calls(ha_log)
'
check_py "herdr-app gives up retrying terminal.keep after the deadline and falls back to the hc label" "$ec" "$out" "$T/hc.log" "$T/herdr-app.log"

out=$(herdr_app_restore_mode="fail" rta launch --spec-file "$T/specs/explore.md" --name "ha-restore" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
ec, out, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert "restore failed" in data["layout_warning"] and data["visible"] is True and data["tab"] == "tab-9", data
assert any(c[:2] == ["do", "terminal.keep"] for c in calls(ha_log)), calls(ha_log)
'
check_py "herdr-app restore failure keeps the placed worker and attaches layout_warning" "$ec" "$out" "$T/herdr-app.log"

out=$(herdr_app_status_mode="fail-late" rta launch --spec-file "$T/specs/explore.md" --name "ha-late" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
ec, out, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
assert "layout_warning" not in json.loads(out), out
assert not any(c[:3] == ["do", "pane.focus", "--pane"] for c in calls(ha_log)), calls(ha_log)
'
check_py "herdr-app skips the focus restore when the status read fails" "$ec" "$out" "$T/herdr-app.log"

while IFS='|' read -r smode lmode; do
  out=$(herdr_app_status_mode="$smode" herdr_app_ls_mode="$lmode" rta launch --spec-file "$T/specs/explore.md" --name "pre-fb" --cwd "$T/work" --json)
  ec=$?
  CHECK_CODE='
ec, out, hc_log, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["visible"] is True and data["tab"] == "tab-9" and "layout_warning" not in data, data
hc_part, _ = child(hc_log)
assert "herdr.space=space-alpha" in hc_part and "herdr.tab=tab-9" in hc_part, hc_part
assert calls(ha_log, "do") == [], calls(ha_log)
'
  check_py "herdr-app precondition (status $smode, ls $lmode) falls back to hc run labels" "$ec" "$out" "$T/hc.log" "$T/herdr-app.log"
done <<'CASES'
other-tab|parent-only
null-pane|parent-only
fail|parent-only
ok|fail
CASES

: >"$T/hc.log"
out=$(env -i HOME="$T/home" USERPROFILE="$T/home" PATH="$T/hc-bin:$PATH" TMPDIR="$T/tmp" TEMP="$T/tmp" TMP="$T/tmp" \
  ODD_FLOW_HOME="$T/odd" ANTIGRAVITY_CONVERSATION_ID="conv-test" HC_PYEXE="$PYEXE" \
  HC_LOG="$T/hc.log" HERDR_APP_LOG="$T/herdr-app.log" HC_CLI_COMMAND="$hc_cli" HC_TERMINAL_ID="t37" \
  "$PYEXE" -I "$W" launch --spec-file "$T/specs/explore.md" --name "path-ha" --cwd "$T/work" --json 2>&1)
ec=$?
CHECK_CODE='
ec, out, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
assert any(c[:2] == ["do", "terminal.keep"] for c in calls(ha_log)), calls(ha_log)
'
check_py "unset HERDR_APP_CLI_COMMAND discovers herdr-app on PATH" "$ec" "$out" "$T/herdr-app.log"

if [[ "$platform" == win32 ]]; then
  CHECK_CODE='
sys.path.insert(0, os.path.dirname(sys.argv[3]))
import hc_worker
path = "C:\\Users\\x\\herdr-app.cmd"
os.environ["HERDR_APP_CLI_COMMAND"] = path
assert hc_worker.herdr_app_command() == [path], hc_worker.herdr_app_command()
os.environ["HERDR_APP_CLI_COMMAND"] = "  "
assert hc_worker.herdr_app_command() is None
'
  check_py "HERDR_APP_CLI_COMMAND keeps the backslashes of a Windows path" 0 "" "$(cygpath -w "$W")"
fi

# hc-dispatch.md and escalation.md documentation contract
HC_DOC="$ROOT/skills/odd-flow/references/hc-dispatch.md"
ESC_DOC="$ROOT/skills/odd-flow/references/escalation.md"
CHECK_CODE='
doc = open(sys.argv[1], encoding="utf-8").read()
esc = open(sys.argv[2], encoding="utf-8").read()
def sec(title):
    return doc.split("## " + title, 1)[1].split("\n## ", 1)[0]
launch, wait, blocked = sec("Launch workers"), sec("Wait for completion"), sec("Blocked prompts and questions")
collect, release, limits = sec("Collect report and verify"), sec("Release and cleanup"), doc.split("## Limits", 1)[1]
wait_msg = next((line for line in wait.splitlines() if "reason: \"message\"" in line), "")
required = {
    "whole doc": (doc, [
        "`orca_terminal` is null and `orca_chat` is absent",
        "herdr.space", "herdr.tab", "split pane in the parent'\''s tab",
        "new tab in the space when `herdr.tab` is absent", "hidden when `herdr.space` is absent", "`--hidden` opts out",
        "status: interaction_required", "question:", "interactive ask tools", "hc send <terminal>",
        "fresh per-turn `report_file`", "hc wait <terminal> --json",
        "## Blocked prompts and questions", "hc read <terminal> --lines 80", "The main session settles", "Goes to the person",
        "hc keys <terminal>", "never `hc send --force`", "always-allow", "Record every answered prompt",
        "2 consecutive 180s `timeout` check-ins", "hc interrupt <terminal>", "correction bounds",
        "blocked (auth)", "google-antigravity/antigravity-cli#2227", "Never escalate it",
        "one wait per tool call", "reason: \"message\"", "turn == 0", "hc read <terminal> --lines 100", "worker_done",
        "hc_worker.py release", "--no-daemon", "bypass the terminal sandbox",
        "Remote `--on` workers are not covered here",
        "hc_worker.py batch", "--manifest", "disjoint writer", "Git repo root", "hc wait --children any --json", "children",
        "report_file", "surface.py changed", "union", "after the batch completes",
        "after T#", "## Tasks", "Route", "done", "blocked (depends on T#)",
        "4 panes", "--max-tab-panes", "ODD_FLOW_HC_MAX_TAB_PANES", "odd-workers-<parent>-<k>", "status: null",
    ]),
    "Launch workers": (launch, [
        "stop and report error", "pass `--role <role>` for `review-*`", "`role`", "review-*",
        "right then down", "herdr-app", "falling back to `hc` labels",
    ]),
    "Wait for completion": (wait, ["right after launch", "screen/turn/report progress", "stop once", "hc interrupt"]),
    "Blocked prompts and questions": (blocked, [
        "hc get <terminal> --json", "blocked", "turn", "status_ms", "hc keys", "abort",
        "right before `hc keys`", "exact prompt", "exact on-screen allow-once key(s)", "always-allow/persist",
        "exact on-screen deny/cancel key(s)", "if guidance is needed once idle", "2 consecutive hits", "per terminal", "real auth",
    ]),
    "Collect report and verify": (collect, ["within a worker'\''s bound"]),
    "Release and cleanup": (release, [
        "hc ls --all", "parent", "$HC_TERMINAL_ID", "hc_worker.py release", "before retrying", "never kill or remove non-children",
    ]),
    "Limits": (limits, ["hc keys", "prompt ID", "visible pane", "residual race", "herdr-app", "right-then-down", "focus"]),
    "reason: message rule": (wait_msg, [
        "end only the shell tool call", "never end your turn idle while workers remain active", "unless waiting on the person",
        "report_file", "hc get <terminal> --json", "fresh `hc wait`",
    ]),
}
for where, (text, needles) in required.items():
    for needle in needles:
        assert needle in text, f"missing in {where}: {needle}"
for stale in ("and `orca_chat` are null", "single sequential worker", "Windows `hc` workers are not covered"):
    assert stale not in doc, f"stale text still present: {stale}"
assert "In Orca," in esc and "hc-dispatch.md" in esc, "escalation.md missing Orca scope + hc-dispatch.md pointer"
assert len(esc.split()) <= 552, f"escalation.md exceeds 552 word cap: {len(esc.split())}"
assert len(doc.split()) <= 861, f"hc-dispatch.md exceeds 861 word cap: {len(doc.split())}"
'
check_py "hc-dispatch.md and escalation.md keep their documented contract and word caps" "$HC_DOC" "$ESC_DOC"

# Role fallback: --fallback and manifest "fallback": true launch the configured fallback.
no_hc_calls() { # name
  if [[ ! -s "$T/hc.log" ]]; then
    pass=$((pass + 1)); echo "PASS $1"
  else
    fail=$((fail + 1)); echo "FAIL $1: expected no hc calls"; cat "$T/hc.log"
  fi
}
out=$(override_profile=fb rt launch --spec-file "$T/specs/verify.md" --name "fb-1" --cwd "$T/work" --fallback --json)
ec=$?
CHECK_CODE='
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert (data["agent"], data["model"], data["effort"]) == ("pi", "pi-b", "low"), data
assert data["used_fallback"] is True, data
assert "role fallback -> pi / pi-b / effort low (primary: codex / g-a / effort high)" in data["notice"], data
_, child_part = child(log_path)
assert child_part[:-1] == ["pi", "--model", "pi-b", "--thinking", "low"], child_part
assert data["argv"] == child_part, data
'
if ((skip_multiline_argv)); then
  echo "SKIP launch --fallback: csc.exe is missing, so the mock hc cannot pass a multi-line prompt"
else
  check_py "launch --fallback spawns the fallback with its notice and used_fallback" "$ec" "$out" "$T/hc.log"
fi

out=$(override_profile=fb rt launch --spec-file "$T/specs/verify.md" --name "fb-2" --cwd "$T/work" --fallback)
ec=$?
assert_exit_and_contains "launch --fallback text prints the fallback notice" 0 "$ec" "role fallback -> pi / pi-b / effort low" "$out"

out=$(override_profile=fb rt launch --spec-file "$T/specs/verify.md" --name "fb-3" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert (data["agent"], data["model"], data["effort"]) == ("codex", "g-a", "high"), data
assert "used_fallback" not in data and "fallback" not in data["notice"], data
'
if ((skip_multiline_argv)); then
  echo "SKIP launch without --fallback: csc.exe is missing, so the mock hc cannot pass a multi-line prompt"
else
  check_py "launch without --fallback keeps the primary and omits used_fallback" "$ec" "$out" "$T/hc.log"
fi

override_profile=fb reject "launch --fallback rejects a role without a fallback" 2 "role 'explore' has no fallback configured" \
  launch --spec-file "$T/specs/explore.md" --name "fb-4" --cwd "$T/work" --fallback --json
no_hc_calls "launch --fallback without a fallback does not call hc"
override_profile=fb-same-writer reject "launch --fallback rejects a verify fallback matching the writer" 2 "fallback for 'verify' cannot be used" \
  launch --spec-file "$T/specs/verify.md" --name "fb-5" --cwd "$T/work" --fallback --json
no_hc_calls "launch --fallback failing independence does not call hc"

mkdir -p "$T/manifests"
printf '%s\n' "{\"workers\":[{\"spec_file\":\"$T/specs/verify.md\",\"name\":\"fbm-1\"},{\"spec_file\":\"$T/specs/verify.md\",\"name\":\"fbm-2\",\"fallback\":true}]}" >"$T/manifests/fallback-ok.json"
printf '%s\n' "{\"workers\":[{\"spec_file\":\"$T/specs/verify.md\",\"name\":\"fbm-3\",\"fallback\":\"yes\"}]}" >"$T/manifests/fallback-bad.json"
out=$(override_profile=fb rt batch --manifest "$T/manifests/fallback-ok.json" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
workers = json.loads(out)["workers"]
assert [w["agent"] for w in workers] == ["codex", "pi"], workers
assert "used_fallback" not in workers[0] and workers[1]["used_fallback"] is True, workers
assert child(log_path, 1)[1][:-1] == ["pi", "--model", "pi-b", "--thinking", "low"], calls(log_path)
'
if ((skip_multiline_argv)); then
  echo "SKIP batch fallback: csc.exe is missing, so the mock hc cannot pass a multi-line prompt"
else
  check_py "batch launches a fallback worker alongside a primary worker" "$ec" "$out" "$T/hc.log"
fi
override_profile=fb reject "batch rejects a non-boolean fallback" 2 "manifest worker[0] 'fallback' must be a boolean" \
  batch --manifest "$T/manifests/fallback-bad.json" --cwd "$T/work" --json
no_hc_calls "batch with a non-boolean fallback does not call hc"

# --author (manifest "author") replaces the profile writer in the fallback independence check.
out=$(override_profile=fb-same-writer rt launch --spec-file "$T/specs/verify.md" --name "fba-1" --cwd "$T/work" --fallback --author codex/g-z --json)
ec=$?
CHECK_CODE='
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert (data["agent"], data["model"], data["effort"]) == ("claude", "m-w", "low"), data
assert data["used_fallback"] is True, data
'
if ((skip_multiline_argv)); then
  echo "SKIP launch --fallback --author: csc.exe is missing, so the mock hc cannot pass a multi-line prompt"
else
  check_py "launch --author unblocks a fallback that matches only the profile writer" "$ec" "$out" "$T/hc.log"
fi
override_profile=fb reject "launch --author matching the fallback is rejected" 2 "matches writer (pi / pi-b)" \
  launch --spec-file "$T/specs/verify.md" --name "fba-2" --cwd "$T/work" --fallback --author pi/pi-b --json
no_hc_calls "launch --author matching the fallback does not call hc"
override_profile=fb reject "launch --author without --fallback is rejected" 2 "--author requires --fallback" \
  launch --spec-file "$T/specs/verify.md" --name "fba-3" --cwd "$T/work" --author codex/g-z --json
no_hc_calls "launch --author without --fallback does not call hc"
override_profile=fb reject "launch rejects a malformed --author" 2 "invalid --author 'codex/'" \
  launch --spec-file "$T/specs/verify.md" --name "fba-4" --cwd "$T/work" --fallback --author codex/ --json
no_hc_calls "launch with a malformed --author does not call hc"

printf '%s\n' "{\"workers\":[{\"spec_file\":\"$T/specs/verify.md\",\"name\":\"fbam-1\",\"fallback\":true,\"author\":\"codex/g-z\"}]}" >"$T/manifests/author-ok.json"
printf '%s\n' "{\"workers\":[{\"spec_file\":\"$T/specs/verify.md\",\"name\":\"fbam-2\",\"author\":\"codex/g-z\"}]}" >"$T/manifests/author-no-fallback.json"
printf '%s\n' "{\"workers\":[{\"spec_file\":\"$T/specs/verify.md\",\"name\":\"fbam-3\",\"fallback\":true,\"author\":7}]}" >"$T/manifests/author-bad.json"
out=$(override_profile=fb-same-writer rt batch --manifest "$T/manifests/author-ok.json" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
workers = json.loads(out)["workers"]
assert [(w["agent"], w["model"], w.get("used_fallback")) for w in workers] == [("claude", "m-w", True)], workers
'
if ((skip_multiline_argv)); then
  echo "SKIP batch author: csc.exe is missing, so the mock hc cannot pass a multi-line prompt"
else
  check_py "batch manifest author unblocks a fallback that matches only the profile writer" "$ec" "$out" "$T/hc.log"
fi
override_profile=fb reject "batch rejects author without fallback" 2 "manifest worker[0] 'author' requires 'fallback': true" \
  batch --manifest "$T/manifests/author-no-fallback.json" --cwd "$T/work" --json
no_hc_calls "batch with author but no fallback does not call hc"
override_profile=fb reject "batch rejects a non-string author" 2 "manifest worker[0] 'author' must be a non-empty string" \
  batch --manifest "$T/manifests/author-bad.json" --cwd "$T/work" --json
no_hc_calls "batch with a non-string author does not call hc"

echo "passed=$pass failed=$fail scratch=$T"
[ "$fail" -eq 0 ]
