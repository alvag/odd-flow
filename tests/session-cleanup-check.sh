#!/usr/bin/env bash
# SessionStart cleanup runs only against isolated session state.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$scratch"' EXIT
python3 -I - "$root" "$scratch" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import time
import unittest
from unittest.mock import patch

root, scratch = map(Path, sys.argv[1:])
sys.argv[1:] = []
day = 86400
stamp_name = "session-cleanup.stamp"
budget_note = ("odd-flow: session-state cleanup stopped at its time budget; "
               "it resumes from the next folder on the next start.")
load_error_note = "odd-flow: session-state cleanup skipped because profile.py failed to load."


def record(path, age=31):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.touch()
    set_age(path, age)
    return path


def set_age(path, days):
    then = time.time() - days * day
    os.utime(path, (then, then))


def key(session):
    return hashlib.sha256(session.encode("ascii")).hexdigest()


def context(result):
    return json.loads(result.stdout)["hookSpecificOutput"]["additionalContext"]


class SessionCleanupCheck(unittest.TestCase):
    def setUp(self):
        self.state = scratch / self._testMethodName
        self.data = self.state / "data"
        self.bindings = self.state / "odd-flow" / "sessions"
        self.env = {
            "PATH": os.environ["PATH"],
            "HOME": str(self.state / "home"),
            "USERPROFILE": str(self.state / "home"),
            "ODD_FLOW_HOME": str(self.bindings.parent),
            "CLAUDE_CONFIG_DIR": str(self.state / "claude"),
            "CODEX_HOME": str(self.state / "codex"),
            "ODD_FLOW_STATE_DIR": str(self.state),
            "TMPDIR": str(self.state),
        }

    def hook(self, runtime="claude", **data_env):
        session_key = "conversationId" if runtime == "antigravity" else "session_id"
        args = [] if runtime == "claude" else ["--runtime", runtime]
        return subprocess.run(
            [sys.executable, "-I", str(root / "scripts/session-start.py"), *args],
            input=json.dumps({session_key: "current", "source": "startup"}).encode(),
            env=dict(self.env, **{name: str(path) for name, path in data_env.items()}),
            capture_output=True,
        )

    def output(self, result):
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stderr, b"")
        self.assertTrue(result.stdout)
        return result.stdout, result.stderr, result.returncode

    def test_expired_state_only(self):
        expired = [record(self.bindings / "expired.json")]
        kept = [record(self.bindings / "recent.json", 29),
                record(self.bindings / "notes.txt"),
                record(self.state / "worker-tokens" / key("token"))]
        outside = record(self.state / "outside")
        can_symlink = True
        for bucket in ("prompt-sessions", "session-modes"):
            expired.append(record(self.data / bucket / key("expired")))
            kept.extend([record(self.data / bucket / key("recent"), 29),
                         record(self.data / bucket / "notes")])
            link = self.data / bucket / key("symlink")
            if can_symlink:
                try:
                    link.symlink_to(outside)
                except OSError as exc:
                    if getattr(exc, "winerror", None) != 1314:
                        raise
                    print("SKIP test_expired_state_only symlink check: symlinks require elevated privilege on Windows (WinError 1314)")
                    can_symlink = False
                else:
                    kept.append(link)
        for bucket in ("worker-surfaces", "worker-roles", "worker-action-grants", "writer-launches"):
            expired.append(record(self.data / bucket / key("orphan")))
            kept.extend([record(self.data / bucket / key("recent")),
                         record(self.data / bucket / key("young-orphan"), 29),
                         record(self.data / bucket / "notes")])
            link = self.data / bucket / key("symlink")
            if can_symlink:
                try:
                    link.symlink_to(outside)
                except OSError as exc:
                    if getattr(exc, "winerror", None) != 1314:
                        raise
                    print("SKIP test_expired_state_only symlink check: symlinks require elevated privilege on Windows (WinError 1314)")
                    can_symlink = False
                else:
                    kept.append(link)
        self.output(self.hook(CLAUDE_PLUGIN_DATA=self.data))
        for path in expired:
            self.assertFalse(path.exists(), path)
        for path in [*kept, outside]:
            self.assertTrue(path.exists(), path)

    def test_stamp_limits_cleanup_to_once_a_day(self):
        first = record(self.data / "prompt-sessions" / key("first"))
        self.output(self.hook(CLAUDE_PLUGIN_DATA=self.data))
        stamp = self.data / stamp_name
        self.assertTrue(stamp.is_file())
        self.assertFalse(first.exists())
        later = record(self.data / "prompt-sessions" / key("later"))
        self.output(self.hook(CLAUDE_PLUGIN_DATA=self.data))
        self.assertTrue(later.is_file())
        set_age(stamp, 2)
        self.output(self.hook(CLAUDE_PLUGIN_DATA=self.data))
        self.assertFalse(later.exists())

    def test_future_stamp_does_not_throttle_cleanup(self):
        expired = record(self.data / "prompt-sessions" / key("expired"))
        stamp = self.data / stamp_name
        stamp.write_bytes(b"\n")
        set_age(stamp, -2)
        future = stamp.stat().st_mtime
        self.output(self.hook(CLAUDE_PLUGIN_DATA=self.data))
        self.assertFalse(expired.exists())
        self.assertLess(stamp.stat().st_mtime, future)
        self.assertLess(time.time() - stamp.stat().st_mtime, day)

    def test_budget_exhaustion_leaves_a_resume_cursor_and_resumes(self):
        expired = [record(self.data / "prompt-sessions" / key(session))
                   for session in ("first", "second")]
        stamp = self.data / stamp_name
        stamp.write_bytes(b"\n")
        set_age(stamp, 2)
        before = stamp.stat().st_mtime_ns
        cleanup = runpy.run_path(str(root / "scripts/session-start.py"))["cleanup_session_state"]
        with patch.dict(os.environ, self.env, clear=True), \
                patch.object(time, "monotonic", side_effect=lambda: 101.0 if any(not p.exists() for p in expired) else 100.0):
            note = cleanup(str(self.data))

        self.assertEqual(note, budget_note)
        self.assertEqual(sum(path.exists() for path in expired), 1)
        self.assertEqual(stamp.read_bytes(), b"budget:2\n")
        self.assertGreater(stamp.stat().st_mtime_ns, before)
        self.output(self.hook(CLAUDE_PLUGIN_DATA=self.data))
        self.assertFalse(any(path.exists() for path in expired))
        self.assertEqual(stamp.read_bytes(), b"\n")

    def slow_bindings_hook(self):
        """Run the hook with a clock that jumps ahead while the session bindings folder is listed."""
        wrapper = (
            "import os, runpy, sys, time\n"
            "script, bindings = sys.argv[1:3]\n"
            "sys.argv = [script]\n"
            "inode = os.stat(bindings).st_ino\n"
            "real_monotonic, real_scandir, skew = time.monotonic, os.scandir, [0.0]\n"
            "def monotonic():\n"
            "    return real_monotonic() + skew[0]\n"
            "def scandir(*args, **kwargs):\n"
            "    if args and isinstance(args[0], int) and os.fstat(args[0]).st_ino == inode:\n"
            "        skew[0] += 10\n"
            "    return real_scandir(*args, **kwargs)\n"
            "time.monotonic, os.scandir = monotonic, scandir\n"
            "runpy.run_path(script, run_name='__main__')\n"
        )
        return subprocess.run(
            [sys.executable, "-I", "-c", wrapper, str(root / "scripts/session-start.py"), str(self.bindings)],
            input=json.dumps({"session_id": "current", "source": "startup"}).encode(),
            env=dict(self.env, CLAUDE_PLUGIN_DATA=str(self.data)), capture_output=True,
        )

    @unittest.skipIf(os.name == "nt", "the clock hook lists the bindings folder through a directory descriptor")
    def test_budget_spent_on_live_bindings_resumes_at_the_next_folder(self):
        record(self.bindings / "live.json", 1)
        expired = [record(self.data / bucket / key("expired"))
                   for bucket in ("prompt-sessions", "session-modes")]
        stamp = self.data / stamp_name

        first = self.slow_bindings_hook()
        self.assertEqual((first.returncode, first.stderr), (0, b""))
        self.assertIn(budget_note, context(first))
        self.assertEqual(stamp.read_bytes(), b"budget:1\n")
        for path in expired:
            self.assertTrue(path.exists(), path)

        second = self.slow_bindings_hook()
        self.assertEqual((second.returncode, second.stderr), (0, b""))
        self.assertIn(budget_note, context(second))
        for path in expired:
            self.assertFalse(path.exists(), path)
        self.assertTrue((self.bindings / "live.json").exists())

    def test_budget_is_respected_per_start(self):
        expired = [record(self.data / "prompt-sessions" / key(str(number))) for number in range(50)]
        cleanup = runpy.run_path(str(root / "scripts/session-start.py"))["cleanup_session_state"]
        ticks = iter(number / 10 for number in range(10_000))
        with patch.dict(os.environ, self.env, clear=True), \
                patch.object(time, "monotonic", side_effect=lambda: next(ticks)):
            note = cleanup(str(self.data))
        removed = sum(not path.exists() for path in expired)
        self.assertEqual(note, budget_note)
        self.assertTrue(0 < removed <= 10, removed)
        self.assertTrue((self.data / stamp_name).read_bytes().startswith(b"budget:"))

    def test_budget_cleanup_reaches_worker_buckets_and_resumes_from_old_cursor(self):
        worker_buckets = ("worker-surfaces", "worker-roles", "worker-action-grants", "writer-launches")
        orphaned = [record(self.data / bucket / key("orphan")) for bucket in worker_buckets]
        active_prompt = record(self.data / "prompt-sessions" / key("active"), 10)
        active_worker = record(self.data / "worker-roles" / key("active"), 31)
        stamp = self.data / stamp_name
        cleanup = runpy.run_path(str(root / "scripts/session-start.py"))["cleanup_session_state"]
        # Seed an old-format budget cursor from before worker buckets existed.
        stamp.parent.mkdir(parents=True, exist_ok=True)
        stamp.write_bytes(b"budget:2\n")
        set_age(stamp, 2)

        def step_clock():
            # Allow the scan to start, then exhaust budget once any orphaned file is removed in this run.
            return 101.0 if len([p for p in orphaned if not p.exists()]) > removed_before else 100.0

        seen_cursors = []
        for _ in range(10):
            removed_before = sum(not p.exists() for p in orphaned)
            with patch.dict(os.environ, self.env, clear=True), \
                    patch.object(time, "monotonic", side_effect=step_clock):
                note = cleanup(str(self.data))
            if note is None:
                break
            self.assertEqual(note, budget_note)
            raw = stamp.read_bytes()
            self.assertTrue(raw.startswith(b"budget:"), raw)
            seen_cursors.append(raw)
        self.assertTrue(seen_cursors)
        self.assertEqual(stamp.read_bytes(), b"\n")
        for path in orphaned:
            self.assertFalse(path.exists(), path)
        self.assertTrue(active_prompt.exists())
        self.assertTrue(active_worker.exists())

        # An oversized legacy cursor (e.g. from a larger index space) still resumes without error.
        late_orphan = record(self.data / "writer-launches" / key("late-orphan"))
        stamp.write_bytes(b"budget:99\n")
        self.output(self.hook(CLAUDE_PLUGIN_DATA=self.data))
        self.assertFalse(late_orphan.exists())
        self.assertEqual(stamp.read_bytes(), b"\n")

    def test_profile_load_failure_is_signaled_once_a_day(self):
        broken = self.state / "plugin"
        script = broken / "skills" / "odd-flow" / "scripts" / "profile.py"
        script.parent.mkdir(parents=True)
        script.write_text("def broken(:\n")
        expired = record(self.data / "prompt-sessions" / key("expired"))
        stamp = self.data / stamp_name

        first = self.hook(CLAUDE_PLUGIN_DATA=self.data, CLAUDE_PLUGIN_ROOT=broken)
        self.assertEqual((first.returncode, first.stderr), (0, b""))
        self.assertIn(load_error_note, context(first))
        self.assertTrue(expired.exists())

        if os.name == "nt":
            # Windows cannot open the stamp without profile.py, so no stamp is written and every broken start signals.
            self.assertFalse(stamp.exists())
            again = self.hook(CLAUDE_PLUGIN_DATA=self.data, CLAUDE_PLUGIN_ROOT=broken)
            self.assertEqual((again.returncode, again.stderr), (0, b""))
            self.assertIn(load_error_note, context(again))
            self.assertFalse(stamp.exists())
            shutil.copyfile(root / "skills/odd-flow/scripts/profile.py", script)
            repaired = self.hook(CLAUDE_PLUGIN_DATA=self.data, CLAUDE_PLUGIN_ROOT=broken)
            self.assertEqual((repaired.returncode, repaired.stderr), (0, b""))
            self.assertNotIn(load_error_note, context(repaired))
            self.assertFalse(expired.exists())
            self.assertEqual(stamp.read_bytes(), b"\n")
            return

        self.assertEqual(stamp.read_bytes(), b"load-error\n")
        stamped = stamp.stat().st_mtime_ns

        shutil.copyfile(root / "skills/odd-flow/scripts/profile.py", script)
        second = self.hook(CLAUDE_PLUGIN_DATA=self.data, CLAUDE_PLUGIN_ROOT=broken)
        self.assertEqual((second.returncode, second.stderr), (0, b""))
        self.assertNotIn(load_error_note, context(second))
        self.assertEqual((stamp.read_bytes(), stamp.stat().st_mtime_ns), (b"load-error\n", stamped))
        self.assertTrue(expired.exists())

        set_age(stamp, 2)
        third = self.hook(CLAUDE_PLUGIN_DATA=self.data, CLAUDE_PLUGIN_ROOT=broken)
        self.assertNotIn(load_error_note, context(third))
        self.assertFalse(expired.exists())
        self.assertEqual(stamp.read_bytes(), b"\n")

    def test_prune_keeps_a_lazily_discovered_data_directory_open_while_scanning(self):
        prune = runpy.run_path(str(root / "skills/odd-flow/scripts/profile.py"))["prune_session_state"]
        expired = record(self.data / "prompt-sessions" / key("expired"))
        closed_after_scan = []

        def discover():
            try:
                yield str(self.data)
            finally:
                closed_after_scan.append(not expired.exists())

        with patch.dict(os.environ, self.env, clear=True):
            prune(discover(), time.time() - 30 * day)
        self.assertEqual(closed_after_scan, [True])

    def test_unreadable_bindings_do_not_stop_record_cleanup(self):
        self.bindings.parent.mkdir(parents=True)
        euid = getattr(os, "geteuid", lambda: None)()
        probe = self.state / "unreadable-probe"
        probe.mkdir(mode=0o000)
        try:
            list(probe.iterdir())
        except PermissionError:
            self.bindings.mkdir(mode=0o000)
        else:
            reason = ("POSIX chmod 000 does not restrict access on Windows" if os.name == "nt"
                      else "chmod 000 does not restrict directory access" + (" as root" if euid == 0 else ""))
            print(f"SKIP test_unreadable_bindings_do_not_stop_record_cleanup: {reason}")
            self.bindings.touch()
        finally:
            probe.chmod(0o700)
        expired = [record(self.data / bucket / key("expired"))
                   for bucket in ("prompt-sessions", "session-modes")]
        try:
            expected = self.output(self.hook())
            self.assertEqual(self.output(self.hook(CLAUDE_PLUGIN_DATA=self.data)), expected)
        finally:
            if self.bindings.is_dir():
                self.bindings.chmod(0o700)
        self.assertTrue((self.data / stamp_name).is_file())
        for path in expired:
            self.assertFalse(path.exists(), path)

    def test_each_runtime_only_cleans_its_own_data(self):
        for runtime in ("claude", "codex", "antigravity"):
            with self.subTest(runtime=runtime):
                owned = self.state / runtime
                foreign = self.state / (runtime + "-foreign")
                expired = record(owned / "prompt-sessions" / key("expired"))
                untouched = record(foreign / "prompt-sessions" / key("expired"))
                data = (dict(CLAUDE_PLUGIN_DATA=owned, PLUGIN_DATA=foreign)
                        if runtime == "claude" else
                        dict(PLUGIN_DATA=owned, CLAUDE_PLUGIN_DATA=foreign))
                self.output(self.hook(runtime, **data))
                self.assertFalse(expired.exists())
                self.assertTrue(untouched.is_file())
                self.assertFalse((foreign / stamp_name).exists())

    @unittest.skipIf(os.name == "nt", "tests/win-state-dir-check.sh covers ancestor junctions")
    def test_prune_stays_on_the_pinned_data_directory_after_an_ancestor_symlink_is_retargeted(self):
        buckets = ("prompt-sessions", "session-modes", "worker-roles")
        pinned, other = ([record(self.state / side / "data" / bucket / key("expired")) for bucket in buckets]
                         for side in "ab")
        alias = self.state / "alias"
        alias.symlink_to(self.state / "a", target_is_directory=True)
        cleanup = runpy.run_path(str(root / "scripts/session-start.py"))["cleanup_session_state"]
        load = runpy.run_path

        def retarget_before_prune(path, *args, **kwargs):
            helpers = load(path, *args, **kwargs)
            prune = helpers["prune_session_state"]

            def retarget_then_prune(*prune_args, **prune_kwargs):
                alias.unlink()
                alias.symlink_to(self.state / "b", target_is_directory=True)
                return prune(*prune_args, **prune_kwargs)

            helpers["prune_session_state"] = retarget_then_prune
            return helpers

        with patch.dict(os.environ, self.env, clear=True), \
                patch.object(time, "monotonic", return_value=100.0), \
                patch.object(runpy, "run_path", retarget_before_prune):
            cleanup(str(alias / "data"))
        self.assertEqual(os.path.realpath(alias), os.path.realpath(self.state / "b"))
        for path in other:
            self.assertTrue(path.exists(), path)
        for path in pinned:
            self.assertFalse(path.exists(), path)
        self.assertEqual((self.state / "a" / "data" / stamp_name).read_bytes(), b"\n")

    @unittest.skipIf(os.name == "nt", "tests/win-state-dir-check.sh covers a linked data directory")
    def test_linked_data_directory_with_a_trailing_slash_keeps_its_records(self):
        outside = [record(self.state / "outside" / bucket / key("expired"))
                   for bucket in ("prompt-sessions", "session-modes")]
        self.data.symlink_to(self.state / "outside", target_is_directory=True)
        self.output(self.hook(CLAUDE_PLUGIN_DATA=f"{self.data}/"))
        for path in outside:
            self.assertTrue(path.exists(), path)

    @unittest.skipIf(os.name == "nt", "the leaf-name check is in the POSIX branch")
    def test_data_settings_without_a_directory_name_prune_what_the_path_form_did(self):
        cleanup = runpy.run_path(str(root / "scripts/session-start.py"))["cleanup_session_state"]
        load, real_open = runpy.run_path, os.open
        self.addCleanup(os.chdir, os.getcwd())
        for number, data in enumerate((".", "./", "..", "branch/child/..", "/", "")):
            with self.subTest(data=data):
                outer = self.state / str(number) / "outer"
                binding = record(self.bindings / "expired.json")
                here, above, branch = ([record(folder / bucket / key("expired"))
                                        for bucket in ("prompt-sessions", "session-modes")]
                                       for folder in (outer / "cwd", outer, outer / "cwd" / "branch"))
                (outer / "cwd" / "branch" / "child").mkdir()
                os.chdir(outer / "cwd")
                calls, stamped, passed = [], [], []

                def identity(fd):
                    info = os.fstat(fd)
                    return info.st_dev, info.st_ino

                def spy(path, *args, **kwargs):
                    helpers = load(path, *args, **kwargs)
                    prune = helpers["prune_session_state"]

                    def spied(dirs, *prune_args, **prune_kwargs):
                        calls.append(dirs)
                        passed.extend(identity(item[1]) for item in dirs if isinstance(item, tuple))
                        # The filesystem root is only recorded, never scanned for deletion.
                        return None if data == "/" else prune(dirs, *prune_args, **prune_kwargs)

                    helpers["prune_session_state"] = spied
                    return helpers

                def scratch_stamp(path, flags, *args, **kwargs):
                    if path == stamp_name:
                        stamped.append(identity(kwargs["dir_fd"]))
                        if data == "/":
                            del kwargs["dir_fd"]
                            path = outer / "root-stamp"
                    return real_open(path, flags, *args, **kwargs)

                with patch.dict(os.environ, self.env, clear=True), \
                        patch.object(time, "monotonic", return_value=100.0), \
                        patch.object(runpy, "run_path", spy), patch.object(os, "open", scratch_stamp):
                    cleanup(data)
                removed = [path for path in (binding, *here, *above, *branch) if not path.exists()]
                expected = {"": [], "/": [], "..": [binding, *above],
                            "branch/child/..": [binding, *branch]}.get(data, [binding])
                self.assertEqual(removed, expected)
                self.assertEqual(passed, stamped if data.endswith("..") else [])
                if data == "/":
                    self.assertEqual(calls, [["/"]])

    def test_output_and_status_are_unchanged(self):
        for runtime in ("claude", "codex", "antigravity"):
            with self.subTest(runtime=runtime):
                variable = "CLAUDE_PLUGIN_DATA" if runtime == "claude" else "PLUGIN_DATA"
                binding = record(self.bindings / "expired.json")
                expected = self.output(self.hook(runtime))
                self.assertTrue(binding.is_file())  # No plugin data means no cleanup.
                unwritable = self.state / (runtime + "-unwritable")
                if getattr(os, "geteuid", lambda: None)() == 0:
                    unwritable.touch()
                else:
                    unwritable.mkdir(mode=0o555)
                    probe = unwritable / "probe"
                    try:
                        probe.touch()
                    except PermissionError:
                        pass
                    else:
                        print(f"SKIP test_output_and_status_are_unchanged ({runtime}) read-only directory: chmod 555 does not prevent file creation")
                        probe.unlink()
                        unwritable.rmdir()
                        unwritable.touch()
                try:
                    self.assertEqual(self.output(self.hook(runtime, **{variable: unwritable})), expected)
                finally:
                    if unwritable.is_dir():
                        unwritable.chmod(0o700)
                self.assertTrue(binding.is_file())
                data = self.state / runtime
                record(data / "session-modes" / key("expired"))
                self.assertEqual(self.output(self.hook(runtime, **{variable: data})), expected)

    @unittest.skipIf(os.name == "nt", "rewrite_stamp uses POSIX pwrite and ftruncate")
    def test_rewrite_stamp_writes_at_zero_then_truncates_longer_content(self):
        rewrite = runpy.run_path(str(root / "scripts/session-start.py"))["rewrite_stamp"]
        stamp = self.data / stamp_name
        stamp.parent.mkdir(parents=True, exist_ok=True)
        stamp.write_bytes(b"budget:99999\n")
        calls = []
        real_pwrite, real_ftruncate = os.pwrite, os.ftruncate

        def spy_pwrite(fd, data, offset):
            calls.append(("pwrite", bytes(data), offset))
            return real_pwrite(fd, data, offset)

        def spy_ftruncate(fd, length):
            calls.append(("ftruncate", length))
            return real_ftruncate(fd, length)

        fd = os.open(stamp, os.O_RDWR)
        try:
            with patch.object(os, "pwrite", spy_pwrite), patch.object(os, "ftruncate", spy_ftruncate):
                rewrite(fd, b"\n")
        finally:
            os.close(fd)
        self.assertEqual(stamp.read_bytes(), b"\n")
        self.assertEqual(calls, [("pwrite", b"\n", 0), ("ftruncate", 1)])

    @unittest.skipIf(os.name == "nt", "rewrite_stamp uses POSIX pwrite and ftruncate")
    def test_rewrite_stamp_rejects_short_write_without_truncating(self):
        rewrite = runpy.run_path(str(root / "scripts/session-start.py"))["rewrite_stamp"]
        stamp = self.data / stamp_name
        stamp.parent.mkdir(parents=True, exist_ok=True)
        stamp.write_bytes(b"budget:99\n")
        fd = os.open(stamp, os.O_RDWR)
        try:
            with patch.object(os, "pwrite", return_value=1), \
                    patch.object(os, "ftruncate", wraps=os.ftruncate) as trunc:
                with self.assertRaises(OSError):
                    rewrite(fd, b"load-error\n")
        finally:
            os.close(fd)
        trunc.assert_not_called()
        self.assertEqual(stamp.read_bytes(), b"budget:99\n")

    @unittest.skipIf(os.name == "nt", "rewrite_stamp uses POSIX pwrite and ftruncate")
    def test_cleanup_keeps_budget_note_when_stamp_rewrite_fails(self):
        failures = [
            ("pwrite_error", patch.object(os, "pwrite", side_effect=OSError("disk full"))),
            ("pwrite_short", patch.object(os, "pwrite", return_value=1)),
            ("ftruncate_error", patch.object(os, "ftruncate", side_effect=OSError("io error"))),
        ]
        cleanup = runpy.run_path(str(root / "scripts/session-start.py"))["cleanup_session_state"]
        for label, failure in failures:
            with self.subTest(case=label):
                case_data = self.state / label / "data"
                expired = [record(case_data / "prompt-sessions" / key(session))
                           for session in ("first", "second")]
                stamp = case_data / stamp_name
                stamp.write_bytes(b"\n")
                set_age(stamp, 2)
                with patch.dict(os.environ, self.env, clear=True), \
                        patch.object(time, "monotonic",
                                     side_effect=lambda: 101.0 if any(not p.exists() for p in expired) else 100.0), \
                        failure:
                    note = cleanup(str(case_data))
                self.assertEqual(note, budget_note)
                if label != "ftruncate_error":
                    self.assertEqual(stamp.read_bytes(), b"\n")

    @unittest.skipIf(os.name == "nt", "rewrite_stamp uses POSIX pwrite and ftruncate")
    def test_cleanup_keeps_load_error_note_when_stamp_rewrite_fails(self):
        broken = self.state / "plugin"
        script = broken / "skills" / "odd-flow" / "scripts" / "profile.py"
        script.parent.mkdir(parents=True)
        script.write_text("def broken(:\n")
        failures = [
            ("pwrite_error", patch.object(os, "pwrite", side_effect=OSError("disk full"))),
            ("pwrite_short", patch.object(os, "pwrite", return_value=1)),
            ("ftruncate_error", patch.object(os, "ftruncate", side_effect=OSError("io error"))),
        ]
        for label, failure in failures:
            with self.subTest(case=label):
                case_data = self.state / label / "data"
                case_data.mkdir(parents=True, exist_ok=True)
                with patch.dict(os.environ, dict(self.env, CLAUDE_PLUGIN_ROOT=str(broken)), clear=True):
                    cleanup = runpy.run_path(str(root / "scripts/session-start.py"))["cleanup_session_state"]
                    with failure:
                        note = cleanup(str(case_data))
                self.assertEqual(note, load_error_note)

        # SessionStart still exits 0 with empty stderr and surfaces the note when rewriting fails.
        wrapper = (
            "import os, runpy, sys\n"
            "script = sys.argv[1]\n"
            "sys.argv = [script]\n"
            "def fail_pwrite(*args, **kwargs):\n"
            "    raise OSError('disk full')\n"
            "os.pwrite = fail_pwrite\n"
            "runpy.run_path(script, run_name='__main__')\n"
        )
        hook_data = self.state / "hook-pwrite-error" / "data"
        hook_data.mkdir(parents=True, exist_ok=True)
        result = subprocess.run(
            [sys.executable, "-I", "-c", wrapper, str(root / "scripts/session-start.py")],
            input=json.dumps({"session_id": "current", "source": "startup"}).encode(),
            env=dict(self.env, CLAUDE_PLUGIN_DATA=str(hook_data), CLAUDE_PLUGIN_ROOT=str(broken)),
            capture_output=True,
        )
        self.assertEqual((result.returncode, result.stderr), (0, b""))
        self.assertIn(load_error_note, context(result))

    @unittest.skipIf(os.name == "nt", "POSIX symlink")
    def test_linked_prompt_sessions_keeps_worker_records(self):
        outside = self.state / "outside-prompts"
        outside.mkdir(parents=True)
        (outside / key("linked")).write_text("worker")
        self.data.mkdir(parents=True, exist_ok=True)
        (self.data / "prompt-sessions").symlink_to(outside, target_is_directory=True)
        workers = [record(self.data / b / key("linked"))
                   for b in ("worker-surfaces", "worker-roles", "worker-action-grants", "writer-launches")]
        self.output(self.hook(CLAUDE_PLUGIN_DATA=self.data))
        for path in workers:
            self.assertTrue(path.exists(), path)

    @unittest.skipIf(os.name == "nt" or os.geteuid() == 0, "POSIX permissions")
    def test_unsearchable_prompt_sessions_keeps_worker_records(self):
        prompt = record(self.data / "prompt-sessions" / key("held"), 1)
        worker = record(self.data / "worker-roles" / key("held"))
        prompt.parent.chmod(0o600)
        try:
            self.output(self.hook(CLAUDE_PLUGIN_DATA=self.data))
        finally:
            prompt.parent.chmod(0o700)
        self.assertTrue(worker.exists())


unittest.main(verbosity=2)
PY
