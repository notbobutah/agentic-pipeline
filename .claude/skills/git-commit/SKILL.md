---
name: git-commit
description: Create well-scoped git commits with Conventional Commit messages. Use when the user asks to commit, write a commit message, split work into commits, or clean up history before a PR.
---

# Git commits

Adapted from `addyosmani/agent-skills: git-workflow-and-versioning` and `sickn33/agentic-awesome-skills: commit` / `git-commit-message`.

## Before committing

```bash
git status --short
git diff            # unstaged
git diff --staged   # what will actually be committed
git log --oneline -10   # match the repo's existing style
```

- **Commit only what belongs to this change.** Stage files by name (`git add path/a path/b`) or by hunk (`git add -p` is interactive, so use explicit paths instead). Never `git add -A` blindly: it sweeps in scratch files, `.env`, build output.
- Never commit secrets (`.env`, credentials, tokens, `settings.local.json`). If one is staged, unstage it and warn the user.
- On the default branch? Create a branch first (`git switch -c type/short-slug`) unless the user wants otherwise.
- Run the fast checks the repo uses (formatter, linter, unit tests for touched packages) before committing. Go: `gofmt -l . && go vet ./... && go test ./...`.

## Message format (Conventional Commits)

```
<type>(<optional scope>): <imperative summary, ≤ 72 chars, no trailing period>

<body: what changed and WHY, wrapped at 72. Skip for trivial changes.>

<footers: Refs: ABC-123 | Fixes #42 | BREAKING CHANGE: ...>
```

Types: `feat` new behaviour · `fix` bug fix · `refactor` no behaviour change · `perf` · `test` · `docs` · `build` · `ci` · `chore` · `revert`.

Good: `fix(feed): publish empty lists as [] instead of null`
Bad: `fix bug`, `updates`, `WIP`, `address review comments`.

The summary says what the commit does to the codebase; the body says why, including context a reviewer can't see in the diff (the bug's cause, the rejected alternative).

## Splitting

One logical change per commit. Separate refactors from behaviour changes, and formatting churn from logic. Each commit should build and pass tests.

## Rules

- Never `--amend`, rebase, or force-push commits that are already pushed unless the user asks.
- Never skip hooks (`--no-verify`). If a hook fails, fix the cause.
- Follow any attribution or trailer lines the environment or the user's instructions require.
- Pass multi-line messages with a heredoc:

```bash
git commit -F - <<'EOF'
feat(jira): watch labelled issues and their comments

Polls JQL every N seconds and emits work.item.* events so the planner
can react to new acceptance criteria posted as comments.

Refs: AP-12
EOF
```
