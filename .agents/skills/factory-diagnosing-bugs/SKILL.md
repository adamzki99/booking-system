---
name: factory-diagnosing-bugs
description: "Headless bug diagnosis for factory sessions: reproduce, bisect, decide."
disable-model-invocation: true
---

Find the cause of a reported bug before changing code.

## Deterministic defaults

- **Reproduce** with the narrowest test or command from the issue.
- **Fixed point** for comparison is `origin/main`; if the bug exists there,
  diagnose against it, otherwise against the PR branch.
- **Spec** is the issue body plus the plan comment.
- When two explanations remain, add one discriminating test or log, pick the
  explanation it supports, and record the choice in the PR body.
- Do not request more information from a person. If the report is genuinely
  contradictory, write the open question in an issue comment and stop.

Report the observed failure, the cause, and the fix you verified.
