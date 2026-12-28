#!/usr/bin/env python3
"""Measure the current agent session's context growth for the writer context trigger.

Scans the whole session transcript or rollout as a stream. For every runtime, the
baseline is the lowest positive context reading of the session, zero readings are
ignored, and growth is the latest positive reading minus the baseline.
Claude Code: under $CLAUDE_CONFIG_DIR (default ~/.claude), main-thread non-synthetic
assistant replies count input + cache creation + cache read tokens. The window is
inferred: 1M when the latest main-thread model id carries [1m] (case-insensitive)
or belongs to a native 1M family (claude-fable-* and claude-mythos-* any version,
claude-opus >= 4.7, claude-sonnet >= 5, claude-haiku >= 5.5), otherwise 200k.
A truthy CLAUDE_CODE_DISABLE_1M_CONTEXT (1, true, yes, on) disables both rules.
A reading over 200k by a model id still proves 1M for that model id, even after
switching away and back; another model id does not inherit it. Codex: under
$CODEX_HOME (default ~/.codex),
token_count events record input tokens and the model context window. Antigravity:
under $ANTIGRAVITY_APP_DATA_DIR (default ~/.gemini/antigravity-cli), PLANNER_RESPONSE
records count input + cache read + cache creation tokens. Any other runtime, or a
missing file, reports unknown with a reason.
The growth threshold is 15% of the model window, rounded down and clamped to
1-150,000 tokens. With no known window it stays at 150,000. A positive integer in
ODD_FLOW_CONTEXT_WINDOW overrides the runtime window.
Always exits 0: a measurement never blocks work.
"""

import argparse
import glob
import json
import os
import re
import sys

THRESHOLD_CAP = 150_000
CLAUDE_WINDOW = 200_000
CLAUDE_LONG_WINDOW = 1_000_000
CLAUDE_HINT = b'"assistant"'
CODEX_HINT = b'"token_count"'
ANTIGRAVITY_HINT = b'"PLANNER_RESPONSE"'
TRUTHY = ("1", "true", "yes", "on")
CLAUDE_ALWAYS_1M_RE = re.compile(r"(?:^|[./:])claude-(?:fable|mythos)-", re.IGNORECASE)
CLAUDE_VERSIONED_RE = re.compile(
    r"(?:^|[./:])claude-(opus|sonnet|haiku)-(\d{1,2})(?:-(\d{1,2})(?=$|[^0-9]))?(?=$|[^0-9])",
    re.IGNORECASE,
)
CLAUDE_NATIVE_1M_MIN = {
    "opus": (4, 7),
    "sonnet": (5, 0),
    "haiku": (5, 5),
}


def claude_model_is_1m(model):
    if not model:
        return False
    if "[1m]" in model.lower():
        return True
    if CLAUDE_ALWAYS_1M_RE.search(model):
        return True
    match = CLAUDE_VERSIONED_RE.search(model)
    if not match:
        return False
    family = match.group(1).lower()
    version = (int(match.group(2)), int(match.group(3) or 0))
    return version >= CLAUDE_NATIVE_1M_MIN[family]


def records(path, hint):
    """Yield parsed JSON object lines containing hint, streaming the whole file."""
    with open(path, "rb") as handle:
        for raw in handle:
            if hint not in raw:
                continue
            try:
                record = json.loads(raw.decode("utf-8", errors="replace"))
            except ValueError:
                continue
            if isinstance(record, dict):
                yield record


def claude(session_id):
    home = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(os.path.expanduser("~"), ".claude")
    matches = glob.glob(os.path.join(glob.escape(home), "projects", "*", glob.escape(session_id) + ".jsonl"))
    if not matches:
        return None, None, None, f"no transcript for session {session_id} under {home}/projects"
    tokens = baseline = None
    long_models = set()
    model = ""
    for record in records(max(matches, key=os.path.getmtime), CLAUDE_HINT):
        if record.get("type") != "assistant" or record.get("isSidechain"):
            continue
        message = record.get("message")
        if not isinstance(message, dict):
            continue
        # Error and interrupt replies carry model "<synthetic>" and zero usage: they say nothing about the context.
        msg_model = message.get("model")
        if msg_model == "<synthetic>":
            continue
        if isinstance(msg_model, str):
            model = msg_model
        usage = message.get("usage")
        if isinstance(usage, dict):
            reading = sum(int(usage.get(key) or 0) for key in
                          ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"))
            if reading > 0:
                tokens = reading
                baseline = reading if baseline is None else min(baseline, reading)
                if reading > CLAUDE_WINDOW:
                    long_models.add(model)
    if tokens is None:
        return None, None, None, "transcript has no usage yet"
    disable_1m = os.environ.get("CLAUDE_CODE_DISABLE_1M_CONTEXT", "").strip().lower() in TRUTHY
    # A reading over 200k by the current model proves 1M even when 1M detection is disabled.
    long_window = model in long_models or (not disable_1m and claude_model_is_1m(model))
    return tokens, baseline, CLAUDE_LONG_WINDOW if long_window else CLAUDE_WINDOW, None


def codex(thread_id):
    home = os.environ.get("CODEX_HOME") or os.path.join(os.path.expanduser("~"), ".codex")
    matches = glob.glob(os.path.join(glob.escape(home), "sessions", "**", f"rollout-*{glob.escape(thread_id)}.jsonl"),
                        recursive=True)
    if not matches:
        return None, None, None, f"no rollout for thread {thread_id} under {home}/sessions"
    tokens = baseline = window = None
    for record in records(max(matches, key=os.path.getmtime), CODEX_HINT):
        payload = record.get("payload")
        if not isinstance(payload, dict) or payload.get("type") != "token_count":
            continue
        info = payload.get("info")
        if not isinstance(info, dict):
            continue
        last = info.get("last_token_usage")
        if isinstance(last, dict) and "input_tokens" in last:
            reading = int(last["input_tokens"])
            if reading > 0:
                tokens = reading
                baseline = reading if baseline is None else min(baseline, reading)
                window = info.get("model_context_window") or window
    if tokens is None:
        return None, None, None, "rollout has no token_count yet"
    return tokens, baseline, window, None


def antigravity(conversation_id):
    if conversation_id in (".", "..") or any(char in conversation_id for char in "/\\\0"):
        return None, None, None, f"invalid conversation id {conversation_id!r}"
    home = (os.environ.get("ANTIGRAVITY_APP_DATA_DIR", "").strip()
            or os.path.join(os.path.expanduser("~"), ".gemini", "antigravity-cli"))
    path = os.path.join(home, "brain", conversation_id, ".system_generated", "logs", "transcript.jsonl")
    if not os.path.isfile(path):
        return None, None, None, f"no transcript for conversation {conversation_id} under {home}/brain"
    tokens = baseline = None
    # CHECKPOINT records carry pre-compaction counts; only model turns give the live context.
    for record in records(path, ANTIGRAVITY_HINT):
        if record.get("type") == "PLANNER_RESPONSE" and "input_tokens" in record:
            reading = sum(int(record.get(key) or 0) for key in
                          ("input_tokens", "cache_read_tokens", "cache_creation_tokens"))
            if reading > 0:
                tokens = reading
                baseline = reading if baseline is None else min(baseline, reading)
    if tokens is None:
        return None, None, None, "transcript has no usage yet"
    return tokens, baseline, None, None


def context_window(window=None, source="runtime"):
    """Return the effective window, its source, and the trigger threshold."""
    if type(window) is not int or window <= 0:
        window = None
    window_source = source if window is not None else None
    override_name = "ODD_FLOW_CONTEXT_WINDOW"
    raw = os.environ.get(override_name)
    if raw:
        try:
            override = int(raw) if raw.isascii() and raw.isdecimal() else 0
        except ValueError:
            override = 0
        if override > 0:
            window, window_source = override, override_name
        else:
            print(f"warning: ignoring {override_name}; expected a positive integer", file=sys.stderr)
    threshold = THRESHOLD_CAP if window is None else min(THRESHOLD_CAP, max(1, 15 * window // 100))
    return window, window_source, threshold


def profile_module():
    import runpy

    return runpy.run_path(os.path.join(os.path.dirname(__file__), "profile.py"))


def measure():
    _, session, agent = profile_module()["runtime_session"]()
    if agent == "claude":
        source, (tokens, baseline, window, reason) = "claude transcript", claude(session)
    elif agent == "codex":
        source, (tokens, baseline, window, reason) = "codex rollout", codex(session)
    elif agent == "antigravity":
        source, (tokens, baseline, window, reason) = "antigravity transcript", antigravity(session)
    else:
        source, tokens, baseline, window, reason = None, None, None, None, "no agent session id in the environment"
    window, window_source, threshold = context_window(window, "inferred" if agent == "claude" else "runtime")
    growth = None if tokens is None else tokens - baseline
    return {
        "tokens": tokens,
        "baseline": baseline,
        "growth": growth,
        "window": window,
        "threshold": threshold,
        "holds": None if growth is None else growth >= threshold,
        "source": source,
        "reason": reason,
        "window_source": window_source,
    }


def main(argv=None):
    profile_module()["configure_cli_output"]()
    parser = argparse.ArgumentParser(prog="context.py", description=__doc__.splitlines()[0])
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    try:
        result = measure()
    except Exception as exc:  # a measurement never blocks work
        window, window_source, threshold = context_window()
        result = {"tokens": None, "baseline": None, "growth": None, "window": window,
                  "threshold": threshold, "holds": None, "source": None,
                  "reason": f"measurement failed: {exc}", "window_source": window_source}
    if args.json:
        print(json.dumps(result))
    elif result["tokens"] is None:
        print(f"context: unknown ({result['reason']}); writer context trigger: judge it yourself")
    else:
        window = f" of {result['window']}" if result["window"] else ""
        verdict = "holds" if result["holds"] else "does not hold"
        print(f"context: {result['tokens']} tokens{window} ({result['source']}), "
              f"{result['growth']} above the session baseline of {result['baseline']}; "
              f"writer context trigger: {verdict} (growth threshold {result['threshold']})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
