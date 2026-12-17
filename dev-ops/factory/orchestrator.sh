#!/usr/bin/env bash
# Orchestrator switch for the factory.
#
# FACTORY_ORCHESTRATOR=tick   (default) runs tick.sh only, unchanged.
# FACTORY_ORCHESTRATOR=shadow runs tick.sh as the only mutating path and starts
#                             the Temporal shadow worker/schedule separately.
# FACTORY_ORCHESTRATOR=active is deliberately refused in Phase 1.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null && pwd -P)"
ORCHESTRATOR="${FACTORY_ORCHESTRATOR:-tick}"

cmd="${1:-run}"
if [[ $# -gt 0 ]]; then
  shift
fi

case "$cmd" in
  run)
    case "$ORCHESTRATOR" in
      tick|shadow)
        # In both modes tick.sh remains the only mutating path.
        exec bash "$SCRIPT_DIR/tick.sh" "$@"
        ;;
      active)
        printf '[factory-orchestrator] ERROR: FACTORY_ORCHESTRATOR=active is not implemented in Phase 1; use tick or shadow\n' >&2
        exit 2
        ;;
      *)
        printf '[factory-orchestrator] ERROR: invalid FACTORY_ORCHESTRATOR: %s (expected tick or shadow)\n' "$ORCHESTRATOR" >&2
        exit 2
        ;;
    esac
    ;;
  shadow-worker)
    if [[ "$ORCHESTRATOR" != "shadow" ]]; then
      printf '[factory-orchestrator] ERROR: shadow-worker requires FACTORY_ORCHESTRATOR=shadow\n' >&2
      exit 2
    fi
    exec python3 "$SCRIPT_DIR/temporal/shadow_worker.py" "$@"
    ;;
  *)
    printf 'Usage: orchestrator.sh run [tick args...]\n       orchestrator.sh shadow-worker [shadow worker args...]\n' >&2
    exit 2
    ;;
esac
