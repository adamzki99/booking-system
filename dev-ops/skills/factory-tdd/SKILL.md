---
name: factory-tdd
description: "Headless TDD for factory sessions: deterministic seams and no human confirmation."
disable-model-invocation: true
---

Write tests first, then the smallest implementation that makes them pass.

## Deterministic defaults

- **Seams** are the public functions and HTTP handlers named in the plan
  comment on the issue. If the plan names none, use the package's exported
  functions and its registered HTTP handlers.
- **Fixed point** for comparisons and rebases is `origin/main`.
- **Spec** is the issue body plus the plan comment. Do not request more.
- Write a test at every identified seam. If a seam cannot be tested, record
  why in the PR body and continue with the remaining seams.

## Loop

1. List the seams in the PR body.
2. Add a failing test for each seam.
3. Implement until the tests pass.
4. Run the project's test, lint and format commands before committing.

Never wait for input. Make the default choice, state it in the PR body, and
continue.
