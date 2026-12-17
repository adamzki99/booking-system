#!/usr/bin/env bash
# Validate the Phase 0 Temporal spike: script syntax, Python compile, and tests.
# Tests use the Temporal time-skipping test environment and need no Temporal
# server.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
cd "$REPO_ROOT"

export PYTHONDONTWRITEBYTECODE=1

fail=0
run() {
  echo "+ $*"
  if ! "$@"; then
    echo "[factory-temporal-validate] FAILED: $*" >&2
    fail=1
  fi
}

run bash -n dev-ops/factory/temporal/fixtures/fake-opencode
run python3 -m py_compile \
  dev-ops/factory/temporal/worker.py \
  dev-ops/factory/temporal/factory_temporal/__init__.py \
  dev-ops/factory/temporal/factory_temporal/models.py \
  dev-ops/factory/temporal/factory_temporal/workflows.py \
  dev-ops/factory/temporal/factory_temporal/activities.py

if python3 -c 'import temporalio' >/dev/null 2>&1; then
  run python3 -m pytest -q dev-ops/factory/temporal/tests
else
  echo "[factory-temporal-validate] WARN: temporalio not installed; run: python3 -m pip install -r dev-ops/factory/temporal/requirements.txt" >&2
  fail=1
fi

if [[ $fail -ne 0 ]]; then
  echo "[factory-temporal-validate] FAIL" >&2
  exit 1
fi
echo "[factory-temporal-validate] OK"
