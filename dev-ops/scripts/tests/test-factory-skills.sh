#!/usr/bin/env bash
# Curated per-role skill sets and bounded CI excerpts (issue #197).
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." >/dev/null && pwd)"
FACTORY_PY="$ROOT/dev-ops/factory/lib/factory.py"
TICK="$ROOT/dev-ops/factory/tick.sh"
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); }
fail() { echo "FAIL: $*" >&2; FAIL=$((FAIL + 1)); }

check_role() { # $1 role, rest areas
  local role="$1"; shift
  local skills
  skills="$(python3 "$FACTORY_PY" role-skills "$role" "$@")"
  local count
  count="$(wc -w <<< "$skills")"
  [[ "$count" -le 5 ]] && pass "$role names at most 5 skills" || fail "$role names $count skills"
  local skill
  for skill in $skills; do
    if [[ -d "$ROOT/.opencode/skills/$skill" || -d "$ROOT/dev-ops/skills/$skill" ]]; then
      pass "$role skill $skill exists"
    else
      fail "$role skill $skill is not installed"
    fi
  done
}

check_role plan
if [[ " $(python3 "$FACTORY_PY" role-skills build backend) " == *" es-feature "* ]]; then
  pass "backend build names es-feature"
else
  fail "backend build does not name es-feature"
fi
check_role build backend
check_role build frontend dev-ops
check_role fix

grep -q 'prompt_skills plan' "$TICK" && pass "plan prompt uses curated skills" || fail "plan prompt does not use curated skills"
grep -q 'prompt_skills build' "$TICK" && pass "build prompt uses curated skills" || fail "build prompt does not use curated skills"
grep -q 'prompt_skills fix' "$TICK" && pass "fix prompt uses curated skills" || fail "fix prompt does not use curated skills"

for prompt in build_prompt fix_prompt; do
  if sed -n "/^$prompt()/,/^}/p" "$TICK" | grep -q 'No human is available'; then
    pass "$prompt states that no human is available"
  else
    fail "$prompt is missing the no-human rule"
  fi
done

seq 1 5000 > /tmp/factory-skills-5000.txt
lines="$(python3 "$FACTORY_PY" tail-lines 200 < /tmp/factory-skills-5000.txt | awk 'END{print NR}')"
rm -f /tmp/factory-skills-5000.txt
[[ "$lines" -eq 200 ]] && pass "a 5000-line log is truncated to 200 lines" || fail "expected 200 lines, got $lines"
grep -q 'tail-lines 200' "$TICK" && pass "fix sessions use the bounded excerpt" || fail "fix sessions do not bound the CI log"

missing_paths="$(python3 - "$ROOT" <<'PATHS'
import pathlib, re, sys
root = pathlib.Path(sys.argv[1])
missing = []
backend_skills = {
    "es-feature", "db-migration", "sidecar-rule", "notification",
    "ui-conventions", "e2e",
}
sources = sorted((root / "dev-ops" / "skills").glob("*/SKILL.md"))
sources += [root / "AGENTS.md"]
for source in sources:
    if source.name == "SKILL.md" and source.parent.name not in backend_skills:
        continue
    for token in re.findall(r"`([^`]+)`", source.read_text(encoding="utf-8")):
        token = token.strip().rstrip(".,;:")
        if not token.startswith(("product/", "projects/", "dev-ops/")):
            continue
        if any(char in token for char in "<>*"):
            continue
        if not (root / token).exists():
            missing.append(f"{source.parent.name if source.name == 'SKILL.md' else source.name}: {token}")
print("\n".join(missing))
PATHS
)"
if [[ -z "$missing_paths" ]]; then
  pass "every repository path referenced by a skill exists"
else
  fail "skills reference missing paths: $missing_paths"
fi

for prompt in plan_prompt build_prompt fix_prompt; do
  text="$(sed -n "/^$prompt()/,/^}/p" "$TICK")"
  if grep -q 'frontend-design\|webapp-testing' <<< "$text"; then
    fail "$prompt names a retired skill"
  else
    pass "$prompt names no retired skill"
  fi
done

echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
