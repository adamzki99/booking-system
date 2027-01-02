---
description: Run frontend lint, typecheck and tests through check.sh and report results
subtask: true
---

Check results:

!`bash dev-ops/scripts/check.sh frontend 2>&1 | tail -n 200; echo "check exit: ${PIPESTATUS[0]}"`

Summarize the result above. Do not modify files and do not run auto-fix flags.

## Report format
1. **Verdict**: PASS only if the exit code is 0.
2. **Findings**: lint and type errors grouped by file, each as `path:line  message`, at most 20 with a count omitted.
3. **Tests**: failing tests with the key assertion.
4. **Notes**: say so if `node_modules` is missing or output was truncated. Do not install dependencies.

$ARGUMENTS
