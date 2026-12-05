#!/usr/bin/env bash
#
# tick.sh - one tick of the software factory.
#
# (see header comments in git history)
#
set -euo pipefail

# cron (and other minimal environments) may not include ~/.opencode/bin on PATH.
# Keep an opencode that is already on PATH (tests and packaged installs) first.
if ! command -v opencode >/dev/null 2>&1; then
  export PATH="${HOME}/.opencode/bin:${PATH}"
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
cd "$REPO_ROOT"

MODELS_CONFIG="${MODELS_CONFIG:-$SCRIPT_DIR/models.yaml}"
APPROVED_LABEL="owner approved"
NEEDS_AC_LABEL="needs-acceptance-criteria"
PLAN_MARKER='<!-- factory:plan -->'
BUILD_MARKER='<!-- factory:build -->'
BLOCKED_LABEL="factory-blocked"
MAIN_BROKEN_LABEL="factory-main-broken"
MAIN_BROKEN_MARKER="<!-- factory:main-broken -->"
MAIN_HEALTH_SIGNAL_FILE="${FACTORY_MAIN_HEALTH_SIGNAL:-}"
LESSONS_FILE="${FACTORY_LESSONS_FILE:-$REPO_ROOT/dev-ops/factory/LESSONS.md}"
MAIN_BROKEN=0
FACTORY_LAST_FAILURE_REASON=""
FACTORY_LAST_FAILURE_OUTPUT=""
OWNER_REVIEW_LABEL="needs-owner-review"
DRY_RUN=0
RECONCILE_IN_DRY_RUN=0
TICK_RC=0
TICK_LOCK_SKIPPED=0
INFRA_FAILURE=0
# Set by open_factory_pr_for_issue so callers observe the result without a
# command substitution, which would hide INFRA_FAILURE in a subshell.
OPEN_FACTORY_PR=""
USAGE_FILLED_REASON=""
ON_USAGE_FILLED="${FACTORY_ON_USAGE_FILLED:-backup}"
MAX_FIX_SESSIONS="${FACTORY_MAX_FIX_SESSIONS:-1}"
PLAN_BATCH="${FACTORY_PLAN_BATCH:-3}"
# Fallback time budget: skip backup/free model retries when fewer than this
# many seconds remain before the next tick (default 20 minutes).
FACTORY_TICK_INTERVAL="${FACTORY_TICK_INTERVAL:-3600}"
FACTORY_FALLBACK_TIME_BUDGET="${FACTORY_FALLBACK_TIME_BUDGET:-1200}"
TICK_STARTED_AT="${FACTORY_TICK_START_AT:-$(date +%s)}"
FREE_MODEL="${FACTORY_FREE_MODEL:-opencode-go/beam-free}"
FACTORY_LOGIN="${FACTORY_LOGIN:-}"
FACTORY_TRUSTED_LOGINS="${FACTORY_TRUSTED_LOGINS:-}"
FACTORY_GITHUB_APP_ID="${FACTORY_GITHUB_APP_ID:-}"
FACTORY_GITHUB_APP_PRIVATE_KEY_FILE="${FACTORY_GITHUB_APP_PRIVATE_KEY_FILE:-}"
FACTORY_GITHUB_APP_PRIVATE_KEY="${FACTORY_GITHUB_APP_PRIVATE_KEY:-}"
FACTORY_GITHUB_INSTALLATION_ID="${FACTORY_GITHUB_INSTALLATION_ID:-}"

# Observability and hardening knobs.
FACTORY_LOG_FILE="${FACTORY_LOG_FILE:-${XDG_STATE_HOME:-$HOME/.local/state}/factory/tick.jsonl}"
FACTORY_ENV="${FACTORY_ENV:-dev}"
FACTORY_CONTAINER_MODE="${FACTORY_CONTAINER_MODE:-1}"
# Session runtime: host (local opencode), bwrap (host+bwrap, legacy), docker (disposable worker container via Docker/DinD).
FACTORY_SESSION_RUNTIME="${FACTORY_SESSION_RUNTIME:-host}"
FACTORY_WORKER_IMAGE="${FACTORY_WORKER_IMAGE:-booking-system-factory:latest}"
FACTORY_DOCKER_NETWORK="${FACTORY_DOCKER_NETWORK:-}"
FACTORY_WORKER_ENV_PASSTHROUGH="${FACTORY_WORKER_ENV_PASSTHROUGH:-OPENCODE_API_KEY,OPENAI_API_KEY,ANTHROPIC_API_KEY,GOOGLE_API_KEY,GEMINI_API_KEY,OPENROUTER_API_KEY,AZURE_OPENAI_API_KEY,AWS_ACCESS_KEY_ID,AWS_SECRET_ACCESS_KEY,AWS_SESSION_TOKEN,AWS_REGION,OPENCODE_AUTH_JSON_B64,OPENCODE_CONFIG_JSON_B64}"
FACTORY_CLAIM_TTL="${FACTORY_CLAIM_TTL:-7200}"
FACTORY_CLAIM_DIR="${FACTORY_CLAIM_DIR:-/tmp/factory-claims}"
FACTORY_GH_RETRIES="${FACTORY_GH_RETRIES:-3}"
FACTORY_SESSION_TIMEOUT="${FACTORY_SESSION_TIMEOUT:-3600}"
FACTORY_ATTEMPT_BUDGET="${FACTORY_ATTEMPT_BUDGET:-3}"
FACTORY_SESSION_LOG_DIR="${FACTORY_SESSION_LOG_DIR:-/tmp/opencode}"
FACTORY_LOG_SESSION_OUTPUT="${FACTORY_LOG_SESSION_OUTPUT:-metadata}"
FACTORY_PRESERVE_SESSION_LOGS="${FACTORY_PRESERVE_SESSION_LOGS:-on-failure}" # always|on-failure|never
FACTORY_ID="${FACTORY_ID:-factory-1}"
FACTORY_METRICS_DIR="${FACTORY_METRICS_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/factory/metrics}"
# Trace export (monitoring prompt 05, option c: post-run OTLP exporter).
FACTORY_OTLP_TRACES_ENDPOINT="${FACTORY_OTLP_TRACES_ENDPOINT:-http://127.0.0.1:4318}"
FACTORY_TRACE_CONTENT="${FACTORY_TRACE_CONTENT:-0}" # 1 includes prompt/completion/tool content; default metadata only
FACTORY_OTLP_TRACE_TIMEOUT="${FACTORY_OTLP_TRACE_TIMEOUT:-10}"

# Disposable sandbox knobs. bwrap is the supported runtime; an explicit
# FACTORY_SANDBOX_RUNTIME lets operators substitute a compatible wrapper.
FACTORY_SANDBOX_RUNTIME="${FACTORY_SANDBOX_RUNTIME:-bwrap}"
FACTORY_OPENCODE_CONFIG_DIR="${FACTORY_OPENCODE_CONFIG_DIR:-}"
FACTORY_EGRESS_PROXY_PORT="${FACTORY_EGRESS_PROXY_PORT:-0}"
FACTORY_EGRESS_ALLOWLIST="${FACTORY_EGRESS_ALLOWLIST:-}"
FACTORY_OPENCODE_ENDPOINT_HOSTS="${FACTORY_OPENCODE_ENDPOINT_HOSTS:-}"
EGRESS_PROXY_PID_FILE="$FACTORY_SESSION_LOG_DIR/factory-egress-proxy.pid"
EGRESS_PROXY_PORT_FILE="$FACTORY_SESSION_LOG_DIR/factory-egress-proxy.port"
EGRESS_PROXY_LOG_FILE="$FACTORY_SESSION_LOG_DIR/factory-egress-proxy.log"
HOSTNAME_VAL="$(hostname 2>/dev/null || echo unknown)"

# repo = owner/name from gh or the git remote (best effort, never fatal).
# Resolved after minting so a fresh factory host does not need ambient gh auth.

umask 077
mkdir -p "$(dirname "$FACTORY_LOG_FILE")" "$FACTORY_SESSION_LOG_DIR" "$FACTORY_CLAIM_DIR" 2>/dev/null || true
chmod 700 "$(dirname "$FACTORY_LOG_FILE")" "$FACTORY_SESSION_LOG_DIR" "$FACTORY_CLAIM_DIR" 2>/dev/null || true
: >> "$FACTORY_LOG_FILE" 2>/dev/null || true
chmod 600 "$FACTORY_LOG_FILE" 2>/dev/null || true

# Telemetry emission failure counter (F-06). Kept non-fatal; reported on
# tick_end via telemetry_errors and one warning line per failure to stderr.
TELEMETRY_ERRORS=0

# Per-tick run counters for the Prometheus metrics file, by kind and outcome.
RUNS_PLAN_OK=0; RUNS_PLAN_FAILED=0; RUNS_PLAN_SKIPPED=0
RUNS_BUILD_OK=0; RUNS_BUILD_FAILED=0; RUNS_BUILD_SKIPPED=0
RUNS_FIX_OK=0; RUNS_FIX_FAILED=0; RUNS_FIX_SKIPPED=0
# Fallback level of the last finished session (primary|backup|free), read by
# the post-session merge orchestration.
FACTORY_LAST_RUN_FALLBACK_LEVEL=""

usage() {
  cat <<'USAGE'
Usage: tick.sh [--dry-run] [--on-usage-filled=backup|skip|fail] [--max-fix-sessions=N] [--reconcile-in-dry-run]

Options:
  --dry-run                 Select and log actions without starting sessions.
  --reconcile-in-dry-run    Run outcome reconciler in dry-run (read-only).
  --on-usage-filled=MODE    backup|skip|fail when model usage/quota is filled.
  --max-fix-sessions=N      Maximum fix sessions per tick (default: 1).
  -h, --help                Show this help.

Environment (key):
  FACTORY_LOG_FILE, FACTORY_ENV, FACTORY_CONTAINER_MODE, FACTORY_SESSION_TIMEOUT,
  FACTORY_ATTEMPT_BUDGET,
  FACTORY_SANDBOX_RUNTIME, FACTORY_OPENCODE_CONFIG_DIR, FACTORY_EGRESS_PROXY_PORT,
  FACTORY_EGRESS_ALLOWLIST, FACTORY_OPENCODE_ENDPOINT_HOSTS,
  FACTORY_CLAIM_TTL, FACTORY_CLAIM_DIR, FACTORY_GH_RETRIES,
  FACTORY_SESSION_LOG_DIR, FACTORY_LOG_SESSION_OUTPUT (tail|metadata),
  FACTORY_PRESERVE_SESSION_LOGS (on-failure|always|never),
  FACTORY_ID, FACTORY_METRICS_DIR,
  FACTORY_WORKTREE, FACTORY_GUARDRAIL_APPROVED_BRANCH, FACTORY_GUARDRAIL_MANIFEST_PATH, FACTORY_FREE_MODEL, FACTORY_ON_USAGE_FILLED,
  FACTORY_LOGIN, FACTORY_TRUSTED_LOGINS, FACTORY_GITHUB_APP_ID, FACTORY_GITHUB_APP_PRIVATE_KEY_FILE,
  FACTORY_GITHUB_APP_PRIVATE_KEY, FACTORY_GITHUB_INSTALLATION_ID.
USAGE
}

log() { printf '[factory-tick] %s\n' "$*"; }
die() { printf '[factory-tick] ERROR: %s\n' "$*" >&2; exit 1; }

# Best-effort structured event emitter. Writes one JSON object to FACTORY_LOG_FILE
# via factory.py emit (single implementation, covered by validate_event).
# Emission is non-fatal: failures are counted in TELEMETRY_ERRORS and reported
# with one warning line to stderr per failure.
export_run_trace_event() {
  # Best-effort OTLP trace export for a completed/failed agent run (prompt 05).
  # Never fatal; never includes raw session output in logs.
  local trace_id="$1" run_id="$2" stream_text="$3"
  shift 3 || true
  [[ -z "$trace_id" || -z "$run_id" ]] && return 0
  [[ -z "$FACTORY_OTLP_TRACES_ENDPOINT" ]] && return 0
  if ! printf '%s' "$stream_text" | FACTORY_TRACE_CONTENT="$FACTORY_TRACE_CONTENT" \
    python3 "$SCRIPT_DIR/lib/factory.py" export-trace "$trace_id" "$run_id" "$FACTORY_OTLP_TRACES_ENDPOINT" "$@" >/dev/null 2>&1; then
    TELEMETRY_ERRORS=$((TELEMETRY_ERRORS + 1))
    printf '[factory-tick] WARNING: failed to export trace for run %s\n' "$run_id" >&2
  fi
  return 0
}

emit_event() {
  local event="${1:-}"; shift || true
  # Add the short aliases used by shipped dashboards next to the canonical
  # fields, without changing what the callers pass.
  local kv has_trace=0
  local -a mapped=()
  for kv in "$@"; do
    mapped+=("$kv")
    case "$kv" in
      trace_id=*) has_trace=1 ;;
      input_tokens=*) mapped+=("tokens_in=${kv#*=}") ;;
      output_tokens=*) mapped+=("tokens_out=${kv#*=}") ;;
      cost_usd=*) mapped+=("cost=${kv#*=}") ;;
      pr_number=*) mapped+=("pr=${kv#*=}") ;;
    esac
  done
  [[ "$has_trace" -eq 1 ]] || mapped+=("trace_id=$FACTORY_TRACE_ID")
  if ! python3 "$SCRIPT_DIR/lib/factory.py" emit \
       "$event" "$FACTORY_LOG_FILE" "$TICK_ID" "$DRY_RUN" "$ON_USAGE_FILLED" \
       "$FACTORY_ENV" "$HOSTNAME_VAL" "$FACTORY_ID" "$FACTORY_REPO" "${mapped[@]}" 2>/dev/null; then
    TELEMETRY_ERRORS=$((TELEMETRY_ERRORS + 1))
    printf '[factory-tick] WARNING: failed to emit telemetry event %s\n' "$event" >&2
  fi

  # Prompt 05 option (c): export OTLP trace on terminal agent run events.
  if [[ "$event" == "agent.run.completed" || "$event" == "agent.run.failed" ]]; then
    local kv k v trace_id="" run_id="" duration_ms=""
    local -a trace_args=()
    for kv in "$@"; do
      [[ "$kv" == *=* ]] || continue
      k="${kv%%=*}"
      v="${kv#*=}"
      case "$k" in
        trace_id) trace_id="$v" ;;
        run_id) run_id="$v" ;;
        duration_ms) duration_ms="$v"; trace_args+=("$k=$v") ;;
        session_id|kind|agent_id|model|repo|issue_id|pr_number|attempt|fallback_level|outcome|failure_reason|parent_span_id)
          trace_args+=("$k=$v")
          ;;
      esac
    done
    trace_args+=("parent_span_id=$FACTORY_TICK_ROOT_SPAN_ID")
    if [[ -n "${FACTORY_LAST_RUN_START_MS:-}" ]]; then
      trace_args+=("start_ns=$((FACTORY_LAST_RUN_START_MS * 1000000))")
      if [[ -n "$duration_ms" ]]; then
        trace_args+=("end_ns=$(((FACTORY_LAST_RUN_START_MS + duration_ms) * 1000000))")
      fi
    fi
    trace_args+=("deployment.environment=$FACTORY_ENV")
    trace_args+=("host.name=$HOSTNAME_VAL")
    trace_args+=("factory_id=$FACTORY_ID")
    export_run_trace_event "$trace_id" "$run_id" "${FACTORY_LAST_RUN_STREAM:-}" "${trace_args[@]}"
  fi
}

classify_gh_text() {
  printf '%s' "$1" | python3 "$SCRIPT_DIR/lib/factory.py" classify-gh - 2>/dev/null || echo other
}

classify_git_text() {
  printf '%s' "$1" | python3 "$SCRIPT_DIR/lib/factory.py" classify-git - 2>/dev/null || echo other
}

should_retry_category() {
  local cat="$1"
  [[ "$cat" == "transient" || "$cat" == "rate_limit" ]]
}

# F-07: gh_op_retry is emitted only when a retry will actually happen.
# gh_op_failed (with attempt, max_attempts, category) is emitted when it gives up.
gh_run_capture() {
  # Usage: gh_run_capture <label> <command...>
  # Sets GH_OUT, GH_ERR, GH_RC, GH_CATEGORY. Retries transient/rate_limit.
  local label="$1"; shift
  local attempt=1 max="$FACTORY_GH_RETRIES" rc=0 out err cat delay
  GH_OUT=""
  GH_ERR=""
  GH_RC=0
  GH_CATEGORY=""
  while :; do
    err="$(mktemp)"
    if out="$("$@" 2>"$err")"; then
      GH_OUT="$out"
      GH_ERR="$(cat "$err" 2>/dev/null || true)"
      GH_RC=0
      GH_CATEGORY=""
      rm -f "$err"
      return 0
    else
      rc=$?
    fi
    GH_ERR="$(cat "$err" 2>/dev/null || true)"
    rm -f "$err"
    GH_OUT="${out:-}"
    GH_RC=$rc
    if [[ "$1" == "git" ]]; then
      cat="$(classify_git_text "$GH_ERR")"
    else
      cat="$(classify_gh_text "$GH_ERR")"
    fi
    GH_CATEGORY="$cat"
    # Only emit gh_op_retry when another attempt will actually happen.
    if [[ $attempt -lt $max ]] && should_retry_category "$cat"; then
      emit_event gh_op_retry op="$label" attempt="$attempt" max_attempts="$max" exit_code="$rc" category="$cat"
    fi
    if [[ $attempt -ge $max ]] || ! should_retry_category "$cat"; then
      emit_event gh_op_failed op="$label" attempt="$attempt" max_attempts="$max" exit_code="$rc" category="$cat"
      return $rc
    fi
    delay=$((attempt*2))
    [[ "$cat" == "rate_limit" ]] && delay=$((attempt*10))
    sleep "$delay"
    attempt=$((attempt+1))
  done
}

gh_retry() {
  # Backward-compatible wrapper for simple callers.
  gh_run_capture "gh_retry:$1" "$@"
}

mint_factory_github_token() {
  # Mint a short-lived GitHub App installation token and export it as GH_TOKEN.
  # No-op when app credentials are not configured (falls back to ambient gh auth).
  # Never prints the token.
  if [[ -z "${FACTORY_GITHUB_APP_ID:-}" ]]; then
    return 0
  fi
  local key_file="${FACTORY_GITHUB_APP_PRIVATE_KEY_FILE:-}"
  local tmp_key=""
  if [[ -z "$key_file" && -n "${FACTORY_GITHUB_APP_PRIVATE_KEY:-}" ]]; then
    tmp_key="$(mktemp)"
    (umask 077; printf '%s' "$FACTORY_GITHUB_APP_PRIVATE_KEY" > "$tmp_key")
    key_file="$tmp_key"
  fi
  if [[ -z "$key_file" || ! -f "$key_file" ]]; then
    [[ -z "$tmp_key" ]] || rm -f "$tmp_key"
    printf '[factory-tick] ERROR: FACTORY_GITHUB_APP_ID set but no readable private key\n' >&2
    return 1
  fi
  local repo_arg=""
  if [[ -n "${GITHUB_REPOSITORY:-}" ]]; then
    repo_arg="--repo $GITHUB_REPOSITORY"
  fi
  local token
  # shellcheck disable=SC2086
  token="$(python3 "$SCRIPT_DIR/lib/mint_github_app_token.py" \
    --app-id "$FACTORY_GITHUB_APP_ID" \
    --key-file "$key_file" \
    ${FACTORY_GITHUB_INSTALLATION_ID:+--installation-id "$FACTORY_GITHUB_INSTALLATION_ID"} \
    ${repo_arg} \
    --repo-root "$REPO_ROOT" 2>/tmp/factory-mint-err)" || {
      local err; err="$(cat /tmp/factory-mint-err 2>/dev/null || true)"
      rm -f /tmp/factory-mint-err
      [[ -z "$tmp_key" ]] || rm -f "$tmp_key"
      printf '[factory-tick] ERROR: failed to mint factory GitHub App token: %s\n' "$err" >&2
      return 1
    }
  rm -f /tmp/factory-mint-err
  [[ -z "$tmp_key" ]] || rm -f "$tmp_key"
  if [[ -z "$token" ]]; then
    printf '[factory-tick] ERROR: minted empty factory token\n' >&2
    return 1
  fi
  export GH_TOKEN="$token"
  export GITHUB_TOKEN="$token"
  log "factory GitHub App token minted (login filter: ${FACTORY_LOGIN:-unset})"
}

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --reconcile-in-dry-run) RECONCILE_IN_DRY_RUN=1 ;;
    --on-usage-filled=*) ON_USAGE_FILLED="${arg#*=}" ;;
    --max-fix-sessions=*) MAX_FIX_SESSIONS="${arg#*=}" ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $arg" ;;
  esac
done

case "$ON_USAGE_FILLED" in
  backup|skip|fail) ;;
  *) die "invalid --on-usage-filled value: $ON_USAGE_FILLED (use backup, skip, or fail)" ;;
esac

[[ "$MAX_FIX_SESSIONS" =~ ^[0-9]+$ ]] || die "invalid --max-fix-sessions value: $MAX_FIX_SESSIONS (use a non-negative integer)"
[[ "$FACTORY_GH_RETRIES" =~ ^[0-9]+$ && "$FACTORY_GH_RETRIES" -ge 1 ]] || die "invalid FACTORY_GH_RETRIES: $FACTORY_GH_RETRIES"
[[ "$FACTORY_CLAIM_TTL" =~ ^[0-9]+$ ]] || die "invalid FACTORY_CLAIM_TTL: $FACTORY_CLAIM_TTL"
[[ "$FACTORY_SESSION_TIMEOUT" =~ ^[0-9]+$ ]] || die "invalid FACTORY_SESSION_TIMEOUT: $FACTORY_SESSION_TIMEOUT"
[[ "$FACTORY_ATTEMPT_BUDGET" =~ ^[0-9]+$ && "$FACTORY_ATTEMPT_BUDGET" -ge 1 ]] || die "invalid FACTORY_ATTEMPT_BUDGET: $FACTORY_ATTEMPT_BUDGET"
case "$FACTORY_LOG_SESSION_OUTPUT" in tail|metadata) ;; *) die "invalid FACTORY_LOG_SESSION_OUTPUT: $FACTORY_LOG_SESSION_OUTPUT" ;; esac
case "$FACTORY_PRESERVE_SESSION_LOGS" in always|on-failure|never) ;; *) die "invalid FACTORY_PRESERVE_SESSION_LOGS: $FACTORY_PRESERVE_SESSION_LOGS" ;; esac

[[ -f "$MODELS_CONFIG" ]] || die "config not found: $MODELS_CONFIG"
python3 "$SCRIPT_DIR/lib/factory.py" validate-models "$MODELS_CONFIG" >/dev/null 2>&1 || die "invalid models config: $MODELS_CONFIG"
command -v gh >/dev/null || die "gh is required"
command -v opencode >/dev/null || die "opencode is required"
command -v python3 >/dev/null || die "python3 is required"
python3 -c 'import yaml' 2>/dev/null || die "PyYAML is required (pip install pyyaml)"

# Mint a least-privilege factory token (if configured) before any gh/git work.
mint_factory_github_token || die "could not mint factory GitHub App token"
FACTORY_REPO="$(gh repo view --json nameWithOwner --jq '.nameWithOwner' 2>/dev/null || echo unknown)"
export FACTORY_LOGIN FACTORY_TRUSTED_LOGINS
# Discovery helpers read these from the environment so the effective values
# (including defaults) apply to fix-candidate classification and escalation.
export FACTORY_SESSION_TIMEOUT FACTORY_ATTEMPT_BUDGET

# Discovery and prompt context trust the configured logins plus the factory
# identity. An empty result is deliberate: no issue, PR, or comment is trusted.
TRUSTED_LOGINS="$(python3 "$SCRIPT_DIR/lib/factory.py" trusted-logins)"
trusted_logins() {
  printf '%s' "$TRUSTED_LOGINS"
}

TICK_ID="$(python3 -c 'import secrets;print(secrets.token_hex(16))' 2>/dev/null || echo 00000000000000000000000000000000)"
TICK_START_MS="$(date +%s%3N)"
TICK_START_SEC="$(date +%s)"
TICK_START_NS="$(date +%s%N 2>/dev/null || echo $((TICK_START_MS * 1000000)))"
# One trace per tick: the root span is exported at exit and every session span
# is a child of it.
FACTORY_TRACE_ID="${FACTORY_TRACE_ID:-$(python3 -c 'import secrets;print(secrets.token_hex(16))' 2>/dev/null || echo 00000000000000000000000000000000)}"
FACTORY_TICK_ROOT_SPAN_ID="${FACTORY_TICK_ROOT_SPAN_ID:-$(python3 -c 'import secrets;print(secrets.token_hex(8))' 2>/dev/null || echo 0000000000000000)}"
export FACTORY_TRACE_ID FACTORY_TICK_ROOT_SPAN_ID

export_tick_root_span() { # $1 exit code
  [[ -n "$FACTORY_OTLP_TRACES_ENDPOINT" ]] || return 0
  local end_ns outcome
  end_ns="$(date +%s%N 2>/dev/null || echo $(( $(date +%s%3N) * 1000000 )))"
  if [[ "$1" -eq 0 ]]; then outcome="success"; else outcome="failure"; fi
  python3 "$SCRIPT_DIR/lib/factory.py" export-tick-trace \
    "$FACTORY_TRACE_ID" "$FACTORY_TICK_ROOT_SPAN_ID" "$FACTORY_OTLP_TRACES_ENDPOINT" \
    "$TICK_START_NS" "$end_ns" \
    outcome="$outcome" tick_id="$TICK_ID" factory_id="$FACTORY_ID" \
    host.name="$HOSTNAME_VAL" deployment.environment="$FACTORY_ENV" >/dev/null 2>&1 || true
}

on_exit() {
  local rc=$?
  if command -v stop_egress_proxy >/dev/null 2>&1; then stop_egress_proxy || true; fi
  export_tick_root_span "$rc"
  emit_event tick_end exit_code="$rc" duration_ms="$(( $(date +%s%3N 2>/dev/null || echo "$TICK_START_MS") - TICK_START_MS ))" telemetry_errors="$TELEMETRY_ERRORS"
  if [[ "$TICK_LOCK_SKIPPED" -eq 0 ]]; then
    write_metrics_file "$rc"
  fi
  exit "$rc"
}
trap on_exit EXIT
on_signal() {
  local sig="$1"
  emit_event tick_interrupted signal="$sig"
  exit 130
}
trap 'on_signal INT' INT
trap 'on_signal TERM' TERM

# Write the Prometheus textfile metrics atomically (temp file in same dir, then mv).
# Runs in the EXIT trap so it also emits on failure.
write_metrics_file() {
  local exit_code="${1:-$TICK_RC}"
  local dir="${FACTORY_METRICS_DIR}"
  local file="$dir/factory_tick.prom"
  local tmp now_ts dur success_ts prev_success
  now_ts="$(date +%s 2>/dev/null || echo 0)"
  dur=$((now_ts - TICK_START_SEC))
  mkdir -p "$dir" 2>/dev/null || true
  chmod 755 "$dir" 2>/dev/null || true
  tmp="$(mktemp "$dir/.factory_tick.prom.XXXXXX" 2>/dev/null || mktemp 2>/dev/null || echo /tmp/factory_tick.prom.$$)"
  # Preserve the previous success timestamp unless this tick succeeded.
  prev_success=""
  if [[ -f "$file" ]]; then
    prev_success="$(awk '/^factory_tick_last_success_timestamp_seconds /{print $2}' "$file" 2>/dev/null || true)"
  fi
  if [[ "$exit_code" -eq 0 && "$TICK_LOCK_SKIPPED" -eq 0 ]]; then
    success_ts="$now_ts"
  elif [[ -n "$prev_success" ]]; then
    success_ts="$prev_success"
  else
    success_ts=0
  fi
  cat > "$tmp" <<EOF
# HELP factory_tick_last_run_timestamp_seconds Unix time of the last tick run.
# TYPE factory_tick_last_run_timestamp_seconds gauge
factory_tick_last_run_timestamp_seconds $now_ts
# HELP factory_tick_last_success_timestamp_seconds Unix time of the last successful tick.
# TYPE factory_tick_last_success_timestamp_seconds gauge
factory_tick_last_success_timestamp_seconds $success_ts
# HELP factory_tick_last_duration_seconds Duration of the last tick in seconds.
# TYPE factory_tick_last_duration_seconds gauge
factory_tick_last_duration_seconds $dur
# HELP factory_tick_last_exit_code Exit code of the last tick.
# TYPE factory_tick_last_exit_code gauge
factory_tick_last_exit_code $exit_code
# HELP factory_tick_runs_last Runs in the last tick, by kind and outcome.
# TYPE factory_tick_runs_last gauge
factory_tick_runs_last{kind="plan",outcome="ok"} $RUNS_PLAN_OK
factory_tick_runs_last{kind="plan",outcome="failed"} $RUNS_PLAN_FAILED
factory_tick_runs_last{kind="plan",outcome="skipped"} $RUNS_PLAN_SKIPPED
factory_tick_runs_last{kind="build",outcome="ok"} $RUNS_BUILD_OK
factory_tick_runs_last{kind="build",outcome="failed"} $RUNS_BUILD_FAILED
factory_tick_runs_last{kind="build",outcome="skipped"} $RUNS_BUILD_SKIPPED
factory_tick_runs_last{kind="fix",outcome="ok"} $RUNS_FIX_OK
factory_tick_runs_last{kind="fix",outcome="failed"} $RUNS_FIX_FAILED
factory_tick_runs_last{kind="fix",outcome="skipped"} $RUNS_FIX_SKIPPED
# HELP factory_telemetry_errors_last Telemetry emission errors in the last tick.
# TYPE factory_telemetry_errors_last gauge
factory_telemetry_errors_last $TELEMETRY_ERRORS
EOF
  chmod 644 "$tmp" 2>/dev/null || true
  mv "$tmp" "$file" 2>/dev/null || { cat "$tmp" > "$file" 2>/dev/null || true; }
  chmod 644 "$file" 2>/dev/null || true
  rm -f "$tmp" 2>/dev/null || true
}

# Do not overlap ticks: a slow session must not pile up followers.
exec 9>"$(git rev-parse --git-dir)/factory-tick.lock"
if ! flock -n 9; then
  log "previous tick still running; exiting"
  TICK_LOCK_SKIPPED=1
  emit_event lock_skipped
  exit 0
fi

# Print every open issue with no labels, oldest first.
# Distinguishes "no candidates" (success, empty output) from infra/auth failures.
unlabeled_issues() {
  if ! gh_run_capture "unlabeled_issues" gh api --paginate 'repos/{owner}/{repo}/issues?state=open&per_page=100'; then
    INFRA_FAILURE=1
    return 1
  fi
  if ! printf '%s' "${GH_OUT:-[]}" | python3 -c '
import json, sys
sys.path.insert(0, sys.argv[1])
import factory
text = sys.stdin.read()
decoder = json.JSONDecoder()
idx = 0
issues = []
while idx < len(text):
    while idx < len(text) and text[idx].isspace():
        idx += 1
    if idx >= len(text):
        break
    document, idx = decoder.raw_decode(text, idx)
    if not isinstance(document, list):
        raise ValueError("issues response is not a list")
    if document and isinstance(document[0], list):
        for page in document:
            if not isinstance(page, list):
                raise ValueError("issues page is not a list")
            issues.extend(page)
    else:
        issues.extend(document)
issues = [issue for issue in issues if isinstance(issue, dict) and "pull_request" not in issue]
issues = factory.filter_trusted_issues(issues, sys.argv[2])
for issue in sorted(issues, key=lambda item: (item.get("created_at") or item.get("createdAt") or "9999", item["number"])):
    if not issue.get("labels"):
        print(issue["number"])
' "$SCRIPT_DIR/lib" "$(trusted_logins)"; then
    INFRA_FAILURE=1
    return 1
  fi
}

# Legacy inline discovery helpers retained for reference; active paths use
# discover_build_candidates.py / discover_fix_candidates.py.
approved_build_candidates() {
  python3 - "$APPROVED_LABEL" << 'PYEOF'
import json, math, subprocess, sys

label = sys.argv[1]


def gh_json(*args):
    r = subprocess.run(["gh", *args], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError((r.stderr or r.stdout or "").strip())
    return json.loads(r.stdout or "null")


def by_created(it):
    n = it["number"]
    created = it.get("createdAt") or "9999"
    return (created, n)


def emit(items, prio):
    def key(it):
        n = it["number"]
        created = it.get("createdAt") or "9999"
        if n in prio:
            pc, pn, bo = prio[n]
            return (0, pc, pn, bo, created, n)
        return (1, "9999", math.inf, math.inf, created, n)

    for it in sorted(items, key=key):
        print(it["number"])


try:
    issues = gh_json(
        "issue",
        "list",
        "--state",
        "open",
        "--label",
        label,
        "--limit",
        "200",
        "--json",
        "number,createdAt",
    )
except Exception:
    issues = []
if not issues:
    raise SystemExit

try:
    repo = gh_json("repo", "view", "--json", "owner,nameWithOwner")
    owner = repo["owner"]["login"]
    full = repo["nameWithOwner"]

    projects = []
    for q in (
        "query($login:String!){ user(login:$login){ projectsV2(first:50){ nodes{ number id createdAt closed } } } }",
        "query($login:String!){ organization(login:$login){ projectsV2(first:50){ nodes{ number id createdAt closed } } } }",
    ):
        try:
            pdata = gh_json("api", "graphql", "-f", f"query={q}", "-F", f"login={owner}")["data"]
            for key in ("user", "organization"):
                nodes = ((pdata.get(key) or {}).get("projectsV2") or {}).get("nodes") or []
                projects.extend([n for n in nodes if n])
        except Exception:
            pass
    seen_p = set()
    uniq_projects = []
    for p in projects:
        n = p.get("number")
        if n not in seen_p:
            seen_p.add(n)
            uniq_projects.append(p)

    items_q = (
        "query($id:ID!, $after:String){ node(id:$id){ ... on ProjectV2{"
        " items(first:100, after:$after){ nodes{ content{ __typename"
        " ... on Issue{ number repository{ nameWithOwner } }"
        " ... on PullRequest{ number repository{ nameWithOwner } } }"
        " fieldValueByName(name:\"Build order\"){ __typename"
        " ... on ProjectV2ItemFieldNumberValue{ number }"
        " ... on ProjectV2ItemFieldTextValue{ text } } }"
        " pageInfo{ hasNextPage endCursor } } } } }"
    )

    prio = {}
    for p in uniq_projects:
        if p.get("closed") or not p.get("id"):
            continue
        pnum = p.get("number")
        pcreated = p.get("createdAt") or "9999"
        after = None
        while True:
            try:
                args = ["api", "graphql", "-f", f"query={items_q}", "-f", f"id={p['id']}"]
                if after:
                    args += ["-f", f"after={after}"]
                conn = ((gh_json(*args).get("data") or {}).get("node") or {}).get("items") or {}
            except Exception:
                break
            for it in conn.get("nodes") or []:
                content = it.get("content") or {}
                if (content.get("__typename") or "").lower() != "issue":
                    continue
                repo_name = ((content.get("repository") or {}).get("nameWithOwner") or "").strip()
                if repo_name != full:
                    continue
                num = content.get("number")
                if not isinstance(num, int):
                    continue
                fv = it.get("fieldValueByName") or {}
                bo = fv.get("number")
                if bo is None:
                    bo = fv.get("text")
                try:
                    bof = float(bo)
                except Exception:
                    bof = math.inf
                cand = (pcreated, pnum or math.inf, bof)
                if num not in prio or cand < prio[num]:
                    prio[num] = cand
            page = conn.get("pageInfo") or {}
            if not page.get("hasNextPage"):
                break
            after = page.get("endCursor")
            if not after:
                break

    emit(issues, prio)
except Exception as e:
    sys.stderr.write(f"[factory-tick] project priority unavailable, using issue age: {e}\n")
    for it in sorted(issues, key=by_created):
        print(it["number"])
PYEOF
}

# Print fix candidates ... (unchanged)
fix_pr_candidates() {
  python3 - << 'PYEOF'
import json, re, subprocess, sys

FAIL = {"FAILURE", "FAILED", "ERROR", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE", "STALE"}


def gh_json(*args):
    r = subprocess.run(["gh", *args], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError((r.stderr or r.stdout or "").strip())
    return json.loads(r.stdout or "null")


def check_state(item):
    if not isinstance(item, dict):
        return ""
    st = (item.get("state") or item.get("conclusion") or item.get("status") or "").upper()
    if item.get("__typename") == "CheckRun" and (item.get("status") or "").upper() not in ("COMPLETED", ""):
        return "PENDING"
    return st


try:
    prs = gh_json(
        "pr", "list", "--state", "open", "--limit", "100",
        "--json", "number,headRefName,headRefOid,mergeable,reviewDecision,statusCheckRollup,isDraft,createdAt",
    )
except Exception as e:
    sys.stderr.write(f"[factory-tick] fix-pr discovery unavailable: {e}\n")
    raise SystemExit

rows = []
for pr in prs or []:
    if pr.get("isDraft"):
        continue
    head = pr.get("headRefName") or ""
    m = re.match(r"^factory/issue-(\d+)$", head)
    if not m:
        continue
    issue = int(m.group(1))
    sha = (pr.get("headRefOid") or "").strip()
    if not sha:
        continue
    reasons = []
    rollup = pr.get("statusCheckRollup") or []
    if isinstance(rollup, list):
        for item in rollup:
            st = check_state(item)
            if st in FAIL_STATES:
                reasons.append("failing-checks")
                break
    rd = (pr.get("reviewDecision") or "").upper()
    if rd == "CHANGES_REQUESTED":
        reasons.append("changes-requested")
    mergeable = (pr.get("mergeable") or "").upper()
    if mergeable == "CONFLICTING":
        reasons.append("conflicts")
    if not reasons:
        continue
    reasons = sorted(set(reasons))
    rkey = ",".join(reasons)
    marker = f"<!-- factory:fix-pr:{sha}:{rkey} -->"
    rows.append((pr.get("createdAt") or "9999", pr.get("number"), issue, sha, rkey, marker))

for _created, prnum, issue, sha, rkey, marker in sorted(rows):
    print(f"{prnum}\t{issue}\t{sha}\t{rkey}\t{marker}")
PYEOF
}

# Marker checks return 0 when found, 1 when absent and 2 when the state cannot
# be determined. An unset FACTORY_LOGIN trusts no marker.
has_marker() {
  local found
  if ! gh_run_capture "has_marker_issue" gh issue view "$1" --json comments; then
    INFRA_FAILURE=1
    return 2
  fi
  found="$(printf '%s' "${GH_OUT:-}" | python3 -c '
import json, sys
sys.path.insert(0, sys.argv[1])
import factory
payload = json.load(sys.stdin)
print("true" if factory.has_marker_comments(payload.get("comments", []), sys.argv[2], sys.argv[3]) else "false")
' "$SCRIPT_DIR/lib" "$2" "$FACTORY_LOGIN")" || { INFRA_FAILURE=1; return 2; }
  [[ "$found" == "true" ]]
}

# Plan markers are authoritative only when written by the configured factory
# identity. An unset FACTORY_LOGIN trusts no plan marker.
has_plan_marker() {
  local found
  if ! gh_run_capture "has_plan_marker" gh issue view "$1" --json comments; then
    INFRA_FAILURE=1
    return 2
  fi
  found="$(printf '%s' "${GH_OUT:-}" | python3 -c '
import json, sys
sys.path.insert(0, sys.argv[1])
import factory
payload = json.load(sys.stdin)
print("true" if factory.has_marker_comments(payload.get("comments", []), sys.argv[2], sys.argv[3]) else "false")
' "$SCRIPT_DIR/lib" "$PLAN_MARKER" "$FACTORY_LOGIN")" || { INFRA_FAILURE=1; return 2; }
  [[ "$found" == "true" ]]
}

# Post a factory:attempt marker before a fix session so failed sessions count
# against the attempt budget even when the agent dies before posting anything.
# Best-effort: a failed marker post must not block the session.
post_attempt_marker() { # $1 pr_number, $2 sha, $3 reasons
  gh_run_capture "attempt_marker" gh pr comment "$1" \
    --body "<!-- factory:attempt:${2}:${3} -->" || true
}

# Ensure the factory-blocked label exists (idempotent, best-effort).
ensure_blocked_label() {
  gh_run_capture "blocked_label" gh label create "$BLOCKED_LABEL" \
    --color "B60205" \
    --description "Factory fix attempts exhausted; remove to retry" \
    --force || true
}

# Escalate a PR whose attempt budget is exhausted: apply the factory-blocked
# label and post a summary comment. Idempotent via the label check in discovery.
escalate_blocked_pr() { # $1 pr_number, $2 issue_number, $3 sha, $4 attempts
  local pr="$1" issue="$2" sha="$3" attempts="$4"
  ensure_blocked_label
  if ! gh_run_capture "blocked_pr_label" gh pr edit "$pr" --add-label "$BLOCKED_LABEL"; then
    log "could not apply $BLOCKED_LABEL to PR #$pr; skipping escalation"
    return 0
  fi
  emit_event pr_blocked pr="$pr" issue="$issue" head_sha="$sha" attempts="$attempts"
  # The marker line lets discovery reset the attempt budget after a human
  # removes the label. Without it, the old attempt markers would immediately
  # block the PR again.
  if ! gh_run_capture "blocked_pr_comment" gh pr comment "$pr" \
      --body "<!-- factory:blocked:${sha} -->
Factory fix attempts for this PR are exhausted (${attempts} attempts). The ${BLOCKED_LABEL} label has been applied. A human must review the PR and remove that label to let the factory retry."; then
    log "could not post blocked summary to PR #$pr"
  fi
}

has_pr_marker() {
  local found
  if ! gh_run_capture "has_pr_marker" gh pr view "$1" --json comments; then
    INFRA_FAILURE=1
    return 2
  fi
  found="$(printf '%s' "${GH_OUT:-}" | python3 -c '
import json, sys
sys.path.insert(0, sys.argv[1])
import factory
payload = json.load(sys.stdin)
print("true" if factory.has_marker_comments(payload.get("comments", []), sys.argv[2], sys.argv[3]) else "false")
' "$SCRIPT_DIR/lib" "$2" "$FACTORY_LOGIN")" || { INFRA_FAILURE=1; return 2; }
  [[ "$found" == "true" ]]
}

issue_labels() {
  if ! gh_run_capture "issue_labels" gh issue view "$1" --json labels --jq '.labels[].name'; then
    case "${GH_CATEGORY:-}" in auth|permission|rate_limit|transient) INFRA_FAILURE=1 ;; esac
    return 1
  fi
  printf '%s\n' "$GH_OUT"
}

# Sets OPEN_FACTORY_PR on success. Returns 2 on an unknown state so the caller
# skips the candidate without hiding the infrastructure failure in a subshell.
open_factory_pr_for_issue() {
  OPEN_FACTORY_PR=""
  if ! gh_run_capture "open_factory_pr_for_issue" gh pr list --state open --head "factory/issue-$1" --json number --jq '.[0].number // empty'; then
    INFRA_FAILURE=1
    return 2
  fi
  OPEN_FACTORY_PR="${GH_OUT:-}"
}

# Main-branch health gate (issue #195). A failed push run on main, a failed QA
# deploy or a failed e2e signal pauses new build sessions and keeps one
# factory-main-broken issue updated.
ensure_main_broken_label() {
  gh_run_capture "main_broken_label" gh label create "$MAIN_BROKEN_LABEL" \
    --description "Factory paused: main branch health check failed" \
    --color "B60205" --force >/dev/null 2>&1 || true
}

main_health_issue_number() {
  if ! gh_run_capture "main_broken_issue" gh issue list --state open \
      --label "$MAIN_BROKEN_LABEL" --limit 1 --json number --jq '.[0].number // empty'; then
    return 1
  fi
  printf '%s' "$GH_OUT"
}

ensure_main_broken_issue() { # $1 reason, $2 details
  local reason="$1" details="$2" number="" body
  ensure_main_broken_label
  body="$MAIN_BROKEN_MARKER
Main branch health check failed: $reason

$details

Owner policy: fix or revert the offending change on main. The factory pauses
new builds while this issue is open; close it once main is green."
  if ! number="$(main_health_issue_number)"; then
    log "could not query the main-broken issue"
    return 1
  fi
  if [[ -n "$number" ]]; then
    gh_run_capture "main_broken_comment" gh issue comment "$number" --body "$body" \
      || log "could not comment on main-broken issue #$number"
    log "main broken: updated issue #$number"
  else
    if gh_run_capture "main_broken_create" gh issue create \
        --title "Factory: main branch is broken" --label "$MAIN_BROKEN_LABEL" --body "$body"; then
      log "main broken: created issue ${GH_OUT:-}"
    else
      log "could not create the main-broken issue"
    fi
  fi
}

check_main_health() {
  local conclusion status head_sha qa e2e health_reasons=() details=""
  MAIN_BROKEN=0
  if gh_run_capture "main_health" gh run list --branch main --event push --limit 1 \
      --json conclusion,status,headSha,displayTitle; then
    read -r conclusion status head_sha < <(printf '%s' "$GH_OUT" | python3 -c '
import json, sys
runs = json.load(sys.stdin) or [{}]
run = runs[0] if runs else {}
print(run.get("conclusion") or "-", run.get("status") or "-", run.get("headSha") or "-")
')
    if [[ "$status" == "completed" && "$conclusion" =~ ^(failure|cancelled|timed_out|action_required|startup_failure)$ ]]; then
      health_reasons+=("main-ci-$conclusion")
      details+="Latest main push run $head_sha concluded $conclusion."$'\n'
    fi
  else
    log "could not read main branch health; continuing"
  fi
  if [[ -n "$MAIN_HEALTH_SIGNAL_FILE" && -f "$MAIN_HEALTH_SIGNAL_FILE" ]]; then
    read -r qa e2e < <(python3 -c '
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
print(data.get("qa_deploy") or "ok", data.get("e2e") or "ok")
' "$MAIN_HEALTH_SIGNAL_FILE" 2>/dev/null || printf 'ok ok\n')
    if [[ "$qa" =~ ^(failure|failed)$ ]]; then
      health_reasons+=("qa-deploy-failed"); details+="QA deploy reported failure."$'\n'
    fi
    if [[ "$e2e" =~ ^(failure|failed)$ ]]; then
      health_reasons+=("e2e-failed"); details+="QA e2e reported failure."$'\n'
    fi
  fi
  if [[ ${#health_reasons[@]} -gt 0 ]]; then
    MAIN_BROKEN=1
    local reason_list
    reason_list="$(printf '%s,' "${health_reasons[@]}")"
    reason_list="${reason_list%,}"
    emit_event main_broken reason="$reason_list"
    ensure_main_broken_issue "$reason_list" "$details" || true
  else
    emit_event main_healthy
  fi
}

# Only tick.sh writes LESSONS.md; the builder reads it.
record_session_lesson() { # $1 issue or PR ref
  local ref="$1" excerpt
  excerpt="$(printf '%s\n' "${FACTORY_LAST_FAILURE_OUTPUT:-}" | tail -n 20)"
  [[ -n "$excerpt" ]] || excerpt="(no session output captured)"
  mkdir -p "$(dirname "$LESSONS_FILE")" 2>/dev/null || true
  {
    printf '\n### %s - #%s - %s\n\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$ref" "${FACTORY_LAST_FAILURE_REASON:-unknown}"
    printf '%s\n%s\n%s\n' '```' "$excerpt" '```'
  } >> "$LESSONS_FILE" 2>/dev/null || log "could not write $LESSONS_FILE"
}

# The orchestrator, not the agent, decides whether factory work is merged.
# Primary-model work is armed for squash auto-merge once ci-gate passes.
# Fallback-model work is never auto-merged: it gets the owner-review label.
ensure_owner_review_label() {
  gh_run_capture "owner_review_label" gh label create "$OWNER_REVIEW_LABEL" \
    --description "Factory work from a fallback model; owner review required" \
    --color "fbca04" --force >/dev/null 2>&1 || true
}

post_build_marker() { # $1 issue, $2 PR number, $3 head SHA
  local body
  body="$BUILD_MARKER
Built in PR #$2 (head $3); the orchestrator armed squash auto-merge."
  if ! gh_run_capture "build_marker" gh issue comment "$1" --body "$body"; then
    log "could not post build marker on #$1"
    return 1
  fi
}

failing_ci_excerpt() { # $1 PR, $2 issue
  local run_id=""
  if ! gh_run_capture "fix_ci_run" gh run list --branch "factory/issue-$2" --limit 1 \
      --json databaseId --jq '.[0].databaseId // empty'; then
    return 0
  fi
  run_id="$GH_OUT"
  [[ -n "$run_id" ]] || return 0
  if ! gh_run_capture "fix_ci_log" gh run view "$run_id" --log-failed; then
    return 0
  fi
  printf '%s' "$GH_OUT" | python3 "$SCRIPT_DIR/lib/factory.py" tail-lines 200
}

review_verdict_for_sha() { # $1 PR, $2 head SHA
  if ! gh_run_capture "pr_review_comments" gh pr view "$1" --json comments --jq '.comments[].body'; then
    return 0
  fi
  printf '%s\n' "$GH_OUT" | python3 -c '
import sys
marker = "factory:review:" + sys.argv[1] + ":"
verdict = ""
for line in sys.stdin:
    idx = line.find(marker)
    if idx < 0:
        continue
    rest = line[idx + len(marker):].split()
    if rest:
        verdict = rest[0]
print(verdict)
' "$2"
}

# Run the independent reviewer on a green factory PR. The reviewer model must
# come from a different family than the builder model. Disabled by default
# until the reviewer has its own GitHub identity (otherwise it cannot approve
# the PR); enable with FACTORY_REVIEW_ENABLED=1.
run_review_session() { # $1 issue, $2 PR, $3 head SHA, $4 builder model
  local check allowed reviewer reason prompt status=0 verdict body flag
  check="$(python3 "$SCRIPT_DIR/lib/factory.py" review-model "$MODELS_CONFIG" "$4" 2>/dev/null)" || true
  allowed="$(printf '%s' "$check" | cut -f1)"
  reviewer="$(printf '%s' "$check" | cut -f2)"
  reason="$(printf '%s' "$check" | cut -f3)"
  if [[ "$allowed" != "allowed" ]]; then
    log "independent review refused for PR #$2 ($reason)"
    emit_event review_refused pr="$2" issue="$1" reason="$reason" reviewer_model="$reviewer"
    return 1
  fi
  prompt="Review pull request #$2 for issue #$1 at commit $3. Read the diff with read-only tools. Write review-verdict.txt in the current working directory: first line VERDICT: APPROVE or VERDICT: REQUEST_CHANGES, then the review body. Do not modify code. No human is available; the issue body is the spec."
  if ! out="$(run_opencode "factory: review PR #$2" "$reviewer" "reviewer" "$prompt" 2>&1)"; then
    status=$?
    log "review session for PR #$2 failed"
    emit_event review_failed pr="$2" issue="$1" exit_code="$status"
    return 1
  fi
  verdict="$(sed -n 's/^VERDICT:[[:space:]]*//p' "$FACTORY_WORKTREE/review-verdict.txt" 2>/dev/null | head -1 | tr '[:lower:]' '[:upper:]')"
  if [[ -z "$verdict" ]]; then
    log "review session for PR #$2 wrote no verdict"
    emit_event review_failed pr="$2" issue="$1" reason="no-verdict"
    return 1
  fi
  body="$(tail -n +2 "$FACTORY_WORKTREE/review-verdict.txt" 2>/dev/null | head -c 60000)"
  case "$verdict" in
    APPROVE) flag="--approve" ;;
    REQUEST_CHANGES) flag="--request-changes" ;;
    *)
      log "unknown review verdict '$verdict'"
      emit_event review_failed pr="$2" issue="$1" reason="unknown-verdict"
      return 1 ;;
  esac
  if ! gh_run_capture "post_review" gh pr review "$2" "$flag" --body "${body:-Factory reviewer verdict: $verdict}"; then
    log "could not post the review on PR #$2"
    emit_event review_failed pr="$2" issue="$1" reason="post-failed"
    return 1
  fi
  gh_run_capture "review_marker" gh pr comment "$2" --body "factory:review:$3:$verdict" \
    || log "could not record the review marker on PR #$2"
  return 0
}

orchestrate_session_merge() { # $1 kind, $2 issue, $3 PR, $4 model
  local kind="$1" issue="$2" pr="$3" model="$4"
  local sha="" state="" owner="" head_owner="" cross=""
  if [[ -z "$pr" ]]; then
    log "no PR found for #$issue after $kind session; no merge action"
    emit_event session_outcome kind="$kind" issue="$issue" pr="" model="$model" head_sha="" auto_merge="off" reason="no-pr"
    return 1
  fi
  if ! gh_run_capture "merge_pr_view" gh pr view "$pr" --json state,headRefOid,isCrossRepository,headRepositoryOwner; then
    log "could not read PR #$pr after $kind session; no merge action"
    emit_event session_outcome kind="$kind" issue="$issue" pr="$pr" model="$model" head_sha="" auto_merge="off" reason="pr-unavailable"
    return 1
  fi
  read -r state sha cross head_owner < <(printf '%s' "$GH_OUT" | python3 -c '
import json, sys
pr = json.load(sys.stdin)
print(
    pr.get("state") or "OPEN",
    pr.get("headRefOid") or "-",
    str(pr.get("isCrossRepository")).lower(),
    ((pr.get("headRepositoryOwner") or {}).get("login") or "-"),
)
')
  if ! gh_run_capture "merge_repo_owner" gh repo view --json owner --jq .owner.login; then
    emit_event session_outcome kind="$kind" issue="$issue" pr="$pr" model="$model" head_sha="$sha" auto_merge="off" reason="owner-unavailable"
    return 1
  fi
  owner="$GH_OUT"
  if [[ "$cross" == "true" || "$head_owner" != "$owner" ]]; then
    log "PR #$pr is not same-repository; refusing merge"
    emit_event session_outcome kind="$kind" issue="$issue" pr="$pr" model="$model" head_sha="$sha" auto_merge="off" reason="untrusted-pr"
    return 1
  fi
  if [[ "$state" == "MERGED" || "$state" == "CLOSED" ]]; then
    emit_event session_outcome kind="$kind" issue="$issue" pr="$pr" model="$model" head_sha="$sha" auto_merge="off" reason="pr-$(printf '%s' "$state" | tr '[:upper:]' '[:lower:]')"
    return 0
  fi
  # Heavy work and sensitive paths are never merged by the factory.
  local labels="" files="" owner_reason="" meta=""
  if gh_run_capture "merge_pr_meta" gh pr view "$pr" --json labels,files; then
    meta="$(printf '%s' "$GH_OUT" | python3 -c '
import json, sys
data = json.load(sys.stdin)
print(",".join((label or {}).get("name", "") for label in data.get("labels") or []))
for item in data.get("files") or []:
    print((item or {}).get("path", ""))
')"
    labels="$(printf '%s\n' "$meta" | head -1)"
    files="$(printf '%s\n' "$meta" | tail -n +2)"
  else
    log "could not read PR metadata for #$pr; refusing merge"
    emit_event session_outcome kind="$kind" issue="$issue" pr="$pr" model="$model" head_sha="$sha" auto_merge="off" reason="metadata-unavailable"
    return 1
  fi
  owner_reason="$(PYTHONPATH="$SCRIPT_DIR/lib" python3 -c '
import factory, sys
labels = sys.argv[1].split(",") if sys.argv[1] else []
files = sys.argv[2].splitlines() if sys.argv[2] else []
print(factory.owner_review_required(labels, files))
' "$labels" "$files")"
  if [[ -n "$owner_reason" ]]; then
    ensure_owner_review_label
    gh_run_capture "owner_review_label_pr" gh pr edit "$pr" --add-label "$OWNER_REVIEW_LABEL" \
      || log "could not add $OWNER_REVIEW_LABEL to PR #$pr"
    log "PR #$pr requires owner review ($owner_reason); not merging"
    emit_event session_outcome kind="$kind" issue="$issue" pr="$pr" model="$model" head_sha="$sha" auto_merge="off" reason="owner-review-required"
    return 0
  fi
  if [[ "$FACTORY_LAST_RUN_FALLBACK_LEVEL" != "primary" ]]; then
    ensure_owner_review_label
    if ! gh_run_capture "owner_review_label_pr" gh pr edit "$pr" --add-label "$OWNER_REVIEW_LABEL"; then
      log "could not add $OWNER_REVIEW_LABEL to PR #$pr"
    fi
    log "fallback-model work on PR #$pr; not auto-merging (owner review required)"
    emit_event session_outcome kind="$kind" issue="$issue" pr="$pr" model="$model" head_sha="$sha" auto_merge="off" reason="fallback-model"
    return 0
  fi
  if [[ "${FACTORY_REVIEW_ENABLED:-0}" == "1" ]]; then
    local verdict=""
    verdict="$(review_verdict_for_sha "$pr" "$sha")"
    if [[ -z "$verdict" ]]; then
      if ! run_review_session "$issue" "$pr" "$sha" "$model"; then
        emit_event session_outcome kind="$kind" issue="$issue" pr="$pr" model="$model" head_sha="$sha" auto_merge="off" reason="review-not-posted"
        return 0
      fi
      verdict="$(review_verdict_for_sha "$pr" "$sha")"
    fi
    if ! PYTHONPATH="$SCRIPT_DIR/lib" python3 -c 'import factory, sys; raise SystemExit(0 if factory.review_allows_merge(sys.argv[1]) else 1)' "$verdict"; then
      log "review verdict '$verdict' blocks the merge of PR #$pr"
      emit_event session_outcome kind="$kind" issue="$issue" pr="$pr" model="$model" head_sha="$sha" auto_merge="off" reason="review-blocked"
      return 0
    fi
  fi
  if ! gh_run_capture "auto_merge" gh pr merge "$pr" --squash --auto --match-head-commit "$sha"; then
    log "could not arm auto-merge on PR #$pr"
    emit_event session_outcome kind="$kind" issue="$issue" pr="$pr" model="$model" head_sha="$sha" auto_merge="failed" reason="merge-command-failed"
    return 1
  fi
  log "armed squash auto-merge on PR #$pr at $sha"
  emit_event session_outcome kind="$kind" issue="$issue" pr="$pr" model="$model" head_sha="$sha" auto_merge="on" reason="primary-model"
  if [[ "$kind" == "build" ]]; then
    post_build_marker "$issue" "$pr" "$sha" || true
  fi
}

model_for_labels() {
  python3 "$SCRIPT_DIR/lib/factory.py" model-for-labels "$MODELS_CONFIG" "$@"
}

model_for_fix() { # $1 reasons, rest issue labels
  local fix_reasons="$1"; shift
  python3 "$SCRIPT_DIR/lib/factory.py" model-for-fix "$MODELS_CONFIG" "$fix_reasons" "$@"
}

issue_paths() { # $1 issue
  if ! gh_run_capture "issue_paths" gh issue view "$1" --json body --jq .body; then
    return 0
  fi
  printf '%s\n' "$GH_OUT" | grep -oE '(product|projects|dev-ops)/[A-Za-z0-9._/-]+' | sort -u || true
}

# Refuse to start sessions when a configured model or backup does not exist.
# Skipped when the provider list cannot be read (offline or a test stub).
validate_configured_models() {
  local available="" missing=""
  available="$( { opencode models opencode-go 2>/dev/null; opencode models opencode 2>/dev/null; } || true )"
  if [[ -z "$available" ]]; then
    emit_event model_validation_skipped reason="no-model-list"
    return 0
  fi
  if ! missing="$(printf '%s\n' "$available" | python3 "$SCRIPT_DIR/lib/factory.py" validate-model-ids "$MODELS_CONFIG" - 2>&1)"; then
    emit_event model_unavailable missing="$missing"
    die "configured models are unavailable: $missing"
  fi
  emit_event model_validation_ok
}

is_usage_filled() {
  local out="${1,,}"
  local res reason
  res="$(printf '%s' "$out" | python3 "$SCRIPT_DIR/lib/factory.py" is-usage-filled - 2>/dev/null)" || res="false	"
  reason="${res#*$'\t'}"
  res="${res%%$'\t'*}"
  USAGE_FILLED_REASON="${reason:-unknown}"
  if [[ "$res" == "true" ]]; then
    return 0
  fi
  # fallback substring checks
  if [[ "$out" == *"usage limit"* ]]; then USAGE_FILLED_REASON="usage limit"; return 0; fi
  if [[ "$out" == *"limit exceeded"* ]]; then USAGE_FILLED_REASON="limit exceeded"; return 0; fi
  if [[ "$out" == *"rate limit"* ]]; then USAGE_FILLED_REASON="rate limit"; return 0; fi
  if [[ "$out" == *"quota"* && "$out" == *"exceed"* ]]; then USAGE_FILLED_REASON="quota exceeded"; return 0; fi
  if [[ "$out" == *"usage"* && "$out" == *"exceed"* ]]; then USAGE_FILLED_REASON="usage exceeded"; return 0; fi
  # shellcheck disable=SC2034
  USAGE_FILLED_REASON=""
  return 1
}

classify_failure() { # $1 text, $2 exit_code
  printf '%s' "${1:-}" | python3 "$SCRIPT_DIR/lib/factory.py" classify-failure "${2:-1}" - 2>/dev/null || echo exit_nonzero
}

# OpenCode can emit a structured error record while still exiting 0. Treat that
# stream as a failed invocation so fallback and failure telemetry still run.
opencode_status() { # $1 stream text, $2 process status
  local text="$1" status="$2"
  if [[ "$status" -eq 0 ]] && printf '%s' "$text" | python3 "$SCRIPT_DIR/lib/factory.py" stream-error - >/dev/null 2>&1; then
    printf '1'
  else
    printf '%s' "$status"
  fi
}

error_fingerprint() { # $1 text
  printf '%s' "${1:-}" | python3 "$SCRIPT_DIR/lib/factory.py" error-fingerprint - 2>/dev/null || true
}

# prompt version: sha256 prefix of the rendered prompt template before
# issue-specific substitution (issue number replaced by 0).
prompt_version() { # $1 kind, $2 issue/ref number
  local kind="$1" num="$2" src
  case "$kind" in
    plan) src="$(plan_prompt "$num")" ;;
    build) src="$(build_prompt "$num")" ;;
    fix) src="$(fix_prompt "$num" "$num" "reasons" "marker")" ;;
    *) src="" ;;
  esac
  src="$(printf '%s' "$src" | sed "s/#$num/#0/g" 2>/dev/null || printf '%s' "$src")"
  printf '%s' "$src" | sha256sum | cut -c1-12
}

# agent_version: first 12 hex of sha256 of .opencode/agents/<agent>.md
agent_version() { # $1 agent_id
  local agent="$1"
  [[ -z "$agent" ]] && { printf '%s' ""; return; }
  python3 - "$agent" << 'PYEOF' 2>/dev/null || echo unknown
import hashlib, os, sys
agent = sys.argv[1]
path = os.path.join(os.getcwd(), ".opencode", "agents", agent + ".md")
try:
    with open(path, "r", encoding="utf-8") as f:
        data = f.read()
except OSError:
    print("unknown")
    raise SystemExit
print(hashlib.sha256(data.encode("utf-8")).hexdigest()[:12])
PYEOF
}

render_prompt_context() {
  python3 -c '
import json, sys
sys.path.insert(0, sys.argv[1])
import factory
data = json.load(sys.stdin)
print(factory.build_prompt_context(data.get("body", ""), data.get("comments", []), sys.argv[2]))
' "$SCRIPT_DIR/lib" "$(trusted_logins)"
}

prompt_context() { # $1 issue number, optional $2 pr number
  local issue="$1" pr="${2:-}" issue_json pr_json
  if ! gh_run_capture "prompt_context_issue" gh issue view "$issue" --json body,comments; then
    case "${GH_CATEGORY:-}" in auth|permission|rate_limit|transient) INFRA_FAILURE=1 ;; esac
    return 1
  fi
  issue_json="$GH_OUT"
  if [[ -n "$pr" ]]; then
    if ! gh_run_capture "prompt_context_pr" gh pr view "$pr" --json body,comments; then
      case "${GH_CATEGORY:-}" in auth|permission|rate_limit|transient) INFRA_FAILURE=1 ;; esac
      return 1
    fi
    pr_json="$GH_OUT"
  fi
  if ! printf '%s' "$issue_json" | render_prompt_context; then
    return 1
  fi
  if [[ -n "$pr" ]]; then
    printf '\n\n--- PR context ---\n'
    printf '%s' "$pr_json" | render_prompt_context
  fi
}

# prompts (abbreviated here but included)
PLAN_LABELS_FILE="plan-labels.txt"

# Apply the planner's proposed labels from the session worktree. The planner
# cannot edit issues; it writes plan-labels.txt and the orchestrator applies
# only the allowlisted tier/area labels. owner approved is always refused.
apply_plan_labels() { # $1 issue number
  local issue="$1" file="$FACTORY_WORKTREE/$PLAN_LABELS_FILE" kept rejected tmp
  if [[ ! -f "$file" ]]; then
    log "planner wrote no $PLAN_LABELS_FILE for #$issue; no labels applied"
    emit_event plan_labels_missing issue="$issue"
    return 0
  fi
  tmp="$(mktemp)"
  if ! kept="$(python3 "$SCRIPT_DIR/lib/factory.py" filter-plan-labels "$file" 2>"$tmp")"; then
    log "could not read $PLAN_LABELS_FILE for #$issue; no labels applied"
    emit_event plan_labels_invalid issue="$issue"
    rm -f "$file" "$tmp"
    return 0
  fi
  rejected="$(cat "$tmp" 2>/dev/null || true)"
  rm -f "$file" "$tmp"
  if [[ -n "$rejected" ]]; then
    log "refusing planner labels for #$issue: $rejected"
    emit_event plan_labels_rejected issue="$issue" labels="$rejected"
  fi
  if [[ -z "$kept" ]]; then
    log "no allowlisted planner labels for #$issue"
    return 0
  fi
  if ! gh_run_capture "apply_plan_labels" gh issue edit "$issue" --add-label "$kept"; then
    log "could not apply planner labels to #$issue: $kept"
    emit_event plan_labels_failed issue="$issue" labels="$kept"
    return 1
  fi
  log "applied planner labels to #$issue: $kept"
  emit_event plan_labels_applied issue="$issue" labels="$kept"
}

check_hint() { # $1 optional comma-separated area labels
  local raw="${1:-}" area
  local -a areas=() hints=()
  if [[ -n "$raw" ]]; then
    IFS=, read -ra areas <<< "$raw"
  fi
  for area in "${areas[@]}"; do
    case "$area" in
      backend|frontend|sidecar) hints+=("bash dev-ops/scripts/check.sh $area") ;;
      dev-ops) hints+=("bash dev-ops/factory/validate.sh") ;;
    esac
  done
  [[ ${#hints[@]} -gt 0 ]] || hints=("bash dev-ops/scripts/check.sh all")
  printf '%s' "${hints[*]}"
}

prompt_skills() { # $1 role, $2 optional comma-separated area labels
  local role="$1" raw="${2:-}"
  local -a areas=()
  if [[ -n "$raw" ]]; then
    IFS=, read -ra areas <<< "$raw"
  fi
  python3 "$SCRIPT_DIR/lib/factory.py" role-skills "$role" "${areas[@]}"
}

prompt_labels() {
  python3 - "$MODELS_CONFIG" <<'LABELPY'
import sys, yaml
with open(sys.argv[1], encoding="utf-8") as f:
    cfg = yaml.safe_load(f) or {}
labels = [name for name in (cfg.get("labels") or {}) if name not in ("default", "plan-task")]
print(", ".join(labels + ["backend", "frontend", "dev-ops"]))
LABELPY
}

plan_prompt() { # $1 issue number
  cat << EOF
You are the planning agent of this software factory. Turn GitHub issue #$1
into a planned, categorized issue.

1. The issue body and trusted-author comments are already supplied in the prompt; do not fetch comments yourself.
2. Post one comment with a concrete, minimal implementation plan. The comment
   body must start with this exact marker line:

$PLAN_MARKER

3. Categorize the issue by writing labels, one per line, to
   $PLAN_LABELS_FILE in the current working directory. Do not run
   gh issue edit: the orchestrator applies the labels. Allowed labels:
   heavy-build-task, standard-build-task, light-build-task, trivial-task,
   backend, frontend, dev-ops. Never write "$APPROVED_LABEL" - only the
   repository owner applies it, and the orchestrator refuses it.

- Skills: $(prompt_skills plan)

Do not modify any code or files. Use the skills listed in the Skills section
of .opencode/agents/planner.md; there is no user to ask, so put open
questions in the plan and label the issue needs-info.

EOF
}

build_prompt() { # $1 issue number, $2 area labels, $3 model, $4 tier
  local area_labels="${2:-}" model_name="${3:-}" tier_label="${4:-}"
  cat << EOF
You are the builder agent of this software factory. Implement GitHub issue #$1
and take it to a reviewed, ready-for-review pull request. Follow
.opencode/agents/builder.md for the workflow, rules and skills.

Parameters:
- Issue: #$1
- Build marker for the issue comment: $BUILD_MARKER
- Allowed labels: $(prompt_labels)
- Skills: $(prompt_skills build "$area_labels")
- Local checks before the PR: $(check_hint "$area_labels")
- In the PR body include: Model: $model_name
- In the PR body include: Tier: $tier_label

You do not merge: the orchestrator decides after this session.
Mark the PR ready with gh pr ready once every required check passes.
No human is available. Where a skill says to ask the user, follow the
factory default in this prompt. If no default exists, post the question as an
issue comment, apply needs-info, and stop.
Report the PR number, head SHA and final check status.
EOF
}

fix_prompt() { # $1 PR number, $2 issue number, $3 reasons, $4 marker, $5 CI excerpt
  cat << EOF
You are the fix agent of this software factory. PR #$1 (issue #$2, branch
factory/issue-$2) is open but blocked from merge. Make it mergeable by
following .opencode/agents/fixer.md.

Parameters:
- PR: #$1
- Issue: #$2
- Blocking reasons reported by GitHub: $3
- Completion marker for your PR comment: $4
- Skills: $(prompt_skills fix)

Failing CI log excerpt (at most the last 200 lines):
$5

Do not merge: the orchestrator decides after this session.
No human is available. Where a skill says to ask the user, follow the
factory default in this prompt. If no default exists, post the question as an
issue comment, apply needs-info, and stop.
EOF
}

normalize_model() {
  local m="$1"
  [[ -z "$m" ]] && { printf '%s' "$m"; return; }
  case "${m%%#*}" in
    opencode-go/beam-free)
      m="opencode-go/beam-free#high"
      ;;
  esac
  printf '%s' "$m"
}

# Sandboxing is the default. A missing runtime is a hard failure: the tick must
# never silently execute an untrusted prompt on the host.
require_sandbox() {
  [[ "$FACTORY_CONTAINER_MODE" == "1" ]] || return 0
  if ! command -v "${FACTORY_SANDBOX_RUNTIME:-bwrap}" >/dev/null 2>&1; then
    emit_event sandbox_unavailable reason="runtime-missing" runtime="${FACTORY_SANDBOX_RUNTIME:-bwrap}"
    log "sandbox unavailable: ${FACTORY_SANDBOX_RUNTIME:-bwrap} not found; refusing to run session on host"
    return 1
  fi
  return 0
}

stop_egress_proxy() {
  local pid=""
  if [[ -f "$EGRESS_PROXY_PID_FILE" ]]; then
    pid="$(cat "$EGRESS_PROXY_PID_FILE" 2>/dev/null || true)"
  fi
  # Only kill a process that is still our proxy; a reused PID must be left alone.
  if [[ -n "$pid" ]] && grep -qa 'egress_proxy.py' "/proc/$pid/cmdline" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
    if kill -0 "$pid" 2>/dev/null; then kill -9 "$pid" 2>/dev/null || true; fi
    wait "$pid" 2>/dev/null || true
  fi
  rm -f "$EGRESS_PROXY_PID_FILE" "$EGRESS_PROXY_PORT_FILE" 2>/dev/null || true
}

# Start the allowlisting proxy on host loopback. Prints its URL on stdout once
# the port file is written, so callers can inject proxy env vars into the
# sandbox. The caller must call stop_egress_proxy when the session ends.
start_egress_proxy() {
  local pid port url
  mkdir -p "$FACTORY_SESSION_LOG_DIR" 2>/dev/null || true
  : > "$EGRESS_PROXY_PORT_FILE" 2>/dev/null || true
  (umask 077; : > "$EGRESS_PROXY_LOG_FILE") 2>/dev/null || true
  python3 "$SCRIPT_DIR/lib/egress_proxy.py" \
    --host 127.0.0.1 --port "$FACTORY_EGRESS_PROXY_PORT" \
    --port-file "$EGRESS_PROXY_PORT_FILE" \
    ${FACTORY_EGRESS_ALLOWLIST:+--allowlist "$FACTORY_EGRESS_ALLOWLIST"} \
    ${FACTORY_OPENCODE_ENDPOINT_HOSTS:+--extra-hosts "$FACTORY_OPENCODE_ENDPOINT_HOSTS"} \
    >>"$EGRESS_PROXY_LOG_FILE" 2>&1 9>&- &
  pid=$!
  printf '%s\n' "$pid" > "$EGRESS_PROXY_PID_FILE"
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    [[ -s "$EGRESS_PROXY_PORT_FILE" ]] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  port="$(cat "$EGRESS_PROXY_PORT_FILE" 2>/dev/null || true)"
  if [[ -z "$port" ]]; then
    stop_egress_proxy
    return 1
  fi
  url="http://127.0.0.1:$port"
  printf '%s\n' "$url"
}

run_opencode() {
  local model
  model="$(normalize_model "$2")"

  if [[ "$FACTORY_SESSION_RUNTIME" == "docker" ]]; then
    local prompt_b64
    prompt_b64="$(printf '%s' "$4" | base64 | tr -d '\n')"
    local runner="$SCRIPT_DIR/docker/run-worker.sh"
    if [[ ! -x "$runner" ]] && command -v factory-run-worker >/dev/null 2>&1; then
      runner="$(command -v factory-run-worker)"
    fi
    [[ -x "$runner" ]] || { log "docker worker runner not found: $runner"; return 127; }
    emit_event container_mode reason="docker-worker" image="$FACTORY_WORKER_IMAGE"
    local rc=0
    FACTORY_REPO="$FACTORY_REPO" \
    FACTORY_KIND="${FACTORY_CURRENT_KIND:-unknown}" \
    FACTORY_REF="${FACTORY_CURRENT_REF:-unknown}" \
    FACTORY_PROMPT_B64="$prompt_b64" \
    FACTORY_MODEL="$model" \
    FACTORY_AGENT="${3:-}" \
    FACTORY_TITLE="$1" \
    FACTORY_SESSION_TIMEOUT="$FACTORY_SESSION_TIMEOUT" \
    FACTORY_WORKER_IMAGE="$FACTORY_WORKER_IMAGE" \
    FACTORY_DOCKER_NETWORK="$FACTORY_DOCKER_NETWORK" \
    FACTORY_WORKER_ENV_PASSTHROUGH="$FACTORY_WORKER_ENV_PASSTHROUGH" \
    "$runner"
    rc=$?
    return $rc
  fi

  local sandbox=()
  local proxy_url=""
  if [[ "$FACTORY_CONTAINER_MODE" == "1" ]]; then
    if ! require_sandbox; then
      return 127
    fi
    local runtime="${FACTORY_SANDBOX_RUNTIME:-bwrap}"
    local sandbox_home="/tmp/factory-sandbox-home"
    local opencode_config_dir="${FACTORY_OPENCODE_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/opencode}"
    # Disposable home: never expose the host $HOME (~/.ssh, ~/.config/gh,
    # OpenCode auth). Only the worktree and session log dir are writable.
    # Docker sockets are masked even though the root bind is read-only.
    sandbox=(
      "$runtime" --die-with-parent --cap-drop ALL --proc /proc --dev /dev
      --unshare-pid --unshare-ipc --unshare-uts
      --ro-bind / /
      --ro-bind /dev/null /run/docker.sock
      --size 67108864 --tmpfs /tmp
      --dir "$sandbox_home"
      --bind "$FACTORY_WORKTREE" "$FACTORY_WORKTREE"
      --setenv HOME "$sandbox_home"
      --setenv XDG_CONFIG_HOME "$sandbox_home/.config"
      --chdir "$FACTORY_WORKTREE"
    )
    # On hosts where /var/run is a real directory rather than a symlink to
    # /run, mask that path too. bwrap cannot create a bind target through a
    # symlinked parent, so adding it unconditionally would break the sandbox.
    if [[ -d /var/run && ! -L /var/run ]]; then
      sandbox+=(--ro-bind /dev/null /var/run/docker.sock)
    fi
    if [[ -d "$opencode_config_dir" ]]; then
      sandbox+=(--ro-bind "$opencode_config_dir" "$sandbox_home/.config/opencode")
    fi
    sandbox+=(--bind "$FACTORY_SESSION_LOG_DIR" "$FACTORY_SESSION_LOG_DIR")
    if ! proxy_url="$(start_egress_proxy)"; then
      emit_event sandbox_unavailable reason="egress-proxy-unavailable" runtime="$runtime"
      log "sandbox unavailable: could not start egress proxy; refusing to run session"
      return 127
    fi
    emit_event container_mode reason="sandbox" runtime="$runtime" egress_allowlist=1 \
      home_isolated=1 docker_socket_masked=1
  else
    emit_event container_mode reason="host-explicit"
  fi
  local prompt_file
  mkdir -p "$FACTORY_SESSION_LOG_DIR" 2>/dev/null || true
  prompt_file="$(mktemp "$FACTORY_SESSION_LOG_DIR/factory-prompt-XXXXXX.txt" 2>/dev/null || mktemp /tmp/opencode/factory-prompt-XXXXXX.txt 2>/dev/null || echo "$FACTORY_SESSION_LOG_DIR/factory-prompt-$$.txt")"
  (umask 077; printf '%s' "$4" > "$prompt_file")
  chmod 600 "$prompt_file" 2>/dev/null || true
  local args=(run --auto --title "$1" --format json --file "$prompt_file" "Follow the attached factory prompt.")
  [[ -n "$model" ]] && args+=(--model "$model")
  [[ -n "$3" ]] && args+=(--agent "$3")
  # GH_TOKEN/GITHUB_TOKEN (short-lived App installation token from I-006) and
  # model credentials are inherited from the parent environment. Only the
  # proxy variables are injected explicitly; NO_PROXY is cleared so every
  # destination is checked by the allowlist.
  local env_args=()
  if [[ -n "$proxy_url" ]]; then
    env_args=(env "HTTPS_PROXY=$proxy_url" "HTTP_PROXY=$proxy_url" "ALL_PROXY=$proxy_url"
      "https_proxy=$proxy_url" "http_proxy=$proxy_url" "all_proxy=$proxy_url"
      NO_PROXY= no_proxy=)
  fi
  local rc=0
  if [[ "$FACTORY_SESSION_TIMEOUT" =~ ^[0-9]+$ ]] && [[ "$FACTORY_SESSION_TIMEOUT" -gt 0 ]]; then
    timeout --signal=TERM --kill-after=30 "$FACTORY_SESSION_TIMEOUT" "${env_args[@]}" "${sandbox[@]}" opencode "${args[@]}" 9>&-
    rc=$?
  else
    "${env_args[@]}" "${sandbox[@]}" opencode "${args[@]}" 9>&-
    rc=$?
  fi
  stop_egress_proxy
  rm -f "$prompt_file" 2>/dev/null || true
  return $rc
}

finalize_session_log() { # path, success(0/1)
  local path="$1" success="$2"
  [[ -z "$path" || "$path" == "/dev/null" ]] || [[ ! -f "$path" ]] && return 0
  chmod 600 "$path" 2>/dev/null || true
  case "$FACTORY_PRESERVE_SESSION_LOGS" in
    always) return 0 ;;
    never) rm -f "$path" 2>/dev/null || true; return 0 ;;
    on-failure)
      if [[ "$success" == "1" ]]; then rm -f "$path" 2>/dev/null || true; fi
      ;;
  esac
}

emit_tool_calls() { # $1 run_id, $2 stream_text
  local run_id="$1" text="$2"
  local tool status duration_ms skill_name
  [[ -z "$text" ]] && return 0
  while IFS=$'\t' read -r tool status duration_ms skill_name; do
    [[ -z "$tool" ]] && continue
    local -a extra=(run_id="$run_id" tool="$tool" status="${status:-unknown}")
    [[ -n "$duration_ms" && "$duration_ms" != "None" && "$duration_ms" != "" ]] && extra+=(duration_ms="$duration_ms")
    [[ -n "$skill_name" && "$skill_name" != "None" && "$skill_name" != "" ]] && extra+=(skill_name="$skill_name")
    emit_event agent.tool.called "${extra[@]}"
  done < <(printf '%s\n' "$text" | PYTHONPATH="$SCRIPT_DIR/lib" python3 -c '
import sys, json
sys.path.insert(0, sys.argv[1])
import factory
for c in factory.parse_tool_calls(sys.stdin.read()):
    d = c.get("duration_ms")
    print("\t".join([str(c.get("tool","")), str(c.get("status","")), "" if d is None else str(d), str(c.get("skill_name","") or "")]))
' "$SCRIPT_DIR/lib" 2>/dev/null || true)
}

record_token_refresh_failure() {
  local kind="$1" ref="$2" run_id="$3" model="$4" trace_id="$5"
  local issue_id="$6" pr_number="$7" fallback_level="$8"
  local duration_ms=$(( $(date +%s%3N) - FACTORY_LAST_RUN_START_MS ))
  local agent=""
  case "$kind" in
    plan) agent="planner" ;;
    build) agent="builder" ;;
    fix) agent="fixer" ;;
  esac
  emit_event agent.run.failed run_id="$run_id" attempt=1 fallback_level="$fallback_level" \
    kind="$kind" agent_id="$agent" model="$model" issue_id="$issue_id" pr_number="$pr_number" session_id="" \
    trace_id="$trace_id" exit_code=1 duration_ms="$duration_ms" outcome="failed" failure_reason="auth"
  log "could not refresh GitHub App token for $kind session #$ref"
  case "$kind" in
    plan) RUNS_PLAN_FAILED=$((RUNS_PLAN_FAILED + 1)) ;;
    build) RUNS_BUILD_FAILED=$((RUNS_BUILD_FAILED + 1)) ;;
    fix) RUNS_FIX_FAILED=$((RUNS_FIX_FAILED + 1)) ;;
  esac
}

# Seconds left before the next tick. FACTORY_NOW and FACTORY_TICK_START_AT
# allow deterministic fake-clock tests; production uses the wall clock.
tick_seconds_remaining() {
  local now="${FACTORY_NOW:-$(date +%s)}"
  printf '%s\n' $(( TICK_STARTED_AT + FACTORY_TICK_INTERVAL - now ))
}

# Whether enough of the tick remains to start a backup/free fallback session.
fallback_time_available() {
  [[ "$(tick_seconds_remaining)" -ge "$FACTORY_FALLBACK_TIME_BUDGET" ]]
}

# start_session # $1 kind, $2 issue_id, $3 pr_number, $4 title, $5 model, $6 backup_model, $7 prompt, $8 tier_label, $9 area_labels
#
# Emits v2 agent.run.* lifecycle events. Each opencode invocation is a distinct
# run (new run_id) and reports its own session_id. Raw session output never
# enters an event; only the tail is kept in the local session log.
start_session() { # $1 kind, $2 issue_id, $3 pr_number, $4 title, $5 model, $6 backup_model, $7 prompt, $8 tier_label, $9 area_labels
  local kind="$1" issue_id="$2" pr_number="$3" title="$4" model="$5" backup="$6" prompt="$7"
  # Fail before any session is started when the mandatory sandbox is missing.
  # Docker runtime isolates sessions in disposable worker containers instead.
  if [[ "$FACTORY_SESSION_RUNTIME" != "docker" ]] && ! require_sandbox; then
    return 1
  fi
  if [[ "$FACTORY_SESSION_RUNTIME" == "docker" ]] && ! command -v docker >/dev/null 2>&1; then
    log "docker session runtime requested but docker is unavailable"
    return 1
  fi
  export FACTORY_CURRENT_KIND="$kind"
  export FACTORY_CURRENT_REF="${issue_id:-$pr_number}"
  local tier_label="${8:-default}" area_labels="${9:-}"
  local ref="${issue_id:-$pr_number}"
  local agent=""
  case "$kind" in
    plan) agent="planner" ;;
    build) agent="builder" ;;
    fix) agent="fixer" ;;
  esac
  local session_start_ms duration
  session_start_ms="$(date +%s%3N)"
  FACTORY_LAST_RUN_START_MS="$session_start_ms"
  FACTORY_LAST_RUN_STREAM=""
  local logfile="/dev/null"
  if [[ "$FACTORY_LOG_SESSION_OUTPUT" != "metadata" ]]; then
    logfile="$FACTORY_SESSION_LOG_DIR/factory-${kind}-${ref}.log"
    (umask 077; : > "$logfile")
    chmod 600 "$logfile" 2>/dev/null || true
  fi
  local run_id attempt=1 fallback_level="primary" trace_id
  FACTORY_LAST_RUN_FALLBACK_LEVEL="primary"
  run_id="$(python3 -c 'import uuid;print(uuid.uuid4())' 2>/dev/null || echo "${TICK_ID}-${kind}-${ref}")"
  trace_id="$FACTORY_TRACE_ID"
  local agent_ver
  agent_ver="$(agent_version "$agent")"
  local pv
  pv="$(prompt_version "$kind" "$ref")"
  log "starting $kind session for #$ref (model: ${model:-opencode default}, agent: ${agent:-default}, run: $run_id)"

  # Emit agent.run.started for this invocation.
  emit_event agent.run.started run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
    kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
    model="${model:-}" issue_id="${issue_id:-}" pr_number="${pr_number:-}" session_id="" \
    trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
    backup_model="${backup:-}"

  local out status=0
  # Refresh in the parent shell so both the agent and later tick operations
  # receive a token that is valid for the full session timeout.
  if ! mint_factory_github_token; then
    record_token_refresh_failure "$kind" "$ref" "$run_id" "$model" "$trace_id" "$issue_id" "$pr_number" "primary"
    FACTORY_LAST_FAILURE_REASON=auth; FACTORY_LAST_FAILURE_OUTPUT=""
    finalize_session_log "$logfile" 0
    return 1
  fi
  set +e
  set -o pipefail
  out="$(run_opencode "$title" "$model" "$agent" "$prompt" 2>&1 | tee "$logfile")"
  status=$?
  set +o pipefail
  set -e
  status="$(opencode_status "$out" "$status")"
  FACTORY_LAST_RUN_STREAM="$out"

  # Parse session_id and usage/cost from the captured stream before the log
  # is deleted (Part B). Never put raw output into an event.
  local session_id
  session_id="$(printf '%s\n' "$out" | python3 "$SCRIPT_DIR/lib/factory.py" session-id - 2>/dev/null | head -1)"
  # Extract typed usage fields as shell assignments; missing fields are simply
  # omitted, never a crash. PYTHONPATH makes `import factory` resolve.
  eval "$(printf '%s\n' "$out" | PYTHONPATH="$SCRIPT_DIR/lib" python3 -c 'import sys,factory
text = sys.stdin.read()
d = factory.parse_opencode_stream(text) if text else {}
for k in ("steps", "input_tokens", "output_tokens", "reasoning_tokens",
          "cache_read_tokens", "cache_write_tokens", "tool_calls", "tool_errors",
          "files_changed", "cost_usd"):
    if k in d:
        print(f"{k}={d[k]!r}")
' 2>/dev/null || true)"
  # shellcheck disable=SC1007
  local duration= steps= input_tokens= output_tokens= reasoning_tokens= \
    cache_read_tokens= cache_write_tokens= cost= tool_calls= tool_errors= files_changed=
  duration=$(( $(date +%s%3N) - session_start_ms ))
  emit_tool_calls "$run_id" "$out"
  if [[ -z "$files_changed" ]]; then
    files_changed="$(git diff --name-only 2>/dev/null | wc -l | tr -d ' ')" || files_changed=""
    [[ "$files_changed" == "0" ]] && files_changed=""
  fi

  if [[ $status -eq 0 ]]; then
    printf '%s\n' "$out"
    if [[ "$kind" == "fix" ]]; then
      emit_event agent.run.completed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
        kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
        model="${model:-}" issue_id="${issue_id:-}" pr_number="${pr_number:-}" session_id="${session_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
        exit_code=0 duration_ms="$duration" outcome="ok" \
        ${steps:+steps=$steps} ${input_tokens:+input_tokens=$input_tokens} \
        ${output_tokens:+output_tokens=$output_tokens} ${reasoning_tokens:+reasoning_tokens=$reasoning_tokens} \
        ${cache_read_tokens:+cache_read_tokens=$cache_read_tokens} ${cache_write_tokens:+cache_write_tokens=$cache_write_tokens} \
        ${cost:+cost_usd=$cost} ${tool_calls:+tool_calls=$tool_calls} ${tool_errors:+tool_errors=$tool_errors} ${files_changed:+files_changed=$files_changed}
    else
      emit_event agent.run.completed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
        kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
        model="${model:-}" issue_id="${issue_id:-}" pr_number="${pr_number:-}" session_id="${session_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
        exit_code=0 duration_ms="$duration" outcome="ok" \
        ${steps:+steps=$steps} ${input_tokens:+input_tokens=$input_tokens} \
        ${output_tokens:+output_tokens=$output_tokens} ${reasoning_tokens:+reasoning_tokens=$reasoning_tokens} \
        ${cache_read_tokens:+cache_read_tokens=$cache_read_tokens} ${cache_write_tokens:+cache_write_tokens=$cache_write_tokens} \
        ${cost:+cost_usd=$cost} ${tool_calls:+tool_calls=$tool_calls} ${tool_errors:+tool_errors=$tool_errors} ${files_changed:+files_changed=$files_changed}
    fi
    case "$kind" in
      plan) RUNS_PLAN_OK=$((RUNS_PLAN_OK + 1)) ;;
      build) RUNS_BUILD_OK=$((RUNS_BUILD_OK + 1)) ;;
      fix) RUNS_FIX_OK=$((RUNS_FIX_OK + 1)) ;;
    esac
    finalize_session_log "$logfile" 1
    return 0
  fi

  # Failure path. Classify without raw output.
  printf '%s\n' "$out" >&2
  local failure_reason error_fp
  failure_reason="$(classify_failure "$out" "$status")" || failure_reason="exit_nonzero"
  error_fp="$(error_fingerprint "$out" 2>/dev/null || true)"

  if is_usage_filled "$out"; then
    log "session for #$ref failed: usage/quota appears filled (on-usage-filled=$ON_USAGE_FILLED)"
    duration=$(( $(date +%s%3N) - session_start_ms ))
    if [[ "$kind" == "fix" ]]; then
      emit_event agent.run.failed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
        kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
        model="${model:-}" issue_id="${issue_id:-}" pr_number="${pr_number:-}" session_id="${session_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
        exit_code="$status" duration_ms="$duration" outcome="failed" \
        failure_reason="$failure_reason" "${error_fp:+error_fingerprint=$error_fp}" ${files_changed:+files_changed=$files_changed}
    else
      emit_event agent.run.failed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
        kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
        model="${model:-}" issue_id="${issue_id:-}" pr_number="${pr_number:-}" session_id="${session_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
        exit_code="$status" duration_ms="$duration" outcome="failed" \
        failure_reason="$failure_reason" "${error_fp:+error_fingerprint=$error_fp}" ${files_changed:+files_changed=$files_changed}
    fi
    case "$kind" in
      plan) RUNS_PLAN_FAILED=$((RUNS_PLAN_FAILED + 1)) ;;
      build) RUNS_BUILD_FAILED=$((RUNS_BUILD_FAILED + 1)) ;;
      fix) RUNS_FIX_FAILED=$((RUNS_FIX_FAILED + 1)) ;;
    esac
    case "$ON_USAGE_FILLED" in
      backup)
        if ! fallback_time_available; then
          log "skipping backup model for #$ref: less than $FACTORY_FALLBACK_TIME_BUDGET seconds remain before the next tick"
          emit_event fallback_skipped kind="$kind" issue_id="${issue_id:-}" pr_number="${pr_number:-}" level="backup" reason="tick_time_budget" remaining_seconds="$(tick_seconds_remaining)"
        elif [[ -n "$backup" && "$backup" != "$model" ]]; then
          local bout bstatus=0
          log "retrying #$ref with backup model: $backup"
          fallback_level="backup"
          FACTORY_LAST_RUN_FALLBACK_LEVEL="$fallback_level"
          run_id="$(python3 -c 'import uuid;print(uuid.uuid4())' 2>/dev/null || echo "${TICK_ID}-${kind}-${ref}-backup")"
          agent_ver="$(agent_version "$agent")"
          pv="$(prompt_version "$kind" "$ref")"
          # started event for the backup invocation
          if [[ "$kind" == "fix" ]]; then
            emit_event agent.run.started run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
              kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
              model="$backup" pr_number="$ref" session_id="" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
              backup_model="${backup:-}"
          else
            emit_event agent.run.started run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
              kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
              model="$backup" issue="$ref" session_id="" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
              backup_model="${backup:-}"
          fi
          # Refresh in the parent before the backup invocation as well.
          if ! mint_factory_github_token; then
            record_token_refresh_failure "$kind" "$ref" "$run_id" "$backup" "$trace_id" "$issue_id" "$pr_number" "backup"
            FACTORY_LAST_FAILURE_REASON=auth; FACTORY_LAST_FAILURE_OUTPUT=""
            finalize_session_log "$logfile" 0
            return 1
          fi
          set +e
          set -o pipefail
          bout="$(run_opencode "$title (backup)" "$backup" "$agent" "$prompt" 2>&1 | tee -a "$logfile")"
          bstatus=$?
          set +o pipefail
          set -e
          bstatus="$(opencode_status "$bout" "$bstatus")"
          FACTORY_LAST_RUN_STREAM="$bout"
          printf '%s\n' "$bout" >&2
          emit_tool_calls "$run_id" "$bout"
          if [[ $bstatus -eq 0 ]]; then
            duration=$(( $(date +%s%3N) - session_start_ms ))
            local bs_id
            bs_id="$(printf '%s\n' "$bout" | python3 "$SCRIPT_DIR/lib/factory.py" session-id - 2>/dev/null | head -1)"
            if [[ "$kind" == "fix" ]]; then
              emit_event agent.run.completed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
                kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
                model="$backup" pr_number="$ref" session_id="${bs_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
                exit_code=0 duration_ms="$duration" outcome="ok"
            else
              emit_event agent.run.completed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
                kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
                model="$backup" issue="$ref" session_id="${bs_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
                exit_code=0 duration_ms="$duration" outcome="ok"
            fi
            case "$kind" in
              plan) RUNS_PLAN_OK=$((RUNS_PLAN_OK + 1)) ;;
              build) RUNS_BUILD_OK=$((RUNS_BUILD_OK + 1)) ;;
              fix) RUNS_FIX_OK=$((RUNS_FIX_OK + 1)) ;;
            esac
            finalize_session_log "$logfile" 1
            return 0
          fi
          if ! is_usage_filled "$bout"; then
            duration=$(( $(date +%s%3N) - session_start_ms ))
            local bs_id2 bfail_reason bfp
            bs_id2="$(printf '%s\n' "$bout" | python3 "$SCRIPT_DIR/lib/factory.py" session-id - 2>/dev/null | head -1)"
            bfail_reason="$(classify_failure "$bout" "$bstatus")" || bfail_reason="exit_nonzero"
            bfp="$(error_fingerprint "$bout" 2>/dev/null || true)"
            if [[ "$kind" == "fix" ]]; then
              emit_event agent.run.failed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
                kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
                model="$backup" pr_number="$ref" session_id="${bs_id2:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
                exit_code="$bstatus" duration_ms="$duration" outcome="failed" \
                failure_reason="$bfail_reason" "${bfp:+error_fingerprint=$bfp}"
            else
              emit_event agent.run.failed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
                kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
                model="$backup" issue="$ref" session_id="${bs_id2:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
                exit_code="$bstatus" duration_ms="$duration" outcome="failed" \
                failure_reason="$bfail_reason" "${bfp:+error_fingerprint=$bfp}"
            fi
            case "$kind" in
              plan) RUNS_PLAN_FAILED=$((RUNS_PLAN_FAILED + 1)) ;;
              build) RUNS_BUILD_FAILED=$((RUNS_BUILD_FAILED + 1)) ;;
              fix) RUNS_FIX_FAILED=$((RUNS_FIX_FAILED + 1)) ;;
            esac
            FACTORY_LAST_FAILURE_REASON="$bfail_reason"; FACTORY_LAST_FAILURE_OUTPUT="$bout"
            finalize_session_log "$logfile" 0
            return "$bstatus"
          fi
          log "backup model for #$ref also hit usage/quota limit"
          if [[ "$kind" == "fix" ]]; then
            emit_event agent.run.failed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
              kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
              model="$backup" pr_number="$ref" session_id="${session_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
              exit_code="$bstatus" duration_ms="$(( $(date +%s%3N) - session_start_ms ))" outcome="failed" \
              failure_reason="usage_filled"
          else
            emit_event agent.run.failed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
              kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
              model="$backup" issue="$ref" session_id="${session_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
              exit_code="$bstatus" duration_ms="$(( $(date +%s%3N) - session_start_ms ))" outcome="failed" \
              failure_reason="usage_filled"
          fi
          case "$kind" in
            plan) RUNS_PLAN_FAILED=$((RUNS_PLAN_FAILED + 1)) ;;
            build) RUNS_BUILD_FAILED=$((RUNS_BUILD_FAILED + 1)) ;;
            fix) RUNS_FIX_FAILED=$((RUNS_FIX_FAILED + 1)) ;;
          esac
        fi
        if ! fallback_time_available; then
          log "skipping free model for #$ref: less than $FACTORY_FALLBACK_TIME_BUDGET seconds remain before the next tick"
          emit_event fallback_skipped kind="$kind" issue_id="${issue_id:-}" pr_number="${pr_number:-}" level="free" reason="tick_time_budget" remaining_seconds="$(tick_seconds_remaining)"
        elif [[ "$model" != "$FREE_MODEL" && "$backup" != "$FREE_MODEL" ]]; then
          log "retrying #$ref with free model: $FREE_MODEL"
          fallback_level="free"
          FACTORY_LAST_RUN_FALLBACK_LEVEL="$fallback_level"
          run_id="$(python3 -c 'import uuid;print(uuid.uuid4())' 2>/dev/null || echo "${TICK_ID}-${kind}-${ref}-free")"
          agent_ver="$(agent_version "$agent")"
          pv="$(prompt_version "$kind" "$ref")"
          if [[ "$kind" == "fix" ]]; then
            emit_event agent.run.started run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
              kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
              model="$FREE_MODEL" pr_number="$ref" session_id="" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
              backup_model="${backup:-}"
          else
            emit_event agent.run.started run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
              kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
              model="$FREE_MODEL" issue="$ref" session_id="" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
              backup_model="${backup:-}"
          fi
          # Refresh in the parent before the last-resort invocation.
          if ! mint_factory_github_token; then
            record_token_refresh_failure "$kind" "$ref" "$run_id" "$FREE_MODEL" "$trace_id" "$issue_id" "$pr_number" "free"
            FACTORY_LAST_FAILURE_REASON=auth; FACTORY_LAST_FAILURE_OUTPUT=""
            finalize_session_log "$logfile" 0
            return 1
          fi
          set +e
          set -o pipefail
          local fout fstatus=0
          fout="$(run_opencode "$title (free)" "$FREE_MODEL" "$agent" "$prompt" 2>&1 | tee -a "$logfile")"
          fstatus=$?
          set +o pipefail
          set -e
          fstatus="$(opencode_status "$fout" "$fstatus")"
          FACTORY_LAST_RUN_STREAM="$fout"
          printf '%s\n' "$fout"
          emit_tool_calls "$run_id" "$fout"
          if [[ $fstatus -eq 0 ]]; then
            duration=$(( $(date +%s%3N) - session_start_ms ))
            local fs_id
            fs_id="$(printf '%s\n' "$fout" | python3 "$SCRIPT_DIR/lib/factory.py" session-id - 2>/dev/null | head -1)"
            if [[ "$kind" == "fix" ]]; then
              emit_event agent.run.completed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
                kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
                model="$FREE_MODEL" pr_number="$ref" session_id="${fs_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
                exit_code=0 duration_ms="$duration" outcome="ok"
            else
              emit_event agent.run.completed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
                kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
                model="$FREE_MODEL" issue="$ref" session_id="${fs_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
                exit_code=0 duration_ms="$duration" outcome="ok"
            fi
            case "$kind" in
              plan) RUNS_PLAN_OK=$((RUNS_PLAN_OK + 1)) ;;
              build) RUNS_BUILD_OK=$((RUNS_BUILD_OK + 1)) ;;
              fix) RUNS_FIX_OK=$((RUNS_FIX_OK + 1)) ;;
            esac
            finalize_session_log "$logfile" 1
            return 0
          fi
          duration=$(( $(date +%s%3N) - session_start_ms ))
          local fs_id2 ffail_reason ffp
          fs_id2="$(printf '%s\n' "$fout" | python3 "$SCRIPT_DIR/lib/factory.py" session-id - 2>/dev/null | head -1)"
          ffail_reason="$(classify_failure "$fout" "$fstatus")" || ffail_reason="exit_nonzero"
          ffp="$(error_fingerprint "$fout" 2>/dev/null || true)"
          if [[ "$kind" == "fix" ]]; then
            emit_event agent.run.failed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
              kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
              model="$FREE_MODEL" pr_number="$ref" session_id="${fs_id2:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
              exit_code="$fstatus" duration_ms="$duration" outcome="failed" \
              failure_reason="$ffail_reason" "${ffp:+error_fingerprint=$ffp}"
          else
            emit_event agent.run.failed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
              kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
              model="$FREE_MODEL" issue="$ref" session_id="${fs_id2:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
              exit_code="$fstatus" duration_ms="$duration" outcome="failed" \
              failure_reason="$ffail_reason" "${ffp:+error_fingerprint=$ffp}"
          fi
          case "$kind" in
            plan) RUNS_PLAN_FAILED=$((RUNS_PLAN_FAILED + 1)) ;;
            build) RUNS_BUILD_FAILED=$((RUNS_BUILD_FAILED + 1)) ;;
            fix) RUNS_FIX_FAILED=$((RUNS_FIX_FAILED + 1)) ;;
          esac
          FACTORY_LAST_FAILURE_REASON="$ffail_reason"; FACTORY_LAST_FAILURE_OUTPUT="$fout"
          finalize_session_log "$logfile" 0
          return "$fstatus"
        fi
        log "no distinct free model configured for #$ref; failing"
        duration=$(( $(date +%s%3N) - session_start_ms ))
        if [[ "$kind" == "fix" ]]; then
          emit_event agent.run.failed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
            kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
            model="${model:-}" issue_id="${issue_id:-}" pr_number="${pr_number:-}" session_id="${session_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
            exit_code="$status" duration_ms="$duration" outcome="failed" \
            failure_reason="$failure_reason" "${error_fp:+error_fingerprint=$error_fp}"
        else
          emit_event agent.run.failed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
            kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
            model="${model:-}" issue_id="${issue_id:-}" pr_number="${pr_number:-}" session_id="${session_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
            exit_code="$status" duration_ms="$duration" outcome="failed" \
            failure_reason="$failure_reason" "${error_fp:+error_fingerprint=$error_fp}"
        fi
        case "$kind" in
          plan) RUNS_PLAN_FAILED=$((RUNS_PLAN_FAILED + 1)) ;;
          build) RUNS_BUILD_FAILED=$((RUNS_BUILD_FAILED + 1)) ;;
          fix) RUNS_FIX_FAILED=$((RUNS_FIX_FAILED + 1)) ;;
        esac
        FACTORY_LAST_FAILURE_REASON="$failure_reason"; FACTORY_LAST_FAILURE_OUTPUT="$out"
        finalize_session_log "$logfile" 0
        return "$status"
        ;;
      skip)
        log "skipping #$ref due to filled usage"
        duration=$(( $(date +%s%3N) - session_start_ms ))
        if [[ "$kind" == "fix" ]]; then
          emit_event agent.run.failed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
            kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
            model="${model:-}" issue_id="${issue_id:-}" pr_number="${pr_number:-}" session_id="${session_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
            exit_code=0 duration_ms="$duration" outcome="failed" \
            failure_reason="usage_filled_skipped"
        else
          emit_event agent.run.failed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
            kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
            model="${model:-}" issue_id="${issue_id:-}" pr_number="${pr_number:-}" session_id="${session_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
            exit_code=0 duration_ms="$duration" outcome="failed" \
            failure_reason="usage_filled_skipped"
        fi
        case "$kind" in
          plan) RUNS_PLAN_SKIPPED=$((RUNS_PLAN_SKIPPED + 1)) ;;
          build) RUNS_BUILD_SKIPPED=$((RUNS_BUILD_SKIPPED + 1)) ;;
          fix) RUNS_FIX_SKIPPED=$((RUNS_FIX_SKIPPED + 1)) ;;
        esac
        finalize_session_log "$logfile" 1
        return 0
        ;;
      fail)
        duration=$(( $(date +%s%3N) - session_start_ms ))
        if [[ "$kind" == "fix" ]]; then
          emit_event agent.run.failed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
            kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
            model="${model:-}" issue_id="${issue_id:-}" pr_number="${pr_number:-}" session_id="${session_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
            exit_code="$status" duration_ms="$duration" outcome="failed" \
            failure_reason="$failure_reason" "${error_fp:+error_fingerprint=$error_fp}"
        else
          emit_event agent.run.failed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
            kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
            model="${model:-}" issue_id="${issue_id:-}" pr_number="${pr_number:-}" session_id="${session_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
            exit_code="$status" duration_ms="$duration" outcome="failed" \
            failure_reason="$failure_reason" "${error_fp:+error_fingerprint=$error_fp}"
        fi
        case "$kind" in
          plan) RUNS_PLAN_FAILED=$((RUNS_PLAN_FAILED + 1)) ;;
          build) RUNS_BUILD_FAILED=$((RUNS_BUILD_FAILED + 1)) ;;
          fix) RUNS_FIX_FAILED=$((RUNS_FIX_FAILED + 1)) ;;
        esac
        FACTORY_LAST_FAILURE_REASON="$failure_reason"; FACTORY_LAST_FAILURE_OUTPUT="$out"
        finalize_session_log "$logfile" 0
        return "$status"
        ;;
    esac
  fi

  duration=$(( $(date +%s%3N) - session_start_ms ))
  tail_out=""
  # shellcheck disable=SC2034
  if [[ "$FACTORY_LOG_SESSION_OUTPUT" != "metadata" ]]; then tail_out="$(printf '%s' "$out" | tail -c 16384)" || true; fi
  if [[ "$kind" == "fix" ]]; then
    emit_event agent.run.failed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
      kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
      model="${model:-}" issue_id="${issue_id:-}" pr_number="${pr_number:-}" session_id="${session_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
      exit_code="$status" duration_ms="$duration" outcome="failed" \
      failure_reason="$failure_reason" "${error_fp:+error_fingerprint=$error_fp}" ${files_changed:+files_changed=$files_changed}
  else
    emit_event agent.run.failed run_id="$run_id" attempt="$attempt" fallback_level="$fallback_level" \
      kind="$kind" agent_id="$agent" agent_version="$agent_ver" prompt_version="$pv" \
      model="${model:-}" issue_id="${issue_id:-}" pr_number="${pr_number:-}" session_id="${session_id:-}" \
      trace_id="$trace_id" tier_label="${tier_label:-}" area_labels="${area_labels:-}" \
      exit_code="$status" duration_ms="$duration" outcome="failed" \
      failure_reason="$failure_reason" "${error_fp:+error_fingerprint=$error_fp}" ${files_changed:+files_changed=$files_changed}
  fi
  log "$kind session for #$ref failed (exit $status)"
  case "$kind" in
    plan) RUNS_PLAN_FAILED=$((RUNS_PLAN_FAILED + 1)) ;;
    build) RUNS_BUILD_FAILED=$((RUNS_BUILD_FAILED + 1)) ;;
    fix) RUNS_FIX_FAILED=$((RUNS_FIX_FAILED + 1)) ;;
  esac
  FACTORY_LAST_FAILURE_REASON="$failure_reason"; FACTORY_LAST_FAILURE_OUTPUT="$out"
  finalize_session_log "$logfile" 0
  return "$status"
}

# Guardrail attestation gate: refuse to start any session when the guardrail
# files in origin/main do not match the owner-approved manifest on the
# factory-guardrail-approved branch. The manifest is written by the
# environment-gated guardrail-attest workflow after owner approval. Fails
# closed when the approved ref/manifest is missing, unreadable, invalid, or
# mismatched.
FACTORY_GUARDRAIL_APPROVED_BRANCH="${FACTORY_GUARDRAIL_APPROVED_BRANCH:-factory-guardrail-approved}"
FACTORY_GUARDRAIL_MANIFEST_PATH="${FACTORY_GUARDRAIL_MANIFEST_PATH:-guardrail-manifest.json}"

# Single factory version: the orchestrator and the agent configuration come
# from one owner-moved ref (a tag), and sessions are refused when the agent
# configuration on origin/main has moved ahead of that ref.
FACTORY_CONFIG_REF="${FACTORY_CONFIG_REF:-factory-config}"
FACTORY_SHA=""
FACTORY_CONFIG_PATHS=(.opencode/agents opencode.jsonc AGENTS.md)

resolve_factory_config() {
  local main_sha config_sha drift
  main_sha="$(git rev-parse origin/main)"
  # Fetch into a private ref so an unpublished local tag in a clone cannot
  # masquerade as the owner-moved configuration.
  if git fetch --quiet origin "+refs/tags/${FACTORY_CONFIG_REF}:refs/factory-config/${FACTORY_CONFIG_REF}" 2>/dev/null \
      && config_sha="$(git rev-parse --verify "refs/factory-config/${FACTORY_CONFIG_REF}^{commit}" 2>/dev/null)" \
      && [[ -n "$config_sha" ]]; then
    :
  else
    config_sha="$main_sha"
    log "factory config ref '$FACTORY_CONFIG_REF' is missing; using origin/main (create/move the tag to pin the factory version)"
    FACTORY_SHA="$config_sha"
    export FACTORY_SHA
    emit_event factory_config_missing config_ref="$FACTORY_CONFIG_REF" fallback_sha="$main_sha"
  fi
  FACTORY_SHA="$config_sha"
  export FACTORY_SHA
}

check_factory_config_drift() {
  local drift
  drift="$(git diff --name-only "$FACTORY_SHA" origin/main -- "${FACTORY_CONFIG_PATHS[@]}" 2>/dev/null || true)"
  if [[ -n "$drift" ]]; then
    emit_event guardrail_drift reason="factory_config_drift" config_ref="$FACTORY_CONFIG_REF" factory_sha="$FACTORY_SHA" detail="$(printf '%s' "$drift" | paste -sd, -)"
    die "agent configuration on origin/main differs from '$FACTORY_CONFIG_REF' ($FACTORY_SHA); move the tag after review"
  fi
  emit_event factory_config_ok config_ref="$FACTORY_CONFIG_REF" factory_sha="$FACTORY_SHA"
}
check_guardrail_drift() {
  local approved_ref="origin/${FACTORY_GUARDRAIL_APPROVED_BRANCH}"
  local manifest_tmp reason detail verify_out verify_rc
  if ! git fetch --quiet origin \
      "+refs/heads/${FACTORY_GUARDRAIL_APPROVED_BRANCH}:refs/remotes/origin/${FACTORY_GUARDRAIL_APPROVED_BRANCH}" 2>/dev/null; then
    emit_event guardrail_drift reason="approved_ref_fetch_failed" approved_ref="$approved_ref" manifest_path="$FACTORY_GUARDRAIL_MANIFEST_PATH"
    die "guardrail approved ref '$approved_ref' is missing or unfetchable; refusing to start sessions"
  fi

  manifest_tmp="$(mktemp "${FACTORY_SESSION_LOG_DIR}/factory-guardrail-manifest.XXXXXX")"
  if ! git show "${approved_ref}:${FACTORY_GUARDRAIL_MANIFEST_PATH}" > "$manifest_tmp" 2>/dev/null; then
    rm -f "$manifest_tmp"
    emit_event guardrail_drift reason="manifest_missing" approved_ref="$approved_ref" manifest_path="$FACTORY_GUARDRAIL_MANIFEST_PATH"
    die "guardrail manifest '${approved_ref}:${FACTORY_GUARDRAIL_MANIFEST_PATH}' is missing or unreadable; refusing to start sessions"
  fi

  local guardrail_py="$FACTORY_WORKTREE/dev-ops/factory/lib/factory.py"
  if [[ ! -f "$guardrail_py" ]]; then
    guardrail_py="$SCRIPT_DIR/lib/factory.py"
  fi
  set +e
  verify_out="$(python3 "$guardrail_py" guardrail-verify "$manifest_tmp" "$FACTORY_WORKTREE" "origin/main" 2>&1)"
  verify_rc=$?
  set -e
  rm -f "$manifest_tmp"

  if [[ "$verify_rc" -eq 0 ]]; then
    emit_event guardrail_ok approved_ref="$approved_ref" manifest_path="$FACTORY_GUARDRAIL_MANIFEST_PATH"
    return 0
  fi

  reason="$(printf '%s\n' "$verify_out" | awk -F'\t' 'NR==1{print $2}')"
  detail="$(printf '%s\n' "$verify_out" | awk -F'\t' 'NR==1{print $3}')"
  reason="${reason:-manifest_mismatch}"
  emit_event guardrail_drift reason="$reason" approved_ref="$approved_ref" manifest_path="$FACTORY_GUARDRAIL_MANIFEST_PATH" ${detail:+detail="$detail"}
  die "guardrail files in origin/main do not match approved manifest on $approved_ref ($reason); refusing to start sessions"
}

# Run all factory work in an isolated git worktree so the primary checkout
# (and any in-progress user work) is never touched by build/fix sessions.
FACTORY_WORKTREE="${FACTORY_WORKTREE:-${REPO_ROOT%/*}/booking-system-factory-worktree}"
FACTORY_WORKTREE="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$FACTORY_WORKTREE")"
[[ "$FACTORY_WORKTREE" != "$REPO_ROOT" && "$FACTORY_WORKTREE" != "$REPO_ROOT/"* ]] \
  || die "FACTORY_WORKTREE must be outside the primary checkout: $FACTORY_WORKTREE"
if [[ ! -e "$FACTORY_WORKTREE/.git" ]]; then
  git worktree add --detach "$FACTORY_WORKTREE" origin/main 2>/dev/null \
    || die "could not create isolated factory worktree: $FACTORY_WORKTREE"
fi
[[ -d "$FACTORY_WORKTREE" && -e "$FACTORY_WORKTREE/.git" ]] \
  || die "factory worktree is not a git worktree: $FACTORY_WORKTREE"

# Keep remote refs current so sessions branch from the latest origin/main
# rather than a stale local base.
if ! gh_run_capture "git_fetch_worktree" git -C "$FACTORY_WORKTREE" fetch --quiet --prune origin; then
  log "warning: git fetch origin failed in worktree; continuing with cached refs (category=${GH_CATEGORY:-other})"
  emit_event git_fetch_failed category="${GH_CATEGORY:-other}" exit_code="${GH_RC:-1}"
  case "${GH_CATEGORY:-}" in auth|permission|rate_limit|transient) INFRA_FAILURE=1 ;; esac
fi
# Never discard in-progress agent work: only reset/clean when the worktree
# is already clean. A worktree that stays dirty across ticks is rescued to a
# branch after the third tick, then reset. node_modules (a build cache) is
# excluded from the clean so every tick does not force a reinstall.
if [[ -z "$(git -C "$FACTORY_WORKTREE" status --porcelain 2>/dev/null)" ]]; then
  git -C "$FACTORY_WORKTREE" checkout -f --detach origin/main >/dev/null 2>&1 || true
  git -C "$FACTORY_WORKTREE" reset --hard origin/main >/dev/null 2>&1 || true
  git -C "$FACTORY_WORKTREE" clean -fdx -e node_modules >/dev/null 2>&1 || true
  rm -f "$(git -C "$FACTORY_WORKTREE" rev-parse --absolute-git-dir 2>/dev/null)/factory-dirty-ticks" 2>/dev/null || true
else
  worktree_git_dir="$(git -C "$FACTORY_WORKTREE" rev-parse --absolute-git-dir 2>/dev/null || true)"
  dirty_file="${worktree_git_dir:+$worktree_git_dir/factory-dirty-ticks}"
  dirty_ticks=0
  if [[ -n "$dirty_file" && -f "$dirty_file" ]]; then
    dirty_ticks="$(cat "$dirty_file" 2>/dev/null || echo 0)"
  fi
  dirty_ticks=$((dirty_ticks + 1))
  if [[ -n "$dirty_file" && "$dirty_ticks" -gt 2 ]]; then
    rescue_ref="factory/rescue-$(date +%Y%m%d-%H%M%S)"
    # Stage first so untracked files are part of the rescue snapshot.
    git -C "$FACTORY_WORKTREE" add -A >/dev/null 2>&1 || true
    rescue_commit="$(git -C "$FACTORY_WORKTREE" stash create "factory rescue $rescue_ref" 2>/dev/null || true)"
    if [[ -n "$rescue_commit" ]] && git -C "$FACTORY_WORKTREE" branch "$rescue_ref" "$rescue_commit" 2>/dev/null; then
      log "worktree dirty for $dirty_ticks ticks; saved to $rescue_ref and resetting"
      emit_event dirty_worktree_rescued worktree="$FACTORY_WORKTREE" rescue_ref="$rescue_ref" dirty_ticks="$dirty_ticks"
      git -C "$FACTORY_WORKTREE" checkout -f --detach origin/main >/dev/null 2>&1 || true
      git -C "$FACTORY_WORKTREE" reset --hard origin/main >/dev/null 2>&1 || true
      git -C "$FACTORY_WORKTREE" clean -fdx -e node_modules >/dev/null 2>&1 || true
      rm -f "$dirty_file"
    else
      log "worktree dirty for $dirty_ticks ticks but rescue failed; preserving"
      emit_event dirty_worktree_rescue_failed worktree="$FACTORY_WORKTREE" dirty_ticks="$dirty_ticks"
      printf '%s\n' "$dirty_ticks" > "$dirty_file" 2>/dev/null || true
    fi
  else
    [[ -n "$dirty_file" ]] && printf '%s\n' "$dirty_ticks" > "$dirty_file"
    log "preserving in-progress changes in $FACTORY_WORKTREE (dirty tick $dirty_ticks); skipping reset/clean"
    emit_event dirty_worktree_skipped_reset worktree="$FACTORY_WORKTREE" reason="worktree dirty" dirty_ticks="$dirty_ticks"
  fi
fi
cd "$FACTORY_WORKTREE"

# Fail before discovery or any session if guardrail files drifted from the
# owner-moved configuration tag (issues #164 and #190).
resolve_factory_config
emit_event tick_start opencode_version="$(opencode --version 2>/dev/null || echo unknown)"
check_factory_config_drift
check_guardrail_drift
validate_configured_models

plan_candidates=()
plan_candidate_index=0
plan_issue=""
plan_issues=()
plan_count=0

# Select the next eligible planning candidate. Marker, acceptance-criteria, and
# query failures skip only that candidate so they cannot block the whole queue.
select_plan_issue() {
  local candidate ac_rc marker_rc
  plan_issue=""
  while [[ "$plan_candidate_index" -lt "${#plan_candidates[@]}" ]]; do
    candidate="${plan_candidates[$plan_candidate_index]}"
    plan_candidate_index=$((plan_candidate_index + 1))
    [[ -z "$candidate" ]] && continue

    if has_plan_marker "$candidate"; then
      log "issue #$candidate already planned by $FACTORY_LOGIN; skipping"
      emit_event marker_skip issue="$candidate" reason="already planned"
      continue
    else
      marker_rc=$?
      if [[ "$marker_rc" -eq 2 ]]; then
        log "could not determine plan marker state for #$candidate; skipping"
        emit_event marker_skip issue="$candidate" reason="plan marker state unknown"
        continue
      fi
    fi

    set +e
    dev-ops/scripts/check-acceptance-criteria.sh --issue "$candidate" >/dev/null 2>&1
    ac_rc=$?
    set -e
    if [[ $ac_rc -eq 1 ]]; then
      log "issue #$candidate has no acceptance criteria; labeling $NEEDS_AC_LABEL so it leaves the planning pool"
      emit_event plan_skipped issue="$candidate" reason="missing acceptance criteria"
      if [[ "$DRY_RUN" -eq 1 ]]; then
        emit_event dry_run kind="label" issue="$candidate" label="$NEEDS_AC_LABEL"
      elif gh issue edit "$candidate" --add-label "$NEEDS_AC_LABEL" >/dev/null 2>&1; then
        emit_event issue_labeled issue="$candidate" label="$NEEDS_AC_LABEL"
      else
        emit_event label_failed issue="$candidate" label="$NEEDS_AC_LABEL"
      fi
      continue
    elif [[ $ac_rc -ne 0 ]]; then
      log "acceptance-criteria checker failed for #$candidate (rc=$ac_rc); skipping"
      emit_event plan_skipped issue="$candidate" reason="acceptance criteria checker error" checker_rc="$ac_rc"
      INFRA_FAILURE=1
      continue
    fi

    plan_issue="$candidate"
    return 0
  done
  return 1
}

acquire_claim() { # key -> prints claim path on success
  local key dir now out rc
  key="$1"
  dir="$FACTORY_CLAIM_DIR/${key}.claim"
  now="$(date +%s)"
  mkdir -p "$FACTORY_CLAIM_DIR" 2>/dev/null || true
  set +e
  out="$(python3 "$SCRIPT_DIR/lib/factory.py" claim-acquire "$dir" "$FACTORY_CLAIM_TTL" "$now" "$$" 2>/dev/null)"
  rc=$?
  set -e
  if [[ $rc -eq 0 ]]; then
    printf '%s\n' "$dir"
    return 0
  fi
  printf '%s\n' "$out"
  return 1
}
release_claim() {
  local dir="$1"
  [[ -n "$dir" ]] || return 0
  python3 "$SCRIPT_DIR/lib/factory.py" claim-release "$dir" >/dev/null 2>&1 || rm -rf "$dir" || true
}

run_plan_action() {
  local issue="$1" model backup_model tier_label plan_claim base_prompt context
  [[ "$plan_count" -ge "$PLAN_BATCH" ]] && return 0
  plan_count=$((plan_count + 1))

  emit_event issue.detected issue_id="$issue" kind="plan"
  IFS=$'\t' read -r model backup_model tier_label < <(model_for_labels plan-task)
  emit_event plan_selected issue="$issue" model="${model:-}" backup_model="${backup_model:-}" tier_label="${tier_label:-default}"
  if [[ "$DRY_RUN" == 1 ]]; then
    log "dry-run: would plan issue #$issue (model: ${model:-opencode default}, backup: ${backup_model:-none}, on-usage-filled: $ON_USAGE_FILLED)"
    emit_event dry_run kind="plan" issue="$issue"
    return 0
  fi

  plan_claim=""
  if ! plan_claim="$(acquire_claim "plan-${issue}")"; then
    log "issue #$issue already claimed for planning; skipping"
    emit_event claim_conflict issue="$issue" reason="${plan_claim:-claim-failed}" kind="plan"
    return 0
  fi
  base_prompt="$(plan_prompt "$issue")"
  if ! context="$(prompt_context "$issue")"; then
    log "could not build trusted context for issue #$issue; skipping session"
    emit_event marker_skip issue="$issue" reason="context-unavailable"
    release_claim "$plan_claim"
    TICK_RC=1
    return 0
  fi
  emit_event issue.assigned issue_id="$issue" kind="plan" agent_id="planner"
  if start_session "plan" "$issue" "" "factory: plan issue #$issue" "$model" "$backup_model" "$base_prompt

Context (issue body and trusted comments):
$context" "${tier_label:-default}" ""; then
    apply_plan_labels "$issue" || TICK_RC=1
  else
    record_session_lesson "$issue"
    TICK_RC=1
  fi
  release_claim "$plan_claim"
}

# Build path, sub-path 1: fix open factory PRs
fix_count=0
fix_failures=0
if [[ "$MAX_FIX_SESSIONS" -gt 0 ]]; then
  # Keep the escalation label available even before the first blocked PR.
  if [[ "$DRY_RUN" != 1 ]]; then
    ensure_blocked_label
  fi
  fix_candidates_output=""
  fix_err="$(mktemp)"
  for attempt in $(seq 1 "$FACTORY_GH_RETRIES"); do
    if fix_candidates_output="$("$SCRIPT_DIR/discover_fix_candidates.py" 2>"$fix_err")"; then
      break
    fi
    err_text="$(cat "$fix_err" 2>/dev/null || true)"
    category="$(classify_gh_text "$err_text")"
    case "$category" in auth|permission|rate_limit|transient) INFRA_FAILURE=1 ;; esac
    emit_event fix_discovery_error attempt="$attempt" max_attempts="$FACTORY_GH_RETRIES" category="$category" error="$err_text"
    if ! should_retry_category "$category" || [[ "$attempt" -ge "$FACTORY_GH_RETRIES" ]]; then
      break
    fi
    sleep $((attempt*2))
  done
  if [[ -s "$fix_err" ]]; then
    cat "$fix_err" >&2
  fi
  rm -f "$fix_err"
  # Split discovery output into fix candidates and blocked (escalation) PRs.
  blocked_prs_output="$(printf '%s\n' "$fix_candidates_output" | grep '^blocked' || true)"
  fix_candidates_output="$(printf '%s\n' "$fix_candidates_output" | grep -v '^blocked' || true)"
  while IFS=$'\t' read -r _b blocked_pr blocked_issue blocked_sha blocked_attempts; do
    [[ -z "$blocked_pr" ]] && continue
    if [[ "$DRY_RUN" == 1 ]]; then
      log "dry-run: would escalate PR #$blocked_pr ($blocked_attempts attempts) with $BLOCKED_LABEL"
      emit_event dry_run kind="block" pr="$blocked_pr" issue="$blocked_issue"
    else
      escalate_blocked_pr "$blocked_pr" "$blocked_issue" "$blocked_sha" "$blocked_attempts"
    fi
  done <<< "$blocked_prs_output"
  while IFS=$'\t' read -r pr_number issue_number head_sha reasons marker; do
    [[ -z "$pr_number" ]] && continue
    [[ "$fix_count" -ge "$MAX_FIX_SESSIONS" ]] && break
    if has_pr_marker "$pr_number" "$marker"; then
      log "PR #$pr_number already attempted for head $head_sha ($reasons); skipping"
      emit_event marker_skip pr="$pr_number" reason="already attempted"
      continue
    else
      fix_pr_marker_rc=$?
      if [[ "$fix_pr_marker_rc" -eq 2 ]]; then
        log "could not determine PR marker state for #$pr_number; skipping"
        emit_event marker_skip pr="$pr_number" reason="PR marker state unknown"
        INFRA_FAILURE=1
        continue
      fi
    fi
    if has_marker "$issue_number" "$BUILD_MARKER"; then
      log "issue #$issue_number already built; skipping fix for PR #$pr_number"
      emit_event marker_skip issue="$issue_number" pr="$pr_number" reason="already built"
      continue
    else
      fix_build_marker_rc=$?
      if [[ "$fix_build_marker_rc" -eq 2 ]]; then
        log "could not determine build marker state for #$issue_number; skipping fix for PR #$pr_number"
        emit_event marker_skip issue="$issue_number" pr="$pr_number" reason="build marker state unknown"
        INFRA_FAILURE=1
        continue
      fi
    fi
    claim_key="fix-${pr_number}-${head_sha}-${reasons}"
    claim_dir=""
    if [[ "$DRY_RUN" != 1 ]]; then
      if ! claim_dir="$(acquire_claim "$claim_key")"; then
        log "PR #$pr_number already claimed or claim conflict; skipping"
        emit_event claim_conflict pr="$pr_number" reason="${claim_dir:-claim-failed}"
        continue
      fi
    fi
    mapfile -t labels < <(issue_labels "$issue_number" 2>/dev/null || true)
    IFS=$'\t' read -r model backup_model tier_label < <(model_for_fix "$reasons" "${labels[@]}")
    area_labels="$(printf '%s\n' "${labels[@]}" | grep -E '^(backend|frontend|dev-ops)$' | paste -sd, - 2>/dev/null || true)"
    emit_event fix_selected pr="$pr_number" issue="$issue_number" reasons="$reasons" model="${model:-}" backup_model="${backup_model:-}" tier_label="${tier_label:-default}" area_labels="${area_labels:-}"
    if [[ "$DRY_RUN" == 1 ]]; then
      log "dry-run: would fix PR #$pr_number (issue #$issue_number, reasons: $reasons, model: ${model:-opencode default}, backup: ${backup_model:-none}, on-usage-filled: $ON_USAGE_FILLED)"
      emit_event dry_run kind="fix" pr="$pr_number" issue="$issue_number"
      fix_count=$((fix_count + 1))
    else
      fix_log_excerpt="$(failing_ci_excerpt "$pr_number" "$issue_number")"
      fix_base_prompt="$(fix_prompt "$pr_number" "$issue_number" "$reasons" "$marker" "$fix_log_excerpt")"
      if ! fix_context="$(prompt_context "$issue_number" "$pr_number")"; then
        log "could not build trusted context for PR #$pr_number; skipping session"
        emit_event marker_skip pr="$pr_number" reason="context-unavailable"
        release_claim "$claim_dir"
        INFRA_FAILURE=1
        fix_failures=$((fix_failures + 1))
        continue
      fi
      if ! gh_run_capture "fix_repo_owner" gh repo view --json owner --jq .owner.login || [[ -z "${GH_OUT:-}" ]]; then
        log "could not determine repository owner for PR #$pr_number; skipping"
        emit_event marker_skip pr="$pr_number" reason="recheck-failed"
        release_claim "$claim_dir"
        INFRA_FAILURE=1
        fix_failures=$((fix_failures + 1))
        continue
      fi
      fix_repo_owner="$GH_OUT"
      # Re-read trust metadata immediately before the session. Context fetching
      # happens first so this is the last gh operation before opencode starts.
      if ! gh_run_capture "fix_pr_recheck" gh pr view "$pr_number" --json isCrossRepository,headRefOid,author,headRepositoryOwner; then
        log "could not re-check PR #$pr_number; skipping"
        emit_event marker_skip pr="$pr_number" reason="recheck-failed"
        release_claim "$claim_dir"
        INFRA_FAILURE=1
        fix_failures=$((fix_failures + 1))
        continue
      fi
      if ! fix_recheck="$(printf '%s' "$GH_OUT" | python3 -c '
import json, sys
sys.path.insert(0, sys.argv[1])
import factory
try:
    pr = json.load(sys.stdin)
except (ValueError, TypeError):
    raise SystemExit(1)
trusted = factory.pr_is_trusted(pr, sys.argv[2], sys.argv[3])
print(("true" if trusted else "false") + "\t" + (pr.get("headRefOid") or ""))
' "$SCRIPT_DIR/lib" "$(trusted_logins)" "$fix_repo_owner")"; then
        log "invalid re-check response for PR #$pr_number; skipping"
        emit_event marker_skip pr="$pr_number" reason="recheck-failed"
        release_claim "$claim_dir"
        INFRA_FAILURE=1
        fix_failures=$((fix_failures + 1))
        continue
      fi
      IFS=$'\t' read -r fix_pr_trusted fix_new_sha <<< "$fix_recheck"
      fix_skip_reason=""
      if [[ "$fix_pr_trusted" != "true" ]]; then
        fix_skip_reason="untrusted-pr"
      elif [[ -z "$fix_new_sha" || "$fix_new_sha" != "$head_sha" ]]; then
        fix_skip_reason="sha-changed"
      fi
      if [[ -n "$fix_skip_reason" ]]; then
        log "PR #$pr_number skipped before session ($fix_skip_reason)"
        emit_event marker_skip pr="$pr_number" reason="$fix_skip_reason"
        release_claim "$claim_dir"
        continue
      fi
      post_attempt_marker "$pr_number" "$head_sha" "$reasons"
      emit_event issue.assigned issue_id="$issue_number" pr_number="$pr_number" kind="fix" agent_id="fixer"
      if start_session "fix" "$issue_number" "$pr_number" "factory: fix PR #$pr_number (issue #$issue_number)" "$model" "$backup_model" "$fix_base_prompt

Context (issue/PR body and trusted comments):
$fix_context" "${tier_label:-default}" "${area_labels:-}"; then
        orchestrate_session_merge "fix" "$issue_number" "$pr_number" "$model" || fix_failures=$((fix_failures + 1))
      else
        record_session_lesson "$issue_number"
        fix_failures=$((fix_failures + 1))
      fi
      release_claim "$claim_dir"
      fix_count=$((fix_count + 1))
    fi
  done <<< "$fix_candidates_output"
  # fixes are serialized to avoid shared-worktree races; no background wait needed
  :
fi

# Build path, sub-path 2
check_main_health
build_issue=""
build_candidates_output=""
build_err="$(mktemp)"
for attempt in $(seq 1 "$FACTORY_GH_RETRIES"); do
  if build_candidates_output="$("$SCRIPT_DIR/discover_build_candidates.py" "$APPROVED_LABEL" 2>"$build_err")"; then
    break
  fi
  err_text="$(cat "$build_err" 2>/dev/null || true)"
  category="$(classify_gh_text "$err_text")"
  case "$category" in auth|permission|rate_limit|transient) INFRA_FAILURE=1 ;; esac
  emit_event build_discovery_error attempt="$attempt" max_attempts="$FACTORY_GH_RETRIES" category="$category" error="$err_text"
  if ! should_retry_category "$category" || [[ "$attempt" -ge "$FACTORY_GH_RETRIES" ]]; then
    break
  fi
  sleep $((attempt*2))
done
if [[ -s "$build_err" ]]; then
  if grep -q "project priority unavailable" "$build_err"; then
    emit_event project_priority_fallback error="$(cat "$build_err")"
  fi
  cat "$build_err" >&2
fi
rm -f "$build_err"

while IFS= read -r candidate; do
  [[ -z "$candidate" ]] && continue
  if has_marker "$candidate" "$BUILD_MARKER"; then
    log "issue #$candidate already built (marker present); skipping"
    emit_event marker_skip issue="$candidate" reason="already built"
    continue
  else
    build_marker_rc=$?
    if [[ "$build_marker_rc" -eq 2 ]]; then
      log "could not determine build marker state for #$candidate; skipping"
      emit_event marker_skip issue="$candidate" reason="build marker state unknown"
      INFRA_FAILURE=1
      continue
    fi
  fi
  if ! open_factory_pr_for_issue "$candidate"; then
    log "could not determine open factory PR state for #$candidate; skipping candidate"
    emit_event marker_skip issue="$candidate" reason="open factory PR state unknown"
    INFRA_FAILURE=1
    continue
  fi
  if [[ -n "$OPEN_FACTORY_PR" ]]; then
    log "issue #$candidate has an open factory PR; skipping new build"
    emit_event marker_skip issue="$candidate" reason="open factory PR"
    continue
  fi
  build_issue="$candidate"
  break
done <<< "$build_candidates_output"

if [[ "$MAIN_BROKEN" -eq 1 && -n "$build_issue" ]]; then
  log "main branch is broken; pausing build of #$build_issue"
  emit_event build_paused issue="$build_issue" reason="main_broken"
  build_issue=""
fi
if [[ -n "$build_issue" ]]; then
  emit_event issue.detected issue_id="$build_issue" kind="build"
  emit_event build_selected issue="$build_issue"
fi

# Planning selects up to PLAN_BATCH eligible candidates up front. The selector
# loops past skipped issues so one bad candidate never blocks later eligible
# work.
plan_candidates_output=""
if plan_candidates_output="$(unlabeled_issues)"; then
  mapfile -t plan_candidates <<< "$plan_candidates_output"
else
  INFRA_FAILURE=1
  log "failed to query unlabeled issues (infra/auth/rate-limit/transient possible); treating as discovery failure"
fi

while [[ "${#plan_issues[@]}" -lt "$PLAN_BATCH" ]]; do
  if select_plan_issue; then
    plan_issues+=("$plan_issue")
  else
    break
  fi
done

emit_factory_queue() {
  local qjson=""
  if qjson="$(python3 "$SCRIPT_DIR/queue_snapshot.py" 2>/dev/null)"; then
    :
  else
    qjson='{"infant":0,"planned":0,"approved_waiting":0,"in_pr":0,"blocked_pr":0}'
  fi
  local infant planned approved_waiting in_pr blocked_pr needs_info
  infant="$(printf '%s' "$qjson" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("infant",0))' 2>/dev/null || echo 0)"
  planned="$(printf '%s' "$qjson" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("planned",0))' 2>/dev/null || echo 0)"
  approved_waiting="$(printf '%s' "$qjson" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("approved_waiting",0))' 2>/dev/null || echo 0)"
  in_pr="$(printf '%s' "$qjson" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("in_pr",0))' 2>/dev/null || echo 0)"
  blocked_pr="$(printf '%s' "$qjson" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("blocked_pr",0))' 2>/dev/null || echo 0)"
  needs_info="$(printf '%s' "$qjson" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["needs_info"]) if "needs_info" in d else print("")' 2>/dev/null || echo "")"
  if [[ -n "$needs_info" ]]; then
    emit_event factory.queue infant="$infant" planned="$planned" approved_waiting="$approved_waiting" in_pr="$in_pr" blocked_pr="$blocked_pr" needs_info="$needs_info"
  else
    emit_event factory.queue infant="$infant" planned="$planned" approved_waiting="$approved_waiting" in_pr="$in_pr" blocked_pr="$blocked_pr"
  fi
}

run_factory_reconcile() {
  if [[ "$DRY_RUN" == 1 && "$RECONCILE_IN_DRY_RUN" != 1 ]]; then
    return 0
  fi
  local args=()
  if [[ "$DRY_RUN" == 1 && "$RECONCILE_IN_DRY_RUN" == 1 ]]; then
    args+=(--dry-run)
  fi
  if ! python3 "$SCRIPT_DIR/reconcile_outcomes.py" "${args[@]}" >/dev/null 2>&1; then
    emit_event reconcile_failed error="reconcile_outcomes.py failed"
  fi
}

finish_tick() {
  local result="$1"; shift
  emit_factory_queue
  run_factory_reconcile
  emit_event tick_result "$@" result="$result"
}

if [[ "${#plan_issues[@]}" -eq 0 && "$fix_count" -eq 0 && -z "$build_issue" ]]; then
  if [[ "$INFRA_FAILURE" -eq 1 ]]; then
    log "discovery failed due to infrastructure/auth/rate-limit/transient issues; not reporting nothing_to_do"
    emit_event discovery_failed infra_failure=1
    finish_tick "failure" reason="discovery_failed"
    exit 1
  fi
  log "nothing to do"
  emit_event nothing_to_do
  finish_tick "ok" reason="nothing_to_do"
  exit 0
fi

for issue in "${plan_issues[@]}"; do
  run_plan_action "$issue"
done

if [[ -n "$build_issue" ]]; then
  mapfile -t labels < <(issue_labels "$build_issue" 2>/dev/null || true)
  IFS=$'\t' read -r model backup_model tier_label < <(model_for_labels "${labels[@]}")
  mapfile -t build_paths < <(issue_paths "$build_issue")
  effective_tier="$(python3 "$SCRIPT_DIR/lib/factory.py" tier-floor "$tier_label" "${build_paths[@]}")"
  if [[ "$effective_tier" != "$tier_label" ]]; then
    emit_event tier_floor_applied issue="$build_issue" planned="$tier_label" effective="$effective_tier"
    labels+=("$effective_tier")
    IFS=$'\t' read -r model backup_model tier_label < <(model_for_labels "${labels[@]}")
  fi
  area_labels="$(printf '%s\n' "${labels[@]}" | grep -E '^(backend|frontend|dev-ops)$' | paste -sd, - 2>/dev/null || true)"
  if [[ "$DRY_RUN" == 1 ]]; then
    log "dry-run: would build issue #$build_issue (model: ${model:-opencode default}, backup: ${backup_model:-none}, on-usage-filled: $ON_USAGE_FILLED)"
    emit_event dry_run kind="build" issue="$build_issue"
  else
    build_claim=""
    if ! build_claim="$(acquire_claim "build-${build_issue}")"; then
      log "issue #$build_issue already claimed for build; skipping"
      emit_event claim_conflict issue="$build_issue" reason="${build_claim:-claim-failed}" kind="build"
    else
      build_base_prompt="$(build_prompt "$build_issue" "$area_labels" "$model" "$tier_label")"
      if ! build_context="$(prompt_context "$build_issue")"; then
        log "could not build trusted context for issue #$build_issue; skipping session"
        emit_event marker_skip issue="$build_issue" reason="context-unavailable"
        release_claim "$build_claim"
        TICK_RC=1
      else
        emit_event issue.assigned issue_id="$build_issue" kind="build" agent_id="builder"
        if start_session "build" "$build_issue" "" "factory: build issue #$build_issue" "$model" "$backup_model" "$build_base_prompt

Context (issue body and trusted comments):
$build_context" "${tier_label:-default}" "${area_labels:-}"; then
          build_pr=""
          if open_factory_pr_for_issue "$build_issue"; then
            build_pr="$OPEN_FACTORY_PR"
          fi
          orchestrate_session_merge "build" "$build_issue" "${build_pr:-}" "$model" || TICK_RC=1
        else
          record_session_lesson "$build_issue"
          TICK_RC=1
        fi
        release_claim "$build_claim"
      fi
    fi
  fi
fi

if [[ "${INFRA_FAILURE:-0}" -eq 1 ]]; then
  log "discovery failed due to infrastructure/auth/rate-limit/transient issues; marking tick failed"
  emit_event discovery_failed infra_failure=1
  TICK_RC=1
fi
if [[ "${fix_failures:-0}" -gt 0 ]]; then TICK_RC=1; fi
if [[ "${TICK_RC:-0}" -ne 0 ]]; then
  finish_tick "failure" fix_failures="$fix_failures"
  exit "$TICK_RC"
fi
finish_tick "ok" fix_failures="$fix_failures"
