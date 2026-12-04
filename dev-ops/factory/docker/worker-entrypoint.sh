#!/usr/bin/env bash
set -euo pipefail
umask 077

log() { printf '[factory-worker] %s\n' "$*"; }
die() { printf '[factory-worker] ERROR: %s\n' "$*" >&2; exit 1; }

: "${FACTORY_REPO:?FACTORY_REPO is required}"
: "${FACTORY_PROMPT_B64:?FACTORY_PROMPT_B64 is required}"
: "${FACTORY_KIND:?FACTORY_KIND is required}"
: "${FACTORY_REF:?FACTORY_REF is required}"

WORKDIR="${FACTORY_WORKDIR:-/tmp/factory-work}"
mkdir -p "$WORKDIR" /tmp/opencode

# GitHub auth (token is provided by ticker; never print it)
if [[ -n "${GH_TOKEN:-}" ]]; then
  export GITHUB_TOKEN="$GH_TOKEN"
  gh auth setup-git >/dev/null 2>&1 || true
fi

# Git identity
git config --global user.name "${FACTORY_GIT_USER_NAME:-booking-system-factory[bot]}"
git config --global user.email "${FACTORY_GIT_USER_EMAIL:-booking-system-factory[bot]@users.noreply.github.com}"
git config --global --add safe.directory '*'

# OpenCode auth/config material (optional, base64-encoded tar or json)
if [[ -n "${OPENCODE_AUTH_JSON_B64:-}" ]]; then
  mkdir -p "$HOME/.local/share/opencode"
  printf '%s' "$OPENCODE_AUTH_JSON_B64" | base64 -d > "$HOME/.local/share/opencode/auth.json"
  chmod 600 "$HOME/.local/share/opencode/auth.json"
fi
if [[ -n "${OPENCODE_CONFIG_JSON_B64:-}" ]]; then
  mkdir -p "$HOME/.config/opencode"
  printf '%s' "$OPENCODE_CONFIG_JSON_B64" | base64 -d > "$HOME/.config/opencode/opencode.json"
  chmod 600 "$HOME/.config/opencode/opencode.json"
fi

REPO_URL="${FACTORY_REPO_URL:-https://github.com/${FACTORY_REPO}.git}"
log "cloning ${FACTORY_REPO}"
if [[ -n "${GH_TOKEN:-}" ]]; then
  clone_url="https://x-access-token:${GH_TOKEN}@github.com/${FACTORY_REPO}.git"
else
  clone_url="$REPO_URL"
fi
git clone --quiet "$clone_url" "$WORKDIR/repo"
cd "$WORKDIR/repo"

# Ensure origin uses token for pushes by agent/git commands.
if [[ -n "${GH_TOKEN:-}" ]]; then
  git remote set-url origin "$clone_url"
fi

# Avoid leaking token in git output later.
export GIT_TERMINAL_PROMPT=0

PROMPT_FILE="$WORKDIR/prompt.txt"
printf '%s' "$FACTORY_PROMPT_B64" | base64 -d > "$PROMPT_FILE"
chmod 600 "$PROMPT_FILE"

MODEL="${FACTORY_MODEL:-}"
AGENT="${FACTORY_AGENT:-}"
TITLE="${FACTORY_TITLE:-factory: ${FACTORY_KIND} #${FACTORY_REF}}"
TIMEOUT_SEC="${FACTORY_SESSION_TIMEOUT:-3600}"

args=(run --auto --title "$TITLE" --format json --file "$PROMPT_FILE" "Follow the attached factory prompt.")
[[ -n "$MODEL" ]] && args+=(--model "$MODEL")
[[ -n "$AGENT" ]] && args+=(--agent "$AGENT")

log "starting opencode ${FACTORY_KIND} #${FACTORY_REF} (model=${MODEL:-default}, agent=${AGENT:-default})"
set +e
if [[ "$TIMEOUT_SEC" =~ ^[0-9]+$ ]] && [[ "$TIMEOUT_SEC" -gt 0 ]]; then
  timeout --signal=TERM --kill-after=30 "$TIMEOUT_SEC" opencode "${args[@]}"
  rc=$?
else
  opencode "${args[@]}"
  rc=$?
fi
set -e

# Best-effort scrub token from remote before exit (container is ephemeral anyway).
git remote set-url origin "$REPO_URL" >/dev/null 2>&1 || true

exit "$rc"
