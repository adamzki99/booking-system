---
name: factory-pr
description: "Headless pull request workflow for factory sessions: evidence is test output."
disable-model-invocation: true
---

Prepare a pull request that another agent or the owner can review without a
conversation.

## Deterministic defaults

- Base the branch on `origin/main` and open the PR against `main`.
- **Evidence** is test output, lint output and the commands that produced
  them. Do not add screenshots or wait for a visual review.
- Include `Closes #<issue>` in the body and summarize the change and the
  verification commands.
- Mark the PR ready only when every required check passes. Do not merge: the
  orchestrator decides after the session.
- If checks fail, fix the root cause in the same branch and push again, up to
  three cycles, then report the blocker.

Never ask for permission to open, update or describe the PR.
