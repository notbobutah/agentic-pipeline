---
name: pr-create
description: Open a GitHub pull request with a clear title and description written from the branch's commits and diff. Use when the user asks to open/create/raise a PR, write a PR description, or push a branch for review.
---

# Create a pull request

Adapted from `sickn33/agentic-awesome-skills: pr-writer` (Sentry practices), `git-pr-review`, and `VoltAgent → callstackincubator/github`.
Requires `gh` (check `gh auth status`).

## 1. Verify branch state

```bash
BASE=$(gh repo view --json defaultBranchRef --jq .defaultBranchRef.name)
git status --short                 # anything uncommitted that belongs in the PR? → git-commit skill
git fetch origin "$BASE"
git log --oneline "origin/$BASE..HEAD"
gh pr view --json url,state 2>/dev/null   # a PR may already exist; if so, update it instead
```

Not on a feature branch? Create one before pushing. Don't sweep unrelated dirty files into the PR.

## 2. Understand the whole change

```bash
git diff --stat "origin/$BASE...HEAD"
git diff "origin/$BASE...HEAD"
```

Read all of it, not just the latest commit. If the diff is > ~400 changed lines or mixes unrelated concerns, suggest splitting before opening.

## 3. Write the description

Use `.github/pull_request_template.md` if the repo has one. Otherwise:

```markdown
<One paragraph: what this PR does and why it is needed.>

<How it works, only the parts that aren't obvious from the diff. Alternatives considered.>

**Verification**
- <test names / commands run and result>
- <manual checks, screenshots for UI>

**Review focus:** <the risky part, a migration, a concurrency change...>

Refs ABC-123 / Fixes #42
```

- Lead with intent, not a file-by-file narration of the diff.
- Be honest about what was **not** tested.
- Title follows commit conventions: `fix(feed): publish empty lists as [] instead of null`. Include the Jira key if the team links that way.

## 4. Push and create

Pushing and opening a PR are outward-facing: confirm with the user unless they asked for exactly this.

```bash
git push -u origin HEAD
gh pr create --base "$BASE" --title "<title>" --body-file - <<'EOF'
<body>
EOF
# add --draft if work is incomplete; --reviewer <login> only if the user names reviewers
```

End the body with any attribution lines the environment requires. Report the PR URL.

## 5. After

- If a Jira key is involved, offer to link the PR (`jira` skill: `link-pr`).
- Check CI: `gh pr checks --watch` → failures go to `pr-fix-ci`.
- Never merge unless the user asks.
