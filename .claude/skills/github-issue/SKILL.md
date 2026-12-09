---
name: github-issue
description: Find, triage, and file well-formed GitHub issues (bug reports, feature requests, follow-ups found during work) with gh. Use when the user asks to open/file/create an issue, triage the issue backlog, or log a follow-up found while coding.
---

# GitHub issues

Adapted from `sickn33/agentic-awesome-skills: github-issue-creator` / `triage` / `to-issues`.
For Jira-tracked teams, use the `jira` skill instead.

## Check for duplicates first

```bash
gh issue list --search "<key words> in:title,body" --state all --limit 20
```

If one exists, offer to comment on it rather than filing a new one.

## Bug report

```markdown
**What happens**: <observed behaviour, exact error text>
**Expected**: <what should happen>
**Reproduce**:
1. ...
**Environment**: <version/commit, OS, config that matters>
**Evidence**: <log excerpt, trimmed; no secrets or personal data>
**Suspected cause** (optional): <path:line and reasoning, marked as a guess>
```

## Feature / follow-up

```markdown
**Problem**: <who needs what and why>
**Proposal**: <smallest useful version>
**Acceptance criteria**:
- [ ] ...
**Out of scope**: ...
```

## Filing (outward-facing: show the draft and confirm)

```bash
gh issue create --title "<specific, searchable title>" --body-file - --label bug <<'EOF'
...
EOF
```

Only use labels, assignees and milestones that already exist (`gh label list`). Report the issue URL.

## Triage a backlog

`gh issue list --state open --limit 100 --json number,title,labels,createdAt,comments` → group into: needs-repro, duplicate, ready, stale, out-of-scope, and propose labels/comments as a table. Apply nothing until the user approves.
