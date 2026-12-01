#!/usr/bin/env bash
# Plugin data discovery names the entry that failed and bounds the errors it reports per root.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$scratch"' EXIT
python3 -I - "$root" "$scratch" <<'PY'
import errno
import os
from pathlib import Path
import runpy
import sys
import unittest
from unittest.mock import patch

root, scratch = map(Path, sys.argv[1:])
sys.argv[1:] = []


@unittest.skipIf(os.name == "nt", "the Windows discovery path is covered by win-state-dir-check.sh")
class DiscoveryErrorsCheck(unittest.TestCase):
    def setUp(self):
        self.state = scratch / self._testMethodName
        self.data = self.state / "claude" / "plugins" / "data"
        self.env = {
            "PATH": os.environ["PATH"],
            "HOME": str(self.state / "home"),
            "ODD_FLOW_HOME": str(self.state / "odd-flow"),
            "CLAUDE_CONFIG_DIR": str(self.state / "claude"),
            "CODEX_HOME": str(self.state / "codex"),
        }
        self.module = runpy.run_path(str(root / "skills/odd-flow/scripts/profile.py"))

    def discover(self, failures, *, collect=True):
        """Run discovery with lstat failing on the named entries; return (found, messages)."""
        for name in failures:
            (self.data / name).mkdir(parents=True)
        real_lstat, real_listdir = os.lstat, os.listdir

        def lstat(path, *args, dir_fd=None, **kwargs):
            if dir_fd is not None and path in failures:
                failure = failures[path]
                if isinstance(failure, BaseException):
                    raise failure
                raise OSError(failure, os.strerror(failure))
            return real_lstat(path, *args, dir_fd=dir_fd, **kwargs)

        def listdir(path="."):
            return sorted(real_listdir(path))

        errors = [] if collect else None
        with patch.dict(os.environ, self.env, clear=True), \
                patch("os.lstat", lstat), patch("os.listdir", listdir):
            found = list(self.module["discover_plugin_data_dirs"](errors=errors))
        return found, [str(error) for error in errors or []]

    def message(self, name, code=errno.EACCES):
        path = self.data / name
        return f"{path}: cannot discover plugin data: {OSError(code, os.strerror(code), str(path))}"

    def test_entry_failure_names_the_entry(self):
        found, messages = self.discover({"odd-flow-one": errno.EACCES})
        self.assertEqual(found, [])
        self.assertEqual(messages, [self.message("odd-flow-one")])

    def test_later_distinct_error_is_reported_with_its_entry(self):
        _, messages = self.discover({"odd-flow-one": errno.EACCES, "odd-flow-two": errno.EIO})
        self.assertEqual(messages, [self.message("odd-flow-one"), self.message("odd-flow-two", errno.EIO)])

    def test_many_failing_entries_are_bounded_per_root(self):
        names = [f"odd-flow-{index:02d}" for index in range(20)]
        _, messages = self.discover(dict.fromkeys(names, errno.EACCES))
        self.assertEqual(messages, [
            *(self.message(name) for name in names[:5]),
            f"{self.data}: cannot discover plugin data: 15 more error(s) suppressed",
        ])

    def test_distinct_error_after_a_flood_is_not_suppressed(self):
        names = [f"odd-flow-{index:02d}" for index in range(20)]
        failures = {**dict.fromkeys(names, errno.EACCES), "odd-flow-zz": errno.EIO}
        _, messages = self.discover(failures)
        self.assertEqual(messages, [
            *(self.message(name) for name in names[:5]),
            self.message("odd-flow-zz", errno.EIO),
            f"{self.data}: cannot discover plugin data: 15 more error(s) suppressed",
        ])

    def test_distinct_errors_are_capped_at_ten_per_root(self):
        codes = (
            errno.EACCES,
            errno.EIO,
            errno.EPERM,
            errno.EBADF,
            errno.EBUSY,
            errno.EINVAL,
            errno.ELOOP,
            errno.EMFILE,
            errno.ENFILE,
            errno.ENAMETOOLONG,
            errno.EROFS,
            errno.EFAULT,
        )
        failures = {f"odd-flow-{index:02d}": code for index, code in enumerate(codes)}
        _, messages = self.discover(failures)
        self.assertEqual(messages, [
            *(self.message(name, code) for name, code in list(failures.items())[:10]),
            f"{self.data}: cannot discover plugin data: 2 more error(s) suppressed",
        ])

    def test_distinct_winerror_after_same_errno_flood_is_not_suppressed(self):
        def access_denied(winerror):
            exc = OSError(errno.EACCES, os.strerror(errno.EACCES))
            exc.winerror = winerror
            return exc

        names = [f"odd-flow-{index:02d}" for index in range(10)]
        failures = {
            **{name: access_denied(5) for name in names},
            "odd-flow-zz": access_denied(32),
        }
        _, messages = self.discover(failures)
        self.assertEqual(messages, [
            *(self.message(name, errno.EACCES) for name in names[:5]),
            self.message("odd-flow-zz", errno.EACCES),
            f"{self.data}: cannot discover plugin data: 5 more error(s) suppressed",
        ])

    def test_distinct_ntstatus_and_type_after_same_errno_flood_are_not_suppressed(self):
        unmapped_type = self.module["_UnmappedNtStatusError"]

        def unmapped(status):
            exc = unmapped_type(errno.EIO, f"cannot open relative state entry (NTSTATUS 0x{status:08X})")
            exc.ntstatus = status
            return exc

        names = [f"odd-flow-{index:02d}" for index in range(10)]
        later_unmapped = unmapped(0xC000000D)
        failures = {
            **{name: unmapped(0xC0000056) for name in names},
            "odd-flow-zy": later_unmapped,
            "odd-flow-zz": errno.EIO,
        }
        _, messages = self.discover(failures)
        first_detail = str(unmapped(0xC0000056))
        self.assertEqual(messages, [
            *(f"{self.data / name}: cannot discover plugin data: {first_detail}" for name in names[:5]),
            f"{self.data / 'odd-flow-zy'}: cannot discover plugin data: {later_unmapped}",
            self.message("odd-flow-zz", errno.EIO),
            f"{self.data}: cannot discover plugin data: 5 more error(s) suppressed",
        ])

    def test_without_an_error_list_the_first_failure_raises_naming_the_entry(self):
        with self.assertRaises(self.module["ProfileError"]) as raised:
            self.discover({"odd-flow-one": errno.EACCES}, collect=False)
        self.assertEqual(str(raised.exception), self.message("odd-flow-one"))


unittest.main(verbosity=2)
PY
