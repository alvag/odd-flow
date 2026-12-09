#!/usr/bin/env bash
# Every hook entry point exits 0 with no output and no state when PI_CODING_AGENT=true or ODD_FLOW_DISABLE=1.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$scratch"' EXIT
python3 -I - "$root" "$scratch" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest

root, scratch = map(Path, sys.argv[1:])
sys.argv[1:] = []
scratch = scratch.resolve()
workspace = scratch / "repo"
profiles = scratch / "profiles"
data = scratch / "data"
for directory in (workspace, profiles, scratch / "home", scratch / "claude", scratch / "codex"):
    directory.mkdir()
(profiles / "profiles.json").write_text(json.dumps({
    "default": "fd",
    "profiles": {"fd": {}},
    "workflow": {"fd": {"orchestratorMode": "full-delegation"}},
}))
subprocess.run(["git", "init", "-q", str(workspace)], check=True)
base_env = {
    "PATH": os.environ["PATH"], "HOME": str(scratch / "home"), "TMPDIR": str(scratch),
    "ODD_FLOW_HOME": str(profiles), "CLAUDE_CONFIG_DIR": str(scratch / "claude"),
    "CODEX_HOME": str(scratch / "codex"), "CLAUDE_PLUGIN_DATA": str(data), "PLUGIN_DATA": str(data),
}
patch = "*** Begin Patch\n*** Add File: code.py\n+x\n*** End Patch\n"
RUNTIMES = {
    "claude": [],
    "codex": ["--runtime", "codex"],
    "antigravity": ["--runtime", "antigravity"],
}
PAYLOADS = {
    ("session-start", "claude"): {"source": "startup", "session_id": "s"},
    ("session-start", "codex"): {"source": "startup", "session_id": "s"},
    ("session-start", "antigravity"): {"source": "startup", "conversationId": "s"},
    ("prompt-submit", "claude"): {"session_id": "w", "prompt": "# Role: write"},
    ("prompt-submit", "codex"): {"session_id": "w", "prompt": "# Role: write"},
    ("prompt-submit", "antigravity"): {"conversationId": "w", "lastUserInput": "# Role: write", "invocationNum": 0},
    ("pre-tool-use", "claude"): {"session_id": "s", "tool_name": "Write", "cwd": str(workspace),
                                 "tool_input": {"file_path": "code.py"}},
    ("pre-tool-use", "codex"): {"session_id": "s", "tool_name": "apply_patch", "cwd": str(workspace),
                                "tool_input": {"command": patch}},
    ("pre-tool-use", "antigravity"): {"conversationId": "s", "cwd": str(workspace),
                                      "workspacePaths": [str(workspace)],
                                      "toolCall": {"id": "c", "name": "write_file", "args": {"Path": "code.py"}}},
}


def run(hook, runtime, **env):
    result = subprocess.run(
        [sys.executable, "-I", str(root / "scripts" / f"{hook}.py"), *RUNTIMES[runtime]],
        input=json.dumps(PAYLOADS[hook, runtime]), cwd=root, env=base_env | env,
        capture_output=True, text=True, timeout=20)
    assert result.returncode == 0, result
    return result


class OptOutCheck(unittest.TestCase):
    def test_opt_out_is_silent(self):
        for env in ({"PI_CODING_AGENT": "true"}, {"ODD_FLOW_DISABLE": "1"}):
            for hook, runtime in PAYLOADS:
                with self.subTest(hook=hook, runtime=runtime, env=env):
                    result = run(hook, runtime, **env)
                    self.assertEqual((result.stdout, result.stderr), ("", ""))
                    self.assertFalse(data.exists())

    def test_other_values_keep_hooks_active(self):
        for env in ({}, {"PI_CODING_AGENT": "false"}, {"ODD_FLOW_DISABLE": "0"}):
            for hook, runtime in PAYLOADS:
                with self.subTest(hook=hook, runtime=runtime, env=env):
                    result = run(hook, runtime, **env)
                    self.assertNotEqual(result.stdout, "")
                    if hook == "prompt-submit":
                        self.assertIn("dispatched worker", result.stdout)
                    if hook == "pre-tool-use":
                        self.assertIn("deny", result.stdout)


unittest.main(verbosity=1)
PY
