#!/usr/bin/env bash
# Shared area checks used by agents and CI.
#
# Usage: check.sh [backend|frontend|sidecar|e2e|all]
#
# Exits non-zero when any area fails and bounds each area's output to
# CHECK_MAX_LINES (default 200) lines so a session is never flooded.
set -euo pipefail

ROOT="${CHECK_ROOT:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." >/dev/null && pwd)}"
MAX_LINES="${CHECK_MAX_LINES:-200}"

bounded() { tail -n "$MAX_LINES"; }

run_area() { # $1 area
  local area="$1"
  case "$area" in
    backend)
      (cd "$ROOT/product/backend" && go build ./... && go vet ./... && go test ./...) 2>&1 | bounded ;;
    frontend)
      (cd "$ROOT/product/frontend-solid" && npm run lint && npm run typecheck && npm test) 2>&1 | bounded ;;
    sidecar)
      (cd "$ROOT/projects/sauna/sidecar" && go build ./... && go test ./...) 2>&1 | bounded ;;
    e2e)
      (cd "$ROOT/dev-ops/testing" && npm run lint && npm run typecheck) 2>&1 | bounded ;;
    *)
      echo "unknown area: $area" >&2
      return 2 ;;
  esac
}

areas=()
case "${1:-all}" in
  all) areas=(backend frontend sidecar e2e) ;;
  backend|frontend|sidecar|e2e) areas=("$1") ;;
  *)
    echo "usage: check.sh [backend|frontend|sidecar|e2e|all]" >&2
    exit 2 ;;
esac

rc=0
for area in "${areas[@]}"; do
  echo "== check: $area"
  if ! run_area "$area"; then
    echo "== check: $area FAILED" >&2
    rc=1
  fi
done
exit "$rc"
