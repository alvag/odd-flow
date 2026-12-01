# Committing

Load before creating, amending or proposing a commit. Only the parent commits (Hard Rule 5).

## Precedence

1. The user's instructions, including a commit skill the runtime lists: follow it instead of this file.
2. The repository's rules: contributing guide, commitlint or hook config, recent history (`git log --oneline -5`).
3. This file.

## Steps

1. Run `git diff --staged`. If empty, show `git status`, ask which paths to stage, and stage exactly those. Never run `git add -A`, `git add .` or `git commit -a` on your own, and never add files to existing staging.
2. Scope: a ticket the user named, else the first match of `[A-Z][A-Z0-9]+-\d+` in `git branch --show-current`. None found: ask once whether to add one; otherwise omit the scope.
3. Compose the message (format below).
4. Show the staged files and the proposed message, and ask for confirmation. Commit only after approval. If the user already approved this commit ("commit directly"), show the summary and commit without asking again.
5. Write the message with the file tool to a scratch file outside the worktree, then run `git commit -F <file>`. Never pass a multi-line message through a heredoc or here-string: some agent shells and Orca terminals hang on them. Verify with `git log -1 --format='%h %s'` and `git status --porcelain`, and report the hash.

## Message format

- Header: `type(SCOPE): subject` (`type: subject` without a scope), under 72 characters, with Conventional Commits types and a lowercase imperative subject, no period.
- Body: only when the change spans several concerns; one bullet per concern.
- Trailers (`Co-Authored-By`, sign-off, attribution): only those the user's or repository's rules ask for; none when forbidden.
- Language: English unless the user or the repository asks otherwise.

## Failures

A failing pre-commit hook: show the error and stop; never retry with `--no-verify` unless the user asks. It created no commit, so after the fix re-stage and create a new one; never `--amend`, which would rewrite the previous commit.

## Amend

- First run `git branch -r --contains HEAD`: output means `HEAD` is published and amending rewrites shared history; warn and get explicit confirmation.
- `--amend`: read `git log -1 --format=%B` and `git diff --staged`, propose a message covering old and new changes, confirm, then run `git commit --amend -F <scratch file>`.
- `--amend --no-edit`: show the staged files and the current message, confirm, then run `git commit --amend --no-edit`.

## Scope of this file

Branching and unit size: `tracking.md`. Push, pull requests and merge stay with the user. Before a push, pull request or deploy the user asks for, every testable change it carries has observed local proof; name any without it and ask before pushing.
