#!/usr/bin/env python3
"""Measure the current agent session's context size for the writer context trigger.

Claude Code: the session transcript under $CLAUDE_CONFIG_DIR (default ~/.claude)
records each reply's usage; the context is input + cache creation + cache read
tokens of the last main-thread reply. The window is inferred: 1M when the latest
main-thread model id carries [1m] or a main-thread reply in the tail exceeded
200k tokens, otherwise 200k. Codex: the session rollout under $CODEX_HOME
(default ~/.codex) records token_count events; the context is the last event's
input tokens. Antigravity: the conversation transcript under $ANTIGRAVITY_APP_DATA_DIR
(default ~/.gemini/antigravity-cli) records each model turn; the context is input +
cache read + cache creation tokens of the last PLANNER_RESPONSE. Any other runtime,
or a missing file, reports unknown with a reason.
The trigger threshold is 15% of the model window, rounded down and clamped to
1–150,000 tokens. With no known window it stays at 150,000. A positive integer in
ODD_FLOW_CONTEXT_WINDOW overrides the runtime window.
Always exits 0: a measurement never blocks work.
"""

import argparse
import glob
import json
import os
import sys

THRESHOLD_CAP = 150_000
CLAUDE_WINDOW = 200_000
CLAUDE_LONG_WINDOW = 1_000_000
TAIL_BYTES = 4 * 1024 * 1024


def tail_lines(path):
    """Last lines of a possibly large JSONL file, newest last."""
    with open(path, "rb") as handle:
        handle.seek(0, os.SEEK_END)
        size = handle.tell()
        handle.seek(max(0, size - TAIL_BYTES))
        data = handle.read().decode("utf-8", errors="replace")
    lines = data.splitlines()
    return lines[1:] if size > TAIL_BYTES else lines


def records(path):
    for line in tail_lines(path):
        try:
            record = json.loads(line)
        except ValueError:
            continue
        if isinstance(record, dict):
            yield record


def claude(session_id):
    home = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(os.path.expanduser("~"), ".claude")
    matches = glob.glob(os.path.join(glob.escape(home), "projects", "*", glob.escape(session_id) + ".jsonl"))
    if not matches:
        return None, None, f"no transcript for session {session_id} under {home}/projects"
    tokens = None
    peak = 0
    model = ""
    for record in records(max(matches, key=os.path.getmtime)):
        if record.get("type") != "assistant" or record.get("isSidechain"):
            continue
        message = record.get("message") or {}
        # Error and interrupt replies carry model "<synthetic>" and zero usage: they say nothing about the context.
        if message.get("model") == "<synthetic>":
            continue
        if isinstance(message.get("model"), str):
            model = message["model"]
        usage = message.get("usage")
        if isinstance(usage, dict):
            tokens = sum(int(usage.get(key) or 0) for key in
                         ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"))
            peak = max(peak, tokens)
    if tokens is None:
        return None, None, "transcript has no usage yet"
    # Plain model ids also run with the 1M window; only a peak past 200k reveals those sessions.
    long_window = "[1m]" in model.lower() or peak > CLAUDE_WINDOW
    return tokens, CLAUDE_LONG_WINDOW if long_window else CLAUDE_WINDOW, None


def codex(thread_id):
    home = os.environ.get("CODEX_HOME") or os.path.join(os.path.expanduser("~"), ".codex")
    matches = glob.glob(os.path.join(glob.escape(home), "sessions", "**", f"rollout-*{glob.escape(thread_id)}.jsonl"),
                        recursive=True)
    if not matches:
        return None, None, f"no rollout for thread {thread_id} under {home}/sessions"
    tokens = window = None
    for record in records(max(matches, key=os.path.getmtime)):
        payload = record.get("payload") or {}
        if payload.get("type") != "token_count":
            continue
        info = payload.get("info") or {}
        last = info.get("last_token_usage") or {}
        if "input_tokens" in last:
            tokens = int(last["input_tokens"])
            window = info.get("model_context_window") or window
    if tokens is None:
        return None, None, "rollout has no token_count yet"
    return tokens, window, None


def antigravity(conversation_id):
    if conversation_id in (".", "..") or any(char in conversation_id for char in "/\\\0"):
        return None, None, f"invalid conversation id {conversation_id!r}"
    home = (os.environ.get("ANTIGRAVITY_APP_DATA_DIR", "").strip()
            or os.path.join(os.path.expanduser("~"), ".gemini", "antigravity-cli"))
    path = os.path.join(home, "brain", conversation_id, ".system_generated", "logs", "transcript.jsonl")
    if not os.path.isfile(path):
        return None, None, f"no transcript for conversation {conversation_id} under {home}/brain"
    tokens = None
    # CHECKPOINT records carry pre-compaction counts; only model turns give the live context.
    for record in records(path):
        if record.get("type") == "PLANNER_RESPONSE" and "input_tokens" in record:
            tokens = sum(int(record.get(key) or 0) for key in
                         ("input_tokens", "cache_read_tokens", "cache_creation_tokens"))
    if tokens is None:
        return None, None, "transcript has no usage yet"
    return tokens, None, None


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
        source, (tokens, window, reason) = "claude transcript", claude(session)
    elif agent == "codex":
        source, (tokens, window, reason) = "codex rollout", codex(session)
    elif agent == "antigravity":
        source, (tokens, window, reason) = "antigravity transcript", antigravity(session)
    else:
        source, tokens, window, reason = None, None, None, "no agent session id in the environment"
    window, window_source, threshold = context_window(window, "inferred" if agent == "claude" else "runtime")
    return {
        "tokens": tokens,
        "window": window,
        "threshold": threshold,
        "holds": None if tokens is None else tokens >= threshold,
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
        result = {"tokens": None, "window": window, "threshold": threshold, "holds": None,
                  "source": None, "reason": f"measurement failed: {exc}", "window_source": window_source}
    if args.json:
        print(json.dumps(result))
    elif result["tokens"] is None:
        print(f"context: unknown ({result['reason']}); writer context trigger: judge it yourself")
    else:
        window = f" of {result['window']}" if result["window"] else ""
        verdict = "holds" if result["holds"] else "does not hold"
        print(f"context: {result['tokens']} tokens{window} ({result['source']}); "
              f"writer context trigger: {verdict} (threshold {result['threshold']})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
