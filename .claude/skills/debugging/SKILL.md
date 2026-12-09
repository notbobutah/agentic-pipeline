---
name: debugging
description: Systematic root-cause debugging - reproduce, isolate, hypothesise, verify, fix with a regression test. Use when something is broken, a test fails unexpectedly, there's a crash, panic, stack trace, wrong output, flaky behaviour, or a production error to triage.
---

# Systematic debugging

Adapted from `addyosmani/agent-skills: debugging-and-error-recovery` and `sickn33/agentic-awesome-skills: debugging-strategies` / `diagnosing-bugs`.

## 1. Reproduce

Get a reliable, minimal reproduction before touching code: exact command, input, environment, expected vs actual.
Can't reproduce? Gather evidence (logs, versions, config, timing) rather than guessing. For intermittent failures, loop it: `go test -run X -count=200 -race`.

## 2. Read the evidence

Read the full error and stack trace: the first frame in *our* code is usually where to start. Check what changed recently: `git log -p --since=... -- <path>`. If there's a known-good commit, `git bisect run <test-cmd>` finds the culprit mechanically.

## 3. Hypothesise and test, one at a time

Write the hypothesis down ("the poller reads the map while the orchestrator writes it"). Design an experiment that would *disprove* it: a log line, a debugger breakpoint, an assertion, a narrowed input. Change one variable per experiment. Discard hypotheses the evidence kills, however attractive.

Narrowing tools: binary-search the input or the code path; add temporary logging at boundaries; `dlv test` / `dlv debug` for Go; the race detector for concurrency; `strace`/`tcpdump` for I/O.

## 4. Fix the root cause

Ask "why" until you reach the actual cause, not the place it surfaced. A nil check that hides a broken invariant is not a fix.
Then search for the same bug pattern elsewhere.

## 5. Lock it in

Add a regression test that fails without the fix (`tdd` skill). Remove temporary logging. Commit with a body that explains the cause.

## Stop conditions

- Three failed hypotheses in a row → step back, re-read the evidence, and tell the user what you've ruled out.
- Never "fix" by deleting the failing test, swallowing the error, or adding retries/sleeps to mask a race, unless the user agrees it's the right trade-off.
- Production systems: read-only investigation by default. Any restart, data change, or deploy needs the user's go-ahead.
