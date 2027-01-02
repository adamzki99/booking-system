---
description: Run frontend lint, typecheck and tests through check.sh
subtask: true
---

!`bash dev-ops/scripts/check.sh frontend 2>&1 | tail -n 200; echo "check exit: ${PIPESTATUS[0]}"`

Report the verdict and the most important findings. Do not modify files.

$ARGUMENTS
