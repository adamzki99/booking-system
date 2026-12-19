---
description: Run sidecar build and tests through check.sh
subtask: true
---

!`bash dev-ops/scripts/check.sh sidecar 2>&1 | tail -n 200; echo "check exit: ${PIPESTATUS[0]}"`

Report the verdict and failing tests with their key assertion. Do not modify
files and do not start services.

$ARGUMENTS
