#!/usr/bin/env bash
# Factory worktree handling for tick.sh (issue #191).
#
# - node_modules survives the per-tick clean
# - a worktree dirty for three ticks is rescued to factory/rescue-* and reset
# - an unusable worktree path is fatal and starts no session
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
elif [[ "$1 $2" == "issue list" || "$1 $2" == "pr list" || "$1 $2" == "label list" ]]; then
  printf '[]\n'
elif [[ "$1 $2" == "api graphql" ]]; then
  printf '{"data":{"user":{"projectsV2":{"nodes":[]}},"organization":{"projectsV2":{"nodes":[]}}}}\n'
else
  printf '[]\n'
fi
SH

cat > "$stubs/opencode" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == "models" ]]; then exit 0; fi
printf '%s\n' "$*" >> "$OPENCODE_LOG"
if [[ "${1:-}" == "--version" ]]; then printf 'test\n'; fi
exit 0
SH
chmod +x "$stubs"/*

origin="$tmp/origin.git"; seed="$tmp/seed"; worktree="$tmp/runtime"
"$git_bin" init -q --bare "$origin"
"$git_bin" -C "$origin" symbolic-ref HEAD refs/heads/main
"$git_bin" init -q "$seed"
"$git_bin" -C "$seed" config user.email "fixture@example.invalid"
"$git_bin" -C "$seed" config user.name "fixture"
mkdir -p "$seed/.opencode/agents" "$seed/dev-ops/scripts" "$seed/product/frontend"
printf '{}\n' > "$seed/product/frontend/package.json"
printf 'node_modules/\n' > "$seed/.gitignore"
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

run_tick() { # $1 log name; extra args passed through
  local name="$1"; shift
  : > "$gh_log"; : > "$opencode_log"
  env -u GH_TOKEN -u GITHUB_TOKEN \
    HOME="$tmp/home" PATH="$stubs:$PATH" REAL_PYTHON="$real_python" MINT_COUNTER="$tmp/mint-counter" \
    GH_LOG="$gh_log" OPENCODE_LOG="$opencode_log" \
    FACTORY_WORKTREE="$worktree" FACTORY_CONTAINER_MODE=0 \
    FACTORY_LOG_FILE="$tmp/$name-events.jsonl" \
    FACTORY_METRICS_DIR="$tmp/$name-metrics" \
    FACTORY_SESSION_LOG_DIR="$tmp/$name-sessions" \
    FACTORY_LESSONS_FILE="$tmp/LESSONS.md" \
    FACTORY_CLAIM_DIR="$tmp/$name-claims" \
    FACTORY_LOGIN="factory-bot" FACTORY_TRUSTED_LOGINS="owner" \
    FACTORY_GITHUB_APP_ID="123" FACTORY_GITHUB_APP_PRIVATE_KEY_FILE="$key" \
    FACTORY_GH_RETRIES=1 FACTORY_SESSION_TIMEOUT=30 \
    FACTORY_PRESERVE_SESSION_LOGS=never FACTORY_LOG_SESSION_OUTPUT=metadata \
    FACTORY_OTLP_TRACES_ENDPOINT="" \
    bash "$TICK" --dry-run "$@" >"$tmp/$name.log" 2>&1
}

# A: node_modules survives the clean.
mkdir -p "$worktree/product/frontend/node_modules/demo"
printf 'cached\n' > "$worktree/product/frontend/node_modules/demo/index.js"
if run_tick cache; then pass "cache: tick succeeds"; else fail "cache: tick failed"; cat "$tmp/cache.log" >&2; fi
[[ -f "$worktree/product/frontend/node_modules/demo/index.js" ]] \
  && pass "node_modules survives a tick" || fail "node_modules was removed"

# B: dirty for three ticks is rescued and reset.
printf 'work in progress\n' > "$worktree/wip.txt"
for n in 1 2; do
  run_tick "dirty$n" || true
  [[ -f "$worktree/wip.txt" ]] && pass "dirty tick $n preserves the worktree" || fail "dirty tick $n discarded work early"
done
run_tick dirty3 || true
if "$git_bin" -C "$worktree" branch --list 'factory/rescue-*' | grep -q .; then
  pass "third dirty tick creates a rescue branch"
else
  fail "no factory/rescue-* branch after three dirty ticks"
fi
if [[ -z "$("$git_bin" -C "$worktree" status --porcelain)" ]]; then
  pass "worktree is clean after the rescue"
else
  fail "worktree still dirty after the rescue"; "$git_bin" -C "$worktree" status --porcelain >&2
fi

# C: an unusable worktree path is fatal and starts no session.
blocked="$tmp/not-a-directory"
printf 'blocked\n' > "$blocked"
set +e
env -u GH_TOKEN -u GITHUB_TOKEN \
  HOME="$tmp/home" PATH="$stubs:$PATH" REAL_PYTHON="$real_python" MINT_COUNTER="$tmp/mint-counter" \
  GH_LOG="$gh_log" OPENCODE_LOG="$opencode_log" \
  FACTORY_WORKTREE="$blocked" FACTORY_CONTAINER_MODE=0 \
  FACTORY_LOG_FILE="$tmp/bad-events.jsonl" FACTORY_SESSION_LOG_DIR="$tmp/bad-sessions" \
  FACTORY_LESSONS_FILE="$tmp/LESSONS.md" \
  FACTORY_CLAIM_DIR="$tmp/bad-claims" FACTORY_LOGIN="factory-bot" \
  bash "$TICK" --dry-run >"$tmp/bad.log" 2>&1
rc=$?
set -e
[[ "$rc" -ne 0 ]] && pass "unusable worktree exits non-zero" || fail "unusable worktree accepted"
grep -q "could not create isolated factory worktree" "$tmp/bad.log" \
  && pass "unusable worktree reports isolation error" || fail "isolation error missing"
if grep -qE '(^| )run( |$)' "$opencode_log"; then fail "a session started without a worktree"; else pass; fi

echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
