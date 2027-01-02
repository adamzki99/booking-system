#!/usr/bin/env bash
# Shared check.sh contract (issue #203).
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." >/dev/null && pwd)"
CHECK="$ROOT/dev-ops/scripts/check.sh"
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); }
fail() { echo "FAIL: $*" >&2; FAIL=$((FAIL + 1)); }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/product/frontend-solid"

write_pkg() { # $1 typecheck command, $2 optional verbose
  if [[ -n "${2:-}" ]]; then
    printf '{"scripts":{"lint":"true","typecheck":"%s","test":"true"}}\n' "$1" > "$tmp/product/frontend-solid/package.json"
  else
    printf '{"scripts":{"lint":"true","typecheck":"%s","test":"true"}}\n' "$1" > "$tmp/product/frontend-solid/package.json"
  fi
}

write_pkg true
if CHECK_ROOT="$tmp" bash "$CHECK" frontend >/dev/null 2>&1; then pass "passing area exits 0"; else fail "passing area failed"; fi

write_pkg false
if CHECK_ROOT="$tmp" bash "$CHECK" frontend >/dev/null 2>&1; then fail "type error was accepted"; else pass "type error exits non-zero"; fi

write_pkg "seq 1 500"
lines="$(CHECK_ROOT="$tmp" bash "$CHECK" frontend 2>&1 | wc -l)"
[[ "$lines" -le 202 ]] && pass "area output is bounded ($lines lines)" || fail "area output not bounded ($lines lines)"

for wf in backend-ci frontend-ci sidecar-ci; do
  grep -q 'dev-ops/scripts/check.sh' "$ROOT/.github/workflows/$wf.yml" \
    && pass "$wf invokes check.sh" || fail "$wf does not invoke check.sh"
done
for cmd in test-frontend test-sidecar e2e; do
  grep -q 'check.sh' "$ROOT/.opencode/commands/$cmd.md" \
    && pass "$cmd calls check.sh" || fail "$cmd does not call check.sh"
done
grep -q 'check_hint' "$ROOT/dev-ops/factory/tick.sh" \
  && pass "build prompt uses the area check hint" || fail "build prompt misses the check hint"

echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
