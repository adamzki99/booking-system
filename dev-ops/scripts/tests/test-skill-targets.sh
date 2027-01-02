#!/usr/bin/env bash
# Both harness skill directories must be pinned and identical (dual-harness setup).
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." >/dev/null && pwd)"
CHECK="$ROOT/dev-ops/scripts/check-skill-integrity.sh"
HASHER="$ROOT/dev-ops/scripts/skill-tree-hash.sh"
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); }
fail() { echo "FAIL: $*" >&2; FAIL=$((FAIL + 1)); }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/dev-ops/scripts" "$tmp/.opencode/skills/demo" "$tmp/.agents/skills/demo"
cp "$HASHER" "$tmp/dev-ops/scripts/skill-tree-hash.sh"
printf 'skills:\n  - id: demo\n    local_path: dev-ops/skills/demo\n' > "$tmp/dev-ops/skills.yaml"
printf -- '---\nname: demo\ndescription: demo\n---\n\nDemo body.\n' > "$tmp/.opencode/skills/demo/SKILL.md"
hash="$(bash "$HASHER" "$tmp/.opencode/skills/demo")"
printf 'local_path: dev-ops/skills/demo\ntree_hash: %s\n' "$hash" > "$tmp/.opencode/skills/demo/.source"
cp -a "$tmp/.opencode/skills/demo/." "$tmp/.agents/skills/demo/"

if bash "$CHECK" "$tmp" >/dev/null 2>&1; then pass "mirrored skills pass"; else fail "mirrored skills failed"; fi

printf '\nextra\n' >> "$tmp/.agents/skills/demo/SKILL.md"
if bash "$CHECK" "$tmp" >/dev/null 2>&1; then fail "drifted mirror accepted"; else pass "drifted mirror is rejected"; fi
cp -a "$tmp/.opencode/skills/demo/." "$tmp/.agents/skills/demo/"

rm -rf "$tmp/.agents/skills/demo"
if bash "$CHECK" "$tmp" >/dev/null 2>&1; then fail "missing mirror accepted"; else pass "missing mirror is rejected"; fi

echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
