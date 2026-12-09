---
name: jira-to-pr
description: End-to-end ticket workflow - take a Jira issue from "To Do" to an open pull request linked back to the ticket. Use when the user says "work on ABC-123", "pick up this ticket", "implement this story", or hands over a Jira key to deliver.
---

# Jira ticket → pull request

Orchestrates the other dev skills. Each step names the skill that owns the detail.

## 1. Understand the ticket (`jira`)

```bash
J="$(git rev-parse --show-toplevel)/.claude/skills/jira/scripts/jira.sh"
$J get ABC-123 && $J comments ABC-123
```

Extract: the goal, every acceptance criterion (number them AC1..n), constraints, linked issues.
If criteria are missing, contradictory, or the ticket is too big for one PR (> ~300 changed lines), stop and ask the user. Propose a split rather than guessing.

## 2. Plan

Write a short plan in chat: files you expect to touch, how each AC will be verified (test name or manual check), and risks. Get the user's go-ahead on anything non-obvious before coding.

## 3. Branch

```bash
git switch <default-branch> && git pull --ff-only
git switch -c <type>/ABC-123-short-slug        # e.g. feat/ABC-123-video-portfolio
```

Only move the ticket (`$J transition ABC-123 "In Progress"`, `$J assign ABC-123 me`) if the user wants Jira updated.

## 4. Implement test-first (`tdd`)

One AC at a time: failing test → minimal code → refactor. If something breaks unexpectedly, switch to `debugging`.

## 5. Commit (`git-commit`)

Small commits, Conventional Commit messages, ticket key in the footer: `Refs: ABC-123`.

## 6. Self-review (`pr-review`)

Review your own diff against `main` before anyone else sees it. Fix every required finding.

## 7. Open the PR (`pr-create`)

Title: `<type>(<scope>): <summary> [ABC-123]`. Body maps each AC to the evidence that it is met.

## 8. Close the loop in Jira (`jira`, with confirmation)

```bash
$J link-pr ABC-123 <pr-url> "PR #<n>: <title>"
$J comment ABC-123 "PR opened: <pr-url>. AC1-AC3 covered by tests; AC4 needs manual check on staging."
$J transition ABC-123 "In Review"    # if the workflow has it
```

## 9. Follow through

CI red → `pr-fix-ci`. Review comments → `pr-address-feedback`. Never merge unless the user says so.
