#!/usr/bin/env python3
"""Report read-only ODD feature-document, Git, and candidate-verification status."""

import argparse
import json
from pathlib import Path
import re
import runpy
import subprocess
import sys

TASK_STATUSES = ("pending", "in_progress", "done", "blocked", "dropped")
BRANCH_RE = re.compile(r"(?<![0-9A-Za-z_])Branch:\s*`([^`\r\n]+)`")
PROFILE_RE = re.compile(r"(?<![0-9A-Za-z_])Profile:\s*`([^`\r\n]+)`")


def table_cells(line):
    stripped = re.sub(r"^\||(?<!\\)\|$", "", line.strip())
    return [cell.strip().replace("\\|", "|") for cell in re.split(r"(?<!\\)\|", stripped)]


def parse_feature_doc(path, markdown):
    """Mirror parseFeatureDoc in orca-plugin/src/dashboard.ts plus Profile, Route, Candidates."""
    lines = re.split(r"\r?\n", markdown)
    title = next((line[2:].strip() for line in lines if line.startswith("# ")), "")
    first_section = next((idx for idx, line in enumerate(lines) if re.match(r"^#{2,6}\s", line)), -1)
    header_lines = lines if first_section < 0 else lines[:first_section]
    header = "\n".join(header_lines)
    branch_match = BRANCH_RE.search(header)
    branch = branch_match.group(1) if branch_match else ""
    section = next((idx for idx, line in enumerate(lines) if re.fullmatch(r"## Tasks\s*", line)), -1)
    if not title or not branch or section < 0:
        return None

    profile_match = PROFILE_RE.search(header)
    profile = profile_match.group(1) if profile_match else None
    candidates = [
        tok
        for line in header_lines
        if line.startswith("Candidates:")
        for tok in re.findall(r"`([^`\r\n]+)`", line)
    ]

    for i in range(section + 1, len(lines)):
        if re.match(r"^#{1,2}\s", lines[i]):
            break
        if "|" not in lines[i] or i + 1 >= len(lines) or "|" not in lines[i + 1]:
            continue
        columns = table_cells(lines[i])
        if "ID" not in columns or "Work" not in columns or "Status" not in columns:
            continue
        id_col = columns.index("ID")
        work_col = columns.index("Work")
        status_col = columns.index("Status")
        separator = table_cells(lines[i + 1])
        if len(separator) != len(columns) or not all(
            re.fullmatch(r":?-{3,}:?", cell) for cell in separator
        ):
            continue
        route_col = columns.index("Route") if "Route" in columns else None

        tasks = []
        for j in range(i + 2, len(lines)):
            if "|" not in lines[j] or re.match(r"^#{1,2}\s", lines[j]):
                break
            cells = table_cells(lines[j])
            if len(cells) != len(columns) or not cells[id_col]:
                continue
            status_word = cells[status_col].split(None, 1)[0] if cells[status_col] else ""
            status = status_word if status_word in TASK_STATUSES else "unknown"
            route = (cells[route_col] or None) if route_col is not None else None
            tasks.append({"id": cells[id_col], "work": cells[work_col], "status": status, "route": route})
        return {
            "path": path,
            "title": title,
            "branch": branch,
            "profile": profile,
            "candidates": candidates,
            "tasks": tasks,
        }
    return None


def git_readonly(*command, cwd):
    try:
        return subprocess.run(["git", "--no-optional-locks", *command], cwd=cwd, capture_output=True)
    except (OSError, ValueError):
        return None


def parse_verify_delta_failure(stdout):
    commits, paths = [], []
    section = None
    for line in re.split(r"\r?\n", stdout):
        if line == "unverified commits:":
            section = "commits"
        elif line == "unverified paths:":
            section = "paths"
        elif line.startswith("  "):
            item = line[2:]
            if section == "commits":
                commits.append(item)
            elif section == "paths":
                paths.append(item)
    return commits, paths


def run_verify_delta(root, candidates, *, in_git, checked_out):
    if not candidates:
        return {"status": "none", "commits": [], "paths": [], "reason": None}
    if not in_git:
        return {"status": "skipped", "commits": [], "paths": [], "reason": "not inside a Git repository"}
    if not checked_out:
        return {"status": "skipped", "commits": [], "paths": [], "reason": "branch is not checked out"}
    script = Path(__file__).with_name("verify_delta.py")
    try:
        proc = subprocess.run(
            [sys.executable, "-I", str(script), "--", *candidates],
            cwd=root,
            capture_output=True,
        )
    except (OSError, ValueError) as exc:
        return {"status": "error", "commits": [], "paths": [], "reason": str(exc)}
    stdout = proc.stdout.decode("utf-8", "replace")
    stderr = proc.stderr.decode("utf-8", "replace")
    if proc.returncode == 0:
        return {"status": "verified", "commits": [], "paths": [], "reason": None}
    if proc.returncode == 1:
        commits, paths = parse_verify_delta_failure(stdout)
        return {"status": "unverified", "commits": commits, "paths": paths, "reason": None}
    reason = stderr.strip() or stdout.strip() or f"verify_delta.py exited with status {proc.returncode}"
    return {"status": "error", "commits": [], "paths": [], "reason": reason}


def format_text(report, head_short):
    lines = [f"Root: {report['root']}"]
    git_info = report["git"]
    if git_info["repository"]:
        if git_info["dirty"] is None:
            state = "unknown"
        elif git_info["dirty"]:
            state = "dirty"
        else:
            state = "clean"
        if git_info["branch"] is not None:
            lines.append(f"Git: branch {git_info['branch']} ({state})")
        elif head_short:
            lines.append(f"Git: detached HEAD ({head_short}, {state})")
        else:
            lines.append(f"Git: detached HEAD ({state})")
    else:
        lines.append("Git: unavailable (not a Git repository)")

    features = report["features"]
    unparsed = report["unparsed"]
    if not features and not unparsed:
        lines.append("No feature documents found in odd/tasks/.")
        return "\n".join(lines)

    for feature in features:
        lines.append("")
        lines.append(f"{feature['path']}: {feature['title']}")
        if not git_info["repository"]:
            branch_note = "git unavailable"
        elif feature["branch_exists"] and feature["checked_out"]:
            branch_note = "exists, checked out"
        elif feature["branch_exists"]:
            branch_note = "exists, not checked out"
        elif feature["checked_out"]:
            branch_note = "unborn, checked out"
        else:
            branch_note = "missing"
        lines.append(f"  Branch: {feature['branch']} [{branch_note}]")
        lines.append(f"  Profile: {feature['profile'] or 'none'}")

        tasks = feature["tasks"]
        first_unfinished = feature["first_unfinished"]
        if tasks:
            lines.append("  Tasks:")
            for task in tasks:
                marker = ">" if first_unfinished is task else " "
                route = task["route"] or "-"
                lines.append(f"  {marker} {task['id']} [{task['status']}] ({route}) {task['work']}")
        else:
            lines.append("  Tasks: none")

        if first_unfinished:
            route = first_unfinished["route"] or "-"
            lines.append(
                f"  Next: {first_unfinished['id']} [{first_unfinished['status']}] ({route}) {first_unfinished['work']}"
            )
        else:
            lines.append("  Next: none")

        vd = feature["verify_delta"]
        cand_list = ", ".join(feature["candidates"])
        if vd["status"] == "none":
            lines.append("  Candidates: none")
        elif vd["status"] == "verified":
            lines.append(f"  Candidates: {cand_list} -> verified")
        elif vd["status"] == "skipped":
            lines.append(f"  Candidates: {cand_list} -> skipped ({vd['reason']})")
        elif vd["status"] == "error":
            lines.append(f"  Candidates: {cand_list} -> error: {vd['reason']}")
        elif vd["status"] == "unverified":
            lines.append(f"  Candidates: {cand_list} -> unverified")
            if vd["commits"]:
                lines.append("    unverified commits:")
                for commit in vd["commits"]:
                    lines.append(f"      {commit}")
            if vd["paths"]:
                lines.append("    unverified paths:")
                for path in vd["paths"]:
                    lines.append(f"      {path}")

    if unparsed:
        lines.append("")
        lines.append("Unparsed feature documents:")
        for path in unparsed:
            lines.append(f"  {path}")

    return "\n".join(lines)


def main():
    runpy.run_path(str(Path(__file__).with_name("profile.py")))["configure_cli_output"]()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--json", action="store_true", help="emit machine-readable JSON output")
    parser.error = lambda message: parser.exit(2, f"odd-flow: {message}\n")
    args = parser.parse_args()

    cwd = Path.cwd()
    found = git_readonly("rev-parse", "--show-toplevel", cwd=cwd)
    if found is not None and found.returncode == 0:
        in_git = True
        root = Path(found.stdout.decode("utf-8", "replace").rstrip("\r\n"))
        sym = git_readonly("symbolic-ref", "--quiet", "--short", "HEAD", cwd=root)
        current_branch = sym.stdout.decode("utf-8", "replace").rstrip("\r\n") if sym and sym.returncode == 0 else None
        head_short = None
        if current_branch is None:
            rev = git_readonly("rev-parse", "--short", "--verify", "--quiet", "HEAD", cwd=root)
            if rev and rev.returncode == 0:
                head_short = rev.stdout.decode("utf-8", "replace").rstrip("\r\n")
        st = git_readonly("status", "--porcelain", "--", ".", ":(exclude)odd/tasks/", cwd=root)
        dirty = bool(st.stdout.strip()) if st and st.returncode == 0 else None
    else:
        in_git = False
        root = cwd
        current_branch = None
        head_short = None
        dirty = None

    tasks_dir = root / "odd" / "tasks"
    doc_paths = sorted(tasks_dir.glob("*.md")) if tasks_dir.is_dir() else []

    features = []
    unparsed = []
    for doc_path in doc_paths:
        rel_path = f"odd/tasks/{doc_path.name}"
        if not doc_path.is_file():
            unparsed.append(rel_path)
            continue
        try:
            with doc_path.open("r", encoding="utf-8", newline="") as handle:
                text = handle.read()
        except (OSError, UnicodeDecodeError):
            unparsed.append(rel_path)
            continue
        parsed = parse_feature_doc(rel_path, text)
        if parsed is None:
            unparsed.append(rel_path)
            continue

        branch = parsed["branch"]
        if in_git:
            ref_check = git_readonly("show-ref", "--verify", "--quiet", f"refs/heads/{branch}", cwd=root)
            branch_exists = ref_check is not None and ref_check.returncode == 0
            checked_out = current_branch is not None and branch == current_branch
        else:
            branch_exists = None
            checked_out = None

        tasks = parsed["tasks"]
        first_unfinished = next((t for t in tasks if t["status"] not in ("done", "dropped")), None)
        verify_delta = run_verify_delta(
            root, parsed["candidates"], in_git=in_git, checked_out=bool(checked_out)
        )
        features.append(
            {
                "path": parsed["path"],
                "title": parsed["title"],
                "branch": branch,
                "profile": parsed["profile"],
                "branch_exists": branch_exists,
                "checked_out": checked_out,
                "tasks": tasks,
                "first_unfinished": first_unfinished,
                "candidates": parsed["candidates"],
                "verify_delta": verify_delta,
            }
        )

    report = {
        "root": str(root),
        "git": {
            "repository": in_git,
            "branch": current_branch,
            "dirty": dirty,
        },
        "features": features,
        "unparsed": unparsed,
    }

    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print(format_text(report, head_short))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
