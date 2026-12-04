#!/usr/bin/env bash
set -euo pipefail

# Runs one factory worker session in a disposable Docker container.
# Required env:
#   FACTORY_WORKER_IMAGE
#   FACTORY_REPO
#   FACTORY_KIND
#   FACTORY_REF
#   FACTORY_PROMPT_B64
# Optional:
#   FACTORY_MODEL, FACTORY_AGENT, FACTORY_TITLE, FACTORY_SESSION_TIMEOUT
#   GH_TOKEN / GITHUB_TOKEN
#   FACTORY_GIT_USER_NAME, FACTORY_GIT_USER_EMAIL
#   FACTORY_DOCKER_NETWORK
#   OPENCODE_AUTH_JSON_B64, OPENCODE_CONFIG_JSON_B64
#   FACTORY_WORKER_ENV_PASSTHROUGH (comma-separated env var names to pass through)

: "${FACTORY_WORKER_IMAGE:?FACTORY_WORKER_IMAGE is required}"
: "${FACTORY_REPO:?FACTORY_REPO is required}"
: "${FACTORY_KIND:?FACTORY_KIND is required}"
: "${FACTORY_REF:?FACTORY_REF is required}"
: "${FACTORY_PROMPT_B64:?FACTORY_PROMPT_B64 is required}"

name="factory-${FACTORY_KIND}-${FACTORY_REF}-$(date +%s)-$$"
name="${name//[^a-zA-Z0-9_.-]/-}"

args=(docker run --rm --name "$name" --label factory.worker=1 --label "factory.kind=${FACTORY_KIND}" --label "factory.ref=${FACTORY_REF}")
if [[ -n "${FACTORY_DOCKER_NETWORK:-}" ]]; then
  args+=(--network "$FACTORY_DOCKER_NETWORK")
fi

# Core env
for v in FACTORY_REPO FACTORY_KIND FACTORY_REF FACTORY_PROMPT_B64 FACTORY_MODEL FACTORY_AGENT FACTORY_TITLE FACTORY_SESSION_TIMEOUT FACTORY_GIT_USER_NAME FACTORY_GIT_USER_EMAIL OPENCODE_AUTH_JSON_B64 OPENCODE_CONFIG_JSON_B64; do
  if [[ -n "${!v:-}" ]]; then
    args+=(-e "$v")
  fi
done

# Auth env
for v in GH_TOKEN GITHUB_TOKEN; do
  if [[ -n "${!v:-}" ]]; then
    args+=(-e "$v")
  fi
done

# Optional passthrough (provider keys, etc.)
if [[ -n "${FACTORY_WORKER_ENV_PASSTHROUGH:-}" ]]; then
  IFS=',' read -r -a passthrough <<< "$FACTORY_WORKER_ENV_PASSTHROUGH"
  for v in "${passthrough[@]}"; do
    v="${v// /}"
    [[ -z "$v" ]] && continue
    if [[ -n "${!v:-}" ]]; then
      args+=(-e "$v")
    fi
  done
fi

args+=("$FACTORY_WORKER_IMAGE" /usr/local/bin/factory-worker-entrypoint)
exec "${args[@]}"
