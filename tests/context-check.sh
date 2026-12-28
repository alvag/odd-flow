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
run_text() { env -i HOME="$T" PATH="$PATH" "$@" python3 -I "$C" 2>&1; }

mkdir -p "$T/claude/projects/-repo" "$T/codex/sessions/2026/11/23"
usage() { printf '{"type":"assistant","isSidechain":%s,"message":{"model":"m","usage":{"input_tokens":%s,"cache_creation_input_tokens":%s,"cache_read_input_tokens":%s,"output_tokens":9}}}\n' "$@"; }
{ printf '{"type":"user","message":{"content":"hi \\"assistant\\" 999999"}}\n'
  usage false 10 20 30
  usage false 2 58 160000
  usage true 1 1 999999
  printf 'not json\n'; } >"$T/claude/projects/-repo/sess-1.jsonl"

out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-1); ec=$?
expect "claude: last main-thread usage is the context" '"tokens": 160060' "$out" 0 $ec
expect "claude: baseline and growth are reported" '"baseline": 60, "growth": 160000' "$out" 0 $ec
expect "claude: over the growth threshold, the trigger holds" '"holds": true' "$out" 0 $ec
expect "claude: names its source" '"source": "claude transcript"' "$out" 0 $ec
expect "claude: unparsed model id under 200k infers a 200k window, sidechains ignored" '"window": 200000, "threshold": 30000, "holds": true' "$out" 0 $ec

usage false 1 1 1000 >"$T/claude/projects/-repo/sess-2.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-2); ec=$?
expect "claude: under the threshold, the trigger does not hold" '"holds": false' "$out" 0 $ec

turn() { printf '{"type":"assistant","isSidechain":%s,"message":{"model":"%s","usage":{"input_tokens":%s,"cache_creation_input_tokens":0,"cache_read_input_tokens":%s}}}\n' "$@"; }

# Turn 1 at 65k and exact growth threshold boundary (200k model -> 30k).
turn false claude-sonnet-4-5 0 65000 >"$T/claude/projects/-repo/sess-t1.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-t1); ec=$?
expect "claude: turn 1 at 65k on a 200k model does not hold" '"tokens": 65000, "baseline": 65000, "growth": 0, "window": 200000, "threshold": 30000, "holds": false' "$out" 0 $ec

{ turn false claude-sonnet-4-5 0 65000; turn false claude-sonnet-4-5 0 94999; } >"$T/claude/projects/-repo/sess-below.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-below); ec=$?
expect "claude: growth one token below threshold does not hold" '"tokens": 94999, "baseline": 65000, "growth": 29999, "window": 200000, "threshold": 30000, "holds": false' "$out" 0 $ec

{ turn false claude-sonnet-4-5 0 65000; turn false claude-sonnet-4-5 0 95000; } >"$T/claude/projects/-repo/sess-exact.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-exact); ec=$?
expect "claude: growth exactly at threshold holds" '"tokens": 95000, "baseline": 65000, "growth": 30000, "window": 200000, "threshold": 30000, "holds": true' "$out" 0 $ec

# Drop below first reading lowers baseline; later growth is measured from there.
{ turn false claude-sonnet-4-5 0 60000; turn false claude-sonnet-4-5 0 20000; turn false claude-sonnet-4-5 0 50000; } >"$T/claude/projects/-repo/sess-drop.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-drop); ec=$?
expect "claude: drop below turn 1 lowers baseline and drives growth" '"tokens": 50000, "baseline": 20000, "growth": 30000, "window": 200000, "threshold": 30000, "holds": true' "$out" 0 $ec

# Native 1M model detection vs 200k models and [1m] override.
for model in \
  claude-opus-5-6 \
  claude-sonnet-5-6 \
  claude-haiku-5-5 \
  claude-fable-5-2 \
  claude-mythos-1 \
  claude-opus-4-7 \
  claude-sonnet-5-20260101 \
  global.anthropic.claude-opus-5-6 \
  'claude-opus-4-6[1m]'
do
  turn false "$model" 0 65000 >"$T/claude/projects/-repo/sess-model.jsonl"
  out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-model); ec=$?
  expect "claude: $model infers a 1M window" '"tokens": 65000, "baseline": 65000, "growth": 0, "window": 1000000, "threshold": 150000, "holds": false' "$out" 0 $ec
done

for model in \
  claude-opus-4-6 \
  claude-sonnet-4-6 \
  claude-haiku-5-0 \
  claude-opus-4-20250514 \
  claude-3-5-haiku-20241022 \
  claude-haiku-4-5-20251001 \
  us.anthropic.claude-sonnet-4-5-20250929-v1:0 \
  claude-sonnet-4-5@20250929
do
  turn false "$model" 0 65000 >"$T/claude/projects/-repo/sess-model.jsonl"
  out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-model); ec=$?
  expect "claude: $model infers a 200k window" '"tokens": 65000, "baseline": 65000, "growth": 0, "window": 200000, "threshold": 30000, "holds": false' "$out" 0 $ec
done

# [1m] model id and ODD_FLOW_CONTEXT_WINDOW override.
{ turn false claude-sonnet-4-5 10 1000; turn false 'claude-opus-4-6[1M]' 40 40000; } >"$T/claude/projects/-repo/sess-1m.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-1m); ec=$?
expect "claude: a [1m] model id infers a 1M window" '"tokens": 40040, "baseline": 1010, "growth": 39030, "window": 1000000, "threshold": 150000, "holds": false' "$out" 0 $ec
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-1m ODD_FLOW_CONTEXT_WINDOW=200000); ec=$?
expect "claude: the override wins over an inferred window" '"tokens": 40040, "baseline": 1010, "growth": 39030, "window": 200000, "threshold": 30000, "holds": true' "$out" 0 $ec
expect "claude: the override names its source" '"window_source": "ODD_FLOW_CONTEXT_WINDOW"' "$out" 0 $ec

# CLAUDE_CODE_DISABLE_1M_CONTEXT disables both [1m] and native 1M rules, not peak > 200k.
for val in 1 true YES on; do
  turn false claude-opus-5-6 0 65000 >"$T/claude/projects/-repo/sess-dis.jsonl"
  out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-dis CLAUDE_CODE_DISABLE_1M_CONTEXT="$val"); ec=$?
  expect "claude: CLAUDE_CODE_DISABLE_1M_CONTEXT=$val turns off native 1M" '"window": 200000, "threshold": 30000' "$out" 0 $ec
done
turn false 'claude-opus-4-6[1m]' 0 65000 >"$T/claude/projects/-repo/sess-dis-tag.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-dis-tag CLAUDE_CODE_DISABLE_1M_CONTEXT=1); ec=$?
expect "claude: CLAUDE_CODE_DISABLE_1M_CONTEXT=1 turns off [1m]" '"window": 200000, "threshold": 30000' "$out" 0 $ec
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-dis-tag CLAUDE_CODE_DISABLE_1M_CONTEXT=1 ODD_FLOW_CONTEXT_WINDOW=1000000); ec=$?
expect "claude: ODD_FLOW_CONTEXT_WINDOW still wins over CLAUDE_CODE_DISABLE_1M_CONTEXT" '"window": 1000000, "threshold": 150000' "$out" 0 $ec

{ turn false claude-sonnet-4-5 50 250000; turn false claude-sonnet-4-5 20 20000; } >"$T/claude/projects/-repo/sess-peak.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-peak); ec=$?
expect "claude: a main-thread peak over 200k infers a 1M window after compaction" '"tokens": 20020, "baseline": 20020, "growth": 0, "window": 1000000, "threshold": 150000, "holds": false' "$out" 0 $ec
expect "claude: an inferred window names its source" '"window_source": "inferred"' "$out" 0 $ec
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-peak CLAUDE_CODE_DISABLE_1M_CONTEXT=1); ec=$?
expect "claude: a peak over 200k still proves 1M with CLAUDE_CODE_DISABLE_1M_CONTEXT=1" '"window": 1000000, "threshold": 150000' "$out" 0 $ec

{ turn false claude-opus-5-6 0 250000; turn false claude-sonnet-4-5 0 50000; } >"$T/claude/projects/-repo/sess-switch.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-switch); ec=$?
expect "claude: earlier 1M model does not mark a later 200k model" '"tokens": 50000, "baseline": 50000, "growth": 0, "window": 200000, "threshold": 30000, "holds": false' "$out" 0 $ec

{ turn false claude-sonnet-4-6 0 250000
  turn false claude-sonnet-4-6 0 40000
  turn false claude-opus-5-6 0 45000
  turn false claude-sonnet-4-6 0 75000; } >"$T/claude/projects/-repo/sess-switch-back.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-switch-back); ec=$?
expect "claude: model that passed 200k keeps 1M after switching away and back" '"tokens": 75000, "baseline": 40000, "growth": 35000, "window": 1000000, "threshold": 150000, "holds": false' "$out" 0 $ec

turn false claude-sonnet-4-5 0 200000 >"$T/claude/projects/-repo/sess-exact-200k.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-exact-200k); ec=$?
expect "claude: reading of exactly 200000 keeps the 200k window" '"tokens": 200000, "baseline": 200000, "growth": 0, "window": 200000, "threshold": 30000, "holds": false' "$out" 0 $ec

out=$(run_text CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-switch); ec=$?
expect "text mode: claude turn-1 style line prints does not hold" "writer context trigger: does not hold (growth threshold 30000)" "$out" 0 $ec

{ turn false claude-sonnet-4-5 10 1000; turn true 'claude-opus-4-6[1m]' 10 300000; } >"$T/claude/projects/-repo/sess-side.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-side); ec=$?
expect "claude: sidechain model and peak do not change the window" '"tokens": 1010, "baseline": 1010, "growth": 0, "window": 200000' "$out" 0 $ec

# Synthetic and zero replies affect nothing.
{ turn false 'claude-opus-4-6[1m]' 10 50000; turn false '<synthetic>' 0 0; } >"$T/claude/projects/-repo/sess-syn.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-syn); ec=$?
expect "claude: a synthetic reply does not hide the [1m] model" '"window": 1000000' "$out" 0 $ec
expect "claude: a synthetic reply keeps the real token count" '"tokens": 50010, "baseline": 50010, "growth": 0' "$out" 0 $ec

{ turn false claude-sonnet-4-5 60 60000; turn false claude-sonnet-4-5 60 160000; turn false '<synthetic>' 0 0; turn false claude-sonnet-4-5 0 0; } >"$T/claude/projects/-repo/sess-syn-over.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-syn-over); ec=$?
expect "claude: synthetic and zero replies keep tokens, baseline and trigger" '"tokens": 160060, "baseline": 60060, "growth": 100000, "window": 200000, "threshold": 30000, "holds": true' "$out" 0 $ec

{ turn false '<synthetic>' 0 0; } >"$T/claude/projects/-repo/sess-syn-only.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-syn-only); ec=$?
expect "claude: synthetic-only usage stays unknown" '"tokens": null, "baseline": null, "growth": null, "window": null, "threshold": 150000, "holds": null' "$out" 0 $ec
expect "claude: synthetic-only usage says why" '"reason": "transcript has no usage yet"' "$out" 0 $ec

turn false claude-sonnet-4-5 0 0 >"$T/claude/projects/-repo/sess-zero-only.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-zero-only); ec=$?
expect "claude: zero-only usage stays unknown" '"tokens": null, "baseline": null, "growth": null, "window": null, "threshold": 150000, "holds": null' "$out" 0 $ec

printf '{"type":"user","message":{"content":"hi"}}\n{"type":"assistant","message":{"model":"claude-opus-4-6[1m]"}}\n' \
  >"$T/claude/projects/-repo/sess-nousage.jsonl"
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-nousage); ec=$?
expect "claude: no usage yet keeps the window unknown" '"tokens": null, "baseline": null, "growth": null, "window": null, "threshold": 150000, "holds": null' "$out" 0 $ec
expect "claude: no usage yet says why" '"reason": "transcript has no usage yet", "window_source": null' "$out" 0 $ec

# Transcript over 4 MB still finds its turn-1 baseline.
python3 -I - "$T/claude/projects/-repo/sess-large.jsonl" <<'PY'
import sys
with open(sys.argv[1], "wb") as f:
    f.write(b'{"type":"assistant","isSidechain":false,"message":{"model":"claude-sonnet-4-5","usage":{"input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":50000}}}\n')
    filler = b'{"type":"user","message":{"content":"' + b'x' * 4000 + b' \\"assistant\\""}}\n'
    for _ in range(1200):  # ~4.8 MB
        f.write(filler)
    f.write(b'{"type":"assistant","isSidechain":false,"message":{"model":"claude-sonnet-4-5","usage":{"input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":80000}}}\n')
PY
out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-large); ec=$?
expect "claude: transcript over 4 MB keeps its turn-1 baseline" '"tokens": 80000, "baseline": 50000, "growth": 30000, "window": 200000, "threshold": 30000, "holds": true' "$out" 0 $ec

out=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=missing); ec=$?
expect "claude: no transcript is unknown, not an error" '"tokens": null, "baseline": null, "growth": null' "$out" 0 $ec
expect "claude: unknown says why" 'no transcript' "$out" 0 $ec

# Codex: turn 1, zero ignored, drop lowers baseline, growth and holds.
codex_ev() { printf '{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":%s},"model_context_window":%s}}}\n' "$@"; }
codex_ev 120000 258400 >"$T/codex/sessions/2026/11/23/rollout-2026-11-23T10-00-00-th-t1.jsonl"
out=$(run CODEX_HOME="$T/codex" CODEX_THREAD_ID=th-t1); ec=$?
expect "codex: turn 1 does not hold" '"tokens": 120000, "baseline": 120000, "growth": 0, "window": 258400, "threshold": 38760, "holds": false' "$out" 0 $ec

{ printf '{"type":"event_msg","payload":{"type":"message","content":"token_count 1"}}\n'
  codex_ev 120000 258400
  codex_ev 0 258400
  codex_ev 160000 258400; } >"$T/codex/sessions/2026/11/23/rollout-2026-11-23T10-00-00-th-9.jsonl"
out=$(run CODEX_HOME="$T/codex" CODEX_THREAD_ID=th-9); ec=$?
expect "codex: last token_count is the context with growth" '"tokens": 160000, "baseline": 120000, "growth": 40000' "$out" 0 $ec
expect "codex: reports the context window" '"window": 258400' "$out" 0 $ec
expect "codex: over the growth threshold, the trigger holds" '"holds": true' "$out" 0 $ec

codex_ev 0 258400 >"$T/codex/sessions/2026/11/23/rollout-2026-11-23T10-00-00-th-zero.jsonl"
out=$(run CODEX_HOME="$T/codex" CODEX_THREAD_ID=th-zero); ec=$?
expect "codex: zero-only token_count stays unknown" '"tokens": null, "baseline": null, "growth": null' "$out" 0 $ec

codex_ev '"bad"' 258400 >"$T/codex/sessions/2026/11/23/rollout-2026-11-23T10-00-00-th-bad.jsonl"
out=$(run CODEX_HOME="$T/codex" CODEX_THREAD_ID=th-bad); ec=$?
expect "measurement failure: includes null baseline and growth" '"tokens": null, "baseline": null, "growth": null' "$out" 0 $ec
expect "measurement failure: reports reason" '"reason": "measurement failed:' "$out" 0 $ec

# Antigravity: turn 1, growth, holds, zero ignored.
agy() { # data dir, conversation id: transcript path
  mkdir -p "$1/brain/$2/.system_generated/logs" && echo "$1/brain/$2/.system_generated/logs/transcript.jsonl"; }
planner() { printf '{"type":"PLANNER_RESPONSE","source":"MODEL","input_tokens":%s,"cache_read_tokens":%s,"output_tokens":7}\n' "$@"; }

planner 2400 160000 >"$(agy "$T/agy-data" a-t1)"
out=$(run ANTIGRAVITY_APP_DATA_DIR="$T/agy-data" ANTIGRAVITY_CONVERSATION_ID=a-t1); ec=$?
expect "antigravity: turn 1 at 162.4k does not hold" '"tokens": 162400, "baseline": 162400, "growth": 0, "window": null, "threshold": 150000, "holds": false' "$out" 0 $ec

{ printf '{"type":"USER_INPUT","source":"USER","content":"hi PLANNER_RESPONSE 1"}\n'
  planner 1000 9000
  planner 0 0
  planner 2400 160000
  printf 'not json\n'; } >"$(agy "$T/agy-data" a-1)"
out=$(run ANTIGRAVITY_APP_DATA_DIR="$T/agy-data" ANTIGRAVITY_CONVERSATION_ID=a-1); ec=$?
expect "antigravity: last PLANNER_RESPONSE growth over 150k holds" '"tokens": 162400, "baseline": 10000, "growth": 152400, "window": null, "threshold": 150000, "holds": true' "$out" 0 $ec
expect "antigravity: names its source" '"source": "antigravity transcript"' "$out" 0 $ec

{ printf '{"type":"PLANNER_RESPONSE","input_tokens":1000,"cache_read_tokens":0,"cache_creation_tokens":0}\n'
  printf '{"type":"PLANNER_RESPONSE","input_tokens":1000,"cache_read_tokens":30000,"cache_creation_tokens":500}\n'; } \
  >"$(agy "$T/.gemini/antigravity-cli" a-2)"
out=$(run ANTIGRAVITY_CONVERSATION_ID=a-2); ec=$?
expect "antigravity: falls back to ~/.gemini/antigravity-cli, counts cache creation" '"tokens": 31500, "baseline": 1000, "growth": 30500, "window": null, "threshold": 150000, "holds": false' "$out" 0 $ec
out=$(run ANTIGRAVITY_APP_DATA_DIR="  " ANTIGRAVITY_CONVERSATION_ID=a-2); ec=$?
expect "antigravity: a blank data dir falls back to ~/.gemini/antigravity-cli" '"tokens": 31500' "$out" 0 $ec
out=$(run ANTIGRAVITY_CONVERSATION_ID=a-2 ODD_FLOW_CONTEXT_WINDOW=200000); ec=$?
expect "antigravity: 30.5k growth holds at 15% of the override window" '"tokens": 31500, "baseline": 1000, "growth": 30500, "window": 200000, "threshold": 30000, "holds": true' "$out" 0 $ec

{ planner 3000 190000
  printf '{"type":"CHECKPOINT","source":"SYSTEM","input_tokens":3000,"cache_read_tokens":190000}\n'
  planner 4000 8000
  printf '{"type":"CHECKPOINT","source":"SYSTEM","input_tokens":5000,"cache_read_tokens":195000}\n'; } \
  >"$(agy "$T/agy-data" a-3)"
out=$(run ANTIGRAVITY_APP_DATA_DIR="$T/agy-data" ANTIGRAVITY_CONVERSATION_ID=a-3); ec=$?
expect "antigravity: CHECKPOINT records are ignored after compaction" '"tokens": 12000, "baseline": 12000, "growth": 0' "$out" 0 $ec

planner 0 0 >"$(agy "$T/agy-data" a-zero)"
out=$(run ANTIGRAVITY_APP_DATA_DIR="$T/agy-data" ANTIGRAVITY_CONVERSATION_ID=a-zero); ec=$?
expect "antigravity: zero-only usage stays unknown" '"tokens": null, "baseline": null, "growth": null' "$out" 0 $ec

out=$(run ANTIGRAVITY_APP_DATA_DIR="$T/agy-data" ANTIGRAVITY_CONVERSATION_ID=missing); ec=$?
expect "antigravity: no transcript is unknown, with a reason" '"tokens": null, "baseline": null, "growth": null' "$out" 0 $ec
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

# Text mode output format and unknown line.
out=$(run_text CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-syn-over); ec=$?
expect "text mode: claude line with baseline, growth and verdict" \
  "context: 160060 tokens of 200000 (claude transcript), 100000 above the session baseline of 60060; writer context trigger: holds (growth threshold 30000)" "$out" 0 $ec

out=$(run_text CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=missing); ec=$?
expect "text mode: unknown line is unchanged" \
  "context: unknown (no transcript for session missing under $T/claude/projects); writer context trigger: judge it yourself" "$out" 0 $ec

{ codex_ev 1000 258400; codex_ev 40000 258400; } >"$T/codex/sessions/2026/11/23/rollout-2026-11-23T10-00-00-th-10.jsonl"
runtime=$(run CODEX_HOME="$T/codex" CODEX_THREAD_ID=th-10); ec=$?
expect "codex: 39k growth holds at 15% of the runtime window" '"tokens": 40000, "baseline": 1000, "growth": 39000, "window": 258400, "threshold": 38760, "holds": true' "$runtime" 0 $ec
out=$(run_text CODEX_HOME="$T/codex" CODEX_THREAD_ID=th-10); ec=$?
expect "text mode: prints the computed growth threshold" \
  "context: 40000 tokens of 258400 (codex rollout), 39000 above the session baseline of 1000; writer context trigger: holds (growth threshold 38760)" "$out" 0 $ec

capped=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-1 ODD_FLOW_CONTEXT_WINDOW=1000000); ec=$?
expect "claude: a one-million-token override keeps the 150k cap" '"window": 1000000, "threshold": 150000, "holds": true' "$capped" 0 $ec

{ usage false 500 0 0; usage false 31000 0 0; } >"$T/claude/projects/-repo/sess-3.jsonl"
override=$(run CLAUDE_CONFIG_DIR="$T/claude" CLAUDE_CODE_SESSION_ID=sess-3 ODD_FLOW_CONTEXT_WINDOW=200000); ec=$?
expect "claude: 30.5k growth holds at 15% of the override window" '"tokens": 31000, "baseline": 500, "growth": 30500, "window": 200000, "threshold": 30000, "holds": true' "$override" 0 $ec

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
