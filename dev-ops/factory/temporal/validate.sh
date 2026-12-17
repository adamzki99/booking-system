#!/usr/bin/env bash
# Validate the Temporal factory spike and Phase 1 shadow path: script syntax,
# Python compile, compose config, and tests. Tests use the Temporal
# time-skipping test environment and need no Temporal server.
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

run bash -n dev-ops/factory/orchestrator.sh
run bash -n dev-ops/factory/temporal/fixtures/fake-opencode
run bash -n dev-ops/factory/temporal/compare_shadow.sh
run python3 -m py_compile \
  dev-ops/factory/temporal/worker.py \
  dev-ops/factory/temporal/shadow_worker.py \
  dev-ops/factory/temporal/factory_temporal/__init__.py \
  dev-ops/factory/temporal/factory_temporal/models.py \
  dev-ops/factory/temporal/factory_temporal/workflows.py \
  dev-ops/factory/temporal/factory_temporal/activities.py \
  dev-ops/factory/temporal/factory_temporal/discovery.py

if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  run env FACTORY_REPO=owner/repo docker compose \
    -f dev-ops/factory/docker/docker-compose.yml \
    -f dev-ops/factory/docker/docker-compose.temporal.yml \
    config -q
else
  echo "[factory-temporal-validate] WARN: docker compose not installed; skipped compose config check" >&2
fi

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
