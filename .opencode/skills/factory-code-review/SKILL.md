---
name: factory-code-review
description: "Headless code review for factory sessions: review the spec, not a person."
disable-model-invocation: true
---

Review a change for correctness, safety and fit with the repository.

## Deterministic defaults

- **Spec** is the issue body plus the plan comment. Judge the change against
  them, not against a reviewer's preferences.
- **Evidence** is test output and the diff. Report file and line references.
- If a requirement is ambiguous, state the interpretation you used.
- Classify findings as `blocker`, `major` or `minor`; propose the smallest fix
  for each.

Do not request clarification. When the spec is silent, prefer preserving
existing behavior and say so in the review.
