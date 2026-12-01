#!/usr/bin/env bash
# Windows session-state scanning, pruning and SessionStart cleanup, against isolated state.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$scratch"' EXIT
python3 -I -B - "$root" "$scratch" <<'PY'
import os
import sys

if os.name != "nt":
    print("SKIP Windows session-state checks (not running on Windows)")
    sys.exit(77)

from contextlib import contextmanager, redirect_stderr, redirect_stdout
import ctypes
from ctypes import wintypes
import errno
import hashlib
import importlib.util
import io
import json
import msvcrt
from pathlib import Path
import runpy
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch

root, scratch = map(Path, sys.argv[1:])
scratch = scratch.resolve()
sys.argv[1:] = []
day = 86400
stamp_name = "session-cleanup.stamp"
profile_script = root / "skills/odd-flow/scripts/profile.py"
install_script = root / "skills/odd-flow/scripts/install_check.py"
hook_script = root / "scripts/session-start.py"
buckets = ("prompt-sessions", "session-modes")
budget_note = ("odd-flow: session-state cleanup stopped at its time budget; "
               "it resumes from the next folder on the next start.")
nothing_removed = [f"removed 0 {kind} older than 30 days"
                   for kind in ("session binding(s)", "prompt-hook record(s)",
                                "mode-notice record(s)", "worker record(s)")]


def key(name):
    return hashlib.sha256(name.encode("ascii")).hexdigest()


def set_age(path, days):
    then = time.time() - days * day
    os.utime(path, (then, then))


def record(path, age=31):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b"{}\n")
    set_age(path, age)
    return path


def junction(link, target):
    link.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["cmd", "/c", "mklink", "/J", str(link), str(target)],
                   check=True, capture_output=True)


@contextmanager
def held(path, access, share):
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.CreateFileW.argtypes = [
        wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p,
        wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE,
    ]
    kernel32.CreateFileW.restype = wintypes.HANDLE
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    handle = kernel32.CreateFileW(str(path), access, share, None, 3, 0x02000000, None)
    assert handle != ctypes.c_void_p(-1).value, ctypes.WinError(ctypes.get_last_error())
    try:
        yield
    finally:
        kernel32.CloseHandle(handle)


GENERIC_READ, DELETE = 0x80000000, 0x00010000


class WinStateDirCheck(unittest.TestCase):
    def setUp(self):
        # Short names keep the deepest record path under MAX_PATH when TMPDIR is long.
        self.state = Path(tempfile.mkdtemp(prefix="t", dir=scratch))
        self.home = self.state / "home"
        self.odd = self.state / "odd-flow"
        self.bindings = self.odd / "sessions"
        self.claude = self.state / "claude"
        self.codex = self.state / "codex"
        self.data = self.claude / "plugins/data/odd-flow-market"
        self.agy = self.home / ".gemini/antigravity-cli/plugin_data/odd-flow"
        self.outside = self.state / "outside"
        empty = self.state / "empty-bin"
        for folder in (self.home, empty, self.outside):
            folder.mkdir(parents=True)
        self.env = {
            "PATH": str(empty),
            "SystemRoot": os.environ["SystemRoot"],
            "HOME": str(self.home),
            "USERPROFILE": str(self.home),
            "ODD_FLOW_HOME": str(self.odd),
            "CLAUDE_CONFIG_DIR": str(self.claude),
            "CODEX_HOME": str(self.codex),
            "ODD_FLOW_STATE_DIR": str(self.state / "token-state"),
            "TEMP": str(self.state),
            "TMP": str(self.state),
        }

    def run_script(self, script, *args, stdin=b"", **env):
        return subprocess.run([sys.executable, "-I", "-B", "-X", "utf8", str(script), *args], input=stdin,
                              env=dict(self.env, **env), capture_output=True)

    def prune(self, expected_code=0):
        result = self.run_script(profile_script, "prune", "--days", "30")
        self.assertEqual(result.returncode, expected_code, result)
        if expected_code == 0:
            self.assertEqual(result.stderr, b"", result)
        return result.stdout.decode().splitlines(), result.stderr.decode()

    def counts(self):
        result = self.run_script(install_script, "--json")
        return json.loads(result.stdout)["session_state"]

    def hook(self, data):
        result = self.run_script(
            hook_script, stdin=json.dumps({"session_id": "current", "source": "startup"}).encode(),
            CLAUDE_PLUGIN_DATA=str(data))
        self.assertEqual((result.returncode, result.stderr), (0, b""), result)

    def cleanup(self, data):
        with patch.dict(os.environ, self.env, clear=True):
            runpy.run_path(str(hook_script))["cleanup_session_state"](str(data))

    def load_unhurried_cleanup(self):
        """Load the hook cleanup with a budget that a slow runner cannot exhaust."""
        cleanup = runpy.run_path(str(hook_script))["cleanup_session_state"]
        cleanup.__globals__["CLEANUP_BUDGET_SECONDS"] = 3600
        return cleanup

    def module(self):
        spec = importlib.util.spec_from_file_location("odd_profile", profile_script)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def prune_in_process(self, module, **env):
        out, err = io.StringIO(), io.StringIO()
        with patch.dict(os.environ, dict(self.env, **env), clear=True), \
                redirect_stdout(out), redirect_stderr(err):
            code = module.main(["prune", "--days", "30"])
        return code, out.getvalue().splitlines(), err.getvalue().splitlines()

    def prune_retargeted(self, **env):
        """Prune in process, retargeting junction j from a to b just before the first delete."""
        alias = self.state / "j"
        junction(alias, self.state / "a")
        module = self.module()
        remove = module.remove_session_file
        calls = []

        def retarget_then_remove(path, **kwargs):
            if not calls:
                alias.rmdir()
                junction(alias, self.state / "b")
            calls.append(path)
            return remove(path, **kwargs)

        with patch.object(module, "remove_session_file", retarget_then_remove):
            code, lines, errors = self.prune_in_process(module, **env)
        self.assertEqual((code, errors), (0, []))
        self.assertEqual(len(calls), 1)
        self.assertEqual(os.path.realpath(alias), os.path.realpath(self.state / "b"))
        return lines

    def seed(self):
        old = [record(self.bindings / "old.json")]
        new = [record(self.bindings / "new.json", 0.5)]
        for data in (self.data, self.agy):
            for bucket in buckets:
                old.append(record(data / bucket / key("old")))
                new.append(record(data / bucket / key("new"), 0.5))
                new.append(record(data / bucket / "notes"))
        return old, new

    def assert_present(self, paths):
        for path in paths:
            self.assertTrue(path.is_file(), path)

    def assert_gone(self, paths):
        for path in paths:
            self.assertFalse(path.exists(), path)

    def test_install_check_counts_and_prune_removes_old_records(self):
        old, new = self.seed()
        self.assertEqual(self.counts(),
                         {"session_bindings": 2, "prompt_sessions": 4,
                          "session_modes": 4, "worker_records": 0})
        lines, _ = self.prune()
        self.assertEqual(lines, [
            "removed 1 session binding(s) older than 30 days",
            "removed 2 prompt-hook record(s) older than 30 days",
            "removed 2 mode-notice record(s) older than 30 days",
            "removed 0 worker record(s) older than 30 days",
        ])
        self.assert_gone(old)
        self.assert_present(new)

    def test_session_start_cleanup_runs_once_a_day_under_the_stamp_lock(self):
        old, new = self.seed()
        owned = [path for path in old if self.agy not in path.parents]
        foreign = [path for path in old if self.agy in path.parents]
        self.hook(self.data)
        stamp = self.data / stamp_name
        self.assertEqual(stamp.read_bytes(), b"\n")
        self.assert_gone(owned)
        self.assert_present(new + foreign)

        later = record(self.data / "prompt-sessions" / key("later"))
        self.hook(self.data)
        self.assert_present([later])

        set_age(stamp, 2)
        before = stamp.stat().st_mtime_ns
        with stamp.open("r+b") as holder:
            msvcrt.locking(holder.fileno(), msvcrt.LK_NBLCK, 1)
            try:
                self.cleanup(self.data)
                self.assert_present([later])
            finally:
                holder.seek(0)
                msvcrt.locking(holder.fileno(), msvcrt.LK_UNLCK, 1)
        self.assertEqual(stamp.stat().st_mtime_ns, before)

        self.hook(self.data)
        self.assert_gone([later])
        self.assertGreater(stamp.stat().st_mtime_ns, before)

    def test_future_stamp_is_treated_as_stale(self):
        expired = record(self.data / "prompt-sessions" / key("old"))
        stamp = record(self.data / stamp_name)
        set_age(stamp, -3600 / day)
        started = time.time()
        self.hook(self.data)
        self.assert_gone([expired])
        # File times are coarser than time.time(), so allow a second of slack.
        self.assertTrue(started - 1 <= stamp.stat().st_mtime <= time.time() + 1)

    def test_session_start_cleanup_normalizes_the_data_path(self):
        expired = [record(self.data / bucket / key("old")) for bucket in buckets]
        self.cleanup(self.data / "sub" / "..")
        self.assert_gone(expired)
        self.assertEqual((self.data / stamp_name).read_bytes(), b"\n")

    def test_exhausted_budget_leaves_a_resume_cursor(self):
        expired = [record(self.data / "prompt-sessions" / key(name)) for name in ("first", "second")]
        stamp = record(self.data / stamp_name, 2)

        def clock():
            return 100.0 if all(path.exists() for path in expired) else 101.0

        cleanup = runpy.run_path(str(hook_script))["cleanup_session_state"]
        with patch.dict(os.environ, self.env, clear=True), patch.object(time, "monotonic", clock):
            note = cleanup(str(self.data))
        self.assertEqual(note, budget_note)
        self.assertEqual(sum(path.exists() for path in expired), 1)
        self.assertEqual(stamp.read_bytes(), b"budget:2\n")

        with patch.dict(os.environ, self.env, clear=True):
            self.assertIsNone(cleanup(str(self.data)))
        self.assert_gone(expired)
        self.assertEqual(stamp.read_bytes(), b"\n")

    def test_hard_linked_stamp_stops_cleanup(self):
        expired = record(self.data / "prompt-sessions" / key("old"))
        target = record(self.outside / "target", 2)
        os.link(target, self.data / stamp_name)
        before = target.stat().st_mtime_ns
        self.cleanup(self.data)
        self.assert_present([expired])
        self.assertEqual(target.stat().st_mtime_ns, before)

    def test_directory_stamp_stops_cleanup(self):
        stamp = self.data / stamp_name
        expired = [record(folder / bucket / key("old"))
                   for folder in (self.data, stamp) for bucket in buckets]
        before = stamp.stat().st_mtime_ns
        cleanup = self.load_unhurried_cleanup()
        with patch.dict(os.environ, self.env, clear=True):
            cleanup(str(self.data))
        self.assert_present(expired)
        self.assertEqual((stamp.is_dir(), stamp.stat().st_mtime_ns), (True, before))

    def test_junction_stamp_stops_cleanup(self):
        target = self.outside / "stamp-target"
        expired = [record(folder / bucket / key("old"))
                   for folder in (self.data, target) for bucket in buckets]
        stamp = self.data / stamp_name
        junction(stamp, target)
        before = stamp.lstat().st_mtime_ns, target.stat().st_mtime_ns
        cleanup = self.load_unhurried_cleanup()
        with patch.dict(os.environ, self.env, clear=True):
            cleanup(str(self.data))
        self.assert_present(expired)
        self.assertEqual((stamp.lstat().st_mtime_ns, target.stat().st_mtime_ns), before)
        self.assertTrue(stamp.lstat().st_file_attributes & 0x0400)  # FILE_ATTRIBUTE_REPARSE_POINT
        self.assertEqual(os.path.realpath(stamp), os.path.realpath(target))

    def test_junction_state_directories_are_not_followed(self):
        outside = [record(self.outside / "bindings" / "old.json")]
        outside += [record(self.outside / name / bucket / key("old"))
                    for name in ("root", "buckets") for bucket in buckets]
        junction(self.bindings, self.outside / "bindings")
        junction(self.claude / "plugins/data/odd-flow-junction", self.outside / "root")
        for bucket in buckets:
            junction(self.agy / bucket, self.outside / "buckets" / bucket)
        self.assertEqual(self.counts(),
                         {"session_bindings": 0, "prompt_sessions": 0,
                          "session_modes": 0, "worker_records": 0})
        lines, _ = self.prune()
        self.assertEqual(lines, [
            "no session bindings",
            "removed 0 prompt-hook record(s) older than 30 days",
            "removed 0 mode-notice record(s) older than 30 days",
            "removed 0 worker record(s) older than 30 days",
        ])
        self.cleanup(self.agy)
        self.assert_present(outside)

    def test_session_start_skips_a_junction_data_directory(self):
        outside = [record(self.outside / bucket / key("old")) for bucket in buckets]
        binding = record(self.bindings / "old.json")
        linked = self.state / "linked-data"
        junction(linked, self.outside)
        self.cleanup(linked)
        self.assertFalse((self.outside / stamp_name).exists())
        self.assert_present(outside + [binding])

    def test_stamp_open_stays_on_the_pinned_data_directory_after_an_ancestor_junction_is_retargeted(self):
        pinned_data, other_data = (self.state / side / "d" for side in "ab")
        for folder in (pinned_data, other_data):
            folder.mkdir(parents=True)
        alias = self.state / "j"
        junction(alias, self.state / "a")
        cleanup = self.load_unhurried_cleanup()
        load = runpy.run_path

        def retarget_after_pin(path, *args, **kwargs):
            helpers = load(path, *args, **kwargs)
            pin = helpers["_open_state_dir"]

            @contextmanager
            def pin_then_retarget(*pin_args, **pin_kwargs):
                with pin(*pin_args, **pin_kwargs) as pinned:
                    alias.rmdir()
                    junction(alias, self.state / "b")
                    yield pinned

            helpers["_open_state_dir"] = pin_then_retarget
            return helpers

        with patch.dict(os.environ, self.env, clear=True), \
                patch.object(runpy, "run_path", retarget_after_pin):
            cleanup(str(alias / "d"))
        self.assertEqual(os.path.realpath(alias), os.path.realpath(self.state / "b"))
        self.assertEqual(((pinned_data / stamp_name).exists(), (other_data / stamp_name).exists()),
                         (True, False))
        self.assertEqual((pinned_data / stamp_name).read_bytes(), b"\n")

    def test_prune_stays_on_the_pinned_data_directory_after_an_ancestor_junction_is_retargeted(self):
        pinned, other = ([record(self.state / side / "d" / bucket / key("old")) for bucket in buckets]
                         for side in "ab")
        alias = self.state / "j"
        junction(alias, self.state / "a")
        cleanup = self.load_unhurried_cleanup()
        load = runpy.run_path

        def retarget_before_prune(path, *args, **kwargs):
            helpers = load(path, *args, **kwargs)
            prune = helpers["prune_session_state"]

            def retarget_then_prune(*prune_args, **prune_kwargs):
                alias.rmdir()
                junction(alias, self.state / "b")
                return prune(*prune_args, **prune_kwargs)

            helpers["prune_session_state"] = retarget_then_prune
            return helpers

        with patch.dict(os.environ, self.env, clear=True), \
                patch.object(runpy, "run_path", retarget_before_prune):
            cleanup(str(alias / "d"))
        self.assertEqual(os.path.realpath(alias), os.path.realpath(self.state / "b"))
        self.assert_present(other)
        self.assert_gone(pinned)

    def test_symlinks_are_neither_scanned_nor_removed(self):
        target = record(self.outside / "old.json")
        bucket_target = record(self.outside / "bucket" / key("old"))
        link = self.bindings / "link.json"
        bucket_link = self.data / "prompt-sessions"
        link.parent.mkdir(parents=True)
        self.data.mkdir(parents=True)
        try:
            os.symlink(target, link)
            os.symlink(bucket_target.parent, bucket_link, target_is_directory=True)
        except OSError as exc:
            if exc.winerror != 1314:
                raise
            print("SKIP symlink checks (creating symlinks needs Developer Mode or elevation)")
            self.skipTest("symlinks are not permitted")
        self.assertEqual(self.counts(),
                         {"session_bindings": 0, "prompt_sessions": 0,
                          "session_modes": 0, "worker_records": 0})
        self.prune()
        self.assertTrue(link.is_symlink() and bucket_link.is_symlink())
        self.assert_present([target, bucket_target])

    def test_pinned_state_directories_cannot_be_renamed_or_removed(self):
        folder = self.data / "prompt-sessions"
        folder.mkdir(parents=True)
        module = self.module()
        with module._open_state_dir(self.data.parent, self.data.name, folder.name) as pinned:
            self.assertIsNotNone(pinned)
            for pinned_path in (folder, self.data, self.data.parent):
                with self.assertRaises(OSError):
                    os.rename(pinned_path, pinned_path.with_name("moved"))
            with self.assertRaises(OSError):
                os.rmdir(folder)
        os.rename(folder, folder.with_name("moved"))

    def test_pinned_base_directory_cannot_be_renamed_or_removed(self):
        folder = self.state / "root"
        folder.mkdir()
        module = self.module()
        with module._open_state_dir(folder) as pinned:
            self.assertIsNotNone(pinned)
            with self.assertRaises(OSError):
                os.rename(folder, folder.with_name("moved"))
            with self.assertRaises(OSError):
                os.rmdir(folder)
        os.rmdir(folder)

    def test_held_state_directory_is_skipped_with_an_error(self):
        for name, access, share in (("exclusive", GENERIC_READ, 0), ("delete-access", DELETE, 7)):
            with self.subTest(name):
                locked = record(self.bindings / f"{name}.json")
                other = record(self.data / "prompt-sessions" / key(name))
                with held(self.bindings, access, share):
                    lines, errors = self.prune(2)
                self.assertIn(f"{self.bindings}: cannot read session bindings:", errors)
                self.assertEqual(lines[0], "removed 0 session binding(s) older than 30 days")
                self.assert_present([locked])
                self.assert_gone([other])
                locked.unlink()

    def test_pinned_listing_error_includes_the_directory_path(self):
        target = record(self.bindings / "old.json")
        module = self.module()
        error = ctypes.WinError(87)

        def failed_entries(kernel32, parent):
            yield from ()
            raise error

        with patch.object(module, "_windows_directory_entries", failed_entries):
            code, lines, errors = self.prune_in_process(module)
        self.assertEqual((code, lines, errors), (2, nothing_removed, [
            f"odd-flow: {self.bindings}: cannot read session bindings: {error}: {str(self.bindings)!r}",
        ]))
        self.assert_present([target])

    def test_held_state_file_is_skipped_with_an_error(self):
        locked = record(self.bindings / "locked.json")
        other = record(self.bindings / "other.json")
        with held(locked, GENERIC_READ, 0):
            lines, errors = self.prune(2)
        sharing = ctypes.WinError(32)
        detail = OSError(sharing.errno, sharing.strerror, str(locked))
        self.assertEqual(errors.splitlines(), [f"odd-flow: {locked}: cannot remove session binding: {detail}"])
        self.assertEqual(lines[0], "removed 1 session binding(s) older than 30 days")
        self.assert_present([locked])
        self.assert_gone([other])

    def test_replaced_file_is_not_deleted(self):
        target = record(self.bindings / "old.json")
        replacement = record(self.outside / "replacement")
        module = self.module()
        remove = module.remove_session_file
        deletions = []
        load = ctypes.WinDLL

        def recording_dll(name, *args, **kwargs):
            library = load(name, *args, **kwargs)
            if name.lower() != "kernel32":
                return library
            real = library.SetFileInformationByHandle

            class Recorder:
                def __call__(self, *call):
                    deletions.append(call)
                    return real(*call)

            library.SetFileInformationByHandle = Recorder()
            return library

        def replace_then_remove(path, **kwargs):
            os.replace(replacement, path)
            return remove(path, **kwargs)

        errors = []
        with patch.dict(os.environ, self.env, clear=True), \
                patch.object(module, "remove_session_file", replace_then_remove), \
                patch.object(ctypes, "WinDLL", recording_dll), \
                patch.object(os, "unlink") as unlink:
            counts = module.prune_session_state([], time.time() - 30 * day, errors=errors)
        self.assertEqual(counts["session_bindings"], 0)
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("changed since it was scanned", str(errors[0]))
        self.assertEqual((deletions, unlink.call_count), ([], 0))
        self.assert_present([target])

    def test_retargeted_ancestor_does_not_redirect_prune(self):
        old, twin = (record(self.state / side / "s" / "sessions" / "old.json") for side in "ab")
        lines = self.prune_retargeted(ODD_FLOW_HOME=str(self.state / "j" / "s"))
        self.assertEqual(lines[0], "removed 1 session binding(s) older than 30 days")
        self.assert_gone([old])
        self.assert_present([twin])

    def test_retargeted_plugin_data_ancestor_does_not_redirect_prune(self):
        name = Path("plugins/data/odd-flow-m/prompt-sessions") / key("old")
        old, twin = (record(self.state / side / "c" / name) for side in "ab")
        lines = self.prune_retargeted(CLAUDE_CONFIG_DIR=str(self.state / "j" / "c"))
        self.assertEqual(lines[1], "removed 1 prompt-hook record(s) older than 30 days")
        self.assert_gone([old])
        self.assert_present([twin])

    def test_relative_opens_do_not_request_backup_intent(self):
        old, new = self.seed()
        module = self.module()
        win32 = module._win32
        options = []

        def recording_win32():
            kernel32 = win32()
            create = kernel32._nt_create_file
            kernel32._nt_create_file = lambda *args: options.append(args[8]) or create(*args)
            return kernel32

        with patch.object(module, "_win32", recording_win32):
            code, _, errors = self.prune_in_process(module)
        self.assertEqual((code, errors), (0, []))
        self.assertTrue(options)
        self.assertEqual([option for option in options if option & 0x4000], [])  # FILE_OPEN_FOR_BACKUP_INTENT
        self.assert_gone(old)
        self.assert_present(new)

    def test_zero_listed_file_id_fails_closed(self):
        old, new = self.seed()
        module = self.module()
        entries = module._windows_directory_entries

        def zero_file_ids(kernel32, handle):
            for name, attrs, mtime, file_id in entries(kernel32, handle):
                yield name, attrs, mtime, file_id if attrs & 0x10 else bytes(16)

        with patch.object(module, "_windows_directory_entries", zero_file_ids):
            code, lines, errors = self.prune_in_process(module)
        self.assertEqual((code, lines), (2, nothing_removed))
        self.assertEqual(len(errors), len(old), errors)
        self.assertTrue(all(error.endswith("no file ID") for error in errors), errors)
        self.assert_present(old + new)

    def test_zero_listed_directory_id_skips_plugin_data(self):
        old, new = self.seed()
        module = self.module()
        entries = module._windows_directory_entries

        def zero_directory_ids(kernel32, handle):
            for name, attrs, mtime, file_id in entries(kernel32, handle):
                yield name, attrs, mtime, bytes(16) if attrs & 0x10 else file_id

        with patch.object(module, "_windows_directory_entries", zero_directory_ids):
            code, lines, errors = self.prune_in_process(module)
        self.assertEqual((code, lines[1:]), (2, nothing_removed[1:]))
        self.assertEqual(len(errors), 2, errors)
        self.assertTrue(all(error.endswith("cannot discover plugin data: no file ID") for error in errors), errors)
        self.assert_present(old[1:] + new)

    def delete_pending(self, module, matches):
        """Fail the relative opens whose access matches with an unmapped NTSTATUS."""
        relative = module._windows_relative_handle

        @contextmanager
        def pending(kernel32, parent, name, access, share):
            real = kernel32._nt_create_file
            if matches(access):
                kernel32._nt_create_file = lambda *args: 0xC0000056  # STATUS_DELETE_PENDING
            try:
                with relative(kernel32, parent, name, access, share) as handle:
                    yield handle
            finally:
                kernel32._nt_create_file = real

        return patch.object(module, "_windows_relative_handle", pending)

    def test_unmapped_ntstatus_keeps_the_file(self):
        target = record(self.bindings / "old.json")
        module = self.module()
        with self.delete_pending(module, lambda access: access & DELETE):
            code, lines, errors = self.prune_in_process(module)
        self.assertEqual((code, lines, errors), (2, nothing_removed, [
            f"odd-flow: {target}: cannot remove session binding: "
            "[Errno 5] cannot open relative state entry (NTSTATUS 0xC0000056)",
        ]))
        self.assert_present([target])

    def test_unmapped_ntstatus_on_inspect_names_the_path_once(self):
        target = record(self.bindings / "old.json")
        module = self.module()
        with patch.dict(os.environ, self.env, clear=True), \
                self.delete_pending(module, lambda access: access == 0x80), \
                self.assertRaises(module.ProfileError) as raised:
            module.list_session_state([])
        self.assertEqual(
            str(raised.exception),
            f"{target}: cannot inspect session binding: "
            "[Errno 5] cannot open relative state entry (NTSTATUS 0xC0000056)",
        )
        self.assert_present([target])

    def test_unmapped_ntstatus_on_a_state_directory_names_the_path_once(self):
        target = record(self.bindings / "old.json")
        module = self.module()
        with patch.dict(os.environ, self.env, clear=True), \
                self.delete_pending(module, lambda access: access == 0x81), \
                self.assertRaises(module.ProfileError) as raised:
            module.list_session_state([])
        self.assertEqual(
            str(raised.exception),
            f"{self.bindings}: cannot read session bindings: "
            "[Errno 5] cannot open relative state entry (NTSTATUS 0xC0000056)",
        )
        self.assert_present([target])

    def test_unmapped_ntstatus_on_discovery_names_the_path_once(self):
        target = record(self.data / "prompt-sessions" / key("old"))
        module = self.module()
        with patch.dict(os.environ, self.env, clear=True), \
                self.delete_pending(module, lambda access: access == 0x80), \
                self.assertRaises(module.ProfileError) as raised:
            list(module.discover_plugin_data_dirs())
        self.assertEqual(
            str(raised.exception),
            f"{self.data}: cannot discover plugin data: "
            "[Errno 5] cannot open relative state entry (NTSTATUS 0xC0000056)",
        )
        self.assert_present([target])

    def test_discovery_bounds_errors_per_root(self):
        data_root = self.data.parent
        names = [f"odd-flow-{index:02d}" for index in range(10)]
        extra_names = (
            "odd-flow-z0",
            "odd-flow-z1",
            "odd-flow-z2",
            "odd-flow-z3",
            "odd-flow-z4",
            "odd-flow-z5",
        )
        for name in (*names, *extra_names):
            (data_root / name).mkdir(parents=True)
        status_by_name = {
            **dict.fromkeys(names, 0xC0000022),  # STATUS_ACCESS_DENIED -> WinError(5) (EACCES)
            "odd-flow-z0": 0xC0000043,  # STATUS_SHARING_VIOLATION -> WinError(32) (EACCES)
            "odd-flow-z1": 0xC0000056,  # STATUS_DELETE_PENDING -> unmapped EIO
            "odd-flow-z2": 0xC000000D,  # STATUS_INVALID_PARAMETER -> unmapped EIO
            "odd-flow-z3": 0xC000000E,  # STATUS_NO_SUCH_DEVICE -> unmapped EIO
            "odd-flow-z4": 0xC0000010,  # STATUS_INVALID_DEVICE_REQUEST -> unmapped EIO
            "odd-flow-z5": 0xC0000023,  # STATUS_BUFFER_TOO_SMALL -> suppressed at 10-report cap
        }
        module = self.module()
        real_entries = module._windows_directory_entries
        real_relative = module._windows_relative_handle

        def sorted_entries(kernel32, handle):
            return sorted(real_entries(kernel32, handle), key=lambda item: item[0])

        @contextmanager
        def failing_relative(kernel32, parent, name, access, share):
            real_create = kernel32._nt_create_file
            if access == 0x80 and name in status_by_name:
                status = status_by_name[name]
                kernel32._nt_create_file = lambda *args, code=status: code
            try:
                with real_relative(kernel32, parent, name, access, share) as handle:
                    yield handle
            finally:
                kernel32._nt_create_file = real_create

        def win_message(name, win_code):
            entry_path = data_root / name
            win_err = ctypes.WinError(win_code)
            detail = OSError(win_err.errno, win_err.strerror, str(entry_path))
            return f"{entry_path}: cannot discover plugin data: {detail}"

        def nt_message(name, status):
            entry_path = data_root / name
            return (
                f"{entry_path}: cannot discover plugin data: "
                f"[Errno {errno.EIO}] cannot open relative state entry (NTSTATUS 0x{status:08X})"
            )

        errors = []
        with patch.dict(os.environ, self.env, clear=True), \
                patch.object(module, "_windows_directory_entries", sorted_entries), \
                patch.object(module, "_windows_relative_handle", failing_relative):
            found = list(module.discover_plugin_data_dirs(errors=errors))
        self.assertEqual(found, [])
        self.assertEqual([str(error) for error in errors], [
            *(win_message(name, 5) for name in names[:5]),
            win_message("odd-flow-z0", 32),
            nt_message("odd-flow-z1", 0xC0000056),
            nt_message("odd-flow-z2", 0xC000000D),
            nt_message("odd-flow-z3", 0xC000000E),
            nt_message("odd-flow-z4", 0xC0000010),
            f"{data_root}: cannot discover plugin data: 6 more error(s) suppressed",
        ])

    def test_ordinary_eio_during_pinned_remove_keeps_the_path(self):
        target = record(self.bindings / "old.json")
        module = self.module()
        error = OSError(errno.EIO, "read failed")
        with patch.object(module, "_windows_state_file_matches", side_effect=error):
            code, lines, errors = self.prune_in_process(module)
        self.assertEqual((code, lines, errors), (2, nothing_removed, [
            f"odd-flow: {target}: cannot remove session binding: [Errno 5] read failed: {str(target)!r}",
        ]))
        self.assert_present([target])

    def test_ordinary_eio_during_inspect_keeps_the_path(self):
        target = record(self.bindings / "old.json")
        module = self.module()
        error = OSError(errno.EIO, "read failed")
        with patch.dict(os.environ, self.env, clear=True), \
                patch.object(module, "_windows_state_file_matches", side_effect=error), \
                self.assertRaises(module.ProfileError) as raised:
            module.list_session_state([])
        self.assertEqual(
            str(raised.exception),
            f"{target}: cannot inspect session binding: [Errno 5] read failed: {str(target)!r}",
        )

    def test_file_id_info_unsupported_fails_closed(self):
        self.assert_file_id_info_fails_closed("unsupported")

    def test_file_id_info_zero_fails_closed(self):
        self.assert_file_id_info_fails_closed("zero")

    def assert_file_id_info_fails_closed(self, failure):
        old, new = self.seed()
        runner = self.state / "bad-id.py"
        runner.write_text("""
import ctypes
import os
import runpy
import sys

load = ctypes.WinDLL
failure = sys.argv[2]


def bad_id_dll(name, *args, **kwargs):
    library = load(name, *args, **kwargs)
    if name.lower() != "kernel32":
        return library
    query = library.GetFileInformationByHandleEx

    def bad_id(handle, info_class, pointer, size):
        if info_class != 18:  # FileIdInfo
            return query(handle, info_class, pointer, size)
        tag = (ctypes.c_uint32 * 2)()  # FILE_ATTRIBUTE_TAG_INFO
        if query(handle, 9, ctypes.byref(tag), ctypes.sizeof(tag)) and tag[0] & 0x10:
            return query(handle, info_class, pointer, size)
        if failure == "unsupported":
            ctypes.set_last_error(50)  # ERROR_NOT_SUPPORTED
            return 0
        result = query(handle, info_class, pointer, size)
        if result:
            ctypes.memset(pointer, 0, size)
        return result

    library.GetFileInformationByHandleEx = bad_id
    library.SetFileInformationByHandle = lambda *call: print("SetFileInformationByHandle") or 1
    return library


ctypes.WinDLL = bad_id_dll
os.unlink = lambda *args, **kwargs: print("os.unlink")
script = sys.argv[1]
sys.argv = [script, "prune"]
runpy.run_path(script, run_name="__main__")
""", encoding="utf-8")
        result = self.run_script(runner, str(profile_script), failure)
        self.assertEqual(result.returncode, 2, result)
        self.assertEqual(result.stdout.decode().splitlines(), [
            "removed 0 session binding(s) older than 30 days",
            "removed 0 prompt-hook record(s) older than 30 days",
            "removed 0 mode-notice record(s) older than 30 days",
            "removed 0 worker record(s) older than 30 days",
        ])
        errors = result.stderr.decode().splitlines()
        self.assertEqual(len(errors), len(old), errors)
        for error in errors:
            self.assertTrue(error.endswith("no file ID"), error)
        self.assert_present(old + new)

    def test_prune_keeps_fresh_binding(self):
        old = record(self.bindings / "old.json")
        fresh = record(self.bindings / "new.json", 0.5)
        lines, _ = self.prune()
        self.assertEqual(lines[0], "removed 1 session binding(s) older than 30 days")
        self.assert_gone([old])
        self.assert_present([fresh])

    def test_missing_win32_symbol_fails_closed(self):
        old, new = self.seed()
        runner = self.state / "missing-symbol.py"
        runner.write_text("""
import ctypes
import runpy
import sys

load = ctypes.WinDLL


class Partial:
    def __init__(self, library):
        self.library = library

    def __getattr__(self, name):
        if name == "SetFileInformationByHandle":
            raise AttributeError("function 'SetFileInformationByHandle' not found")
        return getattr(self.library, name)


ctypes.WinDLL = lambda *args, **kwargs: Partial(load(*args, **kwargs))
script = sys.argv[1]
sys.argv = [script, "prune"]
runpy.run_path(script, run_name="__main__")
""", encoding="utf-8")
        result = self.run_script(runner, str(profile_script))
        self.assertEqual((result.returncode, result.stdout), (2, b""), result)
        self.assertIn(b"requires Windows Win32 handle support", result.stderr)
        self.assert_present(old + new)

    def test_non_directory_state_path_fails(self):
        self.odd.mkdir()
        self.bindings.write_bytes(b"")
        lines, errors = self.prune(2)
        self.assertEqual(lines[0], "removed 0 session binding(s) older than 30 days")
        self.assertEqual(errors.splitlines(), [
            f"odd-flow: {self.bindings}: cannot read session bindings: "
            f"[Errno 20] Not a directory: {str(self.bindings)!r}",
        ])

    def test_worker_records_prune_only_when_orphaned(self):
        worker_buckets = ("worker-surfaces", "worker-roles", "worker-action-grants", "writer-launches")
        orphans = [record(self.data / wb / key("orphan-old")) for wb in worker_buckets]
        young = record(self.data / "worker-roles" / key("orphan-young"), 0.5)
        active_prompt = record(self.data / "prompt-sessions" / key("active"), 0.5)
        active_workers = [record(self.data / wb / key("active")) for wb in worker_buckets]
        notes = record(self.data / "worker-roles" / "notes")
        self.assertEqual(self.counts(), {
            "session_bindings": 0, "prompt_sessions": 1, "session_modes": 0, "worker_records": 9,
        })
        lines, _ = self.prune()
        self.assertEqual(lines, [
            "no session bindings",
            "removed 0 prompt-hook record(s) older than 30 days",
            "removed 0 mode-notice record(s) older than 30 days",
            "removed 4 worker record(s) older than 30 days",
        ])
        self.assert_gone(orphans)
        self.assert_present([young, active_prompt, *active_workers, notes])

        # Removing an expired prompt-sessions record makes its worker records orphaned in the same pass.
        cascade_prompt = record(self.data / "prompt-sessions" / key("cascade"))
        cascade_worker = record(self.data / "worker-roles" / key("cascade"))
        lines, _ = self.prune()
        self.assertEqual(lines, [
            "no session bindings",
            "removed 1 prompt-hook record(s) older than 30 days",
            "removed 0 mode-notice record(s) older than 30 days",
            "removed 1 worker record(s) older than 30 days",
        ])
        self.assert_gone([cascade_prompt, cascade_worker])

        # Failing to inspect the sibling prompt-sessions record keeps the worker record.
        doubt_worker = record(self.data / "worker-roles" / key("doubt"))
        module = self.module()
        with self.delete_pending(module, lambda access: access == 0x80):
            code, lines, errors = self.prune_in_process(module)
        self.assertEqual((code, lines), (2, [
            "removed 0 session binding(s) older than 30 days",
            "removed 0 prompt-hook record(s) older than 30 days",
            "removed 0 mode-notice record(s) older than 30 days",
            "removed 0 worker record(s) older than 30 days",
        ]))
        self.assertTrue(errors and "cannot inspect prompt-hook record" in errors[0], errors)
        self.assert_present([doubt_worker, active_prompt, *active_workers])

    def test_junction_prompt_sessions_keeps_worker_records(self):
        outside = self.outside / "linked-prompts"
        outside.mkdir(parents=True, exist_ok=True)
        (outside / key("linked")).write_bytes(b"worker")
        self.data.mkdir(parents=True, exist_ok=True)
        junction(self.data / "prompt-sessions", outside)
        worker_buckets = ("worker-surfaces", "worker-roles", "worker-action-grants", "writer-launches")
        workers = [record(self.data / wb / key("linked")) for wb in worker_buckets]
        lines, _ = self.prune()
        self.assertEqual(lines, [
            "no session bindings",
            "removed 0 prompt-hook record(s) older than 30 days",
            "removed 0 mode-notice record(s) older than 30 days",
            "removed 0 worker record(s) older than 30 days",
        ])
        self.assert_present(workers)
        self.cleanup(self.data)
        self.assert_present(workers)


unittest.main(verbosity=2)
PY
