---
description: Lint and typecheck the Playwright e2e suite through check.sh
subtask: true
---

!`bash dev-ops/scripts/check.sh e2e 2>&1 | tail -n 200; echo "check exit: ${PIPESTATUS[0]}"`

Report the verdict and the findings. A full browser run needs a deployed
environment, so do not start one; do not modify files.

$ARGUMENTS
