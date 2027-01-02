#!/usr/bin/env bash
# Benchmark manifest, replay and weekly report (issue #209).
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." >/dev/null && pwd)"
BENCH="$ROOT/dev-ops/factory/bench"
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); }
fail() { echo "FAIL: $*" >&2; FAIL=$((FAIL + 1)); }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

python3 - "$BENCH/manifest.yaml" <<'PY' && pass "manifest has enough coverage" || fail "manifest coverage"
import sys, yaml
data = yaml.safe_load(open(sys.argv[1], encoding="utf-8")) or {}
items = data.get("benchmarks") or []
assert len(items) >= 8, len(items)
assert len({i["tier"] for i in items}) >= 3
assert len({i["area"] for i in items}) >= 2
assert all(i.get("base_sha") and i.get("solution_sha") and i.get("hidden_tests") for i in items)
PY

mkdir -p "$tmp/scratch"
head_sha="$(git -C "$ROOT" rev-parse HEAD)"
{
  echo "version: 1"
  echo "benchmarks:"
  echo "  - issue: 999"
  echo "    title: 'replay smoke'"
  echo "    tier: light-build-task"
  echo "    area: dev-ops"
  echo "    base_sha: $head_sha"
  echo "    solution_sha: $head_sha"
  echo "    hidden_tests:"
  echo "      - dev-ops/scripts/tests/test-check-script.sh"
} > "$tmp/manifest.yaml"
bash "$BENCH/replay.sh" --issue 999 --manifest "$tmp/manifest.yaml" --stub-gh \
  --agent-cmd true --check-cmd true \
  --results "$tmp/results.tsv" --scratch "$tmp/scratch" > "$tmp/replay.out" 2>&1 \
  && pass "replay runs" || { fail "replay failed"; cat "$tmp/replay.out" >&2; }

writes=0
for log in "$tmp"/scratch/replay-*/gh-writes.log; do
  [[ -f "$log" ]] || continue
  writes=$((writes + $(wc -l < "$log")))
done
[[ "$writes" -eq 0 ]] && pass "stub gh records no write calls" || fail "stub gh recorded $writes write calls"

python3 - "$tmp/results.tsv" <<'PY' && pass "one row with all six scores" || fail "results row is incomplete"
import sys
rows = [line.rstrip("\n").split("\t") for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert len(rows) == 2, rows
header, row = rows
assert len(row) == len(header) == 9, (header, row)
scores = dict(zip(header, row))
for key in ("hidden_pass", "check_pass", "diff_lines", "arch_violations", "tokens", "wall_ms"):
    assert scores[key] != "", (key, scores)
PY

mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'SH'
#!/usr/bin/env bash
args="$*"
if [[ "$args" == *"issue list"* && "$args" == *"--label bug"* ]]; then
  printf '[{"number":9}]\n'
elif [[ "$args" == *"issue list"* ]]; then
  printf '[{"number":1,"createdAt":"2026-01-01T00:00:00Z","closedAt":"2026-01-01T04:00:00Z"}]\n'
elif [[ "$args" == *"pr list"* ]]; then
  printf '[{"number":2,"title":"x","body":"Model: m/a\\nTier: light-build-task","comments":[{"body":"factory:attempt:sha"} ,{"body":"factory:attempt:sha2"}]}]\n'
else
  printf '[]\n'
fi
SH
chmod +x "$tmp/bin/gh"
PATH="$tmp/bin:$PATH" bash "$BENCH/report.sh" > "$tmp/report.out" 2>&1 \
  && pass "weekly report runs" || { fail "weekly report failed"; cat "$tmp/report.out" >&2; }
for heading in "Lead time" "Rework" "Escaped defects" "Model and tier outcomes"; do
  grep -q "$heading" "$tmp/report.out" && pass "report has $heading" || fail "report misses $heading"
done

echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
