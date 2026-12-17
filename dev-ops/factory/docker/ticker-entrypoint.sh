#!/usr/bin/env bash
set -euo pipefail
umask 077

log() { printf '[factory-ticker] %s\n' "$*"; }

: "${FACTORY_REPO:?FACTORY_REPO is required}"

FACTORY_SCHEDULE="${FACTORY_SCHEDULE:-0 * * * *}"
FACTORY_TICK_ARGS="${FACTORY_TICK_ARGS:-}"
FACTORY_ORCHESTRATOR="${FACTORY_ORCHESTRATOR:-tick}"
case "$FACTORY_ORCHESTRATOR" in
  tick|shadow) ;;
  active)
    printf '[factory-ticker] ERROR: FACTORY_ORCHESTRATOR=active is not implemented in Phase 1; use tick or shadow\n' >&2
    exit 2
    ;;
  *)
    printf '[factory-ticker] ERROR: invalid FACTORY_ORCHESTRATOR: %s (expected tick or shadow)\n' "$FACTORY_ORCHESTRATOR" >&2
    exit 2
    ;;
esac
export FACTORY_ORCHESTRATOR
FACTORY_WORKDIR="${FACTORY_WORKDIR:-/var/lib/factory}"
FACTORY_LOG_FILE="${FACTORY_LOG_FILE:-/dev/null}"
FACTORY_METRICS_DIR="${FACTORY_METRICS_DIR:-/tmp/factory-metrics}"
FACTORY_SESSION_LOG_DIR="${FACTORY_SESSION_LOG_DIR:-/tmp/factory-sessions}"
FACTORY_CLAIM_DIR="${FACTORY_CLAIM_DIR:-/tmp/factory-claims}"
FACTORY_SESSION_RUNTIME="${FACTORY_SESSION_RUNTIME:-docker}"
FACTORY_WORKER_IMAGE="${FACTORY_WORKER_IMAGE:-booking-system-factory:latest}"
FACTORY_REPO_DIR="${FACTORY_REPO_DIR:-$FACTORY_WORKDIR/repo}"

export FACTORY_LOG_FILE FACTORY_METRICS_DIR FACTORY_SESSION_LOG_DIR FACTORY_CLAIM_DIR FACTORY_SESSION_RUNTIME FACTORY_WORKER_IMAGE FACTORY_WORKDIR FACTORY_REPO_DIR
mkdir -p "$FACTORY_WORKDIR" "$FACTORY_SESSION_LOG_DIR" "$FACTORY_CLAIM_DIR" "$FACTORY_METRICS_DIR"

# GitHub auth for ticker (discovery, guardrail, issue/PR API).
if [[ -n "${GH_TOKEN:-}" ]]; then
  export GITHUB_TOKEN="$GH_TOKEN"
  gh auth setup-git >/dev/null 2>&1 || true
fi

git config --global user.name "${FACTORY_GIT_USER_NAME:-booking-system-factory[bot]}"
git config --global user.email "${FACTORY_GIT_USER_EMAIL:-booking-system-factory[bot]@users.noreply.github.com}"
git config --global --add safe.directory '*'

clone_url="https://github.com/${FACTORY_REPO}.git"
if [[ -n "${GH_TOKEN:-}" ]]; then
  clone_url="https://x-access-token:${GH_TOKEN}@github.com/${FACTORY_REPO}.git"
fi

if [[ ! -d "$FACTORY_REPO_DIR/.git" ]]; then
  log "cloning ${FACTORY_REPO}"
  git clone --quiet "$clone_url" "$FACTORY_REPO_DIR"
fi
git -C "$FACTORY_REPO_DIR" remote set-url origin "$clone_url" >/dev/null 2>&1 || true

# Persist runtime env for cron-invoked ticks (cron runs with minimal env).
ENV_FILE="$FACTORY_WORKDIR/factory.env"
{
  printenv | while IFS='=' read -r k _; do
    case "$k" in
      FACTORY_*|GH_TOKEN|GITHUB_TOKEN|OPENCODE_*|OPENAI_*|ANTHROPIC_*|GOOGLE_*|GEMINI_*|OPENROUTER_*|AZURE_*|AWS_*|DOCKER_*|TEMPORAL_*|PATH|HOME)
        printf 'export %q=%q\n' "$k" "$(printenv "$k")" ;;
    esac
  done
} > "$ENV_FILE"
chmod 600 "$ENV_FILE"

# Wait for Docker daemon (DinD sidecar).
for i in $(seq 1 60); do
  if docker info >/dev/null 2>&1; then
    break
  fi
  log "waiting for docker daemon ($i/60)"
  sleep 2
done
docker info >/dev/null 2>&1 || { log "docker daemon unavailable"; exit 1; }

# Ensure worker image is available to the Docker daemon (DinD).
# Always rebuild when enabled so Dockerfile/script updates on origin/main take effect.
if [[ "${FACTORY_BUILD_WORKER_IMAGE:-1}" == "1" ]]; then
  log "building worker image $FACTORY_WORKER_IMAGE"
  docker build -t "$FACTORY_WORKER_IMAGE" -f "$FACTORY_REPO_DIR/dev-ops/factory/docker/Dockerfile" "$FACTORY_REPO_DIR"
fi

run_tick() {
  . "$ENV_FILE"
  cd "$FACTORY_REPO_DIR"
  git fetch --quiet origin main 2>/dev/null || true
  git checkout -f --detach origin/main >/dev/null 2>&1 || true
  exec /bin/bash "$FACTORY_REPO_DIR/dev-ops/factory/orchestrator.sh" run ${FACTORY_TICK_ARGS}
}

# Cron wrapper script.
cat > "$FACTORY_WORKDIR/run-tick.sh" <<WRAP
#!/usr/bin/env bash
set -euo pipefail
. "$ENV_FILE"
cd "$FACTORY_REPO_DIR"
git fetch --quiet origin main 2>/dev/null || true
git checkout -f --detach origin/main >/dev/null 2>&1 || true
exec /bin/bash "$FACTORY_REPO_DIR/dev-ops/factory/orchestrator.sh" run ${FACTORY_TICK_ARGS}
WRAP
chmod 700 "$FACTORY_WORKDIR/run-tick.sh"

printf '%s %s\n' "$FACTORY_SCHEDULE" "$FACTORY_WORKDIR/run-tick.sh" > "$FACTORY_WORKDIR/crontab"
chmod 0600 "$FACTORY_WORKDIR/crontab"

log "ticker started (schedule: $FACTORY_SCHEDULE, orchestrator: $FACTORY_ORCHESTRATOR, runtime: $FACTORY_SESSION_RUNTIME, worker: $FACTORY_WORKER_IMAGE)"

if [[ "$FACTORY_ORCHESTRATOR" == "shadow" ]]; then
  log "starting Temporal shadow worker"
  /bin/bash "$FACTORY_REPO_DIR/dev-ops/factory/orchestrator.sh" shadow-worker &
  shadow_worker_pid=$!
  trap 'kill "$shadow_worker_pid" 2>/dev/null || true' EXIT TERM INT
fi

if [[ "${FACTORY_RUN_ON_STARTUP:-1}" == "1" ]]; then
  log "running startup tick"
  "$FACTORY_WORKDIR/run-tick.sh" || log "startup tick exited with $?"
fi

if [[ "$FACTORY_ORCHESTRATOR" == "shadow" ]]; then
  supercronic "$FACTORY_WORKDIR/crontab"
else
  exec supercronic "$FACTORY_WORKDIR/crontab"
fi
