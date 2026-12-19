#!/usr/bin/env bash
# Main-branch health gate and LESSONS.md recording for tick.sh (issue #195).
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null && pwd)"
TICK="$SCRIPT_DIR/../../factory/tick.sh"
PASS=0; FAIL=0
fail() { echo "FAIL: $*" >&2; FAIL=$((FAIL + 1)); }
pass() { PASS=$((PASS + 1)); }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
real_python="$(command -v python3)"
git_bin="$(command -v git)"
stubs="$tmp/bin"
mkdir -p "$stubs" "$tmp/home/.opencode/bin"
gh_log="$tmp/gh.log"; opencode_log="$tmp/opencode.log"
: > "$gh_log"; : > "$opencode_log"; printf '0\n' > "$tmp/mint-counter"
broken_state="$tmp/broken-exists"

cat > "$stubs/python3" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == *mint_github_app_token.py ]]; then
  count="$(cat "$MINT_COUNTER")"; count=$((count + 1)); printf '%s\n' "$count" > "$MINT_COUNTER"
  printf 'app-token-%s\n' "$count"; exit 0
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
elif [[ "$1 $2" == "run list" ]]; then
  printf '[{"conclusion":"%s","status":"completed","headSha":"main-sha","displayTitle":"push"}]\n' "${MAIN_RUN_CONCLUSION:-success}"
elif [[ "$1 $2" == "issue list" ]]; then
  if [[ "$args" == *"--label factory-main-broken"* ]]; then
    if [[ -e "$BROKEN_STATE" ]]; then
      if [[ "$args" == *"--jq"* ]]; then printf '77\n'; else printf '[{"number":77}]\n'; fi
    else
      if [[ "$args" == *"--jq"* ]]; then printf '\n'; else printf '[]\n'; fi
    fi
  elif [[ "$args" == *"--label owner approved"* ]]; then
    printf '[{"number":10,"createdAt":"2026-01-01T00:00:00Z","author":{"login":"owner"}}]\n'
  else
    printf '[]\n'
  fi
elif [[ "$1 $2" == "issue view" ]]; then
  if [[ "$args" == *"--json comments"* ]]; then
    if [[ "$args" == *"--jq"* ]]; then printf 'false\n'; else printf '{"comments":[]}\n'; fi
  elif [[ "$args" == *"--json labels"* ]]; then
    printf 'light-build-task\n'
  elif [[ "$args" == *"--json body,comments"* ]]; then
    printf '{"body":"## Acceptance Criteria\\n- [ ] Works\\n","comments":[]}\n'
  elif [[ "$args" == *"--json body"* ]]; then
    printf '## Acceptance Criteria\n- [ ] Works\n'
  else
    printf '{"body":"## Acceptance Criteria\\n- [ ] Works\\n","comments":[],"labels":[{"name":"light-build-task"}]}\n'
  fi
elif [[ "$1 $2" == "issue create" ]]; then
  : > "$BROKEN_STATE"
  printf '77\n'
elif [[ "$1 $2" == "pr list" ]]; then
  if [[ "$args" == *"--jq"* ]]; then printf '\n'; else printf '[]\n'; fi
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
if [[ "${1:-}" == "--version" ]]; then printf 'test\n'; exit 0; fi
printf '%s\n' "$*" >> "$OPENCODE_LOG"
if [[ "${FAIL_OPENCODE:-0}" == "1" ]]; then
  printf 'build failed: gofmt check failed in product/backend\n'
  exit 1
fi
exit 0
SH
chmod +x "$stubs"/*

origin="$tmp/origin.git"; seed="$tmp/seed"; worktree="$tmp/runtime"
"$git_bin" init -q --bare "$origin"
"$git_bin" -C "$origin" symbolic-ref HEAD refs/heads/main
"$git_bin" init -q "$seed"
"$git_bin" -C "$seed" config user.email "fixture@example.invalid"
"$git_bin" -C "$seed" config user.name "fixture"
mkdir -p "$seed/.opencode/agents" "$seed/dev-ops/scripts"
printf '# builder\n' > "$seed/.opencode/agents/builder.md"
printf '{}\n' > "$seed/opencode.jsonc"
printf '# rules\n' > "$seed/AGENTS.md"
cp "$SCRIPT_DIR/../check-acceptance-criteria.sh" "$seed/dev-ops/scripts/"
"$git_bin" -C "$seed" add -A
"$git_bin" -C "$seed" commit -qm fixture
"$git_bin" -C "$seed" branch -M main
"$git_bin" -C "$seed" remote add origin "$origin"
"$git_bin" -C "$seed" push -q origin main
python3 "$SCRIPT_DIR/../../factory/lib/factory.py" guardrail-manifest "$seed" HEAD > "$tmp/manifest.json"
"$git_bin" -C "$seed" checkout -q -b factory-guardrail-approved
cp "$tmp/manifest.json" "$seed/guardrail-manifest.json"
"$git_bin" -C "$seed" add guardrail-manifest.json
"$git_bin" -C "$seed" commit -qm "guardrail manifest"
"$git_bin" -C "$seed" push -q origin factory-guardrail-approved
"$git_bin" -C "$seed" checkout -q main
"$git_bin" clone -q "$origin" "$worktree"

key="$tmp/app.pem"
printf '%s\n' '-----BEGIN RSA PRIVATE KEY-----' 'fixture' '-----END RSA PRIVATE KEY-----' > "$key"
chmod 600 "$key"

run_tick() { # $1 name; extra env via arguments
  local name="$1"; shift
  : > "$gh_log"; : > "$opencode_log"
  env -u GH_TOKEN -u GITHUB_TOKEN \
    HOME="$tmp/home" PATH="$stubs:$PATH" REAL_PYTHON="$real_python" MINT_COUNTER="$tmp/mint-counter" \
    GH_LOG="$gh_log" OPENCODE_LOG="$opencode_log" BROKEN_STATE="$broken_state" \
    FACTORY_WORKTREE="$worktree" FACTORY_CONTAINER_MODE=0 \
    FACTORY_LOG_FILE="$tmp/$name-events.jsonl" \
    FACTORY_METRICS_DIR="$tmp/$name-metrics" \
    FACTORY_SESSION_LOG_DIR="$tmp/$name-sessions" \
    FACTORY_CLAIM_DIR="$tmp/$name-claims" \
    FACTORY_LESSONS_FILE="$tmp/LESSONS.md" \
    FACTORY_LOGIN="factory-bot" FACTORY_TRUSTED_LOGINS="owner" \
    FACTORY_GITHUB_APP_ID="123" FACTORY_GITHUB_APP_PRIVATE_KEY_FILE="$key" \
    FACTORY_GH_RETRIES=1 FACTORY_SESSION_TIMEOUT=30 \
    FACTORY_PRESERVE_SESSION_LOGS=never FACTORY_LOG_SESSION_OUTPUT=metadata \
    FACTORY_OTLP_TRACES_ENDPOINT="" \
    "$@" bash "$TICK" >"$tmp/$name.log" 2>&1
}

# Two ticks with a failed main run: one broken issue, created then updated.
if run_tick broken1 MAIN_RUN_CONCLUSION=failure; then pass "broken tick 1 finishes"; else fail "broken tick 1 failed"; cat "$tmp/broken1.log" >&2; fi
grep -q '"event": "main_broken"' "$tmp/broken1-events.jsonl" && pass "main_broken emitted" || fail "main_broken event missing"
grep -q 'issue create .*--label factory-main-broken' "$gh_log" && pass "broken issue created" || fail "broken issue not created"
if grep -qE '(^| )run( |$)' "$opencode_log"; then fail "build ran while main was broken"; else pass "build paused while main was broken"; fi

if run_tick broken2 MAIN_RUN_CONCLUSION=failure; then pass "broken tick 2 finishes"; else fail "broken tick 2 failed"; fi
grep -q 'issue comment 77' "$gh_log" && pass "existing broken issue updated" || fail "broken issue not updated"
if grep -q 'issue create .*--label factory-main-broken' "$gh_log"; then fail "a second broken issue was created"; else pass "only one broken issue"; fi

# Green main lets the build resume.
run_tick green MAIN_RUN_CONCLUSION=success || true
grep -q '"event": "main_healthy"' "$tmp/green-events.jsonl" && pass "main_healthy emitted" || fail "main_healthy event missing"
if grep -qE '(^| )run( |$)' "$opencode_log"; then pass "build resumed on green main"; else fail "build did not resume"; fi

# A failed QA deploy signal takes the same path.
printf '{"qa_deploy":"failure"}\n' > "$tmp/signal.json"
if run_tick qa FACTORY_MAIN_HEALTH_SIGNAL="$tmp/signal.json" MAIN_RUN_CONCLUSION=success; then pass "qa signal tick finishes"; else fail "qa signal tick failed"; fi
grep -q 'qa-deploy-failed' "$tmp/qa-events.jsonl" && pass "qa deploy failure triggers main_broken" || fail "qa deploy failure ignored"

# A forced session failure appends exactly one bounded lesson.
: > "$tmp/LESSONS.md"
if run_tick lesson FAIL_OPENCODE=1 FACTORY_ON_USAGE_FILLED=skip MAIN_RUN_CONCLUSION=success; then
  fail "forced failure tick unexpectedly succeeded"
else
  pass "forced failure tick fails"
fi
entries="$(grep -c '^### ' "$tmp/LESSONS.md" 2>/dev/null || echo 0)"
[[ "$entries" -eq 1 ]] && pass "one lesson recorded" || fail "expected one lesson, got $entries"
grep -q '#10' "$tmp/LESSONS.md" && pass "lesson names the issue" || fail "lesson missing the issue number"
grep -q 'build failed: gofmt' "$tmp/LESSONS.md" && pass "lesson has the failure excerpt" || fail "lesson missing the excerpt"
lines="$(awk '/^### /{n++} n==1 && /^```$/{c++} n==1' "$tmp/LESSONS.md" | wc -l)"
[[ "$lines" -le 24 ]] && pass "lesson excerpt is bounded" || fail "lesson excerpt too long"

# The builder is told to read the lessons file.
if grep -q 'LESSONS.md' "$SCRIPT_DIR/../../../.opencode/agents/builder.md"; then pass "builder references LESSONS.md"; else fail "builder does not reference LESSONS.md"; fi

echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
