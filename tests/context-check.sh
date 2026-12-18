#!/usr/bin/env bash
# Behavioral checks for scripts/context.py against fake Claude Code transcripts,
# Codex rollouts and Antigravity transcripts in an isolated home.
set -u
C="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/skills/odd-flow/scripts/context.py"
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT
pass=0; fail=0
expect() { # name, expected substring, actual, expected exit, actual exit
  if [[ "$3" == *"$2"* && "$4" == "$5" ]]; then pass=$((pass+1)); echo "PASS $1";
  else fail=$((fail+1)); echo "FAIL $1"; echo "  want exit $4 and: $2"; echo "  got  exit $5: $3"; fi
}
run() { env -i HOME="$T" PATH="$PATH" "$@" python3 -I "$C" --json 2>&1; }

mkdir -p "$T/claude/projects/-repo" "$T/codex/sessions/2026/11/23"
usage() { printf '{"type":"assistant","isSidechain":%s,"message":{"model":"m","usage":{"input_tokens":%s,"cache_creation_input_tokens":%s,"cache_read_input_tokens":%s,"output_tokens":9}}}\n' "$@"; }
{ printf '{"type":"user","message":{"content":"hi"}}\n'
  usage false 10 20 30
  usage false 2 58 160000
  usage true 1 1 999999
  printf 'not json\n'; } >"$T/claude/projects/-repo/sess-1.jsonl"

out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-1); ec=$?
expect "claude: last main-thread usage is the context" '"tokens": 160060' "$out" 0 $ec
expect "claude: over the threshold, the trigger holds" '"holds": true' "$out" 0 $ec
expect "claude: names its source" '"source": "claude transcript"' "$out" 0 $ec

usage false 1 1 1000 >"$T/claude/projects/-repo/sess-2.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-2); ec=$?
expect "claude: under the threshold, the trigger does not hold" '"holds": false' "$out" 0 $ec

out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-1); ec=$?
expect "claude: a plain model id under a 200k peak infers a 200k window, sidechains ignored" '"tokens": 160060, "window": 200000, "threshold": 30000, "holds": true' "$out" 0 $ec

turn() { printf '{"type":"assistant","isSidechain":%s,"message":{"model":"%s","usage":{"input_tokens":%s,"cache_creation_input_tokens":0,"cache_read_input_tokens":%s}}}\n' "$@"; }
{ turn false claude-opus-5-5 10 1000; turn false 'claude-opus-5-5[1M]' 40 40000; } >"$T/claude/projects/-repo/sess-1m.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-1m); ec=$?
expect "claude: a [1m] model id infers a 1M window" '"tokens": 40040, "window": 1000000, "threshold": 150000, "holds": false' "$out" 0 $ec
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-1m ODD_FLOW_CONTEXT_WINDOW=200000); ec=$?
expect "claude: the override wins over an inferred window" '"tokens": 40040, "window": 200000, "threshold": 30000, "holds": true' "$out" 0 $ec
expect "claude: the override names its source" '"window_source": "ODD_FLOW_CONTEXT_WINDOW"' "$out" 0 $ec

{ turn false claude-opus-5-5 50 250000; turn false claude-opus-5-5 20 20000; } >"$T/claude/projects/-repo/sess-peak.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-peak); ec=$?
expect "claude: a main-thread peak over 200k infers a 1M window after compaction" '"tokens": 20020, "window": 1000000, "threshold": 150000, "holds": false' "$out" 0 $ec
expect "claude: an inferred window names its source" '"window_source": "inferred"' "$out" 0 $ec

{ turn false claude-opus-5-5 10 1000; turn true 'claude-opus-5-5[1m]' 10 300000; } >"$T/claude/projects/-repo/sess-side.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-side); ec=$?
expect "claude: sidechain model and peak do not change the window" '"tokens": 1010, "window": 200000' "$out" 0 $ec

{ turn false 'claude-opus-5-5[1m]' 10 50000; turn false '<synthetic>' 0 0; } >"$T/claude/projects/-repo/sess-syn.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-syn); ec=$?
expect "claude: a synthetic reply does not hide the [1m] model" '"window": 1000000' "$out" 0 $ec
expect "claude: a synthetic reply keeps the real token count" '"tokens": 50010,' "$out" 0 $ec

{ turn false claude-opus-5-5 60 160000; turn false '<synthetic>' 0 0; } >"$T/claude/projects/-repo/sess-syn-over.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-syn-over); ec=$?
expect "claude: a synthetic zero reply keeps the real trigger" '"tokens": 160060, "window": 200000, "threshold": 30000, "holds": true' "$out" 0 $ec

turn false '<synthetic>' 0 0 >"$T/claude/projects/-repo/sess-syn-only.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-syn-only); ec=$?
expect "claude: synthetic-only usage stays unknown" '"tokens": null, "window": null, "threshold": 150000, "holds": null' "$out" 0 $ec
expect "claude: synthetic-only usage says why" '"reason": "transcript has no usage yet"' "$out" 0 $ec

printf '{"type":"user","message":{"content":"hi"}}\n{"type":"assistant","message":{"model":"claude-opus-5-5[1m]"}}\n' \
  >"$T/claude/projects/-repo/sess-nousage.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-nousage); ec=$?
expect "claude: no usage yet keeps the window unknown" '"tokens": null, "window": null, "threshold": 150000, "holds": null' "$out" 0 $ec
expect "claude: no usage yet says why" '"reason": "transcript has no usage yet", "window_source": null' "$out" 0 $ec

out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=missing); ec=$?
expect "claude: no transcript is unknown, not an error" '"tokens": null' "$out" 0 $ec
expect "claude: unknown says why" 'no transcript' "$out" 0 $ec

printf '{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":120000},"model_context_window":258400}}}\n{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":151000},"model_context_window":258400}}}\n' \
  >"$T/codex/sessions/2026/11/23/rollout-2026-11-23T10-00-00-th-9.jsonl"
out=$(run CODEX_HOME="$T/codex" CODEX_THREAD_ID=th-9); ec=$?
expect "codex: last token_count is the context" '"tokens": 151000' "$out" 0 $ec
expect "codex: reports the context window" '"window": 258400' "$out" 0 $ec
expect "codex: over the threshold, the trigger holds" '"holds": true' "$out" 0 $ec

agy() { # data dir, conversation id: transcript path
  mkdir -p "$1/brain/$2/.system_generated/logs" && echo "$1/brain/$2/.system_generated/logs/transcript.jsonl"; }
planner() { printf '{"type":"PLANNER_RESPONSE","source":"MODEL","input_tokens":%s,"cache_read_tokens":%s,"output_tokens":7}\n' "$@"; }
{ printf '{"type":"USER_INPUT","source":"USER","content":"hi"}\n'
  planner 900 20000
  planner 2400 160000
  printf 'not json\n'; } >"$(agy "$T/agy-data" a-1)"
out=$(run ANTIGRAVITY_APP_DATA_DIR="$T/agy-data" ANTIGRAVITY_CONVERSATION_ID=a-1); ec=$?
expect "antigravity: last PLANNER_RESPONSE input plus cache read is the context" '"tokens": 162400, "window": null, "threshold": 150000, "holds": true' "$out" 0 $ec
expect "antigravity: names its source" '"source": "antigravity transcript"' "$out" 0 $ec

printf '{"type":"PLANNER_RESPONSE","input_tokens":1000,"cache_read_tokens":30000,"cache_creation_tokens":500}\n' \
  >"$(agy "$T/.gemini/antigravity-cli" a-2)"
out=$(run ANTIGRAVITY_CONVERSATION_ID=a-2); ec=$?
expect "antigravity: falls back to ~/.gemini/antigravity-cli, counts cache creation" '"tokens": 31500, "window": null, "threshold": 150000, "holds": false' "$out" 0 $ec
out=$(run ANTIGRAVITY_APP_DATA_DIR="  " ANTIGRAVITY_CONVERSATION_ID=a-2); ec=$?
expect "antigravity: a blank data dir falls back to ~/.gemini/antigravity-cli" '"tokens": 31500' "$out" 0 $ec
out=$(run ANTIGRAVITY_CONVERSATION_ID=a-2 ODD_FLOW_CONTEXT_WINDOW=200000); ec=$?
expect "antigravity: 31.5k holds at 15% of the override window" '"tokens": 31500, "window": 200000, "threshold": 30000, "holds": true' "$out" 0 $ec

{ planner 3000 190000
  printf '{"type":"CHECKPOINT","source":"SYSTEM","input_tokens":3000,"cache_read_tokens":190000}\n'
  planner 4000 8000
  printf '{"type":"CHECKPOINT","source":"SYSTEM","input_tokens":5000,"cache_read_tokens":195000}\n'; } \
  >"$(agy "$T/agy-data" a-3)"
out=$(run ANTIGRAVITY_APP_DATA_DIR="$T/agy-data" ANTIGRAVITY_CONVERSATION_ID=a-3); ec=$?
expect "antigravity: CHECKPOINT records are ignored after compaction" '"tokens": 12000' "$out" 0 $ec

out=$(run ANTIGRAVITY_APP_DATA_DIR="$T/agy-data" ANTIGRAVITY_CONVERSATION_ID=missing); ec=$?
expect "antigravity: no transcript is unknown, with a reason" '"tokens": null' "$out" 0 $ec
expect "antigravity: unknown names the missing transcript" 'no transcript for conversation missing' "$out" 0 $ec

printf '{"type":"USER_INPUT","content":"hi"}\n{"type":"PLANNER_RESPONSE","content":"streaming"}\n' >"$(agy "$T/agy-data" a-4)"
out=$(run ANTIGRAVITY_APP_DATA_DIR="$T/agy-data" ANTIGRAVITY_CONVERSATION_ID=a-4); ec=$?
expect "antigravity: no PLANNER_RESPONSE usage yet is unknown" '"reason": "transcript has no usage yet"' "$out" 0 $ec

mkdir -p "$T/agy-data/brain/x" "$T/agy-data/outside/.system_generated/logs"
planner 1 99999 >"$T/agy-data/outside/.system_generated/logs/transcript.jsonl"
for bad in ../outside x/../../outside "..\\outside" .. .; do
  out=$(run ANTIGRAVITY_APP_DATA_DIR="$T/agy-data" ANTIGRAVITY_CONVERSATION_ID="$bad"); ec=$?
  expect "antigravity: conversation id '$bad' cannot leave brain/" '"tokens": null' "$out" 0 $ec
done

out=$(env -i HOME="$T" PATH="$PATH" CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-1 python3 -I "$C" 2>&1); ec=$?
expect "text mode: one line with tokens and the verdict" "context: 160060 tokens of 200000 (claude transcript); writer context trigger: holds (threshold 30000)" "$out" 0 $ec

printf '{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":40000},"model_context_window":258400}}}\n' \
  >"$T/codex/sessions/2026/11/23/rollout-2026-11-23T10-00-00-th-10.jsonl"
runtime=$(run CODEX_HOME="$T/codex" CODEX_THREAD_ID=th-10); ec=$?
expect "codex: 40k holds at 15% of the runtime window" '"tokens": 40000, "window": 258400, "threshold": 38760, "holds": true' "$runtime" 0 $ec
out=$(env -i HOME="$T" PATH="$PATH" CODEX_HOME="$T/codex" CODEX_THREAD_ID=th-10 python3 -I "$C" 2>&1); ec=$?
expect "text mode: prints the computed threshold" "context: 40000 tokens of 258400 (codex rollout); writer context trigger: holds (threshold 38760)" "$out" 0 $ec

capped=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-1 ODD_FLOW_CONTEXT_WINDOW=1000000); ec=$?
expect "claude: a one-million-token override keeps the 150k cap" '"window": 1000000, "threshold": 150000, "holds": true' "$capped" 0 $ec

usage false 31000 0 0 >"$T/claude/projects/-repo/sess-3.jsonl"
override=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-3 ODD_FLOW_CONTEXT_WINDOW=200000); ec=$?
expect "claude: 31k holds at 15% of the override window" '"tokens": 31000, "window": 200000, "threshold": 30000, "holds": true' "$override" 0 $ec

invalid=$(env -i HOME="$T" PATH="$PATH" CODEX_HOME="$T/codex" CODEX_THREAD_ID=th-10 \
  ODD_FLOW_CONTEXT_WINDOW=oops python3 -I "$C" --json 2>"$T/override-stderr"); ec=$?
warning=$(cat "$T/override-stderr")
if [[ "$ec" == 0 && "$invalid" == "$runtime" &&
      "$(wc -l <"$T/override-stderr" | tr -d '[:space:]')" == 1 &&
      "$warning" == *ODD_FLOW_CONTEXT_WINDOW* ]]; then
  pass=$((pass+1)); echo "PASS invalid override: ignored with one warning on stderr"
else
  echo "FAIL invalid override: expected unchanged output, exit 0, and one warning naming ODD_FLOW_CONTEXT_WINDOW"
  echo "  got exit $ec, stdout: $invalid; stderr: $warning"
  fail=$((fail+1))
fi

unknown=$(run ANTIGRAVITY_APP_DATA_DIR="$T/agy-data" ANTIGRAVITY_CONVERSATION_ID=a-1)
if [[ "$runtime" == *'"window_source": "runtime"'* &&
      "$override" == *'"window_source": "ODD_FLOW_CONTEXT_WINDOW"'* &&
      "$unknown" == *'"window_source": null'* ]]; then
  pass=$((pass+1)); echo "PASS json: identifies runtime, overridden, and unknown windows"
else
  fail=$((fail+1)); echo "FAIL json: identifies runtime, overridden, and unknown windows"
fi

. "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/fake-ps.sh"
if [[ $fake_ps_supported == true ]]; then
  fake_ps "$T/fake-bin"
  nested() { run PATH="$T/fake-bin:$PATH" CLAUDE_CONFIG_DIR="$T/claude" ANTIGRAVITY_APP_DATA_DIR="$T/agy-data" \
    CLAUDE_CODE_SESSION_ID=sess-2 ANTIGRAVITY_CONVERSATION_ID=a-1 "$@"; }
  out=$(nested FAKE_PS_CHAIN='/Users/u/.local/bin/agy|/Users/u/.local/bin/claude'); ec=$?
  expect "nested: agy launched from Claude measures the Antigravity transcript" '"tokens": 162400' "$out" 0 $ec
  out=$(nested FAKE_PS_CHAIN='/Users/u/.local/bin/claude|/Users/u/.local/bin/agy'); ec=$?
  expect "nested: Claude launched from agy measures the Claude transcript" '"tokens": 1002' "$out" 0 $ec
else
  echo "SKIP nested runtime detection: Windows keeps the fixed order"
fi

echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
