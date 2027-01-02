#!/usr/bin/env bash
# Orchestrator-owned merge decision for tick.sh (issue #176).
#
# Runs a live tick with a fake gh and opencode: primary-model work must arm
# squash auto-merge at the head SHA, fallback-model work must only get the
# needs-owner-review label.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null && pwd)"
TICK="$SCRIPT_DIR/../../factory/tick.sh"
PASS=0; FAIL=0
fail() { echo "FAIL: $*" >&2; FAIL=$((FAIL + 1)); }
pass() { PASS=$((PASS + 1)); }

tmp="$(mktemp -d)"
trap 'if [[ ${KEEP_TMP:-0} == 1 ]]; then echo "kept $tmp"; else rm -rf "$tmp"; fi' EXIT
real_python="$(command -v python3)"
git_bin="$(command -v git)"
stubs="$tmp/bin"
mkdir -p "$stubs" "$tmp/home/.opencode/bin"
gh_log="$tmp/gh.log"
mint_counter="$tmp/mint-counter"
: > "$gh_log"
printf '0\n' > "$mint_counter"

cat > "$stubs/python3" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == *mint_github_app_token.py ]]; then
  count="$(cat "$MINT_COUNTER")"
  count=$((count + 1))
  printf '%s\n' "$count" > "$MINT_COUNTER"
  printf 'app-token-%s\n' "$count"
  exit 0
fi
exec "$REAL_PYTHON" "$@"
SH

cat > "$stubs/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
args="$*"
if [[ "$1 $2" == "repo view" ]]; then
  if [[ "$args" == *"nameWithOwner"* ]]; then
    if [[ "$args" == *"--jq"* ]]; then printf 'owner/repo\n'; else printf '{"nameWithOwner":"owner/repo","owner":{"login":"owner"}}\n'; fi
  elif [[ "$args" == *"--json owner"* ]]; then
    if [[ "$args" == *"--jq"* ]]; then printf 'owner\n'; else printf '{"owner":{"login":"owner"}}\n'; fi
  else
    printf 'owner/repo\n'
  fi
elif [[ "$1 $2" == "issue list" ]]; then
  if [[ "$args" == *"--label owner approved"* ]]; then
    printf '[{"number":1,"createdAt":"2026-01-01T00:00:00Z","author":{"login":"owner"}}]\n'
  else
    printf '[]\n'
  fi
elif [[ "$1 $2" == "issue view" ]]; then
  if [[ "$args" == *"--json body,comments"* ]]; then
    printf '{"body":"## Acceptance Criteria\\n- [ ] Works\\n","comments":[]}\n'
  elif [[ "$args" == *"--json comments"* ]]; then
    if [[ "$args" == *"--jq"* ]]; then printf 'false\n'; else printf '{"comments":[]}\n'; fi
  elif [[ "$args" == *"--json labels"* ]]; then
    printf 'light-build-task\n'
  elif [[ "$args" == *"--json body"* ]]; then
    printf '## Acceptance Criteria\n- [ ] Works\n'
  else
    printf '{"body":"## Acceptance Criteria\\n- [ ] Works\\n","comments":[],"labels":[{"name":"light-build-task"}]}\n'
  fi
elif [[ "$1 $2" == "pr list" ]]; then
  if [[ "$args" == *"--jq"* ]]; then
    if [[ -e "$PR_READY_FILE" ]]; then printf '100\n'; else printf '\n'; fi
  else
    printf '[]\n'
  fi
elif [[ "$1 $2" == "pr view" ]]; then
  files_json=""
  if [[ -n "${PR_FILE:-}" ]]; then files_json="{\"path\":\"$PR_FILE\"}"; fi
  printf '{"state":"OPEN","headRefOid":"%s","isCrossRepository":false,"headRepositoryOwner":{"login":"owner"},"labels":[],"files":[%s]}\n' "$PR_HEAD_SHA" "$files_json"
elif [[ "$1 $2" == "pr merge" ]]; then
  if [[ -e "$MERGE_FAIL_FILE" ]]; then printf 'merge refused\n' >&2; exit 1; fi
elif [[ "$1 $2" == "pr edit" || "$1 $2" == "label create" || "$1 $2" == "issue comment" ]]; then
  :
elif [[ "$1 $2" == "api graphql" ]]; then
  printf '{"data":{"user":{"projectsV2":{"nodes":[]}},"organization":{"projectsV2":{"nodes":[]}}}}\n'
elif [[ "$1" == "api" && "$args" == *"issues?"* ]]; then
  printf '[]\n'
elif [[ "$1" == "api" && "$args" == *"/timeline"* ]]; then
  printf '[{"event":"labeled","label":{"name":"owner approved"},"actor":{"login":"owner"}}]\n'
else
  printf '[]\n'
fi
SH

cat > "$stubs/opencode" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == "models" ]]; then exit 0; fi
if [[ "${1:-}" == "--version" ]]; then
  printf 'test\n'
  exit 0
fi
count="$(cat "$OPENCODE_COUNT" 2>/dev/null || echo 0)"
count=$((count + 1))
printf '%s\n' "$count" > "$OPENCODE_COUNT"
if [[ "$OPENCODE_MODE" == "fallback" && "$count" -eq 1 ]]; then
  printf 'usage limit reached\n'
  exit 1
fi
: > "$PR_READY_FILE"
exit 0
SH
chmod +x "$stubs"/*

origin="$tmp/origin.git"
seed="$tmp/seed"
worktree="$tmp/runtime"
"$git_bin" init -q --bare "$origin"
"$git_bin" -C "$origin" symbolic-ref HEAD refs/heads/main
"$git_bin" init -q "$seed"
"$git_bin" -C "$seed" config user.email "fixture@example.invalid"
"$git_bin" -C "$seed" config user.name "fixture"
mkdir -p "$seed/.opencode/agents" "$seed/dev-ops/scripts"
printf '# planner\n' > "$seed/.opencode/agents/planner.md"
printf '{}\n' > "$seed/opencode.jsonc"
printf '# rules\n' > "$seed/AGENTS.md"
cp "$SCRIPT_DIR/../check-acceptance-criteria.sh" "$seed/dev-ops/scripts/check-acceptance-criteria.sh"
"$git_bin" -C "$seed" add -A
"$git_bin" -C "$seed" commit -qm fixture
"$git_bin" -C "$seed" branch -M main
"$git_bin" -C "$seed" remote add origin "$origin"
"$git_bin" -C "$seed" push -q origin main
python3 "$SCRIPT_DIR/../../factory/lib/factory.py" guardrail-manifest "$seed" HEAD > "$tmp/guardrail-manifest.json"
"$git_bin" -C "$seed" checkout -q -b factory-guardrail-approved
cp "$tmp/guardrail-manifest.json" "$seed/guardrail-manifest.json"
"$git_bin" -C "$seed" add guardrail-manifest.json
"$git_bin" -C "$seed" commit -qm "guardrail manifest"
"$git_bin" -C "$seed" push -q origin factory-guardrail-approved
"$git_bin" -C "$seed" checkout -q main
"$git_bin" clone -q "$origin" "$worktree"

key="$tmp/app.pem"
printf '%s\n' '-----BEGIN RSA PRIVATE KEY-----' 'fixture' '-----END RSA PRIVATE KEY-----' > "$key"
chmod 600 "$key"

run_case() { # $1 name, $2 mode (primary|fallback)
  local name="$1" mode="$2"
  local dir="$tmp/$name"
  mkdir -p "$dir"
  : > "$gh_log"
  printf '0\n' > "$dir/opencode-count"
  rm -f "$dir/pr-ready" "$dir/merge-fail"
  env -u GH_TOKEN -u GITHUB_TOKEN \
    HOME="$tmp/home" \
    PATH="$stubs:$PATH" \
    REAL_PYTHON="$real_python" \
    MINT_COUNTER="$mint_counter" \
    GH_LOG="$gh_log" \
    PR_READY_FILE="$dir/pr-ready" \
    MERGE_FAIL_FILE="$dir/merge-fail" \
    PR_HEAD_SHA="sha100" \
    PR_FILE="${PR_FILE:-}" \
    OPENCODE_COUNT="$dir/opencode-count" \
    OPENCODE_MODE="$mode" \
    FACTORY_WORKTREE="$worktree" \
    FACTORY_CONTAINER_MODE=0 \
    FACTORY_LOG_FILE="$dir/events.jsonl" \
    FACTORY_METRICS_DIR="$dir/metrics" \
    FACTORY_SESSION_LOG_DIR="$dir/sessions" \
    FACTORY_LESSONS_FILE="$tmp/LESSONS.md" \
    FACTORY_CLAIM_DIR="$dir/claims" \
    FACTORY_LOGIN="factory-bot" \
    FACTORY_TRUSTED_LOGINS="owner" \
    FACTORY_GITHUB_APP_ID="123" \
    FACTORY_GITHUB_APP_PRIVATE_KEY_FILE="$key" \
    FACTORY_GH_RETRIES=1 \
    FACTORY_SESSION_TIMEOUT=30 \
    FACTORY_PRESERVE_SESSION_LOGS=never \
    FACTORY_LOG_SESSION_OUTPUT=metadata \
    FACTORY_OTLP_TRACES_ENDPOINT="" \
    bash "$TICK" > "$dir/tick.log" 2>&1
}

if run_case primary primary; then
  pass "primary tick succeeds"
else
  fail "primary tick failed"; cat "$tmp/primary/tick.log" >&2
fi
grep -Fq 'pr merge 100 --squash --auto --match-head-commit sha100' "$gh_log" \
  && pass "primary work arms squash auto-merge at the head SHA" \
  || { fail "auto-merge command missing"; cat "$gh_log" >&2; }
grep -Fq 'issue comment 1' "$gh_log" \
  && pass "build marker posted by the orchestrator" || fail "build marker missing"
grep -Fq '"event": "session_outcome"' "$tmp/primary/events.jsonl" \
  && pass "session_outcome event emitted" || fail "session_outcome event missing"

if run_case fallback fallback; then
  pass "fallback tick succeeds"
else
  fail "fallback tick failed"; cat "$tmp/fallback/tick.log" >&2
fi
grep -Fq 'pr merge' "$gh_log" \
  && fail "fallback work must not be auto-merged" || pass "fallback work is not auto-merged"
grep -Fq 'pr edit 100 --add-label needs-owner-review' "$gh_log" \
  && pass "fallback work gets the needs-owner-review label" || { fail "owner-review label missing"; cat "$gh_log" >&2; }
grep -Fq 'label create needs-owner-review' "$gh_log" \
  && pass "needs-owner-review label ensured" || fail "label creation missing"

# Sensitive factory paths are labeled for the owner and never auto-merged.
PR_FILE="dev-ops/factory/tick.sh" run_case ownerreview primary
grep -Fq 'pr edit 100 --add-label needs-owner-review' "$gh_log" \
  && pass "sensitive path gets needs-owner-review" || { fail "owner-review label missing"; cat "$gh_log" >&2; }
grep -Fq 'pr merge' "$gh_log" \
  && fail "sensitive path must not be auto-merged" || pass "sensitive path is not auto-merged"

# Every event belongs to the tick trace.
if python3 - "$tmp/primary/events.jsonl" <<'TRACEPY'
import json, sys
events = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert all(event.get("trace_id") for event in events), [e.get("event") for e in events if not e.get("trace_id")]
ids = {event["trace_id"] for event in events}
assert len(ids) == 1, (ids, [(e.get("event"), e.get("trace_id")) for e in events])
TRACEPY
then pass "every event carries one tick trace id"; else fail "tick trace id missing or inconsistent"; fi

echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
