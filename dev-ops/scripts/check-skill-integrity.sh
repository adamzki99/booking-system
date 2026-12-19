#!/usr/bin/env bash
# Verify vendored OpenCode skills are pinned and unmodified (issue #180).
#
# - Every remote entry in dev-ops/skills.yaml has a full 40-character SHA ref.
# - Every .opencode/skills/*/.source records that ref (never "default") and a
#   tree hash, and the installed tree still matches the hash.
# - Every installed remote skill has a matching skills.yaml entry.
#
# Usage: bash dev-ops/scripts/check-skill-integrity.sh [repo-root]
set -euo pipefail

ROOT="${1:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
CONFIG="$ROOT/dev-ops/skills.yaml"
SKILLS_DIR="$ROOT/.opencode/skills"
HASHER="$ROOT/dev-ops/scripts/skill-tree-hash.sh"
fail=0
err() { echo "FAIL: $*" >&2; fail=1; }

[[ -f "$CONFIG" ]] || { echo "missing $CONFIG" >&2; exit 2; }
[[ -d "$SKILLS_DIR" ]] || { echo "missing $SKILLS_DIR" >&2; exit 2; }

# skills.yaml: refs are full SHAs (or the entry is repository-local).
while IFS=$'\x1f' read -r id ref local_path; do
  if [[ -n "$local_path" ]]; then
    [[ -z "$ref" ]] || err "$id: local_path entry must not set ref"
    continue
  fi
  [[ "$ref" =~ ^[0-9a-f]{40}$ ]] || err "$id: ref '$ref' is not a 40-character hex SHA"
done < <(python3 - "$CONFIG" <<'PY'
import sys, yaml
with open(sys.argv[1], encoding="utf-8") as f:
    data = yaml.safe_load(f) or {}
for skill in data.get("skills") or []:
    print("\x1f".join(str(skill.get(k) or "") for k in ("id", "ref", "local_path")))
PY
)

# Every installed skill records a pinned ref and a matching tree hash.
for source in "$SKILLS_DIR"/*/.source; do
  [[ -f "$source" ]] || continue
  dir="$(dirname "$source")"
  id="$(basename "$dir")"
  ref="$(sed -n 's/^ref: //p' "$source" | head -1)"
  recorded="$(sed -n 's/^tree_hash: //p' "$source" | head -1)"
  [[ "$ref" != "default" ]] || err "$id: .source still records ref: default"
  [[ -n "$recorded" ]] || err "$id: .source records no tree_hash"
  actual="$(bash "$HASHER" "$dir")"
  [[ -z "$recorded" || "$actual" == "$recorded" ]] \
    || err "$id: tree hash mismatch (recorded $recorded, actual $actual); review the change and update .source"
done

# No installed remote skill may be missing from skills.yaml.
while IFS= read -r id; do
  [[ -n "$id" ]] || continue
  grep -q "id: $id\$" "$CONFIG" || err "$id: installed skill has no skills.yaml entry"
done < <(
  for source in "$SKILLS_DIR"/*/.source; do
    [[ -f "$source" ]] || continue
    grep -q '^repo: ' "$source" && basename "$(dirname "$source")"
  done
)

# Freehand reads .agents/skills; it must mirror the OpenCode install exactly.
MIRROR_DIR="$ROOT/.agents/skills"
if [[ ! -d "$MIRROR_DIR" ]]; then
  err ".agents/skills is missing; run dev-ops/scripts/request-skills.sh --local"
else
  for source in "$SKILLS_DIR"/*/.source; do
    [[ -f "$source" ]] || continue
    id="$(basename "$(dirname "$source")")"
    mirror="$MIRROR_DIR/$id"
    if [[ ! -d "$mirror" ]]; then
      err "$id: missing from .agents/skills"
      continue
    fi
    cmp -s "$source" "$mirror/.source" \
      || err "$id: .agents/skills/.source differs from .opencode/skills/.source"
    [[ "$(bash "$HASHER" "$mirror")" == "$(bash "$HASHER" "$(dirname "$source")")" ]] \
      || err "$id: .agents/skills tree differs from .opencode/skills"
  done
  for mirror in "$MIRROR_DIR"/*; do
    [[ -d "$mirror" ]] || continue
    [[ -d "$SKILLS_DIR/$(basename "$mirror")" ]] \
      || err "$(basename "$mirror"): extra skill in .agents/skills"
  done
fi

if [[ "$fail" -ne 0 ]]; then
  exit 1
fi
echo "OK: vendored skills are pinned and match their recorded tree hashes"
