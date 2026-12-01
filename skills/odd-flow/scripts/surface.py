#!/usr/bin/env python3
"""Validate the edit surface declared in a bounded writer spec."""

import argparse
import glob
import hashlib
import hmac
import json
import ntpath
import os
from pathlib import Path
import posixpath
import re
import stat
import sys

ROLE = "# Role: write"
HEADING = "## Allowed edit surfaces"
ATX_HEADING = re.compile(r"^ {0,3}#{1,6}(?:[ \t]|$)")
SETEXT_UNDERLINE = re.compile(r"^ {0,3}(?:=+|-+)[ \t]*$")
FENCE = re.compile(r"^ {0,3}(~{3,}|`{3,})(.*)$")
LIST_OR_QUOTE = re.compile(r"^(?:[-*+>]|\d+[.)])[ \t]+")
# Workspace files that decide what an agent runs, loads or may do, matched casefolded at any depth.
AGENT_CONFIG_PATTERNS = (
    # Claude Code: settings and MCP files register hooks, permissions and servers; the folders hold what it runs or loads.
    r"\.claude/(?:settings(?:\.local)?\.json\Z|(?:hooks|agents|skills|commands)/)",
    r"\.mcp\.json\Z",
    # Codex: configuration and hooks run commands; rules and agents change what it may do and run.
    r"\.codex/(?:(?:config\.toml|hooks\.json)\Z|(?:rules|hooks|agents)/)",
    # Antigravity, in each customization root: registrations, agents and plugin folders. Files directly in plugins/ stay open.
    r"(?:\.agents|\.agent|_agents|_agent)/"
    r"(?:(?:hooks|mcp_config|plugins|skills|agents)\.json\Z|agents/|plugins/[^/]+/)",
)
AGENT_CONFIG = re.compile(rf"(?:\A|/)(?:{'|'.join(AGENT_CONFIG_PATTERNS)})")
# Customization root folder names matched by AGENT_CONFIG_PATTERNS; keep both in sync.
AGENT_CONFIG_ROOTS = frozenset({".claude", ".codex", ".agents", ".agent", "_agents", "_agent"})
SNAPSHOT_VERSION = 2
SNAPSHOT_TYPES = frozenset({"file", "symlink", "other"})
HEX_SHA256 = re.compile(r"[0-9a-f]{64}\Z")


class SurfaceError(ValueError):
    """A spec file or declaration could not be validated."""


def is_writer(spec):
    return next(
        (line.strip().casefold() for line in spec.lstrip("\ufeff").splitlines() if line.strip()), ""
    ) == ROLE.casefold()


def read_spec(path):
    try:
        path = Path(path)
        if not path.is_file():
            raise OSError("not a readable regular file")
        return path.read_text(encoding="utf-8")
    except (OSError, ValueError) as exc:
        raise SurfaceError(f"cannot read spec file {str(path)!r}: {exc}") from exc


def validate_entry(entry):
    parts = [part for part in re.split(r"[/\\]", entry) if part not in {"", "."}]
    if not entry:
        rule = "entry is empty"
    elif not parts and not entry.startswith("\\"):
        rule = "the repository root is not an edit surface"
    elif entry.startswith(("/", "\\")) or ntpath.splitdrive(entry)[0]:
        rule = "an absolute path or drive-qualified path is not repo-relative"
    elif entry.startswith("~") or parts[0].startswith("~"):
        rule = "a home-relative path is not repo-relative"
    elif ".." in parts:
        rule = "a parent segment ('..') is not permitted"
    elif glob.has_magic(parts[0]):
        rule = "a wildcard is not permitted in the first path segment"
    elif re.search(r"<[^<>]*>", entry):
        rule = "replace the unfilled template placeholder"
    elif any(char in entry for char in "`${},"):
        rule = "backticks, dollar signs, braces and commas are not permitted in a path entry"
    elif LIST_OR_QUOTE.match(entry):
        rule = "a list or quote marker is not permitted in a path entry"
    else:
        return
    raise SurfaceError(f"{entry!r}: {rule}")


def outside_fences(spec, unclosed):
    """Yield lines outside code fences; append the opening line number of a fence left open to unclosed."""
    fence = None
    for number, line in enumerate(spec.splitlines(), 1):
        match = FENCE.match(line)
        if fence:
            if match and match[1].startswith(fence) and not match[2].strip():
                fence = None
        elif match and (match[1][0] == "~" or "`" not in match[2]):
            fence, opened = match[1], number
        else:
            yield line
            continue
        # Keep a boundary so lines across a fence cannot form a setext heading.
        yield ""
    if fence:
        unclosed.append(opened)


def check(spec):
    """Return normalized entries from all exact surface sections, or raise SurfaceError."""
    unclosed = []
    lines = list(outside_fences(spec, unclosed))
    entries = []
    section_start = None
    for i, line in enumerate(lines):
        if line == HEADING or ATX_HEADING.match(line) or (
            line.strip() and i + 1 < len(lines) and SETEXT_UNDERLINE.fullmatch(lines[i + 1])
        ):
            if section_start == len(entries):
                raise SurfaceError(f"{HEADING} is empty; list at least one repo-relative path or narrow glob")
            section_start = len(entries) if line == HEADING else None
            continue
        if section_start is None or not line.strip():
            continue
        entry = re.sub(r"^[-*][ \t]+", "", line.lstrip()).strip()
        if entry.startswith("`") and entry.endswith("`"):
            entry = entry[1:-1].strip()
        validate_entry(entry)
        entries.append(entry)
    if section_start == len(entries):
        raise SurfaceError(f"{HEADING} is empty; list at least one repo-relative path or narrow glob")
    if not entries:
        message = f"missing {HEADING}; add one repo-relative path or narrow glob per line"
        if unclosed:
            message += (
                f"; the code fence opened on line {unclosed[0]} is still open at end of input, "
                "and a closing fence may be indented at most three spaces"
            )
        raise SurfaceError(message)
    return entries


def sha256_file(path):
    """Return the hex sha256 digest of a regular file without following symlinks."""
    digest = hashlib.sha256()
    try:
        with open(path, "rb") as handle:
            while chunk := handle.read(65536):
                digest.update(chunk)
    except OSError as exc:
        raise SurfaceError(f"cannot read protected path {str(path)!r}: {exc}") from exc
    return digest.hexdigest()


def scan_agent_config(root):
    """Walk root without following directory symlinks or .git, returning protected entries."""
    root_path = Path(root)
    if not root_path.is_dir():
        raise SurfaceError(f"cannot scan workspace root {str(root)!r}: not a directory")
    records = {}
    stack = [(root_path, "")]
    while stack:
        dir_path, prefix = stack.pop()
        try:
            with os.scandir(dir_path) as entries:
                children = sorted(entries, key=lambda entry: entry.name)
        except OSError as exc:
            raise SurfaceError(f"cannot scan directory {str(dir_path)!r}: {exc}") from exc
        for entry in children:
            name = entry.name
            rel_posix = f"{prefix}/{name}" if prefix else name
            try:
                is_link = entry.is_symlink()
            except OSError as exc:
                raise SurfaceError(f"cannot inspect {rel_posix!r}: {exc}") from exc
            if is_link:
                folded = rel_posix.casefold()
                if AGENT_CONFIG.search(folded) or any(part in AGENT_CONFIG_ROOTS for part in folded.split("/")):
                    try:
                        target = os.readlink(entry.path)
                    except OSError as exc:
                        raise SurfaceError(f"cannot read symlink {rel_posix!r}: {exc}") from exc
                    digest = hashlib.sha256(target.encode("utf-8", errors="surrogateescape")).hexdigest()
                    records[rel_posix] = ("symlink", digest)
                continue
            try:
                is_dir = entry.is_dir(follow_symlinks=False)
            except OSError as exc:
                raise SurfaceError(f"cannot inspect {rel_posix!r}: {exc}") from exc
            if is_dir:
                if name != ".git":
                    stack.append((Path(entry.path), rel_posix))
                continue
            if AGENT_CONFIG.search(rel_posix.casefold()):
                try:
                    mode = entry.stat(follow_symlinks=False).st_mode
                except OSError as exc:
                    raise SurfaceError(f"cannot inspect {rel_posix!r}: {exc}") from exc
                if stat.S_ISREG(mode):
                    records[rel_posix] = ("file", sha256_file(entry.path))
                else:
                    records[rel_posix] = ("other", hashlib.sha256(b"").hexdigest())
    return records


def snapshot(spec_file, root, out_file):
    """Write a JSON snapshot of protected paths and granted surfaces under root to out_file and return its sha256."""
    granted = sorted(granted_agent_config_files(spec_file, root))
    records = scan_agent_config(root)
    payload = (
        json.dumps(
            {
                "version": SNAPSHOT_VERSION,
                "entries": [
                    {"name": name, "type": kind, "sha256": digest}
                    for name, (kind, digest) in sorted(records.items())
                ],
                "granted": granted,
            },
            sort_keys=True,
            indent=2,
        ).encode("utf-8")
        + b"\n"
    )
    out_path = Path(out_file)
    try:
        if out_path.is_symlink() or (out_path.exists() and not stat.S_ISREG(os.lstat(out_path).st_mode)):
            raise OSError("not a regular file target")
        out_path.write_bytes(payload)
    except OSError as exc:
        raise SurfaceError(f"cannot write snapshot file {str(out_file)!r}: {exc}") from exc
    return hashlib.sha256(payload).hexdigest()


def read_snapshot(snapshot_file, digest):
    """Load and verify a JSON snapshot against its expected sha256 digest."""
    digest_norm = digest.casefold()
    if not HEX_SHA256.fullmatch(digest_norm):
        raise SurfaceError(f"invalid snapshot digest {digest!r}")
    snap_path = Path(snapshot_file)
    try:
        mode = os.stat(snap_path).st_mode
        if not stat.S_ISREG(mode):
            raise OSError("not a regular file")
        raw = snap_path.read_bytes()
    except OSError as exc:
        raise SurfaceError(f"cannot read snapshot file {str(snapshot_file)!r}: {exc}") from exc
    actual = hashlib.sha256(raw).hexdigest()
    if not hmac.compare_digest(actual, digest_norm):
        raise SurfaceError(f"snapshot digest mismatch for {str(snapshot_file)!r}")
    try:
        data = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise SurfaceError(f"malformed snapshot file {str(snapshot_file)!r}: {exc}") from exc
    if (
        not isinstance(data, dict)
        or set(data.keys()) != {"version", "entries", "granted"}
        or type(data["version"]) is not int
        or data["version"] != SNAPSHOT_VERSION
        or not isinstance(data["entries"], list)
        or not isinstance(data["granted"], list)
    ):
        raise SurfaceError(f"malformed snapshot structure in {str(snapshot_file)!r}")
    records = {}
    for item in data["entries"]:
        if (
            not isinstance(item, dict)
            or set(item.keys()) != {"name", "type", "sha256"}
            or not isinstance(item["name"], str)
            or not item["name"]
            or item["type"] not in SNAPSHOT_TYPES
            or not isinstance(item["sha256"], str)
            or not HEX_SHA256.fullmatch(item["sha256"])
            or item["name"] in records
        ):
            raise SurfaceError(f"malformed snapshot entry in {str(snapshot_file)!r}")
        records[item["name"]] = (item["type"], item["sha256"])
    granted = set()
    for item in data["granted"]:
        if not isinstance(item, str) or not item or item in granted:
            raise SurfaceError(f"malformed snapshot grant in {str(snapshot_file)!r}")
        granted.add(item)
    return records, {item.casefold() for item in granted}


def granted_agent_config_files(spec_file, root):
    """Return normalized casefolded exact file paths granted by the spec's edit surfaces."""
    root_path = Path(root)
    granted = set()
    for entry in check(read_spec(spec_file)):
        raw = entry.replace("\\", "/")
        if glob.has_magic(entry) or raw.endswith("/") or raw.endswith("/."):
            continue
        norm = posixpath.normpath(raw)
        if norm in {"", ".", ".."} or norm.startswith(("../", "/")):
            continue
        if (root_path / norm).is_dir():
            continue
        granted.add(norm.casefold())
    return granted


def agent_config_changes(snapshot_file, digest, root):
    """Return sorted protected paths created, changed or deleted since snapshot unless granted."""
    before, granted = read_snapshot(snapshot_file, digest)
    after = scan_agent_config(root)
    return [
        name
        for name in sorted(set(before) | set(after))
        if before.get(name) != after.get(name) and name.casefold() not in granted
    ]


def main():
    import runpy

    runpy.run_path(str(Path(__file__).with_name("profile.py")))["configure_cli_output"]()
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    check_parser = subparsers.add_parser("check")
    check_parser.add_argument("spec_file")
    snapshot_parser = subparsers.add_parser("snapshot")
    snapshot_parser.add_argument("spec_file")
    snapshot_parser.add_argument("root")
    snapshot_parser.add_argument("out_file")
    agent_config_parser = subparsers.add_parser("agent-config")
    agent_config_parser.add_argument("snapshot_file")
    agent_config_parser.add_argument("digest")
    agent_config_parser.add_argument("root")
    args = parser.parse_args()
    try:
        if args.command == "check":
            print("\n".join(check(read_spec(args.spec_file))))
        elif args.command == "snapshot":
            print(snapshot(args.spec_file, args.root, args.out_file))
        else:
            flagged = agent_config_changes(args.snapshot_file, args.digest, args.root)
            if flagged:
                print("\n".join(flagged))
                sys.exit(1)
    except SurfaceError as exc:
        parser.exit(2, f"odd-flow: {exc}\n")


if __name__ == "__main__":
    main()
