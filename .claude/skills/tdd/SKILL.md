---
name: tdd
description: Test-driven development - write a failing test, make it pass with minimal code, refactor. Use when implementing a feature or acceptance criterion, fixing a bug (write the reproducing test first), or when the user asks for TDD or "tests first".
---

# Test-driven development

Adapted from `addyosmani/agent-skills: test-driven-development` and `sickn33/agentic-awesome-skills: tdd-workflows-*`.

## The loop

1. **Red**: write one test for the next small behaviour. Run it. **Watch it fail for the right reason** (an assertion, not a compile error or a typo). A test you never saw fail proves nothing.
2. **Green**: write the least code that makes it pass. No speculative generality.
3. **Refactor**: clean up names and duplication in code *and* tests while green. Run the suite after each step.
4. Commit when green (`git-commit`). Repeat.

Keep cycles small: minutes, not hours. If a step needs a big leap, the test is too coarse; split it.

## Bugs: prove it first

1. Write a test that reproduces the reported bug. It must fail on the current code.
2. Fix.
3. The test now passes and stays as a regression guard. Name it after the behaviour, e.g. `TestFeed_EmptyListsPublishedAsArray`, not `TestBug123`.

## Good tests

- Test behaviour through the public API, not private internals. Refactors shouldn't break tests.
- One reason to fail per test. Arrange / act / assert.
- Cover the edges: empty, nil, one, many, boundary, error path, cancelled context.
- Deterministic: no sleeps (inject clocks; use channels/waitgroups), no real network, no test-order dependence, seeded randomness.
- Fakes over mocks where practical; mock only at system boundaries (HTTP, DB, clock).
- Test names describe the expected behaviour.

## Go specifics (this user's main stack)

```bash
go test ./internal/feed/ -run 'TestFeed_Empty' -v   # one test while iterating
go test ./... -race -count=1                         # full suite, no cache, race detector
```

Prefer table-driven tests with `t.Run(tc.name, ...)`, `t.Helper()` in assertion helpers, `t.TempDir()`, `httptest.Server` for HTTP clients, and `t.Cleanup` over defer chains.

## Don'ts

- Don't write the implementation first and back-fill tests that mirror it.
- Don't weaken or delete a failing test to get green; fix the code or ask the user.
- Don't chase coverage percentages; chase "would this test catch a regression?".
