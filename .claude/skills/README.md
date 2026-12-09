# Development skill set

Project Claude Code skills in `.claude/skills/`, built 2026-12-09 from a survey of five public skill repos
(all MIT or Apache-2.0). These are adapted, not copied: tool calls were rewritten to need only `gh`, `git`,
`curl` and `jq`, scripts that the sources left out were replaced, and Jira was wired to the `AP_JIRA_*` env vars
that agentic-pipeline uses.

| Skill | Use it for | Adapted from |
|---|---|---|
| `jira` (+ `scripts/jira.sh`) | read/search/comment/transition/create/assign issues, link PRs | sickn33 `jira-automation` |
| `jira-to-pr` | ticket → branch → TDD → commits → PR → Jira update | orchestrates the rest |
| `git-commit` | scoped commits, Conventional Commit messages | addyosmani `git-workflow-and-versioning`; sickn33 `commit`, `git-commit-message` |
| `pr-create` | PR title and description from the branch diff, `gh pr create` | sickn33 `pr-writer`, `git-pr-review`; VoltAgent→callstack `github` |
| `pr-review` | five-axis review, severity labels, posting via `gh` | addyosmani `code-review-and-quality` |
| `pr-address-feedback` | fetch inline threads, triage, fix, reply | sickn33 `address-github-comments`, `iterate-pr` |
| `pr-fix-ci` | get red GitHub Actions checks green | sickn33 `iterate-pr`, `github-actions-debugger` |
| `tdd` | red/green/refactor, reproduce bugs as tests first | addyosmani `test-driven-development`; sickn33 `tdd-workflows-*` |
| `debugging` | reproduce → hypothesise → verify → root-cause fix | addyosmani `debugging-and-error-recovery`; sickn33 `debugging-strategies` |
| `changelog-release` | semver bump, Keep-a-Changelog notes, tag, `gh release` | sickn33 `changelog-automation`, `release-gate`; addyosmani `shipping-and-launch` |
| `github-issue` | dedupe, file, and triage GitHub issues | sickn33 `github-issue-creator`, `triage` |

Built-in Claude Code skills cover the rest, so these names avoid clashing with them:
`/code-review` (verified bug hunt), `/security-review`, `/simplify`, `/ship`, `/steward`.

## Sources surveyed

- **addyosmani/agent-skills** (26 skills): the strongest source of engineering-practice content.
- **VoltAgent/awesome-agent-skills**: an index with no skills of its own. Dev-relevant pointers: `callstackincubator/github`; the TestMu (LambdaTest) per-framework test generators (`pytest-skill`, `jest-skill`, `playwright-skill`, ...); `testmu-ai/cicd-pipeline-skill`.
- **sickn33/agentic-awesome-skills** (~10.8k SKILL.md files): the Jira, PR, commit, CI and changelog workflows. Many depend on Composio/Rube MCP or helper scripts the catalog doesn't ship. Those parts were rewritten.
- **google/skills** (238): GCP-specific. `gerrit-code-review`, `google-cicd-*` are worth installing only if you use Gerrit or Cloud Build/Deploy.
- **mengto/skills** (277): UI/design and motion. No dev-workflow skills (`publish-project-to-github` is project publishing, not PR flow).

## Not included (easy to add later)

Linear (`sickn33 linear-claude-skill`), Confluence (`confluence-automation`), GitLab (`gitlab-ci-patterns`),
per-framework test generators (TestMu), security hardening (`addyosmani security-and-hardening`, which overlaps `/security-review`),
spec/plan skills (`addyosmani spec-driven-development`, `planning-and-task-breakdown`).
