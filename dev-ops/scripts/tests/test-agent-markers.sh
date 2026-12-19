#!/usr/bin/env bash
# Agent markers and labels must be defined by the factory (issue #196).
#
# Every `<!-- factory:... -->` marker and every backticked label mentioned on a
# "label" line in .opencode/agents/*.md must exist in tick.sh or models.yaml.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." >/dev/null && pwd)"
AGENTS_DIR="$ROOT/.opencode/agents"
TICK="$ROOT/dev-ops/factory/tick.sh"
MODELS="$ROOT/dev-ops/factory/models.yaml"
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); }
fail() { echo "FAIL: $*" >&2; FAIL=$((FAIL + 1)); }

check_agents() { # $1 agents dir
  python3 - "$1" "$TICK" "$MODELS" <<'PY'
import pathlib, re, sys

agents_dir, tick_path, models_path = sys.argv[1:]
tick = pathlib.Path(tick_path).read_text(encoding="utf-8")
models = pathlib.Path(models_path).read_text(encoding="utf-8")
markers, labels = set(), set()
for path in sorted(pathlib.Path(agents_dir).glob("*.md")):
    for line in path.read_text(encoding="utf-8").splitlines():
        for marker in re.findall(r"<!--\s*(factory:[a-z0-9-]+)\s*-->", line):
            markers.add((path.name, marker))
        if re.search(r"label", line, re.I):
            for token in re.findall(r"`([^`]+)`", line):
                token = token.strip()
                if re.fullmatch(r"[a-z][a-z0-9-]*( [a-z][a-z0-9-]*)*", token):
                    labels.add((path.name, token))
missing = []
for name, marker in sorted(markers):
    if marker not in tick:
        missing.append(f"{name}: marker '{marker}' is not defined in tick.sh")
for name, label in sorted(labels):
    if label not in tick and label not in models:
        missing.append(f"{name}: label '{label}' is not defined in tick.sh or models.yaml")
if missing:
    print("\n".join(missing), file=sys.stderr)
    raise SystemExit(1)
print(f"OK: {len(markers)} markers and {len(labels)} labels are defined")
PY
}

if check_agents "$AGENTS_DIR"; then pass "agent markers and labels are defined"; else fail "agent markers or labels are undefined"; fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cp "$AGENTS_DIR"/*.md "$tmp/"
printf '\nUse the label `definitely-not-a-real-label`.\n' >> "$tmp/planner.md"
if check_agents "$tmp" >/dev/null 2>&1; then
  fail "an unknown label was accepted"
else
  pass "an unknown label is rejected"
fi

echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
