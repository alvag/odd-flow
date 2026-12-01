#!/usr/bin/env bash
# Regression checks for skipping a leading T3 Code provenance line in scripts/prompt-submit.py.
set -u
R="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT
pass=0; fail=0
ok() { pass=$((pass+1)); echo "PASS $1"; }
ko() { fail=$((fail+1)); echo "FAIL $1"; [ -n "${2:-}" ] && printf '  %s\n' "$2"; }

FULL='{"default":"A","profiles":{"A":{}},"workflow":{"A":{"orchestratorMode":"full-delegation"}}}'
printf '%s' "$FULL" > "$T/profiles.json"
data="$T/claude-data"

hook() { # script, payload, env...
  local script="$1" payload="$2"; shift 2
  printf '%s' "$payload" | env -i HOME="$HOME" USERPROFILE="${USERPROFILE:-$HOME}" PATH="$PATH" ODD_FLOW_HOME="$T" CLAUDE_PLUGIN_ROOT="$R" "$@" python3 -I "$R/scripts/$script" 2>&1
}
ctx() { python3 -I -X utf8 -c 'import json,sys; d=sys.stdin.read(); print(json.loads(d)["hookSpecificOutput"]["additionalContext"] if d.strip() else "")' | tr -d '\r'; }

check_role() {
  local label="$1" expected="$2" sid="$3" prompt="$4"
  local payload out marker actual
  payload=$(python3 -I -c 'import json,sys; print(json.dumps({"session_id": sys.argv[1], "prompt": sys.argv[2]}))' "$sid" "$prompt")
  out=$(hook prompt-submit.py "$payload" CLAUDE_PLUGIN_DATA="$data" | ctx)
  marker="$data/prompt-sessions/$(printf '%s' "$sid" | shasum -a 256 | cut -d' ' -f1)"
  if [[ ! -f "$marker" ]]; then
    ko "$label" "missing marker for $sid (output: $out)"
    return
  fi
  actual=$(cat "$marker")
  if [[ "$actual" != "$expected" ]]; then
    ko "$label" "expected marker=$expected, got $actual (output: $out)"
    return
  fi
  if [[ "$expected" == "worker" ]]; then
    [[ "$out" == *"You are a dispatched worker."* ]] \
      && ok "$label" || ko "$label" "missing worker context: $out"
  else
    [[ "$out" == *"odd-flow mode: full-delegation"* && "$out" != *"You are a dispatched worker."* ]] \
      && ok "$label" || ko "$label" "unexpected parent context: $out"
  fi
}

PREFIX='[T3 Code: the agent in T3 thread "t3-thread-123" sent this message, not the user.]'
NL=$'\n'

check_role "T3 provenance + blank line + Role marks worker" \
  "worker" "t3-role" "${PREFIX}${NL}${NL}# Role: write${NL}${NL}Implement the task."

check_role "T3 provenance + whitespace-only line + Role marks worker" \
  "worker" "t3-ws-blank" "${PREFIX}${NL}   ${NL}# Role: write${NL}${NL}Implement the task."

check_role "T3 provenance + blank line + Orca prefix marks worker" \
  "worker" "t3-orca-prefix" "${PREFIX}${NL}${NL}You are working inside Orca, a multi-agent IDE."

check_role "Role without prefix still marks worker" \
  "worker" "plain-role" "# Role: write${NL}${NL}Implement the task."

check_role "T3 provenance with no role line marks parent" \
  "parent" "t3-no-role" "${PREFIX}${NL}${NL}Check why the build is failing."

check_role "T3 provenance alone marks parent" \
  "parent" "t3-alone" "${PREFIX}"

check_role "near-miss: other wording marks parent" \
  "parent" "t3-other-wording" '[T3 Code: the agent in T3 thread "t3-thread-123" forwarded this message, not the user.]'"${NL}${NL}# Role: write"

check_role "near-miss: other bracket text marks parent" \
  "parent" "t3-other-bracket" '[Other Agent: the agent in T3 thread "t3-thread-123" sent this message, not the user.]'"${NL}${NL}# Role: write"

check_role "near-miss: prefix not on first line marks parent" \
  "parent" "t3-not-first" "Forwarded note:${NL}${PREFIX}${NL}${NL}# Role: write"

check_role "near-miss: two prefix lines mark parent" \
  "parent" "t3-two-prefixes" "${PREFIX}${NL}${NL}${PREFIX}${NL}${NL}# Role: write"

check_role "near-miss: prefix with no blank line after it marks parent" \
  "parent" "t3-no-blank" "${PREFIX}${NL}# Role: write"

check_role "near-miss: two blank lines after prefix mark parent" \
  "parent" "t3-two-blanks" "${PREFIX}${NL}${NL}${NL}# Role: write"

check_role "user prompt quoting prefix later in body marks parent" \
  "parent" "t3-quoted-body" "Why does T3 prepend this line?${NL}${NL}${PREFIX}${NL}${NL}# Role: write"

echo "passed=$pass failed=$fail scratch=$T"
[ "$fail" -eq 0 ]
