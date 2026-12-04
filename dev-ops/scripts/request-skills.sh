#!/usr/bin/env bash
#
# request-skills.sh - install open-source and repository-local skills.
#
# Reads dev-ops/skills.yaml, installs each missing skill into .opencode/skills/,
# and (default mode) proposes the addition as a pull request.
#
# Usage:
#   dev-ops/scripts/request-skills.sh            # vendor + open a PR
#   dev-ops/scripts/request-skills.sh --local    # vendor only, no branch/PR
#
# Dependencies: git, python3 + PyYAML; gh (authenticated) for PR mode.

set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
CONFIG="${SKILLS_CONFIG:-$REPO_ROOT/dev-ops/skills.yaml}"
SKILLS_DIR="$REPO_ROOT/.opencode/skills"
BASE_BRANCH="${BASE_BRANCH:-main}"
MODE="pr"
[[ "${1:-}" == "--local" ]] && MODE="local"

log() { printf '[request-skills] %s\n' "$*"; }
die() { printf '[request-skills] ERROR: %s\n' "$*" >&2; exit 1; }

[[ -f "$CONFIG" ]] || die "config not found: $CONFIG"
command -v git >/dev/null || die "git is required"
command -v python3 >/dev/null || die "python3 is required"
python3 -c 'import yaml' 2>/dev/null || die "PyYAML is required (pip install pyyaml)"
if [[ "$MODE" == "pr" ]]; then
  command -v gh >/dev/null || die "gh is required for PR mode (or use --local)"
  git diff --cached --quiet || die "staged changes present; commit or stash first"
fi

# Emit unit-separator-delimited config fields, preserving empty fields.
read_config() {
  python3 - "$CONFIG" << 'PYEOF'
import sys, yaml
with open(sys.argv[1]) as f:
    data = yaml.safe_load(f) or {}
for s in data.get("skills") or []:
    row = [str(s.get(k, "") or "") for k in ("id", "repo", "path", "ref", "local_path")]
    if row[0] and (all(row[1:3]) or row[4]):
        print("\x1f".join(row))
PYEOF
}

# AGENTS.md forbids em-dashes (U+2014) anywhere in the repository, and
# upstream skills use them. Replace them in every text file of a fetched skill:
# " - " between words, "-" elsewhere.
scrub_em_dashes() { # $1 skill dir
  python3 - "$1" << 'PYEOF'
import pathlib, sys
for p in pathlib.Path(sys.argv[1]).rglob("*"):
    if not p.is_file():
        continue
    try:
        text = p.read_text(encoding="utf-8")
    except (UnicodeDecodeError, OSError):
        continue
    if "\u2014" in text:
        p.write_text(text.replace(" \u2014 ", " - ").replace("\u2014", "-"), encoding="utf-8")
PYEOF
}

# Sparse-fetch one skill directory from a remote git repo.
fetch_skill() { # $1 repo, $2 path, $3 ref, $4 dest
  local repo="$1" path="$2" ref="$3" dest="$4" tmp
  tmp="$(mktemp -d)" || return 1
  git clone --quiet --filter=blob:none --no-checkout --depth 1 "$repo" "$tmp" || { rm -rf "$tmp"; return 1; }
  git -C "$tmp" sparse-checkout set --no-cone "$path" >/dev/null 2>&1 \
    || git -C "$tmp" sparse-checkout set "$path" >/dev/null || { rm -rf "$tmp"; return 1; }
  if [[ -n "$ref" ]]; then
    git -C "$tmp" fetch --quiet --depth 1 origin "$ref" || { rm -rf "$tmp"; return 1; }
    git -C "$tmp" checkout --quiet FETCH_HEAD || { rm -rf "$tmp"; return 1; }
  else
    git -C "$tmp" checkout --quiet || { rm -rf "$tmp"; return 1; }
  fi
  [[ -f "$tmp/$path/SKILL.md" ]] || { rm -rf "$tmp"; return 1; }
  mkdir -p "$dest" || { rm -rf "$tmp"; return 1; }
  cp -r "$tmp/$path/." "$dest/" || { rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
  scrub_em_dashes "$dest"
}

# Copy one repository-owned skill directory without using the network.
install_local_skill() { # $1 local path, $2 dest
  local local_path="$1" dest="$2" src="$REPO_ROOT/$1"
  [[ -f "$src/SKILL.md" ]] || return 1
  mkdir -p "$dest" || return 1
  cp -r "$src/." "$dest/" || return 1
  printf 'local_path: %s\n' "$local_path" > "$dest/.source"
}

added=()
while IFS=$'\037' read -r id repo path ref local_path; do
  [[ "$id" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || die "invalid skill id '$id' (use kebab-case)"
  dest="$SKILLS_DIR/$id"
  if [[ -d "$dest" ]]; then
    log "skip '$id' (already present)"
    continue
  fi
  if [[ -n "$local_path" ]]; then
    [[ -z "$repo" && -z "$path" && -z "$ref" ]] || die "'$id' cannot combine local_path with repo/path/ref"
    log "installing repository-local '$id' from $local_path"
    if install_local_skill "$local_path" "$dest"; then
      added+=("$id")
    else
      rm -rf "$dest"
      log "WARNING: '$id' has no SKILL.md at $local_path - skipped"
    fi
    continue
  fi
  log "fetching '$id' from $repo ($path${ref:+ @ $ref})"
  if fetch_skill "$repo" "$path" "$ref" "$dest"; then
    printf 'repo: %s\npath: %s\nref: %s\n' "$repo" "$path" "${ref:-default}" > "$dest/.source"
    added+=("$id")
  else
    rm -rf "$dest"
    log "WARNING: '$id' has no SKILL.md at $repo/$path - skipped"
  fi
done < <(read_config)

[[ ${#added[@]} -gt 0 ]] || { log "nothing new to add"; exit 0; }
log "installed: ${added[*]}"

[[ "$MODE" == "local" ]] && exit 0

branch="skills/request-$(date +%Y%m%d-%H%M%S)"
git checkout -b "$branch"
git add "$SKILLS_DIR" "$CONFIG"
if [[ -d "$REPO_ROOT/dev-ops/skills" ]]; then
  git add "$REPO_ROOT/dev-ops/skills"
fi
git commit --quiet -m "Add OpenCode skills: ${added[*]}"
git push --quiet -u origin "$branch"

{
  echo "Installed OpenCode skills into \`.opencode/skills/\` per \`dev-ops/skills.yaml\`:"
  echo
  for id in "${added[@]}"; do
    src="$(cat "$SKILLS_DIR/$id/.source")"
    echo "- **$id** - ${src//[$'\n']/, }"
  done
  echo
  echo "## Review checklist"
  echo "- [ ] Each open-source skill's license permits vendoring; license/notice files are included where required"
  echo "- [ ] Skill content is trusted (skills are instructions loaded by factory agents)"
} | gh pr create --base "$BASE_BRANCH" --title "Add OpenCode skills: ${added[*]}" --body-file -

log "PR opened for: ${added[*]}"
