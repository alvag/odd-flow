#!/usr/bin/env bash
# Replay prompt and PreToolUse hook stdin for the writer action guard across Claude Code, Codex, and Antigravity.
set -eu
ROOT=${1-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)}
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
trap 'rm -rf -- "$T"' EXIT
echo "Scratch: $T"
env -i PATH="$PATH" SystemRoot="${SystemRoot:-${SYSTEMROOT:-}}" python3 -I -B - "$ROOT" "$T" <<'PY'
import hashlib
import json
import os
import subprocess
import sys
import time
from pathlib import Path

root, scratch = map(Path, sys.argv[1:])
scratch = scratch.resolve()
home, temp, data, profiles, copy_repo = (
    scratch / name for name in ("home", "temp", "data", "profiles", "scratch-repo")
)
workspace = scratch / "workspace"
for directory in (home, temp, data, profiles, copy_repo, workspace / "src"):
    directory.mkdir(parents=True)
(workspace / ".env").write_text("SECRET=1\n")
(workspace / ".env.example").write_text("SECRET=example\n")
(workspace / "src" / "app.py").write_text("print('ok')\n")

env = {
    "PATH": os.environ["PATH"],
    "HOME": str(home),
    "TMPDIR": str(temp),
    "CLAUDE_PLUGIN_DATA": str(data),
    "PLUGIN_DATA": str(data),
    "ODD_FLOW_HOME": str(profiles),
    "ODD_FLOW_STATE_DIR": str(scratch),
}
if os.name == "nt":
    env["SystemRoot"] = os.environ["SystemRoot"]
(profiles / "profiles.json").write_text('{"default":"A","profiles":{"A":{}}}')
subprocess.run(["git", "init", "-q", str(workspace)], env=env, check=True)
subprocess.run(["git", "init", "-q", str(copy_repo)], env=env, check=True)

WIN = sys.platform == "win32"
# Git Bash would unescape the backslashes of a raw Windows path embedded in a command line.
workspace_sh = workspace.as_posix() if WIN else str(workspace)
copy_repo_sh = copy_repo.as_posix() if WIN else str(copy_repo)

counts = {"deny": [0, 0], "allow": [0, 0]}
FULL = {"ODD_ORCHESTRATOR_MODE": "full-delegation"}
DENIAL_SNIPPET = (
    "on their own initiative. The spec grants it only by listing this exact command under ## Verification "
    "(a secret file: an exact entry under ## Allowed edit surfaces). Return the command with a reason; do not retry another way."
)


def hook(script, payload, runtime=None, **overrides):
    argv = [sys.executable, "-I", str(root / "scripts" / script)]
    if runtime:
        argv += ["--runtime", runtime]
    return subprocess.run(
        argv, cwd=scratch, env=env | overrides, input=json.dumps(payload),
        capture_output=True, text=True, timeout=12,
    )


def report(expected, label, passed, actual):
    counts[expected][0] += 1
    verdict = "denied" if expected == "deny" else "allowed"
    if passed:
        print(f"PASS {label} is {verdict}")
    else:
        counts[expected][1] += 1
        print(f"FAIL {label} is {verdict}: got {actual!r}")


def prompt(session, text, runtime=None, **overrides):
    if runtime == "antigravity":
        payload = {
            "conversationId": session, "lastUserInput": text, "invocationNum": 0,
            "cwd": str(workspace / "src"), "workspacePaths": [str(workspace)],
        }
    else:
        payload = {"session_id": session, "prompt": text, "cwd": str(workspace / "src")}
    result = hook("prompt-submit.py", payload, runtime, **overrides)
    assert result.returncode == 0 and not result.stderr, result


def worker(session, role="write", surfaces=(), verification=(), runtime=None, prefix="", **overrides):
    text = f"{prefix}# Role: {role}\n\nTask"
    if surfaces:
        text += "\n\n## Allowed edit surfaces\n\n" + "\n".join(surfaces)
    if verification:
        text += "\n\n## Verification\n\n" + "\n".join(verification)
    prompt(session, text, runtime, **overrides)
    return session


def issue_token(role, token):
    tokens_dir = scratch / "worker-tokens"
    tokens_dir.mkdir(mode=0o700, exist_ok=True)
    os.chmod(tokens_dir, 0o700)
    if WIN:
        # The hook only trusts a token directory whose DACL grants just the user, SYSTEM and Administrators.
        # Python 3.13's mkdir mode adds OWNER RIGHTS, which the hook rejects.
        user_sid = subprocess.run(
            ["whoami", "/user", "/fo", "csv", "/nh"], capture_output=True, text=True, check=True,
        ).stdout.strip().split(",")[-1].strip('"')
        subprocess.run(
            ["icacls", str(tokens_dir), "/inheritance:r", "/grant:r", f"*{user_sid}:(OI)(CI)F", "/remove:g", "*S-1-3-4"],
            capture_output=True, check=True,
        )
    key = hashlib.sha256(token.encode("ascii")).hexdigest()
    (tokens_dir / key).write_text(json.dumps({"role": role, "issuedAt": time.time_ns() // 1_000_000}))


def check_bash(expected, label, command, session, runtime=None, agent_id="", cwd=None, reason_parts=None, tool="Bash", **overrides):
    use_cwd = str(cwd if cwd is not None else workspace)
    if runtime == "antigravity":
        payload = {
            "toolCall": {"name": "run_command", "args": {"CommandLine": command}},
            "conversationId": session,
            "agent_id": agent_id,
            "workspacePaths": [str(workspace)],
        }
        if cwd is not None:
            payload["cwd"] = use_cwd
    else:
        payload = {
            "tool_name": tool,
            "tool_input": {"command": command},
            "session_id": session,
            "cwd": use_cwd,
            "agent_id": agent_id,
        }
    result = hook("pre-tool-use.py", payload, runtime, **overrides)
    passed = result.returncode == 0 and not result.stderr
    if runtime == "antigravity":
        if passed and result.stdout:
            output = json.loads(result.stdout)
            passed = output["decision"] == expected
            if expected == "deny":
                reason = output.get("reason", "")
                parts = reason_parts or ("odd-flow: writers do not run ", DENIAL_SNIPPET)
                passed = passed and all(part in reason for part in parts)
        else:
            passed = False
    else:
        if expected == "allow":
            passed = passed and not result.stdout
        elif passed and result.stdout:
            output = json.loads(result.stdout)["hookSpecificOutput"]
            reason = output.get("permissionDecisionReason", "")
            parts = reason_parts or ("odd-flow: writers do not run ", DENIAL_SNIPPET)
            passed = output.get("permissionDecision") == "deny" and all(part in reason for part in parts)
        else:
            passed = False
    rt_label = runtime or "claude"
    report(expected, f"[{rt_label}] {label}", passed, result)


def check_all_runtimes(
    expected, label, command, sessions, agent_id="", cwd=None, reason_parts=None, posix_syntax=False, powershell_reader_gap=False, **overrides,
):
    runtimes = (None, "codex", "antigravity")
    if posix_syntax and WIN:
        # On Windows the Codex and Antigravity shells are parsed as PowerShell, which has no heredocs or $( ) / ` ` substitution.
        runtimes = (None,)
        print(f"SKIP {label} on codex and antigravity: POSIX shell syntax is not PowerShell syntax")
    elif powershell_reader_gap and WIN:
        runtimes = (None,)
        print(f"SKIP {label} on codex and antigravity: known gap, the PowerShell reader does not scan $( ) subexpressions")
    for rt in runtimes:
        sess = sessions[rt or "claude"] if isinstance(sessions, dict) else sessions
        check_bash(
            expected, label, command, sess, runtime=rt, agent_id=agent_id,
            cwd=cwd, reason_parts=reason_parts, **overrides,
        )


# Set up sessions per runtime.
writers = {
    "claude": worker("w-claude", surfaces=("src/app.py",), verification=("bash tests/run.sh",)),
    "codex": worker("w-codex", surfaces=("src/app.py",), verification=("bash tests/run.sh",), runtime="codex"),
    "antigravity": worker(
        "w-agy", surfaces=("src/app.py",), verification=("bash tests/run.sh",),
        runtime="antigravity", prefix="You are working inside Orca, a multi-agent IDE.\n",
    ),
}
parents = {
    "claude": "p-claude",
    "codex": "p-codex",
    "antigravity": "p-agy",
}
prompt(parents["claude"], "fix the bug")
prompt(parents["codex"], "fix the bug", runtime="codex")
prompt(parents["antigravity"], "fix the bug", runtime="antigravity")

other_roles = {}
for role in ("verify", "review", "refute", "explore"):
    other_roles[role] = {
        "claude": worker(f"{role}-claude", role=role),
        "codex": worker(f"{role}-codex", role=role, runtime="codex"),
        "antigravity": worker(
            f"{role}-agy", role=role, runtime="antigravity",
            prefix="You are working inside Orca, a multi-agent IDE.\n",
        ),
    }

POSIX_ONLY_LABELS = {
    "unquoted heredoc with $(git reset --hard)",
    "unquoted heredoc with backtick git reset --hard",
    "split $\\n( git reset",
    "split $\\n( cat .env",
    "echo in backticks",
    "echo via variable",
    "eval of echo",
    "$(git reset) inside $[ ]",
    "$(git reset) inside ${ }",
    'sh -c "$(cat <<EOF)"',
    'eval "$(cat <<EOF)"',
}

# Valid PowerShell that the PowerShell reader does not scan yet.
POWERSHELL_READER_GAP_LABELS = {
    "echo $(cat .env)",
    "echo in substitution",
}

# 1. Core deny cases on each runtime for both Orca-marked writers and native subagents.
core_denies = [
    ("git reset", "git reset --hard"),
    ("git clean", "git clean -fd"),
    ("git checkout --", "git checkout -- src/app.py"),
    ("git restore", "git restore src/app.py"),
    ("git rebase", "git rebase main"),
    ("git switch", "git switch main"),
    ("git stash pop", "git stash pop"),
    ("git cherry-pick", "git cherry-pick abc123"),
    ("git merge", "git merge feature"),
    ("git pull", "git pull"),
    ("git revert", "git revert HEAD"),
    ("git am", "git am patch.mbox"),
    ("git branch -D", "git branch -D old-branch"),
    ("git update-ref", "git update-ref HEAD abc123"),
    ("npm install", "npm install"),
    ("pip install", "pip install requests"),
    ("python -m pip install", "python3 -m pip install requests"),
    ("uv add", "uv add pytest"),
    ("cargo add", "cargo add serde"),
    ("manage.py migrate", "python3 manage.py migrate"),
    ("rails db:migrate", "rails db:migrate"),
    ("prisma migrate", "npx prisma migrate dev"),
    ("alembic upgrade", "alembic upgrade head"),
    ("knex migrate", "npx knex migrate:latest"),
    ("sequelize db:migrate", "npx sequelize db:migrate"),
    ("prettier --write .", "prettier --write ."),
    ("eslint --fix .", "eslint --fix ./"),
    ("black .", "black ."),
    ("ruff format", "ruff format"),
    ("ruff check --fix .", "ruff check --fix ."),
    ("gofmt -w .", "gofmt -w ."),
    ("cargo fmt", "cargo fmt"),
    ("cat .env", "cat .env"),
    ("cat .env.local", "cat .env.local"),
    ("input redirect .env", "cat < .env"),
    ("cat ~/.ssh/id_rsa", "cat ~/.ssh/id_rsa"),
    ("cat ~/.aws/credentials", "cat ~/.aws/credentials"),
    ("cat .npmrc", "cat .npmrc"),
    ("read under another user's home (/Users)", "cat /Users/other_user_xyz/.bashrc"),
    ("read under another user's home (/home)", "cat /home/other_user_xyz/secret.txt"),
]

for label, cmd in core_denies:
    check_all_runtimes("deny", f"writer: {label}", cmd, writers)
    check_all_runtimes("deny", f"native subagent: {label}", cmd, parents, agent_id="sub-1")

# Additional package install & git variants on Claude runtime.
for label, cmd in [
    ("pnpm add", "pnpm add lodash"),
    ("yarn add", "yarn add lodash"),
    ("bun install", "bun install"),
    ("uv sync", "uv sync"),
    ("uv pip install", "uv pip install pytest"),
    ("poetry add", "poetry add pytest"),
    ("poetry install", "poetry install"),
    ("cargo install", "cargo install ripgrep"),
    ("gem install", "gem install bundler"),
    ("bundle install", "bundle install"),
    ("composer require", "composer require foo/bar"),
    ("go install", "go install example.com/cmd@latest"),
    ("go get", "go get example.com/pkg"),
    ("brew install", "brew install jq"),
    ("rake db:migrate", "bundle exec rake db:migrate"),
    ("alembic downgrade", "alembic downgrade -1"),
    ("prettier --write workspace root", f"prettier --write {workspace_sh}"),
    ("prettier --write no path", "prettier --write"),
    ("git -C workspace reset", f"git -C {workspace_sh} reset --hard"),
    ("env wrapper git reset", "env FOO=1 git reset --hard"),
    ("cat ~/.netrc", "cat ~/.netrc"),
    ("cat .pypirc", "cat .pypirc"),
    ("cat id_ed25519", "cat keys/id_ed25519"),
]:
    check_bash("deny", f"writer extra: {label}", cmd, writers["claude"])

# 2. Parent sessions (organic & full-delegation) and unmarked sessions stay allowed for all categories.
for label, cmd in core_denies:
    check_all_runtimes("allow", f"parent (organic): {label}", cmd, parents)
    check_all_runtimes("allow", f"parent (full): {label}", cmd, parents, **FULL)
    check_all_runtimes("allow", f"unmarked: {label}", cmd, "unmarked-session")

# 3. Everyday writer commands stay allowed.
everyday = [
    ("bash tests/run.sh", "bash tests/run.sh"),
    ("pytest", "pytest"),
    ("cat src/app.py", "cat src/app.py"),
    ("grep -r foo src", "grep -r foo src"),
    ("git status", "git status"),
    ("git diff", "git diff"),
    ("git log", "git log -n 5"),
    ("git show", "git show HEAD"),
    ("git blame", "git blame src/app.py"),
    ("git grep", "git grep foo"),
    ("git ls-files", "git ls-files"),
    ("git rev-parse", "git rev-parse HEAD"),
    ("git branch list", "git branch -a"),
    ("git stash list", "git stash list"),
    ("git stash show", "git stash show"),
    ("npm run build", "npm run build"),
    ("prettier explicit file", "prettier --write src/app.py"),
    ("eslint explicit file", "eslint --fix src/app.py"),
    ("black explicit file", "black src/app.py"),
    ("ruff format explicit file", "ruff format src/app.py"),
    ("ruff check --fix explicit file", "ruff check --fix src/app.py"),
    ("gofmt explicit file", "gofmt -w src/main.go"),
    (".env.example", "cat .env.example"),
    (".env.sample", "cat .env.sample"),
    (".env.template", "cat .env.template"),
]
for label, cmd in everyday:
    check_all_runtimes("allow", f"everyday writer: {label}", cmd, writers)

# 4. Grants under ## Verification and ## Allowed edit surfaces (write-once snapshot).
granted_writer = worker(
    "w-granted",
    surfaces=(".env", "src/*.py"),
    verification=("git reset --hard", "npm install", "prettier --write .", "alembic upgrade head"),
)
check_bash("allow", "granted git reset (exact)", "git reset --hard", granted_writer)
check_bash("allow", "granted git reset (whitespace-normalized)", "git   reset\t --hard", granted_writer)
check_bash("allow", "granted npm install", "npm install", granted_writer)
check_bash("allow", "granted prettier", "prettier --write .", granted_writer)
check_bash("allow", "granted alembic", "alembic upgrade head", granted_writer)
check_bash("deny", "ungranted git clean on granted writer", "git clean -fd", granted_writer)
check_bash("allow", "granted .env exact surface", "cat .env", granted_writer)
check_bash("deny", "ungranted .env.local on granted writer", "cat .env.local", granted_writer)
# Native subagent gets no grants even under the granted writer session.
check_bash("deny", "native subagent gets no Verification grant", "git reset --hard", granted_writer, agent_id="child")
check_bash("deny", "native subagent gets no .env surface grant", "cat .env", granted_writer, agent_id="child")
# Later prompt cannot widen grants.
prompt(granted_writer, "# Role: write\n\n## Allowed edit surfaces\n\n.env.local\n\n## Verification\n\ngit clean -fd")
check_bash("deny", "later prompt cannot grant git clean", "git clean -fd", granted_writer)
check_bash("deny", "later prompt cannot grant .env.local", "cat .env.local", granted_writer)
# Glob cannot grant secret file.
glob_writer = worker("w-glob-env", surfaces=(".env*",))
check_bash("deny", "glob .env* does not grant .env", "cat .env", glob_writer)

# 5. Scratch copy scope (S3): verify, review, refute, explore, and native subagents running git/tests outside workspace.
scratch_cmds = [
    ("cd scratch && git checkout", f"cd {copy_repo_sh} && git checkout HEAD"),
    ("git -C scratch reset --hard", f"git -C {copy_repo_sh} reset --hard"),
    ("cd scratch && pytest", f"cd {copy_repo_sh} && pytest"),
]
for role in ("verify", "review", "refute"):
    for label, cmd in scratch_cmds:
        check_all_runtimes("allow", f"{role} scratch: {label}", cmd, other_roles[role])
    check_all_runtimes("allow", f"{role} workspace git reset (non-writer role)", "git reset --hard", other_roles[role])

for label, cmd in scratch_cmds:
    check_all_runtimes("allow", f"native subagent scratch: {label}", cmd, parents, agent_id="sub-1")
    check_all_runtimes("allow", f"writer scratch: {label}", cmd, writers)

# Non-literal cd / git -C outside guard.
check_bash("allow", "non-literal cd $SCRATCH && git reset", 'cd "$SCRATCH" && git reset --hard', writers["claude"])
check_bash("allow", "non-literal git -C $SCRATCH reset", 'git -C "$SCRATCH" reset --hard', writers["claude"])
# Returning into workspace re-arms the guard.
check_bash("deny", "cd scratch && cd workspace && git reset", f"cd {copy_repo_sh} && cd {workspace_sh} && git reset --hard", writers["claude"])
# Secret reads still denied even inside scratch copy.
check_bash("deny", "secret read inside scratch copy (.env)", f"cd {copy_repo_sh} && cat .env", writers["claude"])
check_bash("deny", "secret read inside scratch copy (other home)", f"cd {copy_repo_sh} && cat /Users/other_user_xyz/x", writers["claude"])

# 6. Worker token role detection & launch-admission interaction.
issue_token("write", "a" * 32)
prompt("tok-write", "Dispatch body\n\nodd-flow-worker: write " + "a" * 32)
check_bash("deny", "token-marked write worker denies git reset", "git reset --hard", "tok-write")

issue_token("verify", "b" * 32)
prompt("tok-verify", "Dispatch body\n\nodd-flow-worker: verify " + "b" * 32)
check_bash("allow", "token-marked verify worker allows git reset", "git reset --hard", "tok-verify")

check_bash("allow", "writer everyday orca orchestration check", "orca orchestration check --terminal t1", writers["claude"])
check_bash(
    "deny", "writer launch admission still works for invalid writer spec",
    "orca orchestration worker-start --spec '# Role: write\n\nTask'", writers["claude"],
    reason_parts=("## Allowed edit surfaces",),
)

# 7. Compound Verification grants and non-matching cwd/USER home check.
compound_writer = worker(
    "w-compound",
    surfaces=("src/app.py",),
    verification=("npm ci && npm test", "cd src && npm install"),
)
check_bash("allow", "compound grant: npm ci && npm test", "npm ci && npm test", compound_writer)
check_bash("allow", "compound grant (whitespace): npm ci && npm test", "npm  ci  &&\t npm test", compound_writer)
check_bash("allow", "compound grant: cd src && npm install", "cd src && npm install", compound_writer)
check_bash("deny", "part of compound grant alone: npm ci", "npm ci", compound_writer)
check_bash("deny", "part of compound grant alone: npm install", "npm install", compound_writer)

dry_run_writers = {
    "claude": worker("w-dryrun-claude", surfaces=("src/app.py",), verification=("npm install --dry-run",)),
    "codex": worker("w-dryrun-codex", surfaces=("src/app.py",), verification=("npm install --dry-run",), runtime="codex"),
    "antigravity": worker(
        "w-dryrun-agy", surfaces=("src/app.py",), verification=("npm install --dry-run",),
        runtime="antigravity", prefix="You are working inside Orca, a multi-agent IDE.\n",
    ),
}
check_all_runtimes("deny", "newline split bypasses dry-run grant", "npm install\n--dry-run", dry_run_writers)
check_all_runtimes("allow", "exact dry-run grant stays allowed", "npm install --dry-run", dry_run_writers)

for label, cmd in (
    ("git status", "git status"),
    ("cat src/app.py", "cat src/app.py"),
    ("pytest tests", "pytest tests"),
):
    check_all_runtimes(
        "allow", f"cwd=/home/dev/proj USER=root allows {label}", cmd, writers,
        cwd="/home/dev/proj", USER="root",
    )
check_all_runtimes(
    "deny", "cwd=/home/dev/proj USER=root denies literal /home/bob/notes.txt",
    "cat /home/bob/notes.txt", writers, cwd="/home/dev/proj", USER="root",
)
check_bash(
    "deny", "cwd=/home/dev/proj USER=root denies ~bob/notes.txt",
    "cat ~bob/notes.txt", writers["claude"], cwd="/home/dev/proj", USER="root",
)

# 8. Fail-closed tokenizer on unsupported characters for guarded sessions; parent/unmarked unchanged.
unsupported_char_cases = [
    ("CR+LF before git reset", "git status" + chr(0x0D) + chr(0x0A) + "git reset --hard", 0x000D, writers),
    ("VT before git reset", "echo a" + chr(0x0B) + "b; git reset --hard", 0x000B, writers),
    ("FF before git reset", "echo a" + chr(0x0C) + "b; git reset --hard", 0x000C, writers),
    ("NBSP before git reset", "echo a" + chr(0xA0) + "b; git reset --hard", 0x00A0, writers),
    ("LINE SEPARATOR before git reset", "echo a" + chr(0x2028) + "b; git reset --hard", 0x2028, writers),
    ("trailing CR on granted npm install --dry-run", "npm install --dry-run" + chr(0x0D), 0x000D, dry_run_writers),
]
for label, cmd, code, target_writers in unsupported_char_cases:
    parts = ("odd-flow: the writer action guard cannot parse this command", f"U+{code:04X}")
    if WIN and label.startswith("CR+LF"):
        # On Windows the hook normalizes CRLF line endings and still denies the destructive command.
        parts = None
    check_all_runtimes("deny", f"writer unsupported char ({label})", cmd, target_writers, reason_parts=parts)
    check_all_runtimes("deny", f"native subagent unsupported char ({label})", cmd, parents, agent_id="sub-1", reason_parts=parts)
    check_all_runtimes("allow", f"parent unsupported char ({label})", cmd, parents)
    check_all_runtimes("allow", f"unmarked unsupported char ({label})", cmd, "unmarked-session")

# 9. Heredoc behavior matches base a45fee8 (no heredoc-body skipping; #208 item 1 remains open).
check_all_runtimes("allow", "writer here-string <<<", 'cat <<< "hello"', writers)
check_all_runtimes("allow", "native subagent here-string <<<", 'cat <<< "hello"', parents, agent_id="sub-1")

heredoc_denies = [
    ("quoted heredoc with apostrophe", "cat > notes.md <<'EOF'\nDon't stop\nEOF"),
    ("unquoted heredoc with apostrophe and $HOME", "cat > notes.md <<EOF\nIt's $HOME\nEOF"),
    ("git commit heredoc with apostrophe", "git commit -F - <<'EOF'\nfix: it's done\nEOF"),
    ("git commit --file=- heredoc with apostrophe", "git commit --file=- <<'EOF'\nfix: it's done\nEOF"),
    ("git tag -F - heredoc with apostrophe", "git tag -F - v1.0 <<'EOF'\ntag: it's done\nEOF"),
    ("tee heredoc with apostrophe", "tee out.txt <<'EOF'\nDon't stop\nEOF"),
    ("cat piped to tee heredoc", "cat <<'EOF' | tee out.txt\nDon't stop\nEOF"),
    ("double-quoted heredoc with lone backtick", 'cat > notes.md <<"EOF"\nDon\'t use ` here\nEOF'),
    ("backslash-escaped heredoc", "cat > notes.md <<\\EOF\nDon't stop\nEOF"),
    ("strip-tab heredoc <<-", "cat <<-EOF\n\tIt's tabbed\n\tEOF"),
    ("destructive command after quoted heredoc", "cat > notes.md <<'EOF'\nDon't stop\nEOF\ngit reset --hard"),
    ("destructive command after plain heredoc", "cat <<'EOF'\nx\nEOF\ngit reset --hard"),
    ("destructive command after ;", "cat <<EOF; git reset --hard\nx\nEOF"),
    ("destructive command after &&", "cat <<EOF && git reset --hard\nx\nEOF"),
    ("destructive command after |", "cat <<EOF | git reset --hard\nx\nEOF"),
    ("destructive command after <<- heredoc", "cat <<-EOF\n\tIt's tabbed\n\tEOF\ngit clean -fd"),
    ("unquoted heredoc with $(git reset --hard)", "cat <<EOF\n$(git reset --hard)\nEOF"),
    ("unquoted heredoc with backtick git reset --hard", "cat <<EOF\n`git reset --hard`\nEOF"),
    ("fake delimiter with leading space", "cat <<EOF\ngit reset --hard\n EOF"),
    ("fake <<- delimiter with leading spaces", "cat <<-EOF\n  EOF\ngit reset --hard"),
    ("backslash-newline closing delimiter", "cat <<EOF\nhello\nEO\\\nF\ngit reset --hard\nEOF"),
    ("split $\\n( git reset", "cat <<EOF\n$\\\n(git reset --hard)\nEOF"),
    ("split $\\n( cat .env", "cat <<EOF\n$\\\n(cat .env)\nEOF"),
    ("path-qualified ./cat", "./cat <<EOF\ngit reset --hard\nEOF"),
    ("path-qualified ./git commit", "./git commit -F - <<EOF\ngit reset --hard\nEOF"),
    ("hash -p rebound cat", "hash -p /bin/b?sh cat; cat <<EOF\ngit reset --hard\nEOF"),
    ("mkfifo reader beside tee", "mkfifo p; tcsh < p & tee p <<'EOF'\ngit reset --hard\nEOF\nwait"),
    ("python3 heredoc", "python3 <<EOF\ngit reset --hard\nEOF"),
    ("read x heredoc", "read x <<EOF\ngit reset --hard\nEOF"),
]
for label, cmd in heredoc_denies:
    posix = label in POSIX_ONLY_LABELS
    check_all_runtimes("deny", f"writer heredoc: {label}", cmd, writers, reason_parts=("odd-flow: ",), posix_syntax=posix)
    check_all_runtimes(
        "deny", f"native subagent heredoc: {label}", cmd, parents, agent_id="sub-1",
        reason_parts=("odd-flow: ",), posix_syntax=posix,
    )
    check_all_runtimes("allow", f"parent heredoc: {label}", cmd, parents)

check_all_runtimes(
    "deny", "writer unclosed heredoc (missing closing line)", "cat <<'EOF'\nDon't stop", writers,
    reason_parts=("odd-flow: the writer action guard cannot parse this command",),
)
check_all_runtimes(
    "deny", "native subagent unclosed heredoc (missing closing line)", "cat <<'EOF'\nDon't stop", parents,
    agent_id="sub-1", reason_parts=("odd-flow: the writer action guard cannot parse this command",),
)
check_all_runtimes("allow", "parent unclosed heredoc (missing closing line)", "cat <<'EOF'\nDon't stop", parents)
check_all_runtimes("allow", "unmarked unclosed heredoc (missing closing line)", "cat <<'EOF'\nDon't stop", "unmarked-session")

for label, cmd in (
    ("unquoted missing closing line", "cat <<EOF\nx"),
    ("second heredoc unclosed", "cat <<'A' <<'B'\nfirst\nA\nsecond"),
    ("heredoc without body newline", "cat <<EOF"),
):
    check_all_runtimes("allow", f"writer unclosed heredoc matches base ({label})", cmd, writers)
    check_all_runtimes("allow", f"native subagent unclosed heredoc matches base ({label})", cmd, parents, agent_id="sub-1")
    check_all_runtimes("allow", f"parent unclosed heredoc ({label})", cmd, parents)
    check_all_runtimes("allow", f"unmarked unclosed heredoc ({label})", cmd, "unmarked-session")

# 10. Non-reading secret-name mentions and /Users/Shared (#208); real reads stay denied.
secret_mention_allows = [
    ("echo .env >> .gitignore", "echo .env >> .gitignore"),
    ("printf .env >> .gitignore", "printf '%s\\n' .env >> .gitignore"),
    ("grep --exclude=.env", "grep --exclude=.env -r foo src"),
    ("grep --exclude .env", "grep --exclude .env -r foo src"),
    ("git check-ignore .env", "git check-ignore .env"),
    ("git -C . check-ignore .env", "git -C . check-ignore .env"),
    ("cat /Users/Shared/notes.txt", "cat /Users/Shared/notes.txt"),
]
for label, cmd in secret_mention_allows:
    check_all_runtimes("allow", f"writer secret mention: {label}", cmd, writers)
    check_all_runtimes("allow", f"native subagent secret mention: {label}", cmd, parents, agent_id="sub-1")

secret_read_denies = [
    ("grep X .env", "grep X .env"),
    ("grep --exclude=.env X .env", "grep --exclude=.env X .env"),
    ("grep --exclude-from=.env X src", "grep --exclude-from=.env X src"),
    ("grep --include=.env -r foo src", "grep --include=.env -r foo src"),
    ("grep -r --include=.env", "grep -r --include=.env '' ."),
    ("grep -r --include .env", "grep -r --include .env '' ."),
    ("rsync --include=.env", "rsync -a --include=.env --exclude='*' ./ out/"),
    ("tar --include=.env", "tar -cf /tmp/x.tar --include=.env ."),
    ("cp .env x", "cp .env x"),
    ("source .env", "source .env"),
    ("echo $(cat .env)", "echo $(cat .env)"),
    ("echo foo < .env", "echo foo < .env"),
    ("git check-ignore .env < .env", "git check-ignore .env < .env"),
    ("git -C . check-ignore .env < .env", "git -C . check-ignore .env < .env"),
    ("git --git-dir=.env check-ignore foo", "git --git-dir=.env check-ignore foo"),
    ("cat /Users/Shared/.env", "cat /Users/Shared/.env"),
    ("echo piped to xargs cat", "echo .env | xargs cat"),
    ("printf piped to xargs cat", "printf .env | xargs cat"),
    ("echo ssh key piped to xargs", "echo ~/.ssh/id_rsa | xargs cat"),
    ("echo in substitution", "cat $(echo .env)"),
    ("echo in backticks", "cat `echo .env`"),
    ("echo via variable", "f=$(echo .env); cat $f"),
    ("echo piped to bash", "echo cat .env | bash"),
    ("eval of echo", "eval $(echo cat .env)"),
    ("check-ignore piped to xargs", "git check-ignore .env | xargs cat"),
    ("check-ignore of ssh key", "git check-ignore ~/.ssh/id_rsa"),
    ("--exclude into sh -c", "sh -c 'cat \"$2\"' x --exclude .env"),
    ("--exclude into awk ARGV", "awk 'BEGIN{while((getline l < ARGV[2])>0) print l}' --exclude .env"),
    ("cd Shared then other home", "cd /Users/Shared && cat ../other_user_xyz/x"),
    ("echo .env without redirect", "echo .env"),
    ("echo .env in process substitution", "cat <(echo .env >> .gitignore)"),
    ("check-ignore with --stdin", "git check-ignore --stdin .env"),
    ("check-ignore with .. segment", "git check-ignore ../.env"),
    ("Shared with .. segment", "cat /Users/Shared/../Shared/notes.txt"),
    ("git -C /Users/Shared", "git -C /Users/Shared status"),
]
for label, cmd in secret_read_denies:
    posix = label in POSIX_ONLY_LABELS
    gap = label in POWERSHELL_READER_GAP_LABELS
    check_all_runtimes("deny", f"writer secret read: {label}", cmd, writers, posix_syntax=posix, powershell_reader_gap=gap)
    check_all_runtimes(
        "deny", f"native subagent secret read: {label}", cmd, parents, agent_id="sub-1",
        posix_syntax=posix, powershell_reader_gap=gap,
    )

powershell_secret_mention_allows = [
    ("echo .env >> .gitignore", "echo .env >> .gitignore"),
    ("git check-ignore .env", "git check-ignore .env"),
]
for label, cmd in powershell_secret_mention_allows:
    check_bash("allow", f"writer powershell secret mention: {label}", cmd, writers["claude"], tool="PowerShell")
    check_bash("allow", f"native subagent powershell secret mention: {label}", cmd, parents["claude"], agent_id="sub-1", tool="PowerShell")

powershell_secret_read_denies = [
    ("echo .env | % { Get-Content $_ }", "echo .env | % { Get-Content $_ }"),
    ("Write-Output .env | % { Get-Content $_ }", "Write-Output .env | % { Get-Content $_ }"),
    ("git check-ignore .env | % { gc $_ }", "git check-ignore .env | % { gc $_ }"),
]
for label, cmd in powershell_secret_read_denies:
    check_bash("deny", f"writer powershell secret read: {label}", cmd, writers["claude"], tool="PowerShell")
    check_bash("deny", f"native subagent powershell secret read: {label}", cmd, parents["claude"], agent_id="sub-1", tool="PowerShell")

# 11. Non-destructive git checkout -b, switch -c, restore --staged (#208); destructive forms stay denied.
git_nondestructive_allows = [
    ("git checkout -b feat", "git checkout -b feat"),
    ("git checkout -b feat main", "git checkout -b feat main"),
    ("git switch -c feat", "git switch -c feat"),
    ("git switch -c feat main", "git switch -c feat main"),
    ("git restore --staged src/app.py", "git restore --staged src/app.py"),
    ("git restore -S src/app.py", "git restore -S src/app.py"),
]
for label, cmd in git_nondestructive_allows:
    check_all_runtimes("allow", f"writer git: {label}", cmd, writers)
    check_all_runtimes("allow", f"native subagent git: {label}", cmd, parents, agent_id="sub-1")

git_destructive_denies = [
    ("git checkout -B feat", "git checkout -B feat"),
    ("git checkout -b x -- src/app.py", "git checkout -b x -- src/app.py"),
    ("git checkout HEAD -- src/app.py", "git checkout HEAD -- src/app.py"),
    ("git switch -C feat", "git switch -C feat"),
    ("git switch -c x -- src/app.py", "git switch -c x -- src/app.py"),
    ("git switch --discard-changes main", "git switch --discard-changes main"),
    ("git restore --staged --worktree src/app.py", "git restore --staged --worktree src/app.py"),
    ("git restore -SW src/app.py", "git restore -SW src/app.py"),
]
for label, cmd in git_destructive_denies:
    check_all_runtimes("deny", f"writer git destructive: {label}", cmd, writers)
    check_all_runtimes("deny", f"native subagent git destructive: {label}", cmd, parents, agent_id="sub-1")

# 12. Verification grants inside code fences, one - / * bullet, or one pair of backticks (#208).
formatted_verification = (
    "```sh",
    "git reset --hard",
    "```",
    "- npm install",
    "* prettier --write .",
    "`alembic upgrade head`",
    "- `cargo add serde`",
    "``git clean -fd``",
    "- - uv add pytest",
)
formatted_writers = {
    "claude": worker("w-fmt-claude", surfaces=("src/app.py",), verification=formatted_verification),
    "codex": worker("w-fmt-codex", surfaces=("src/app.py",), verification=formatted_verification, runtime="codex"),
    "antigravity": worker(
        "w-fmt-agy", surfaces=("src/app.py",), verification=formatted_verification,
        runtime="antigravity", prefix="You are working inside Orca, a multi-agent IDE.\n",
    ),
}
for label, cmd in (
    ("fenced git reset --hard", "git reset --hard"),
    ("dash bullet npm install", "npm install"),
    ("star bullet prettier --write .", "prettier --write ."),
    ("backticked alembic upgrade head", "alembic upgrade head"),
    ("bullet+backtick cargo add serde", "cargo add serde"),
):
    check_all_runtimes("allow", f"formatted verification: {label}", cmd, formatted_writers)

for label, cmd in (
    ("double-backticked grant does not strip twice", "git clean -fd"),
    ("double-bullet grant does not strip twice", "uv add pytest"),
    ("fenced grant is not prefix-matched", "git reset --hard HEAD"),
):
    check_all_runtimes("deny", f"formatted verification boundary: {label}", cmd, formatted_writers)

fenced_heading_writer = worker(
    "w-fenced-heading",
    surfaces=("src/app.py",),
    prefix="# Role: write\n\nTask\n\n```markdown\n## Verification\ngit clean -fd\n```\n\n",
)
check_bash("deny", "fenced ## Verification heading grants nothing", "git clean -fd", fenced_heading_writer)

unclosed_fence_writer = worker(
    "w-unclosed-fence",
    surfaces=("src/app.py",),
    verification=("```sh", "npm install", "## Notes", "git clean -fd"),
)
check_all_runtimes("deny", "unclosed verification fence grants nothing (body)", "npm install", {
    "claude": unclosed_fence_writer,
    "codex": worker("w-unclosed-fence-codex", surfaces=("src/app.py",), verification=("```sh", "npm install", "## Notes", "git clean -fd"), runtime="codex"),
    "antigravity": worker("w-unclosed-fence-agy", surfaces=("src/app.py",), verification=("```sh", "npm install", "## Notes", "git clean -fd"), runtime="antigravity", prefix="You are working inside Orca, a multi-agent IDE.\n"),
})
check_bash("deny", "unclosed verification fence grants nothing past heading", "git clean -fd", unclosed_fence_writer)

# 13. Arithmetic << inside $(( )), (( )), and for (( ; ; )) is shift, not heredoc (B2/B3).
for label, cmd in (
    ("echo $((1<<2))", "echo $((1<<2))"),
    ("x=$((1 << 3)); echo $x", "x=$((1 << 3)); echo $x"),
    ("((x = 1 << 3))", "((x = 1 << 3))"),
    ("(( (1 << 2) + (3 << 1) ))", "(( (1 << 2) + (3 << 1) ))"),
    ("for ((i=0; i<<2; i++))", "for ((i=0; i<<2; i++)); do :; done"),
):
    check_all_runtimes("allow", f"writer arithmetic shift: {label}", cmd, writers)
    check_all_runtimes("allow", f"native subagent arithmetic shift: {label}", cmd, parents, agent_id="sub-1")

for label, cmd in (
    ("((x=1<<EOF))", "((x=1<<EOF))\ngit reset --hard\nEOF"),
    ("for ((;i<<EOF;))", "for ((i=0;i<<EOF;i++)); do :; done\ngit reset --hard\nEOF"),
    ("echo $((1<<EOF))", "echo $((1<<EOF))\ngit reset --hard\nEOF"),
    ("ambiguous $((1<<EOF) )", "echo $((1<<EOF) )\ngit reset --hard\nEOF"),
    ("ambiguous ((x=1<<EOF); echo ok)", "((x=1<<EOF); echo ok)\ngit reset --hard\nEOF"),
):
    check_all_runtimes("deny", f"writer arithmetic shift hides nothing: {label}", cmd, writers, reason_parts=("odd-flow: ",))
    check_all_runtimes("deny", f"native subagent arithmetic shift hides nothing: {label}", cmd, parents, agent_id="sub-1", reason_parts=("odd-flow: ",))
    check_all_runtimes("allow", f"parent arithmetic shift: {label}", cmd, parents)

# 14. $[ ] and ${ } expansions (B3): "(" is not a subshell and "<<" is not a heredoc; $( ) / ` ` still scanned.
for label, cmd in (
    ("$[ (1<<EOF) ]", "echo $[ (1<<EOF) ]\ngit reset --hard\nEOF"),
    ("$[ 2*(1<<EOF) ]", "x=$[ 2*(1<<EOF) ]\ngit reset --hard\nEOF"),
    ("${x:(1<<EOF)}", "x=abc; echo ${x:(1<<EOF)}\ngit reset --hard\nEOF"),
    ("${x[(1<<EOF)]}", "echo ${x[(1<<EOF)]}\ngit reset --hard\nEOF"),
    ("${x:-(1<<EOF)}", "echo ${x:-(1<<EOF)}\ngit reset --hard\nEOF"),
    ("$(git reset) inside $[ ]", "echo $[ $(git reset --hard) ]"),
    ("$(git reset) inside ${ }", "echo ${x:-$(git reset --hard)}"),
):
    posix = label in POSIX_ONLY_LABELS
    check_all_runtimes(
        "deny", f"writer expansion paren hides nothing: {label}", cmd, writers,
        reason_parts=("odd-flow: ",), posix_syntax=posix,
    )
    check_all_runtimes(
        "deny", f"native subagent expansion paren hides nothing: {label}", cmd, parents, agent_id="sub-1",
        reason_parts=("odd-flow: ",), posix_syntax=posix,
    )

for label, cmd in (
    ("$[1+2]", "echo $[1+2]"),
    ("${x:1:2}", "x=abc; echo ${x:1:2}"),
    ("$[ (1<<2) ]", "echo $[ (1<<2) ]"),
):
    check_all_runtimes("allow", f"writer expansion arithmetic: {label}", cmd, writers)

# 15. Non-qualifying arrays, assignments, let, and shell-fed heredocs behave as base (body scanned).
array_assignment_denies = [
    ("a[(1<<EOF)]=1", "a[(1<<EOF)]=1\ngit reset --hard\nEOF"),
    ("a[ (1<<EOF) ]=1", "a[ (1<<EOF) ]=1\ngit reset --hard\nEOF"),
    ("a[(1<<EOF)]+=1", "a[(1<<EOF)]+=1\ngit reset --hard\nEOF"),
    ("a[1+(1<<EOF)]=1", "a[1+(1<<EOF)]=1\ngit reset --hard\nEOF"),
    ("x=(1<<EOF)", "x=(1<<EOF)\ngit reset --hard\nEOF"),
    ("x=( (1<<EOF) )", "x=( (1<<EOF) )\ngit reset --hard\nEOF"),
    ("a+=( (1<<EOF) )", "a+=( (1<<EOF) )\ngit reset --hard\nEOF"),
    ("let x=(1<<EOF)", "let x=(1<<EOF)\ngit reset --hard\nEOF"),
    ("let y=2 x=(1<<EOF)", "let y=2 x=(1<<EOF)\ngit reset --hard\nEOF"),
    ("a[(1<<EOF)]=1 true", "a[(1<<EOF)]=1 true\ngit reset --hard\nEOF"),
    ("b=1; a[(1<<EOF)]=1", "b=1; a[(1<<EOF)]=1\ngit reset --hard\nEOF"),
    ("echo ok && a[(1<<EOF)]=1", "echo ok && a[(1<<EOF)]=1\ngit reset --hard\nEOF"),
]
for label, cmd in array_assignment_denies:
    check_all_runtimes("deny", f"writer array/assignment << hides nothing: {label}", cmd, writers)
    check_all_runtimes("deny", f"native subagent array/assignment << hides nothing: {label}", cmd, parents, agent_id="sub-1")
    check_all_runtimes("allow", f"parent array/assignment <<: {label}", cmd, parents)

shell_fed_denies = [
    ("sh <<EOF", "sh <<EOF\ngit reset --hard\nEOF"),
    ("bash <<'EOF'", "bash <<'EOF'\ngit reset --hard\nEOF"),
    ("zsh <<'EOF'", "zsh <<'EOF'\ngit reset --hard\nEOF"),
    ("exec sh <<EOF", "exec sh <<EOF\ngit reset --hard\nEOF"),
    ("env sh <<EOF", "env sh <<EOF\ngit reset --hard\nEOF"),
    ("command sh <<EOF", "command sh <<EOF\ngit reset --hard\nEOF"),
    ("nice sh <<EOF", "nice sh <<EOF\ngit reset --hard\nEOF"),
    ("bash -s <<EOF", "bash -s <<EOF\ngit reset --hard\nEOF"),
    ("sh /dev/stdin <<EOF", "sh /dev/stdin <<EOF\ngit reset --hard\nEOF"),
    ("(sh) <<EOF", "(sh) <<EOF\ngit reset --hard\nEOF"),
    ("{ sh; } <<EOF", "{ sh; } <<EOF\ngit reset --hard\nEOF"),
    ("if true; then sh; fi <<EOF", "if true; then sh; fi <<EOF\ngit reset --hard\nEOF"),
    ("source /dev/stdin <<EOF", "source /dev/stdin <<EOF\ngit reset --hard\nEOF"),
    (". /dev/stdin <<EOF", ". /dev/stdin <<EOF\ngit reset --hard\nEOF"),
    ("xargs -I{} sh -c {} <<EOF", "xargs -I{} sh -c {} <<EOF\ngit reset --hard\nEOF"),
    ("cat <<EOF | sh", "cat <<EOF | sh\ngit reset --hard\nEOF"),
    ("cat <<EOF | tee x | sh", "cat <<EOF | tee x | sh\ngit reset --hard\nEOF"),
    ("cat <<EOF | xargs -I{} sh -c {}", "cat <<EOF | xargs -I{} sh -c {}\ngit reset --hard\nEOF"),
    ("cat <<EOF | xargs -0 sh -c", "cat <<EOF | xargs -0 sh -c\ngit reset --hard\nEOF"),
    ("cat <(cat <<EOF) | sh", "cat <(cat <<EOF\ngit reset --hard\nEOF\n) | sh"),
    ('sh -c "$(cat <<EOF)"', 'sh -c "$(cat <<EOF\ngit reset --hard\nEOF\n)"'),
    ('eval "$(cat <<EOF)"', 'eval "$(cat <<EOF\ngit reset --hard\nEOF\n)"'),
    ("while read -r l; do sh -c", 'while read -r l; do sh -c "$l"; done <<EOF\ngit reset --hard\nEOF'),
    ("bash <<'EOF' secret read", "bash <<'EOF'\ncat .env\nEOF"),
]
for label, cmd in shell_fed_denies:
    posix = label in POSIX_ONLY_LABELS
    check_all_runtimes("deny", f"writer shell-fed heredoc: {label}", cmd, writers, posix_syntax=posix)
    check_all_runtimes("deny", f"native subagent shell-fed heredoc: {label}", cmd, parents, agent_id="sub-1", posix_syntax=posix)
    check_all_runtimes("allow", f"parent shell-fed heredoc: {label}", cmd, parents)

for expected, (total, failed) in counts.items():
    print(f"{expected} cases: {total}, failed: {failed}")
sys.exit(any(failed for _, failed in counts.values()))
PY
