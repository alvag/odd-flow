#!/usr/bin/env bash
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$scratch"' EXIT
python3 -I - "$root" "$scratch" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import time
import unittest

root, scratch = map(Path, sys.argv[1:])
sys.argv[1:] = []
profile = root / "skills/odd-flow/scripts/profile.py"
script = root / "scripts/session-start.py"
conversation = "agy-conversation-test"
env = {
    "PATH": os.environ["PATH"],
    "HOME": str(scratch),
    "ODD_FLOW_HOME": str(scratch / "profiles"),
    "CLAUDE_PLUGIN_ROOT": str(scratch / "wrong-claude-root"),
    "PLUGIN_ROOT": str(scratch / "wrong-codex-root"),
    "CLAUDE_CODE_SESSION_ID": "wrong-claude-session",
    "CODEX_THREAD_ID": "wrong-codex-session",
}
if os.name == "nt":
    env["SystemRoot"] = os.environ["SystemRoot"]


def set_session_mode(mode):
    subprocess.run(
        [sys.executable, "-I", str(profile), "session-mode", mode],
        env={k: v for k, v in env.items() if k in ("PATH", "HOME", "ODD_FLOW_HOME")}
        | {"ANTIGRAVITY_CONVERSATION_ID": conversation},
        check=True, capture_output=True,
    )


class AntigravityPluginCheck(unittest.TestCase):
    def run_hook(self, stdin, hook_env=env, cwd=root, script="session-start.py"):
        result = subprocess.run(
            [sys.executable, "-I", f"./scripts/{script}", "--runtime", "antigravity"],
            input=stdin, env=hook_env, cwd=cwd, check=True, capture_output=True, text=True, encoding="utf-8",
        )
        self.assertEqual(result.stderr, "")
        output = json.loads(result.stdout)
        self.assertEqual(set(output), {"injectSteps"})
        return output["injectSteps"]

    def message(self, steps):
        step, = steps
        self.assertEqual(set(step), {"systemMessage"})
        self.assertEqual(set(step["systemMessage"]), {"systemMessage"})
        return step["systemMessage"]["systemMessage"]

    def test_manifest_selects_default_skill(self):
        manifest = json.loads((root / ".antigravity-plugin/plugin.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["name"], "odd-flow")
        self.assertNotIn("skills", manifest)
        self.assertNotIn("hooks", manifest)
        self.assertTrue((root / "skills/odd-flow/SKILL.md").is_file())

    def test_three_native_hooks(self):
        # Antigravity's root hooks.json maps a hook name to per-event handlers: flat for
        # SessionStart and PreInvocation, grouped (matcher + hooks) for PreToolUse.
        config = json.loads((root / "hooks.json").read_text(encoding="utf-8"))
        spec, = config.values()
        self.assertEqual(set(spec), {"SessionStart", "PreInvocation", "PreToolUse"})
        commands = {
            "SessionStart": ("session-start.py", spec["SessionStart"]),
            "PreInvocation": ("prompt-submit.py", spec["PreInvocation"]),
        }
        group, = spec["PreToolUse"]
        self.assertEqual(set(group), {"matcher", "hooks"})
        commands["PreToolUse"] = ("pre-tool-use.py", group["hooks"])
        for event, (name, handlers) in commands.items():
            with self.subTest(event=event):
                hook, = handlers
                self.assertEqual(set(hook), {"type", "command"})
                self.assertEqual(hook["type"], "command")
                self.assertEqual(
                    shlex.split(hook["command"]),
                    ["python3", "-I", f"./scripts/{name}", "--runtime", "antigravity"],
                )
                self.assertNotIn("PLUGIN_ROOT", hook["command"])
                self.assertTrue((root / "scripts" / name).is_file())

    def test_conversation_id_beats_inherited_ids(self):
        set_session_mode("full-delegation")
        payload = json.dumps({"conversationId": conversation})
        text = self.message(self.run_hook(payload))
        core = root / "skills/odd-flow/assets/core-block-full-delegation.md"
        self.assertTrue(text.startswith(core.read_text(encoding="utf-8").strip()))
        self.assertIn("session key: ANTIGRAVITY_CONVERSATION_ID; agent: antigravity", text)
        self.assertIn("mode: full-delegation", text)
        self.assertNotIn("wrong-", text)

    def test_organic_mode(self):
        payload = json.dumps({"conversationId": "agy-organic"})
        text = self.message(self.run_hook(payload))
        core = root / "skills/odd-flow/assets/core-block.md"
        self.assertTrue(text.startswith(core.read_text(encoding="utf-8").strip()))
        self.assertIn("session key: ANTIGRAVITY_CONVERSATION_ID; agent: antigravity", text)

    def test_ignores_foreign_plugin_roots(self):
        text = self.message(self.run_hook(json.dumps({"conversationId": conversation})))
        self.assertNotIn("core block unavailable", text)

    def test_mode_switch_on_first_invocation_only(self):
        hook_env = dict(env, PLUGIN_DATA=str(scratch / "data"))

        def prompt(number):
            return self.run_hook(json.dumps({
                "conversationId": conversation, "invocationNum": number, "lastUserInput": "hello",
            }), hook_env, script="prompt-submit.py")

        set_session_mode("full-delegation")
        self.run_hook(json.dumps({"conversationId": conversation, "source": "startup"}), hook_env)
        self.assertEqual(prompt(0), [])
        self.assertEqual(prompt(0), [])
        set_session_mode("organic")
        self.assertEqual(prompt(1), [])
        self.assertEqual(
            self.message(prompt(0)),
            "odd-flow mode changed to organic (session (ANTIGRAVITY_CONVERSATION_ID)); "
            "the session-start full-delegation rules no longer apply. "
            "Rules: skills/odd-flow/references/mode-organic.md.",
        )
        self.assertEqual(prompt(0), [])

    def test_marked_worker_gets_worker_context_in_both_modes(self):
        hook_env = dict(env, PLUGIN_DATA=str(scratch / "worker-data"))
        session = "agy-marked-worker"
        worker_line = ("You are a dispatched worker. Follow your spec's role rules, "
                       "not the coordinator rules from session start.")
        reminder = "You are a dispatched worker. Re-read your spec and follow its role rules."
        for mode in ("organic", "full-delegation"):
            with self.subTest(mode=mode):
                mode_env = dict(hook_env, ODD_ORCHESTRATOR_MODE=mode)
                steps = self.run_hook(json.dumps({
                    "conversationId": session, "invocationNum": 0, "lastUserInput": "# Role: write",
                }), mode_env, script="prompt-submit.py")
                self.assertEqual(self.message(steps), worker_line)
                for source in ("resume", "compact"):
                    text = self.message(self.run_hook(
                        json.dumps({"conversationId": session, "source": source}), mode_env))
                    self.assertEqual(text, reminder)

    def test_first_prompt_worker_marker(self):
        tokens = scratch / "worker-tokens"
        if os.name == "nt":
            tokens.mkdir()
            system32 = Path(os.environ["SystemRoot"]) / "System32"

            def set_token_acl(*args):
                subprocess.run([str(system32 / "icacls.exe"), str(tokens), *args],
                               capture_output=True, timeout=10, check=True)

            whoami = subprocess.run(
                [str(system32 / "whoami.exe"), "/user", "/fo", "csv", "/nh"],
                capture_output=True, timeout=10, check=True,
            )
            current_sid = whoami.stdout.strip().split(b'","')[1].rstrip(b'"').decode("ascii")
            set_token_acl("/inheritance:r", "/grant:r", "*S-1-5-18:(OI)(CI)F",
                          "*S-1-5-32-544:(OI)(CI)F", f"*{current_sid}:(OI)(CI)F")
        else:
            tokens.mkdir(mode=0o700)
        hook_env = dict(env, ODD_FLOW_STATE_DIR=str(scratch), PLUGIN_DATA=str(scratch / "marker-data"),
                        ODD_ORCHESTRATOR_MODE="full-delegation")
        worker = ("You are a dispatched worker. Follow your spec's role rules, "
                  "not the coordinator rules from session start.")

        def issue(token, role="review", age_ms=0):
            record = tokens / hashlib.sha256(token.encode("ascii")).hexdigest()
            with os.fdopen(os.open(record, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as stream:
                json.dump({"role": role, "issuedAt": time.time_ns() // 1_000_000 - age_ms}, stream)
            return record

        def prompt(session, value):
            payload = json.dumps({"conversationId": session, "invocationNum": 0, "lastUserInput": value})
            steps = self.run_hook(payload, hook_env, script="prompt-submit.py")
            return self.message(steps) if steps else ""

        def marker_context(session, tail):
            return prompt(session, "Updated Orca dispatch\n" + tail)

        def parent(context):
            self.assertEqual(context, "")

        token = "1" * 32
        record = issue(token)
        with self.subTest(scenario="valid-token"):
            self.assertEqual(marker_context("trailing-worker", f"\n  ODD-Flow-Worker: ReViEw {token}  \n"),
                             worker)
        with self.subTest(scenario="consumed"):
            self.assertFalse(record.exists())
        with self.subTest(scenario="reused-token"):
            parent(marker_context("reused-token", f"odd-flow-worker: review {token}"))

        token = "b" * 32
        record = issue(token, "write")
        dispatch = f"You are working inside Orca, a multi-agent IDE.\n# Role: write\n\nodd-flow-worker: write {token}"
        for session in ("tokened-dispatch", "reused-tokened-dispatch"):
            with self.subTest(scenario=session):
                self.assertEqual(prompt(session, dispatch), worker)
                self.assertFalse(record.exists())

        with self.subTest(scenario="bare-marker"):
            parent(marker_context("bare-marker", "odd-flow-worker: review"))

        for session, digit, role, age_ms in (
            ("wrong-role", "2", "verify", 0),
            ("expired-token", "3", "review", 16 * 60_000),
            ("future-token", "4", "review", -120_000),
            ("malformed-token", "A", "review", 0),
            ("missing-record", "5", None, 0),
        ):
            with self.subTest(scenario=session):
                token = digit * 32
                if role is not None:
                    issue(token, role, age_ms)
                parent(marker_context(session, f"odd-flow-worker: review {token}"))

        for session, tag_id, digit in (
            ("quoted-worker", '"Brief_9-a"', "6"),
            ("unquoted-worker", "Brief_9-a", "7"),
            ("wrapped-parent", '"Brief_9-a"', None),
            ("double-closing-worker", '"Brief_9-a"', "8"),
        ):
            with self.subTest(scenario=session):
                closing = f"</pasted_content id={tag_id}>"
                value = f"<pasted_content id={tag_id}>\nTask text\n"
                if digit is not None:
                    token = digit * 32
                    issue(token)
                    value += f"odd-flow-worker: review {token}\n \t\n"
                value += closing
                if session == "double-closing-worker":
                    value += "\n" + closing
                context = marker_context(session, value)
                if session.endswith("-worker"):
                    self.assertEqual(context, worker)
                else:
                    parent(context)

        token = "9" * 32
        issue(token)
        with self.subTest(scenario="t3-wrapped"):
            self.assertEqual(prompt("t3-wrapped", (
                "<t3_code_instructions>\nUse the T3 tools.\n</t3_code_instructions>\n<user_request>\n"
                '[T3 Code: the agent in T3 thread "x" sent this message, not the user.]\n\n'
                f"# Role: review\n\nodd-flow-worker: review {token}\n\n## Task\n\nReview it.\n"
                "</user_request><runtime_info>\nmacOS\n</runtime_info>"
            )), worker)

        self.assertEqual(prompt("preamble", "You are working inside Orca, a multi-agent IDE.\nTask"), worker)
        self.assertEqual(prompt("first-line-role", "# Role: review\nTask"), worker)
        bare = "You are working inside Orca, a multi-agent IDE.\nDispatch data\n\n=== TASK ===\n"
        parent(prompt("dispatched-main", bare + "# odd-flow: main\nTask"))
        self.assertEqual(prompt("dispatched-role", bare + "# Role: review\nTask"), worker)

        token = "0" * 32
        record = issue(token)
        if os.name == "nt":
            set_token_acl("/grant", "*S-1-1-0:R")
        else:
            tokens.chmod(0o755)
        with self.subTest(scenario="loose-worker-tokens"):
            parent(marker_context("loose-worker-tokens", f"odd-flow-worker: review {token}"))
            self.assertTrue(record.is_file())

    def test_malformed_input_stays_valid(self):
        for stdin in ("not json", "", "[]", '{"conversationId": 7}'):
            with self.subTest(stdin=stdin):
                steps = self.run_hook(stdin)
                self.assertIsInstance(steps, list)
                for step in steps:
                    self.assertEqual(set(step), {"systemMessage"})

    def test_profile_failure_keeps_organic_fallback(self):
        broken = dict(env, ODD_FLOW_HOME=str(scratch / "missing" / "file"))
        (scratch / "missing").write_text("not a directory", encoding="utf-8")
        text = self.message(self.run_hook(json.dumps({"conversationId": conversation}), broken))
        self.assertIn("organic", text.lower())


unittest.main()
PY
