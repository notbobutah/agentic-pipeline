---
name: changelog-release
description: Prepare a release - pick the semantic version, write CHANGELOG entries and release notes from merged PRs/commits, tag, and publish a GitHub release. Use when the user asks to cut a release, bump the version, update the changelog, or write release notes.
---

# Changelog and release

Adapted from `sickn33/agentic-awesome-skills: changelog-automation` / `release-gate` and `addyosmani/agent-skills: shipping-and-launch`.

## 1. Gather what changed

```bash
LAST=$(git describe --tags --abbrev=0 2>/dev/null || git rev-list --max-parents=0 HEAD)
git log --oneline --no-merges "$LAST..HEAD"
gh pr list --state merged --base main --search "merged:>=$(git log -1 --format=%cs "$LAST")" --json number,title,labels,author --limit 200
```

## 2. Choose the version (SemVer)

- Any `BREAKING CHANGE:` footer or `!` after a type → **major** (pre-1.0: minor).
- Any `feat` → **minor**.
- Only `fix`/`perf`/internal → **patch**.

State the reasoning to the user and let them confirm.

## 3. Write the changelog ([Keep a Changelog](https://keepachangelog.com) format)

```markdown
## [1.4.0] - 2026-12-09
### Added
- Jira watcher for labelled issues and their comments (#3)
### Fixed
- Feed publishes empty lists as `[]` instead of `null` (#2)
### Changed / Deprecated / Removed / Security
```

Write for users of the software, not for the diff: say what they can now do or what stopped breaking. Group, dedupe, and drop pure-internal noise (`chore`, `ci`, test-only). Breaking changes get a migration note.

## 4. Release gate (check before tagging)

- Default branch CI is green: `gh run list --branch main --limit 3`.
- Version strings in code/manifests are bumped consistently.
- No unreleased migrations or feature flags left in an unsafe state.

## 5. Tag and publish (outward-facing: confirm first)

```bash
git commit -m "chore(release): v1.4.0" CHANGELOG.md <version files>
git tag -a v1.4.0 -m "v1.4.0"
git push origin HEAD v1.4.0
gh release create v1.4.0 --title "v1.4.0" --notes-file release-notes.md   # add --draft to stage it
```

Never delete or move an existing published tag.
