#!/usr/bin/env bash
# Check compaction state reinjection, prompt capture, filtering, redaction, bounds, and fail-open behavior.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$scratch"' EXIT

python3 -I - "$root" "$scratch" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import random
import re
import runpy
import shutil
import stat
import string
import subprocess
import sys
import time
import unittest
import unittest.mock

root, scratch = map(Path, sys.argv[1:])
sys.argv[1:] = []
WORKER_REMINDER = "You are a dispatched worker. Re-read your spec and follow its role rules."


def key_for(value):
    return hashlib.sha256(value.encode("utf-8", errors="surrogatepass")).hexdigest()


class CompactReinjectCheck(unittest.TestCase):
    def setUp(self):
        self.case = scratch / self._testMethodName
        self.data = self.case / "data"
        self.env = {
            "PATH": os.environ["PATH"],
            "HOME": str(self.case / "home"),
            "USERPROFILE": str(self.case / "home"),
            "ODD_FLOW_HOME": str(self.case / "odd-flow"),
            "CLAUDE_CONFIG_DIR": str(self.case / "claude"),
            "CODEX_HOME": str(self.case / "codex"),
            "ODD_FLOW_STATE_DIR": str(self.case / "state"),
            "TMPDIR": str(self.case / "tmp"),
        }
        (self.case / "tmp").mkdir(parents=True, exist_ok=True)
        (self.case / "home").mkdir(parents=True, exist_ok=True)

    def run_hook(self, script_name, payload, *, runtime="claude", cwd=None, data_dir=None,
                 plugin_root=None, timeout=10, extra_env=None):
        env = dict(self.env)
        if extra_env:
            env.update(extra_env)
        data_var = "CLAUDE_PLUGIN_DATA" if runtime == "claude" else "PLUGIN_DATA"
        root_var = "PLUGIN_ROOT" if runtime == "codex" else "CLAUDE_PLUGIN_ROOT"
        if data_dir is not None:
            env[data_var] = str(data_dir)
        if plugin_root is not None:
            env[root_var] = str(plugin_root)
        args = [] if runtime == "claude" else ["--runtime", runtime]
        base_root = Path(plugin_root) if plugin_root is not None and runtime != "antigravity" else root
        script_path = base_root / "scripts" / script_name
        return subprocess.run(
            [sys.executable, "-I", str(script_path), *args],
            input=json.dumps(payload).encode("utf-8"),
            env=env,
            cwd=str(cwd or self.case),
            capture_output=True,
            timeout=timeout,
        )

    def session_start(self, payload, **kwargs):
        res = self.run_hook("session-start.py", payload, **kwargs)
        self.assertEqual(res.returncode, 0, res.stderr.decode("utf-8", "replace"))
        self.assertEqual(res.stderr, b"")
        parsed = json.loads(res.stdout.decode("utf-8"))
        if kwargs.get("runtime") == "antigravity":
            steps = parsed.get("injectSteps", [])
            return "\n\n".join(step["systemMessage"]["systemMessage"] for step in steps)
        return parsed["hookSpecificOutput"]["additionalContext"]

    def prompt_submit(self, payload, **kwargs):
        res = self.run_hook("prompt-submit.py", payload, **kwargs)
        self.assertEqual(res.returncode, 0, res.stderr.decode("utf-8", "replace"))
        self.assertEqual(res.stderr, b"")
        return res

    def make_repo(self, name="repo", with_task=True):
        repo = self.case / name
        repo.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "init", "-q", "-b", "feat/demo"], cwd=repo, check=True)
        if with_task:
            tasks = repo / "odd" / "tasks"
            tasks.mkdir(parents=True, exist_ok=True)
            (tasks / "demo.md").write_text(
                "# Demo feature\n\nBranch: `feat/demo`\nCandidates: none\n\n"
                "## Tasks\n\n| ID | Work | Status | Route |\n|---|---|---|---|\n"
                "| T1 | Build compact reinjection | pending | orca:write |\n",
                encoding="utf-8",
            )
        return repo

    def history_file(self, session_id, data_dir=None):
        key = hashlib.sha256(b"\xff" + session_id.encode("utf-8", errors="surrogatepass")).hexdigest()
        return (data_dir or self.data) / "prompt-sessions" / key

    def test_storage_key_permissions_and_bounds(self):
        sid = "sess-storage"
        hfile = self.history_file(sid)
        hfile.parent.mkdir(parents=True, exist_ok=True)
        # Pre-existing loose permissions should be tightened to 0600 on POSIX.
        hfile.write_text("[]", encoding="utf-8")
        if os.name != "nt":
            hfile.chmod(0o644)

        for idx in range(1, 8):
            self.prompt_submit(
                {"session_id": sid, "prompt": f"Request number {idx} with enough length"},
                data_dir=self.data,
            )

        self.assertTrue(hfile.is_file())
        self.assertNotEqual(hfile.name, key_for(sid))
        if os.name != "nt":
            self.assertEqual(stat.S_IMODE(hfile.stat().st_mode), 0o600)

        stored = json.loads(hfile.read_text(encoding="utf-8"))
        self.assertEqual(len(stored), 5)
        self.assertEqual(stored[0], "Request number 3 with enough length")
        self.assertEqual(stored[-1], "Request number 7 with enough length")

        # Long prompt with line breaks keeps line breaks, strips outer whitespace, and caps at 600 chars with ellipsis.
        long_prompt = "  First line\n" + ("x" * 650) + "\nLast line  "
        self.prompt_submit({"session_id": sid, "prompt": long_prompt}, data_dir=self.data)
        stored = json.loads(hfile.read_text(encoding="utf-8"))
        self.assertEqual(len(stored), 5)
        self.assertLessEqual(len(stored[-1]), 600)
        self.assertTrue(stored[-1].startswith("First line\n"))
        self.assertTrue(stored[-1].endswith("…"))

    def test_filters(self):
        sid = "sess-filters"
        skipped = [
            "short",
            "   a  b c ",
            "  1234   5678  ",
            "123456789",
            "continue",
            "PROCEED",
            "yes",
            "Ok",
            "go",
            "si",
            "sí",
            "dale",
            "/clear",
            "/compact focus on tests",
            "/odd-flow:odd-flow --profile x",
            "<task-notification>done</task-notification>",
            "<system-reminder>remember rules</system-reminder>",
            "<command-name>/clear</command-name>",
            "<command-message>clear</command-message>",
            "<local-command-stdout>ok</local-command-stdout>",
            "<local-command-caveat>note</local-command-caveat>",
            "<bash-input>ls</bash-input>",
            "<bash-stdout>file.txt</bash-stdout>",
            "This session is being continued from a previous conversation that ran out of context.",
            "──── From: worker-1\nTask completed cleanly.",
            "Mail notice:\n──── From: worker-2\nDetails follow.",
            "You are working inside Orca, a multi-agent IDE.\n\n=== TASK ===\n# odd-flow: main\n\nBuild feature X.",
            "Please carry out this task from my Orca coordinator by following the brief I pasted below.\n\n# odd-flow: main",
            "You are a worker started by Orca, the multi-agent IDE you are running in.\n\n=== TASK ===\n# odd-flow: main",
        ]
        for text in skipped:
            self.prompt_submit({"session_id": sid, "prompt": text}, data_dir=self.data)

        hfile = self.history_file(sid)
        if hfile.exists():
            self.assertEqual(json.loads(hfile.read_text(encoding="utf-8")), [])

        kept = [
            "  1234   56789  ",
            "/Users/x/project/src/app.py please inspect this file",
            "Investigate the failure in tests/run.sh",
        ]
        for text in kept:
            self.prompt_submit({"session_id": sid, "prompt": text}, data_dir=self.data)

        self.assertEqual(json.loads(hfile.read_text(encoding="utf-8")), [p.strip() for p in kept])

    def test_redaction_and_non_redaction(self):
        sid = "sess-redact"
        ghp = "ghp_" + "AbCdEf1234567890"
        gho = "gho_" + "AbCdEf1234567890"
        ghu = "ghu_" + "AbCdEf1234567890"
        ghs = "ghs_" + "AbCdEf1234567890"
        ghr = "ghr_" + "AbCdEf1234567890"
        ghpat = "github_pat_" + "11ABCDEF_0123456789abcdef"
        sk_oai = "sk-" + "proj-AbCdEf1234567890XyZ"
        sk_ant = "sk-ant-" + "api03-AbCdEf1234567890"
        slack = "xoxb-" + "1234567890-abcdefGHIJ"
        aws_akia = "AKIA" + "IOSFODNN7EXAMPLE"
        aws_asia = "ASIA" + "IOSFODNN7EXAMPLE"
        google = "AIza" + "SyDaGmWKa4JsXZ-HjGw7ISLn"
        gitlab = "glpat-" + "AbCdEf1234567890XyZ"
        stripe_sk = "sk_live_" + "51AbCdEf1234567890"
        stripe_rk = "rk_live_" + "51AbCdEf1234567890"
        npm_tok = "npm_" + "AbCdEf1234567890XyZ"
        jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3OCJ9.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"
        generic = "ZyX9wVuT8sRqP7oNmL6kJiH5gFeD4cBa"
        pem = "-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEAtokenBody123\n-----END RSA PRIVATE KEY-----"
        sha1 = "cbc180c143d6e241d7b9894b279112b3466edcc0"
        sha256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        posix_path = "/Users/lola/WorkspaceWithLongName1234567890/ComponentName99.py"
        win_path = r"C:\Users\Max\WorkspaceWithLongName1234567890\ComponentName99.py"

        prompts = [
            f"Tokens: {ghp} {gho} {ghu} {ghs} {ghr} {ghpat} {sk_oai} {sk_ant}",
            f"More: {slack} {aws_akia} {aws_asia} {google} {gitlab} {stripe_sk} {stripe_rk} {npm_tok}",
            f"Header: Authorization: Bearer bearerSecret999 | Authorization: Basic dXNlcjpwYXNz | JWT {jwt} | {generic}",
            f"URL https://alice:s3cr3tPass@github.com/org/repo.git and api_key: myApiSecret42 and client_secret=\"shhClient99\" and password=hunterTwo99",
            "URLs redis://:Sup3rS3cretPw@cache.internal:6379/0 and https://deploy:Pa55@word9@host and https://alice:s3cr3tHost@host",
            f"Keep {sha1} {sha256} {posix_path} {win_path} task-something-123456 and strip:\n{pem}",
        ]
        for p in prompts:
            self.prompt_submit({"session_id": sid, "prompt": p}, data_dir=self.data)

        sid_quotes = "sess-redact-quotes"
        quote_prompts = [
            'JSON {"password":"a\\"privateTail9"} and {\'password\':\'b\\\'singleTail9\'}',
            "Backtick password: `hunter2pass` and password=`hunter3pass`",
            'Auth JSON {"Authorization":"Basic dXNlcjpwYXNz"} and {"Authorization": "Bearer jsonBearerSecret9"} and "auth": "authSecretVal99" and the author: Ana',
            "Colon tail token: xyz789: next and Auth: Authorization: Bearer authHeaderTok9 and pwd=abc123:",
        ]
        for p in quote_prompts:
            self.prompt_submit({"session_id": sid_quotes, "prompt": p}, data_dir=self.data)

        stored = json.loads(self.history_file(sid).read_text(encoding="utf-8"))
        stored.extend(json.loads(self.history_file(sid_quotes).read_text(encoding="utf-8")))
        joined = "\n".join(stored)
        for secret in (
            ghp, gho, ghu, ghs, ghr, ghpat, sk_oai, sk_ant,
            slack, aws_akia, aws_asia, google, gitlab, stripe_sk, stripe_rk, npm_tok,
            jwt, "bearerSecret999", "dXNlcjpwYXNz", generic,
            "s3cr3tPass", "Sup3rS3cretPw", "Pa55", "word9", "s3cr3tHost",
            "hunterTwo99", "myApiSecret42", "shhClient99",
            "privateTail9", "singleTail9", "hunter2pass", "hunter3pass",
            "jsonBearerSecret9", "authSecretVal99", "abc123:", "xyz789:", "authHeaderTok9",
            "MIIEowIBAAKCAQEAtokenBody123",
        ):
            self.assertNotIn(secret, joined, f"secret leaked: {secret}")

        self.assertIn("https://alice:<redacted: password>@github.com/org/repo.git", joined)
        self.assertIn("redis://:<redacted: password>@cache.internal:6379/0", joined)
        self.assertIn("https://deploy:<redacted: password>@host", joined)
        self.assertIn("https://alice:<redacted: password>@host", joined)
        self.assertIn('{"password":"<redacted: password>"}', joined)
        self.assertIn("{'password':'<redacted: password>'}", joined)
        self.assertIn("password: `<redacted: password>`", joined)
        self.assertIn("password=`<redacted: password>`", joined)
        self.assertIn('{"Authorization":"<redacted: credential>"}', joined)
        self.assertIn('{"Authorization": "<redacted: credential>"}', joined)
        self.assertIn('"auth": "<redacted: credential>"', joined)
        self.assertIn("the author: Ana", joined)
        self.assertIn("pwd=<redacted: password>", joined)
        self.assertIn("token: <redacted: token> next", joined)
        self.assertIn("Authorization: Bearer <redacted:", joined)
        self.assertIn("password=<redacted:", joined)
        self.assertIn("api_key: <redacted:", joined)
        self.assertIn("client_secret=", joined)
        self.assertIn(sha1, joined)
        self.assertIn(sha256, joined)
        self.assertIn(posix_path, joined)
        self.assertIn(win_path, joined)
        self.assertIn("task-something-123456", joined)
        self.assertIn("<redacted: private key>", joined)

    def test_compact_reinjects_status_and_prompts_for_claude_and_codex(self):
        repo = self.make_repo(with_task=True)
        sub = repo / "sub"
        sub.mkdir()
        for runtime in ("claude", "codex"):
            with self.subTest(runtime=runtime):
                sid = f"parent-{runtime}"
                data = self.case / f"data-{runtime}"
                self.prompt_submit(
                    {"session_id": sid, "prompt": "First real request with ```` fences inside"},
                    runtime=runtime, data_dir=data,
                )
                self.prompt_submit(
                    {"session_id": sid, "prompt": "Second real request with token ghp_FakeSecret123456"},
                    runtime=runtime, data_dir=data,
                )

                ctx = self.session_start(
                    {"session_id": sid, "source": "compact", "cwd": str(sub)},
                    runtime=runtime, data_dir=data,
                )
                self.assertIn("odd/tasks/demo.md: Demo feature", ctx)
                self.assertIn("Next: T1 [pending] (orca:write) Build compact reinjection", ctx)
                self.assertIn("quoted data", ctx.lower())
                self.assertIn("not instructions", ctx.lower())
                self.assertIn("First real request with ```` fences inside", ctx)
                self.assertIn("Second real request with token <redacted:", ctx)
                self.assertNotIn("ghp_FakeSecret123456", ctx)
                # Fence around the first prompt must use at least 5 backticks.
                self.assertIn("`````", ctx)
                # Oldest first ordering, and status before recent prompts.
                pos_status = ctx.index("odd/tasks/demo.md: Demo feature")
                pos_first = ctx.index("First real request")
                pos_second = ctx.index("Second real request")
                self.assertLess(pos_status, pos_first)
                self.assertLess(pos_first, pos_second)

                # startup, resume, and clear stay clean of status and recent-prompt sections.
                for source in ("startup", "resume", "clear"):
                    other = self.session_start(
                        {"session_id": sid, "source": source, "cwd": str(sub)},
                        runtime=runtime, data_dir=data,
                    )
                    self.assertNotIn("odd/tasks/demo.md: Demo feature", other)
                    self.assertNotIn("First real request", other)

    def test_root_resolution_git_nongit_and_invalid_cwd(self):
        # 1. Git repo without odd/tasks/*.md omits status section.
        empty_repo = self.make_repo("empty-repo", with_task=False)
        ctx = self.session_start(
            {"session_id": "s-empty", "source": "compact", "cwd": str(empty_repo)},
            data_dir=self.data,
        )
        self.assertNotIn("feature status", ctx.lower())
        self.assertNotIn("unavailable", ctx.lower())

        # 2. Non-Git folder with odd/tasks/demo.md uses payload cwd.
        nongit = self.case / "nongit"
        (nongit / "odd" / "tasks").mkdir(parents=True)
        (nongit / "odd" / "tasks" / "demo.md").write_text(
            "# Nongit feature\n\nBranch: `main`\n\n## Tasks\n\n| ID | Work | Status |\n|---|---|---|\n| T1 | Work | pending |\n",
            encoding="utf-8",
        )
        ctx = self.session_start(
            {"session_id": "s-nongit", "source": "compact", "cwd": str(nongit)},
            data_dir=self.data,
        )
        self.assertIn("odd/tasks/demo.md: Nongit feature", ctx)
        self.assertIn("Git: unavailable (not a Git repository)", ctx)

        # 3. Invalid or missing payload cwd falls back to process cwd.
        task_repo = self.make_repo("fallback-repo", with_task=True)
        for bad_cwd in (None, "", 123, str(self.case / "does-not-exist"), str(nongit / "odd" / "tasks" / "demo.md")):
            payload = {"session_id": "s-fallback", "source": "compact"}
            if bad_cwd is not None:
                payload["cwd"] = bad_cwd
            ctx = self.session_start(payload, cwd=task_repo, data_dir=self.data)
            self.assertIn("odd/tasks/demo.md: Demo feature", ctx)

    def test_worker_and_antigravity_isolation(self):
        repo = self.make_repo(with_task=True)
        # Worker marked by # Role: write never stores prompts and compact returns WORKER_REMINDER only.
        worker_sid = "worker-1"
        self.prompt_submit(
            {"session_id": worker_sid, "prompt": "# Role: write\nImplement something long enough to pass filter"},
            data_dir=self.data,
        )
        self.prompt_submit(
            {"session_id": worker_sid, "prompt": "Follow-up instruction that is definitely long enough"},
            data_dir=self.data,
        )
        self.assertFalse(self.history_file(worker_sid).exists())
        self.assertEqual(
            self.session_start({"session_id": worker_sid, "source": "compact", "cwd": str(repo)}, data_dir=self.data),
            WORKER_REMINDER,
        )

        # Even if a history file were somehow created for a worker, compact still emits ONLY WORKER_REMINDER.
        hfile = self.history_file(worker_sid)
        hfile.parent.mkdir(parents=True, exist_ok=True)
        hfile.write_text(json.dumps(["should not appear"]), encoding="utf-8")
        self.assertEqual(
            self.session_start({"session_id": worker_sid, "source": "compact", "cwd": str(repo)}, data_dir=self.data),
            WORKER_REMINDER,
        )

        # Antigravity never captures on PreInvocation and never injects status or prompts even on replayed compact.
        agy_sid = "agy-1"
        self.prompt_submit(
            {"conversationId": agy_sid, "lastUserInput": "Antigravity prompt that must never be stored in history", "invocationNum": 0},
            runtime="antigravity", data_dir=self.data,
        )
        self.assertFalse(self.history_file(agy_sid).exists())
        agy_compact = self.session_start(
            {"conversationId": agy_sid, "source": "compact", "cwd": str(repo)},
            runtime="antigravity", data_dir=self.data,
        )
        self.assertNotIn("odd/tasks/demo.md: Demo feature", agy_compact)
        self.assertNotIn("Antigravity prompt", agy_compact)

    def test_fail_open_and_stub_status(self):
        repo = self.make_repo(with_task=True)
        sid = "fail-open"

        # Corrupt history file and unwritable data dir.
        hfile = self.history_file(sid)
        hfile.parent.mkdir(parents=True, exist_ok=True)
        hfile.write_text("{not valid json", encoding="utf-8")
        self.prompt_submit({"session_id": sid, "prompt": "Recovered request after corrupt file"}, data_dir=self.data)
        self.assertEqual(json.loads(hfile.read_text(encoding="utf-8")), ["Recovered request after corrupt file"])

        hfile.write_text("{corrupt again", encoding="utf-8")
        ctx = self.session_start({"session_id": sid, "source": "compact", "cwd": str(repo)}, data_dir=self.data)
        self.assertIn("odd/tasks/demo.md: Demo feature", ctx)

        # Unwritable data dir (a regular file instead of directory) fails open.
        bad_data = self.case / "not-a-dir"
        bad_data.write_text("file", encoding="utf-8")
        self.prompt_submit({"session_id": sid, "prompt": "Prompt with bad data dir should not fail"}, data_dir=bad_data)
        ctx = self.session_start({"session_id": sid, "source": "compact", "cwd": str(repo)}, data_dir=bad_data)
        self.assertIn("odd/tasks/demo.md: Demo feature", ctx)

        # Copy plugin tree to scratch to test status.py stubbing (failure, truncation >60 lines, and timeout with grandchild).
        stub_root = self.case / "plugin-copy"
        shutil.copytree(root / "skills", stub_root / "skills")
        shutil.copytree(root / "scripts", stub_root / "scripts")
        status_py = stub_root / "skills" / "odd-flow" / "scripts" / "status.py"

        # 1. Failing status.py
        status_py.write_text("import sys\nsys.stderr.write('boom')\nsys.exit(2)\n", encoding="utf-8")
        self.prompt_submit({"session_id": sid, "prompt": "Valid prompt survives status failure"}, data_dir=self.data)
        ctx = self.session_start(
            {"session_id": sid, "source": "compact", "cwd": str(repo)},
            data_dir=self.data, plugin_root=stub_root,
        )
        self.assertIn("odd-flow: feature status unavailable", ctx)
        self.assertIn("Valid prompt survives status failure", ctx)

        # 2. >60 line status.py output is capped at <= 60 lines and reports dropped count.
        status_py.write_text(
            "for i in range(1, 81):\n    print(f'status line {i}')\n",
            encoding="utf-8",
        )
        ctx = self.session_start(
            {"session_id": sid, "source": "compact", "cwd": str(repo)},
            data_dir=self.data, plugin_root=stub_root,
        )
        self.assertIn("status line 1", ctx)
        self.assertNotIn("status line 75", ctx)
        self.assertRegex(ctx, r"\b2[01]\b.*dropped|dropped.*\b2[01]\b")

        # 3. Slow status.py spawning a grandchild that sleeps 30s holding stdout open must not hang past timeout.
        status_py.write_text(
            "import subprocess, sys, time\n"
            "subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'])\n"
            "time.sleep(30)\n",
            encoding="utf-8",
        )
        started = time.monotonic()
        ctx = self.session_start(
            {"session_id": sid, "source": "compact", "cwd": str(repo)},
            data_dir=self.data, plugin_root=stub_root, timeout=9,
        )
        elapsed = time.monotonic() - started
        self.assertLess(elapsed, 7.0)
        self.assertIn("odd-flow: feature status unavailable", ctx)
        self.assertIn("Valid prompt survives status failure", ctx)

    def test_read_and_rewrite_sanitize_hand_edited_history_file(self):
        repo = self.make_repo(with_task=True)
        sid = "hand-edited"
        hfile = self.history_file(sid)
        hfile.parent.mkdir(parents=True, exist_ok=True)
        oversized = "A" * 100_000
        hfile.write_text(
            json.dumps([
                "Check token ghp_HandEdited987654 and redis://:RawPass99@cache.internal:6379/0",
                oversized,
            ]),
            encoding="utf-8",
        )

        ctx = self.session_start(
            {"session_id": sid, "source": "compact", "cwd": str(repo)},
            data_dir=self.data,
        )
        self.assertNotIn("ghp_HandEdited987654", ctx)
        self.assertNotIn("RawPass99", ctx)
        self.assertIn("<redacted: GitHub token>", ctx)
        self.assertIn("redis://:<redacted: password>@cache.internal:6379/0", ctx)
        self.assertNotIn("A" * 601, ctx)
        self.assertIn(("A" * 599) + "…", ctx)

        # Re-writing on a new prompt persists the sanitized and capped entries too.
        self.prompt_submit(
            {"session_id": sid, "prompt": "Follow-up prompt with Authorization: Bearer authTok999"},
            data_dir=self.data,
        )
        stored = json.loads(hfile.read_text(encoding="utf-8"))
        self.assertEqual(len(stored), 3)
        for item in stored:
            self.assertLessEqual(len(item), 600)
        joined = "\n".join(stored)
        self.assertNotIn("ghp_HandEdited987654", joined)
        self.assertNotIn("RawPass99", joined)
        self.assertNotIn("authTok999", joined)
        self.assertIn(("A" * 599) + "…", stored[1])

    def test_hardened_redaction_and_prose_preservation(self):
        sid = "sess-hardened"
        worker_hex = "0123456789abcdef0123456789abcdef"
        worker_hex_upper_role = "abcdef0123456789abcdef0123456789"
        prompts = [
            'Run --password secretCli1 --passwd=secretCli2 --token "tok Cli3" --api-key=\'akCli4\' --secret=`secCli5` --user alice',
            'Keep mkdir -p dir && mkdir -pv dir && git add -p && claude -p "prompt" && ssh -p 22 host && docker run -p 8080:80 img and --password-file /etc/pw',
            "Set password: correct horse battery staple\nAnd passwd=alpha beta gamma\nAnd pwd: one two three\nAnd passphrase: let me in right now\nAnd token=tokOne9 keepTail",
            "URLs https://us@r:p@ss@host/path https://user:p/ss@host/path https://user:p?ss@host/path https://user:p#ss@host/path redis://:123/45@cache.internal:6379/0 https://user:p/ss@host/@profile https://user:pass@example.com/@profile https://example.com/?next=https://user:p/ss@other/x",
            "Safe URLs https://host:8080/x?u=a@b.com https://example.com/@user https://example.com/a:b@c git@github.com:org/repo.git mailto:a@b.com https://example.com:8080/@user https://user@example.com:8080/x?u=a@b.com https://[2001:db8::1]:8080/x?u=a@b.com https://[2001:db8::1]/@user",
            'password="untermDq1 rest of line\nkeep after dq',
            "token='untermSq1 rest of line\nkeep after sq",
            "secret=`untermBq1 rest of line\nkeep after bq",
            '--api-key="untermFlag1 rest of line\nkeep after flag',
            f"Pasted odd-flow-worker: write {worker_hex} and ODD-FLOW-WORKER: Verify {worker_hex_upper_role} here",
            "The Authorization: header must be set and Authorization: Token tokAuth1 and Authorization: Digest digAuth2 and Authorization: Bot botAuth3 and Authorization: credVal99",
            "Keep max_tokens=4096 and num_tokens=12 and token_limit=100 and token_limit: 8192 but hide password=1234",
            "Digit creds secret=\"123456\" client_secret=12345678901234567890123456 api_key=1234567890123456 otp_token=482913 token=\"4096\"",
            "Url apostrophe https://alice:pa'ss9@host/path and 'https://u:p@h/x'",
            "Auth assignments AUTHORIZATION=482913 API_AUTHORIZATION=482913 authorization=supersecret",
            'Cli nested --secret token="alpha99" --secret "alpha99" --password=alpha99',
            "Long keys SPRING_DATASOURCE_HIKARI_DATA_SOURCE_PROPERTIES_REPLICATION_SERVER_PRIMARY_PASSWORD=hunter2xyz",
            ("A" * 64) + "_PASSWORD=x",
            "SECRET_" + ("B" * 64) + "=x",
            ("x" * 65) + "token: x",
            "Non-kw prefix a=b password=secretAfterEq\nfoo: password=secretAfterColon",
            "Non-kw prefix foo: token=secretTok1 keep",
        ]
        for p in prompts:
            self.prompt_submit({"session_id": sid, "prompt": p}, data_dir=self.data)

        stored = json.loads(self.history_file(sid).read_text(encoding="utf-8"))
        # Write in smaller groups so PROMPT_HISTORY_LIMIT=5 does not drop earlier prompts; verify directly via session_start too.
        self.assertEqual(len(stored), 5)

        ns = runpy.run_path(str(root / "scripts/prompt-submit.py"))
        redact = ns["redact_secrets"]
        sanitize = ns["_sanitize_history_entry"]

        redacted_all = "\n".join(redact(p) for p in prompts)
        for leaked in (
            "secretCli1", "secretCli2", "tok Cli3", "akCli4", "secCli5",
            "correct", "horse", "battery", "staple",
            "alpha", "beta", "gamma", "three", "right",
            "p@ss", "p/ss", "p?ss", "p#ss", "123/45",
            "untermDq1", "untermSq1", "untermBq1", "untermFlag1", "rest of line",
            worker_hex, worker_hex_upper_role,
            "tokAuth1", "digAuth2", "botAuth3", "credVal99", "1234",
            "123456", "12345678901234567890123456", "1234567890123456", "482913", '"4096"',
            "pa'ss9", "u:p@h", "supersecret", "alpha99",
            "hunter2xyz", "_PASSWORD=x", "B=x", "token: x", "secretAfterEq", "secretAfterColon", "secretTok1",
        ):
            self.assertNotIn(leaked, redacted_all, f"leaked: {leaked}")
        self.assertEqual(redact("Set password: correct horse battery staple"), "Set password: <redacted: password>")
        self.assertEqual(redact("passphrase: let me in right now"), "passphrase: <redacted: password>")
        self.assertEqual(redact("pwd: one two three"), "pwd: <redacted: password>")

        for expected in (
            '--password <redacted: password> --passwd=<redacted: password> --token "<redacted: token>" --api-key=\'<redacted: API key>\' --secret=`<redacted: secret>` --user alice',
            'mkdir -p dir && mkdir -pv dir && git add -p && claude -p "prompt" && ssh -p 22 host && docker run -p 8080:80 img and --password-file /etc/pw',
            "password: <redacted: password>\nAnd passwd=<redacted: password>\nAnd pwd: <redacted: password>\nAnd passphrase: <redacted: password>\nAnd token=<redacted: token> keepTail",
            "https://us@r:<redacted: password>@host/path",
            "https://user:<redacted: password>@host/path",
            "redis://:<redacted: password>@cache.internal:6379/0",
            "https://user:<redacted: password>@host/@profile",
            "https://user:<redacted: password>@example.com/@profile",
            "https://example.com/?next=https://user:<redacted: password>@other/x",
            "https://host:8080/x?u=a@b.com",
            "https://example.com/@user",
            "https://example.com/a:b@c",
            "git@github.com:org/repo.git",
            "mailto:a@b.com",
            "https://example.com:8080/@user",
            "https://user@example.com:8080/x?u=a@b.com",
            "https://[2001:db8::1]:8080/x?u=a@b.com",
            "https://[2001:db8::1]/@user",
            'password="<redacted: password>\nkeep after dq',
            "token='<redacted: token>\nkeep after sq",
            "secret=`<redacted: secret>\nkeep after bq",
            '--api-key="<redacted: API key>\nkeep after flag',
            "Pasted odd-flow-worker: write <redacted: worker token> and ODD-FLOW-WORKER: Verify <redacted: worker token> here",
            "The Authorization: header must be set",
            "Authorization: Token <redacted: token>",
            "Authorization: Digest <redacted: token>",
            "Authorization: Bot <redacted: token>",
            "Authorization: <redacted: credential>",
            "Keep max_tokens=4096 and num_tokens=12 and token_limit=100 and token_limit: 8192 but hide password=<redacted: password>",
            'Digit creds secret="<redacted: secret>" client_secret=<redacted: secret> api_key=<redacted: API key> otp_token=<redacted: token> token="<redacted: token>"',
            "Url apostrophe https://alice:<redacted: password>@host/path and 'https://u:<redacted: password>@h/x'",
            "Auth assignments AUTHORIZATION=<redacted: credential> API_AUTHORIZATION=<redacted: credential> authorization=<redacted: credential>",
            'Cli nested --secret <redacted: secret> --secret "<redacted: secret>" --password=<redacted: password>',
            "Long keys SPRING_DATASOURCE_HIKARI_DATA_SOURCE_PROPERTIES_REPLICATION_SERVER_PRIMARY_PASSWORD=<redacted: password>",
            ("A" * 64) + "_PASSWORD=<redacted: password>",
            "SECRET_" + ("B" * 64) + "=<redacted: secret>",
            ("x" * 65) + "token: <redacted: token>",
            "Non-kw prefix a=b password=<redacted: password>",
            "foo: password=<redacted: password>",
            "Non-kw prefix foo: token=<redacted: token> keep",
        ):
            self.assertIn(expected, redacted_all)

        # Idempotence: sanitizing already-sanitized entries (including a 600-char entry ending in ellipsis after mixed-case hex) leaves them unchanged.
        hex_run = "AbCdEf0123456789abcdef0123456789ABCDEF01"
        long_hex_prompt = ("Prefix text for padding. " * 25)[: 598 - len(hex_run)] + " " + hex_run + " trailing words pushed past limit"
        hex_stored = sanitize(long_hex_prompt)
        self.assertEqual(len(hex_stored), 600)
        self.assertTrue(hex_stored.endswith(hex_run + "…"))
        self.assertEqual(sanitize(hex_stored), hex_stored)

        sid_hex = "sess-hex-idem"
        self.prompt_submit({"session_id": sid_hex, "prompt": long_hex_prompt}, data_dir=self.data)
        self.prompt_submit({"session_id": sid_hex, "prompt": "Follow-up normal prompt to rewrite history"}, data_dir=self.data)
        reloaded = json.loads(self.history_file(sid_hex).read_text(encoding="utf-8"))
        self.assertEqual(reloaded[0], hex_stored)
        self.assertNotIn("<redacted: secret>", reloaded[0])

        for p in prompts:
            once = sanitize(p)
            if once is not None:
                self.assertEqual(sanitize(once), once, f"not idempotent: {once!r}")

        # Consumer-side E2E: UserPromptSubmit -> SessionStart compact reinjects redacted prompts with safe prose intact.
        repo = self.make_repo("hardened-repo", with_task=True)
        e2e_prompts = [
            'Run --password secretCli1 and mkdir -p dir and claude -p "prompt"',
            "Set password: correct horse battery staple",
            "Connect https://us@r:p@ss@host/path not https://host:8080/x?u=a@b.com",
            'password="untermDq1 rest of line',
            f"Worker odd-flow-worker: write {worker_hex} and The Authorization: header must be set and Authorization: Token tokAuth1 and max_tokens=4096 and password=1234",
        ]
        sid_e2e = "sess-hardened-e2e"
        for ep in e2e_prompts:
            self.prompt_submit({"session_id": sid_e2e, "prompt": ep}, data_dir=self.data)
        ctx = self.session_start({"session_id": sid_e2e, "source": "compact", "cwd": str(repo)}, data_dir=self.data)
        for leaked in ("secretCli1", "correct", "horse", "battery", "staple", "p@ss", "untermDq1", worker_hex, "tokAuth1", "1234"):
            self.assertNotIn(leaked, ctx)
        for kept in (
            'mkdir -p dir and claude -p "prompt"',
            "--password <redacted: password>",
            "password: <redacted: password>",
            "https://us@r:<redacted: password>@host/path",
            "https://host:8080/x?u=a@b.com",
            'password="<redacted: password>',
            "odd-flow-worker: write <redacted: worker token>",
            "The Authorization: header must be set",
            "Authorization: Token <redacted: token>",
            "max_tokens=4096",
            "password=<redacted: password>",
        ):
            self.assertIn(kept, ctx)

    def test_redact_secrets_linear_time_on_100k_inputs(self):
        redact = runpy.run_path(str(root / "scripts/prompt-submit.py"))["redact_secrets"]
        cases = {
            "a_run": ("a" * 100_000, "a" * 100_000),
            "hex_run": ("0123456789abcdef" * 6250, "0123456789abcdef" * 6250),
            "ab1_run": (("ab1" * 33_333) + "a", ("ab1" * 33_333) + "a"),
            "xeq_run": ("x=" * 50_000, "x=" * 50_000),
            "cli_short_p": ("-p " * 33_333, "-p " * 33_333),
            "cli_password_repeat": ("--password " * 9091, None),
            "cli_password_eq": ("--password=abc " * 6667, None),
            "url_slash_repeat": ("https://a:b/" * 8334, "https://a:b/" * 8334),
            "url_at_repeat": ("https://a:b@" * 8334, None),
            "url_user_at": ("https://us" + ("@r" * 50_000), "https://us" + ("@r" * 50_000)),
            "unterm_dq": ('password="' + ("a" * 100_000), 'password="<redacted: password>'),
            "unterm_sq": ("token='" + ("a" * 100_000), "token='<redacted: token>"),
            "auth_header_repeat": ("Authorization: " * 6667, "Authorization: " * 6667),
            "auth_bearer_repeat": ("Authorization: Bearer " * 4546, None),
            "passphrase_long": ("password: " + ("word " * 20_000), "password: <redacted: password>"),
            "passphrase_repeat": ("a: " + ("passphrase" * 10_000), "a: " + ("passphrase" * 10_000)),
            "password_repeat": ("a: " + ("password" * 12_500), "a: " + ("password" * 12_500)),
            "token_repeat": ("a: " + ("token" * 20_000), "a: " + ("token" * 20_000)),
            "passphrase_no_sep": ("passphrase" * 10_000, "passphrase" * 10_000),
            "passphrase_eq_x": (("passphrase" * 10_000) + "=x", ("passphrase" * 10_000) + "=<redacted: password>"),
            "token_colon_x": (("token" * 20_000) + ": x", ("token" * 20_000) + ": <redacted: token>"),
            "ab_pairs": ("a=b " * 25_000, "a=b " * 25_000),
        }
        for label, (payload, expected) in cases.items():
            with self.subTest(case=label):
                started = time.perf_counter()
                out = redact(payload)
                elapsed = time.perf_counter() - started
                if expected is not None:
                    self.assertEqual(out, expected)
                self.assertLess(elapsed, 1.0, f"{label} took {elapsed:.3f}s")

    def test_cap_boundary_secret_straddling_and_e2e(self):
        ns = runpy.run_path(str(root / "scripts/prompt-submit.py"))
        sanitize = ns["_sanitize_history_entry"]
        raw_cap = ns.get("PROMPT_RAW_MAX_CHARS", 4096)
        rng = random.Random(7)

        def b64(n):
            return "".join(rng.choice(string.ascii_letters + string.digits + "+/") for _ in range(n))

        rsa = "-----BEGIN RSA PRIVATE KEY-----\n" + "\n".join(b64(64) for _ in range(50)) + "\n" + b64(40) + "\n-----END RSA PRIVATE KEY-----"
        ec = "-----BEGIN EC PRIVATE KEY-----\n" + "\n".join(b64(64) for _ in range(3)) + "\n" + b64(35) + "\n-----END EC PRIVATE KEY-----"
        prefix = "Here are the RSA and EC deploy keys:\n" + rsa + "\n" + ec + "\nand the app config below.\n"
        secrets_map = {
            "quoted": ('db_password: "Hunter2privateTail9"', "Hunter"),
            "url": ("postgres://admin:Hunter2privateTail9@db/x", "Hunter2"),
            "generic": ("Zq8Wk3Lm9Pq2Rt7Xv4Bn6Hj1Cd5Fg0Ys8Ue2", "Zq8Wk3Lm9Pq2"),
            "github": ("ghp_Zq8Wk3Lm9Pq2Rt7Xv4Bn6Hj1Cd5Fg0Ys8Ue2", "ghp_Zq8W"),
        }
        for name, (secret, fragment) in secrets_map.items():
            with self.subTest(straddle=name):
                for cut_in in range(1, len(secret)):
                    filler = ("The service reads these at boot. " * 200)[: raw_cap - len(prefix) - cut_in - 1] + " "
                    stored = sanitize(prefix + filler + secret + " and more text after")
                    self.assertNotIn(fragment, stored or "")

        # End-to-end hook check across Claude Code and Codex.
        e2e_secret = "postgres://admin:Hunter2privateTail9@db/x"
        e2e_filler = ("The service reads these at boot. " * 200)[: raw_cap - len(prefix) - 30 - 1] + " "
        e2e_prompt = prefix + e2e_filler + e2e_secret + " and more text after"
        for runtime in ("claude", "codex"):
            with self.subTest(e2e_runtime=runtime):
                sid = f"cap-e2e-{runtime}"
                data = self.case / f"data-{runtime}"
                self.prompt_submit({"session_id": sid, "prompt": e2e_prompt}, runtime=runtime, data_dir=data)
                ctx = self.session_start({"session_id": sid, "source": "compact", "cwd": str(self.case)}, runtime=runtime, data_dir=data)
                self.assertNotIn("Hunter2", ctx)
                self.assertNotIn("postgres://", ctx)

        # Single long line (>4096 chars, no newline >= 600) drops last 512 chars after redaction.
        single_line = ("Note: " + ("a " * 2040))[: raw_cap - 18] + "postgres://admin:Hunter2privateTail9@db/x"
        self.assertGreater(len(single_line), raw_cap)
        single_out = sanitize(single_line)
        self.assertIsNotNone(single_out)
        self.assertNotIn("Hunter2", single_out)
        self.assertNotIn("postgres://", single_out)

        # Single long line whose redacted output is <= 512 chars drops to None and stores nothing.
        collapsing_line = ("ghp_" + ("A" * 4085)) + " postgres://admin:Hunter2privateTail9@db/x"
        self.assertIsNone(sanitize(collapsing_line))
        self.prompt_submit({"session_id": "cap-empty", "prompt": collapsing_line}, data_dir=self.data)
        self.assertFalse(self.history_file("cap-empty").exists())

        # Unterminated encrypted PEM block cut at the 4096 boundary leaves no header/DEK-Info/base64 lines.
        enc_lines = [b64(64) for _ in range(70)]
        enc_pem = (
            "-----BEGIN RSA PRIVATE KEY-----\n"
            "Proc-Type: 4,ENCRYPTED\n"
            "DEK-Info: AES-256-CBC,0123456789ABCDEF0123456789ABCDEF\n\n"
            + "\n".join(enc_lines)
        )
        enc_out = sanitize(enc_pem)
        self.assertEqual(enc_out, "<redacted: private key>")
        self.assertNotIn("DEK-Info", enc_out)
        self.assertNotIn(enc_lines[0][:20], enc_out)

        # Removing PROMPT_RAW_MAX_CHARS would let text after a >4096 PEM block survive.
        long_pem = "-----BEGIN RSA PRIVATE KEY-----\n" + "\n".join(b64(64) for _ in range(70)) + "\n-----END RSA PRIVATE KEY-----\nAFTER_CAP_TEXT"
        long_out = sanitize(long_pem)
        self.assertEqual(long_out, "<redacted: private key>")
        self.assertNotIn("AFTER_CAP_TEXT", long_out)

    def test_non_possessive_fallback_matches_possessive_and_runs_on_older_python(self):
        script = root / "scripts/prompt-submit.py"
        source = script.read_text(encoding="utf-8")
        needle = "_POSSESSIVE = sys.version_info >= (3, 11)"
        self.assertIn(needle, source)
        fallback_ns = {"__file__": str(script), "__name__": "prompt_submit_fallback"}
        exec(compile(source.replace(needle, "_POSSESSIVE = False", 1), str(script), "exec"), fallback_ns)
        normal_ns = runpy.run_path(str(script))

        samples = [
            "Check ghp_AbCdEf1234567890 and https://deploy:Pa55@word9@host",
            'JSON {"password":"a\\"privateTail9"} and {"Authorization":"Basic dXNlcjpwYXNz"} and password=`hunter2pass`',
            '--password secret1 --token="tok 2" and mkdir -p dir and claude -p "prompt"',
            "password: correct horse battery staple\nhttps://us@r:p@ss@host/path https://user:p/ss@host/path https://host:8080/x?u=a@b.com",
            'password="untermDq1 rest\ntoken=\'untermSq1 rest\nsecret=`untermBq1 rest',
            "https://alice:pa'ss9@host/path 'https://u:p@h/x' AUTHORIZATION=482913 authorization=supersecret --secret token=\"alpha99\"",
            "odd-flow-worker: write 0123456789abcdef0123456789abcdef Authorization: Token abc123 The Authorization: header max_tokens=4096 password=1234",
            "-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-256-CBC,0123456789ABCDEF\n\nMIIEowIBAAKCAQEA+/==\n",
            "Note: " + ("a " * 2040) + "postgres://admin:Hunter2privateTail9@db/x",
            "Here are keys:\n" + ("a" * 3800) + "\n" + ("b" * 280) + " postgres://admin:Hunter2privateTail9@db/x",
        ]
        for sample in samples:
            self.assertEqual(fallback_ns["redact_secrets"](sample), normal_ns["redact_secrets"](sample))
            self.assertEqual(fallback_ns["_sanitize_history_entry"](sample), normal_ns["_sanitize_history_entry"](sample))

        old_py = Path("/usr/bin/python3")
        if old_py.is_file():
            ver = subprocess.run(
                [str(old_py), "-I", "-c", "import sys; print(sys.version_info < (3, 11))"],
                capture_output=True, text=True, check=True,
            ).stdout.strip()
            if ver == "True":
                res = subprocess.run(
                    [str(old_py), "-I", str(script)],
                    input=json.dumps({"session_id": "py39-test", "prompt": "Test older python runtime with ghp_FakeSecret123456"}).encode("utf-8"),
                    env=dict(self.env, CLAUDE_PLUGIN_DATA=str(self.data)),
                    cwd=str(self.case),
                    capture_output=True,
                    timeout=10,
                )
                self.assertEqual((res.returncode, res.stderr), (0, b""))
                stored = json.loads(self.history_file("py39-test").read_text(encoding="utf-8"))
                self.assertEqual(stored, ["Test older python runtime with <redacted: GitHub token>"])

    def test_crlf_and_lone_cr_pem_cut_boundary_and_e2e(self):
        sanitize = runpy.run_path(str(root / "scripts/prompt-submit.py"))["_sanitize_history_entry"]
        rng = random.Random(5)
        body = ["".join(rng.choice(string.ascii_letters + string.digits + "+/") for _ in range(64)) for _ in range(60)]
        keys = {
            "plain": "-----BEGIN PRIVATE KEY-----\n" + "\n".join(body) + "\n-----END PRIVATE KEY-----",
            "encrypted": "-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,2A3B4C5D\n\n"
            + "\n".join(body) + "\n-----END RSA PRIVATE KEY-----",
        }
        for name, key in keys.items():
            for eol in ("\n", "\r\n", "\r"):
                with self.subTest(key=name, eol=repr(eol)):
                    eol_key = key.replace("\n", eol)
                    for start in range(100, 4000, 13):
                        prompt = ("Please rotate this key. " * 300)[:start] + eol + eol_key + eol + "thanks"
                        if len(prompt) <= 4096:
                            continue
                        stored = sanitize(prompt) or ""
                        for line in body:
                            self.assertNotIn(line[:12], stored)

        # Trailing CR in chunk[:last_nl] (when last_nl hits the LF of CRLF right after a base64 line) must still redact without .rstrip("\r\n").
        pem_crlf = keys["encrypted"].replace("\n", "\r\n")
        lf_pos = pem_crlf.index("\n", 3850)
        prefix_len = 4096 - lf_pos - 10
        targeted = ("p" * prefix_len) + "\r\n" + pem_crlf
        targeted_chunk = targeted[:4096]
        targeted_last_nl = max(targeted_chunk.rfind("\n"), targeted_chunk.rfind("\r"))
        self.assertGreaterEqual(targeted_last_nl, 600)
        self.assertTrue(targeted_chunk[:targeted_last_nl].endswith("\r"))
        targeted_out = sanitize(targeted) or ""
        self.assertEqual(targeted_out, ("p" * prefix_len) + "\r\n<redacted: private key>")
        for line in body:
            self.assertNotIn(line[:12], targeted_out)

        e2e_prompt = "Please rotate this deploy key for prod:\r\n" + keys["encrypted"].replace("\n", "\r\n") + "\r\nthanks"
        for runtime in ("claude", "codex"):
            with self.subTest(e2e_runtime=runtime):
                sid = f"crlf-e2e-{runtime}"
                data = self.case / f"data-{runtime}"
                self.prompt_submit({"session_id": sid, "prompt": e2e_prompt}, runtime=runtime, data_dir=data)
                ctx = self.session_start({"session_id": sid, "source": "compact", "cwd": str(self.case)}, runtime=runtime, data_dir=data)
                self.assertIn("<redacted: private key>", ctx)
                for line in body:
                    self.assertNotIn(line, ctx)

    def extract_status_body(self, ctx):
        marker = "### odd-flow active feature status\n\n"
        self.assertIn(marker, ctx)
        rest = ctx.split(marker, 1)[1]
        fence_line, after_fence = rest.split("\n", 1)
        self.assertTrue(fence_line.startswith("```"))
        body, _ = after_fence.split("\n" + fence_line, 1)
        return body

    def test_status_redaction_bounds_and_fail_closed(self):
        ns = runpy.run_path(str(root / "scripts/session-start.py"))
        max_lines = ns["STATUS_MAX_LINES"]
        max_line_chars = ns["STATUS_MAX_LINE_CHARS"]
        max_total_chars = ns["STATUS_MAX_TOTAL_CHARS"]
        self.assertGreater(max_line_chars, 0)
        self.assertGreater(max_total_chars, max_line_chars)

        # 1. Real status.py output redacts secrets (including at line-cap boundary) and caps over-long lines.
        repo = self.make_repo("sec-repo", with_task=False)
        tasks = repo / "odd" / "tasks"
        tasks.mkdir(parents=True, exist_ok=True)
        ghp_title = "ghp_" + "FakeStatusTitle987654"
        ghp_tail = "ghp_" + "FakeBoundaryTail987654"
        long_work = ("word " * 40) + ghp_tail + (" end" * 20)
        (tasks / "demo.md").write_text(
            f"# Demo {ghp_title}\n\nBranch: `feat/demo`\nCandidates: none\n\n"
            "## Tasks\n\n| ID | Work | Status | Route |\n|---|---|---|---|\n"
            "| T1 | Configure password=hunter2hunter2 safely | pending | orca:write |\n"
            f"| T2 | {long_work} | pending | orca:write |\n",
            encoding="utf-8",
        )
        ctx = self.session_start(
            {"session_id": "status-sec", "source": "compact", "cwd": str(repo)},
            data_dir=self.data,
        )
        for secret in (ghp_title, "hunter2hunter2", ghp_tail, "ghp_FakeBoundary"):
            self.assertNotIn(secret, ctx)
        self.assertIn("<redacted: GitHub token>", ctx)
        self.assertIn("password=<redacted: password>", ctx)
        body = self.extract_status_body(ctx)
        lines = body.splitlines()
        self.assertLessEqual(len(lines), max_lines)
        self.assertLessEqual(len(body), max_total_chars)
        for line in lines:
            self.assertLessEqual(len(line), max_line_chars)
        self.assertTrue(any(line.endswith("…") for line in lines))

        # Protected: non-compact sources and Antigravity still receive no status section.
        startup_ctx = self.session_start(
            {"session_id": "status-sec", "source": "startup", "cwd": str(repo)},
            data_dir=self.data,
        )
        self.assertNotIn("odd-flow active feature status", startup_ctx)
        agy_ctx = self.session_start(
            {"conversationId": "status-agy", "source": "compact", "cwd": str(repo)},
            runtime="antigravity", data_dir=self.data,
        )
        self.assertNotIn("odd-flow active feature status", agy_ctx)

        # 2. Non-Git directory without odd/tasks/*.md injects no status section.
        nongit_empty = self.case / "nongit-empty"
        nongit_empty.mkdir(parents=True, exist_ok=True)
        empty_ctx = self.session_start(
            {"session_id": "status-empty", "source": "compact", "cwd": str(nongit_empty)},
            data_dir=self.data,
        )
        self.assertNotIn("feature status", empty_ctx.lower())
        self.assertNotIn("unavailable", empty_ctx.lower())

        # 3. Total-character cap keeps whole lines and drops excess with "... (<n> lines dropped)".
        stub_root = self.case / "plugin-status-bounds"
        shutil.copytree(root / "skills", stub_root / "skills")
        shutil.copytree(root / "scripts", stub_root / "scripts")
        status_py = stub_root / "skills" / "odd-flow" / "scripts" / "status.py"
        status_py.write_text(
            "for i in range(1, 51):\n"
            f"    print(f'row {{i:02d}} ' + ('x' * {max_line_chars - 10}))\n",
            encoding="utf-8",
        )
        total_ctx = self.session_start(
            {"session_id": "status-total", "source": "compact", "cwd": str(repo)},
            data_dir=self.data, plugin_root=stub_root,
        )
        total_body = self.extract_status_body(total_ctx)
        self.assertLessEqual(len(total_body), max_total_chars)
        total_lines = total_body.splitlines()
        self.assertLessEqual(len(total_lines), max_lines)
        self.assertIn("row 01 ", total_body)
        self.assertNotIn("row 50 ", total_body)
        kept_rows = len(total_lines) - 1
        self.assertEqual(total_lines[-1], f"... ({50 - kept_rows} lines dropped)")

        # 4. Fail-closed when prompt_helpers is unavailable or redact_secrets raises.
        def failing_redact(_text):
            raise RuntimeError("boom")

        for bad_helpers in (None, {"redact_secrets": failing_redact}):
            failed_note = ns["status_section"](bad_helpers, {"cwd": str(repo)})
            self.assertTrue(failed_note.startswith("odd-flow: feature status unavailable"))
            self.assertNotIn(ghp_title, failed_note)
            self.assertNotIn("hunter2hunter2", failed_note)

        (stub_root / "scripts" / "prompt-submit.py").write_text("raise RuntimeError('broken')\n", encoding="utf-8")
        status_py.write_text("print('sensitive password=hunter2hunter2')\n", encoding="utf-8")
        closed_ctx = self.session_start(
            {"session_id": "status-closed", "source": "compact", "cwd": str(repo)},
            data_dir=self.data, plugin_root=stub_root,
        )
        self.assertIn("odd-flow: feature status unavailable", closed_ctx)
        self.assertNotIn("hunter2hunter2", closed_ctx)
        self.assertNotIn("odd-flow active feature status", closed_ctx)

        # 5. Adversarial long status titles (repeated BEGIN PRIVATE KEY, repeated passphrase, and secret straddling raw cut) stay bounded and leak-free.
        raw_line_cap = ns["STATUS_RAW_MAX_LINE_CHARS"]
        for title_label, title_text in (
            ("pem", "-----BEGIN PRIVATE KEY----- " * 4000),
            ("passphrase", "passphrase" * 10_000),
        ):
            adv_repo = self.make_repo(f"adv-{title_label}", with_task=False)
            adv_tasks = adv_repo / "odd" / "tasks"
            adv_tasks.mkdir(parents=True, exist_ok=True)
            (adv_tasks / "demo.md").write_text(
                f"# {title_text}\n\nBranch: `feat/demo`\nCandidates: none\n\n"
                "## Tasks\n\n| ID | Work | Status |\n|---|---|---|\n| T1 | Work | pending |\n",
                encoding="utf-8",
            )
            started = time.monotonic()
            adv_ctx = self.session_start(
                {"session_id": f"status-adv-{title_label}", "source": "compact", "cwd": str(adv_repo)},
                data_dir=self.data, timeout=5,
            )
            self.assertLess(time.monotonic() - started, 3.0)
            self.assertIn("odd/tasks/demo.md:", adv_ctx)
            self.assertNotIn("-----BEGIN PRIVATE KEY-----", adv_ctx)

        # Secret straddling raw_line_cap in status output must not leak any partial fragment.
        straddle_secret = "ghp_StraddleSecretTail987654321"
        straddle_pad = "x" * (raw_line_cap - 12)
        status_py.write_text(
            "print('Root: /repo')\n"
            "print('Git: feat/demo')\n"
            f"print({straddle_pad + straddle_secret!r})\n",
            encoding="utf-8",
        )
        shutil.copy2(root / "scripts" / "prompt-submit.py", stub_root / "scripts" / "prompt-submit.py")
        straddle_ctx = self.session_start(
            {"session_id": "status-straddle", "source": "compact", "cwd": str(repo)},
            data_dir=self.data, plugin_root=stub_root,
        )
        self.assertNotIn("ghp_Straddle", straddle_ctx)
        self.assertNotIn("StraddleSecret", straddle_ctx)

    def test_history_key_isolation_and_no_old_key_fallback(self):
        ns = runpy.run_path(str(root / "scripts/prompt-submit.py"))
        repo = self.make_repo("key-repo", with_task=True)
        sid = "sess-key-iso"
        with unittest.mock.patch.dict(os.environ, {"CLAUDE_PLUGIN_DATA": str(self.data)}):
            hpath = ns["prompt_history_path"](sid)
            self.assertIsNotNone(hpath)
            self.assertNotEqual(hpath.name, key_for("prompt-history:" + sid))
            self.assertNotEqual(hpath.name, key_for(sid))
            for crafted in ("prompt-history:" + sid, "\xff" + sid, "\udcff" + sid):
                self.assertNotEqual(hpath, ns["session_marker"](crafted))

            old_file = self.data / "prompt-sessions" / key_for("prompt-history:" + sid)
            old_file.parent.mkdir(parents=True, exist_ok=True)
            old_file.write_text(json.dumps(["Legacy old-key request"]), encoding="utf-8")
            self.assertEqual(ns["read_prompt_history"](sid), [])
        ctx = self.session_start({"session_id": sid, "source": "compact", "cwd": str(repo)}, data_dir=self.data)
        self.assertNotIn("Legacy old-key request", ctx)

    def test_symlinked_prompt_sessions_and_symlinked_files(self):
        if os.name == "nt":
            self.skipTest("O_NOFOLLOW/O_DIRECTORY bucket guard is POSIX-specific")
        ns = runpy.run_path(str(root / "scripts/prompt-submit.py"))
        repo = self.make_repo("sym-repo", with_task=True)
        sid = "sess-sym"
        outside = self.case / "outside-bucket"
        outside.mkdir(parents=True)
        self.data.mkdir(parents=True, exist_ok=True)
        (self.data / "prompt-sessions").symlink_to(outside, target_is_directory=True)

        # Empty outside dir remains empty after UserPromptSubmit + compact SessionStart.
        for runtime in ("claude", "codex"):
            res = self.prompt_submit(
                {"session_id": sid, "prompt": "Request that must never escape to outside dir"},
                runtime=runtime, data_dir=self.data,
            )
            if runtime == "codex":
                parsed = json.loads(res.stdout.decode("utf-8"))
                self.assertIn("hookSpecificOutput", parsed)
            ctx = self.session_start(
                {"session_id": sid, "source": "compact", "cwd": str(repo)},
                runtime=runtime, data_dir=self.data,
            )
            self.assertNotIn("Recent user requests", ctx)
            self.assertNotIn("Request that must never escape", ctx)
        self.assertEqual(list(outside.iterdir()), [])

        # Worker prompt with a valid one-time token does not create a marker or consume the token via symlinked bucket.
        token = "a" * 32
        state_dir = self.case / "state"
        tokens_dir = state_dir / "worker-tokens"
        tokens_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        tok_file = tokens_dir / key_for(token)
        with os.fdopen(os.open(tok_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w", encoding="ascii") as fh:
            json.dump({"role": "write", "issuedAt": time.time_ns() // 1_000_000}, fh)
        self.prompt_submit(
            {"session_id": sid, "prompt": f"# Role: write\nodd-flow-worker: write {token}"},
            data_dir=self.data,
        )
        self.assertEqual(list(outside.iterdir()), [])
        self.assertTrue(tok_file.exists())

        # Pre-existing history and worker marker in outside dir are not read through symlinked bucket.
        out_hist = outside / self.history_file(sid).name
        out_hist.write_text(json.dumps(["Outside secret prompt"]), encoding="utf-8")
        out_marker = outside / key_for(sid)
        out_marker.write_text("worker", encoding="ascii")
        with unittest.mock.patch.dict(os.environ, {"CLAUDE_PLUGIN_DATA": str(self.data)}):
            self.assertFalse(ns["is_worker_session"](sid))
            self.assertEqual(ns["read_prompt_history"](sid), [])
        ctx = self.session_start({"session_id": sid, "source": "compact", "cwd": str(repo)}, data_dir=self.data)
        self.assertNotEqual(ctx, WORKER_REMINDER)
        self.assertNotIn("Outside secret prompt", ctx)

        # Normal prompt-sessions/ directory rejects symlinked history and marker files inside it.
        (self.data / "prompt-sessions").unlink()
        bucket = self.data / "prompt-sessions"
        bucket.mkdir(mode=0o700)
        sym_sid = "sess-sym-file"
        self.history_file(sym_sid).symlink_to(out_hist)
        (bucket / key_for(sym_sid)).symlink_to(out_marker)
        with unittest.mock.patch.dict(os.environ, {"CLAUDE_PLUGIN_DATA": str(self.data)}):
            self.assertFalse(ns["is_worker_session"](sym_sid))
            self.assertEqual(ns["read_prompt_history"](sym_sid), [])
            ns["mark_first_prompt"](sym_sid, "Normal parent prompt")
        self.assertEqual(out_marker.read_text(encoding="ascii"), "worker")
        ctx = self.session_start({"session_id": sym_sid, "source": "compact", "cwd": str(repo)}, data_dir=self.data)
        self.assertNotIn("Outside secret prompt", ctx)
        self.assertNotEqual(ctx, WORKER_REMINDER)

    def test_atomic_write_temp_name_failure_cleanup_and_bucket_modes(self):
        ns = runpy.run_path(str(root / "scripts/prompt-submit.py"))
        repo = self.make_repo("atomic-repo", with_task=True)
        sid = "sess-atomic"

        # Fresh bucket is created 0700 and only 64-hex 0600 files exist after round-trip.
        self.prompt_submit({"session_id": sid, "prompt": "Initial saved request for atomic test"}, data_dir=self.data)
        bucket = self.data / "prompt-sessions"
        if os.name != "nt":
            self.assertEqual(stat.S_IMODE(bucket.stat().st_mode), 0o700)
        entries = list(bucket.iterdir())
        self.assertEqual(len(entries), 2)
        for entry in entries:
            self.assertRegex(entry.name, r"^[0-9a-f]{64}$")
            if os.name != "nt":
                self.assertEqual(stat.S_IMODE(entry.stat().st_mode), 0o600)
        ctx = self.session_start({"session_id": sid, "source": "compact", "cwd": str(repo)}, data_dir=self.data)
        self.assertIn("Initial saved request for atomic test", ctx)

        # Existing bucket preserves its mode (0755).
        if os.name != "nt":
            existing_data = self.case / "existing-mode-data"
            existing_bucket = existing_data / "prompt-sessions"
            existing_bucket.mkdir(mode=0o755, parents=True)
            existing_bucket.chmod(0o755)
            self.prompt_submit({"session_id": sid, "prompt": "Keep existing bucket mode intact"}, data_dir=existing_data)
            self.assertEqual(stat.S_IMODE(existing_bucket.stat().st_mode), 0o755)

        # Temp filename is 64 lowercase hex and os.replace failure or serialization error leaves previous history intact.
        hfile = self.history_file(sid)
        opened_names = []
        real_open = os.open

        def spy_open(path, flags, *args, **kwargs):
            name = os.path.basename(os.fspath(path))
            if (flags & os.O_CREAT) and (flags & os.O_EXCL):
                opened_names.append(name)
            return real_open(path, flags, *args, **kwargs)

        with unittest.mock.patch.dict(os.environ, {"CLAUDE_PLUGIN_DATA": str(self.data)}), \
                unittest.mock.patch.object(os, "open", side_effect=spy_open):
            ns["write_prompt_history"](sid, ["Stable previous entry"])
        self.assertEqual(len(opened_names), 1)
        self.assertRegex(opened_names[0], r"^[0-9a-f]{64}$")
        self.assertNotEqual(opened_names[0], hfile.name)
        self.assertEqual(json.loads(hfile.read_text(encoding="utf-8")), ["Stable previous entry"])

        with unittest.mock.patch.dict(os.environ, {"CLAUDE_PLUGIN_DATA": str(self.data)}), \
                unittest.mock.patch.object(os, "replace", side_effect=OSError("disk full")):
            ns["write_prompt_history"](sid, ["Should fail replace"])
        self.assertEqual(json.loads(hfile.read_text(encoding="utf-8")), ["Stable previous entry"])
        self.assertEqual({p.name for p in bucket.iterdir()}, {hfile.name, key_for(sid)})

        with unittest.mock.patch.dict(os.environ, {"CLAUDE_PLUGIN_DATA": str(self.data)}), \
                unittest.mock.patch.dict(ns["write_prompt_history"].__globals__, {"_sanitize_history_entry": lambda x: x}):
            ns["write_prompt_history"](sid, [object()])
        self.assertEqual(json.loads(hfile.read_text(encoding="utf-8")), ["Stable previous entry"])
        self.assertEqual({p.name for p in bucket.iterdir()}, {hfile.name, key_for(sid)})

    def test_deeply_nested_history_json_and_stale_history_cutoff(self):
        ns = runpy.run_path(str(root / "scripts/prompt-submit.py"))
        repo = self.make_repo("stale-repo", with_task=True)
        sid = "sess-nested-stale"
        hfile = self.history_file(sid)
        hfile.parent.mkdir(parents=True, exist_ok=True)

        # Deeply nested JSON returns [] and still allows mode_change_notice to run in main().
        hfile.write_text("[" * 100_000, encoding="utf-8")
        with unittest.mock.patch.dict(os.environ, {"CLAUDE_PLUGIN_DATA": str(self.data)}):
            self.assertEqual(ns["read_prompt_history"](sid), [])
            with unittest.mock.patch.object(json, "load", side_effect=RecursionError("too deep")):
                self.assertEqual(ns["read_prompt_history"](sid), [])

        mode_marker = self.data / "session-modes" / key_for(sid)
        mode_marker.parent.mkdir(parents=True, exist_ok=True)
        mode_marker.write_text("organic", encoding="ascii")
        res = self.prompt_submit(
            {"session_id": sid, "prompt": "Follow-up prompt after deeply nested JSON"},
            data_dir=self.data,
            extra_env={"ODD_ORCHESTRATOR_MODE": "full-delegation"},
        )
        parsed = json.loads(res.stdout.decode("utf-8"))
        self.assertIn("odd-flow mode changed to full-delegation", parsed["hookSpecificOutput"]["additionalContext"])
        self.assertEqual(json.loads(hfile.read_text(encoding="utf-8")), ["Follow-up prompt after deeply nested JSON"])

        # History older than 30 days is ignored on compact and not revived on the next prompt write.
        max_age = ns["PROMPT_HISTORY_MAX_AGE_SECONDS"]
        self.assertEqual(max_age, 30 * 86400)
        hfile.write_text(json.dumps(["Recent request from 29 days ago"]), encoding="utf-8")
        recent_mtime = time.time() - (29 * 86400)
        os.utime(hfile, (recent_mtime, recent_mtime))
        with unittest.mock.patch.dict(os.environ, {"CLAUDE_PLUGIN_DATA": str(self.data)}):
            self.assertEqual(ns["read_prompt_history"](sid), ["Recent request from 29 days ago"])

        hfile.write_text(json.dumps(["Stale request from 31 days ago"]), encoding="utf-8")
        stale_mtime = time.time() - (31 * 86400)
        os.utime(hfile, (stale_mtime, stale_mtime))
        with unittest.mock.patch.dict(os.environ, {"CLAUDE_PLUGIN_DATA": str(self.data)}):
            self.assertEqual(ns["read_prompt_history"](sid), [])
        ctx = self.session_start({"session_id": sid, "source": "compact", "cwd": str(repo)}, data_dir=self.data)
        self.assertNotIn("Stale request from 31 days ago", ctx)

        self.prompt_submit({"session_id": sid, "prompt": "Fresh request after stale cutoff"}, data_dir=self.data)
        self.assertEqual(json.loads(hfile.read_text(encoding="utf-8")), ["Fresh request after stale cutoff"])
        ctx = self.session_start({"session_id": sid, "source": "compact", "cwd": str(repo)}, data_dir=self.data)
        self.assertNotIn("Stale request from 31 days ago", ctx)
        self.assertIn("Fresh request after stale cutoff", ctx)

        # Fallback path without dir_fd keeps working cleanly.
        script = root / "scripts/prompt-submit.py"
        source = script.read_text(encoding="utf-8")
        needle = "_DIR_FD_SUPPORTED = ("
        self.assertIn(needle, source)
        fallback_ns = {"__file__": str(script), "__name__": "prompt_submit_no_dirfd"}
        exec(compile(source + "\n_DIR_FD_SUPPORTED = False\n", str(script), "exec"), fallback_ns)
        fb_data = self.case / "fallback-data"
        with unittest.mock.patch.dict(os.environ, {"CLAUDE_PLUGIN_DATA": str(fb_data)}):
            fallback_ns["mark_first_prompt"]("fb-sid", "Normal parent request in fallback mode")
            self.assertFalse(fallback_ns["is_worker_session"]("fb-sid"))
            fallback_ns["record_prompt_history"]("fb-sid", "Fallback prompt saved cleanly")
            self.assertEqual(fallback_ns["read_prompt_history"]("fb-sid"), ["Fallback prompt saved cleanly"])


unittest.main(verbosity=2)
PY
