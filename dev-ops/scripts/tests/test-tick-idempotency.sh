#!/usr/bin/env bash
# Idempotency marker checks for tick.sh.
#
# A stubbed gh exercises the public --dry-run interface so fail-closed marker
# checks, infrastructure propagation and author filtering can be tested without
# network access or live issues.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null && pwd)"
TICK="$SCRIPT_DIR/../../factory/tick.sh"
PASS=0; FAIL=0
fail() { echo "FAIL: $*" >&2; FAIL=$((FAIL + 1)); }
pass() { PASS=$((PASS + 1)); }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
git_bin="$(command -v git)"
stubs="$tmp/bin"; mkdir -p "$stubs"
gh_log="$tmp/gh.log"; opencode_log="$tmp/opencode.log"
: > "$gh_log"; : > "$opencode_log"

cat > "$stubs/gh" <<'PY'
#!/usr/bin/env python3
import json
import os
import sys

args = sys.argv[1:]
with open(os.environ["GH_LOG"], "a", encoding="utf-8") as log:
    log.write(" ".join(args) + "\n")
with open(os.environ["GH_FIXTURE"], encoding="utf-8") as fixture_file:
    fixture = json.load(fixture_file)


def option(name):
    try:
        return args[args.index(name) + 1]
    except (ValueError, IndexError):
        return ""


def trusted(items):
    for item in items:
        if isinstance(item, dict):
            item.setdefault("author", {"login": "owner"})
    return items


def comments(number):
    return {"comments": []}


if args[:2] == ["repo", "view"]:
    print(json.dumps({"nameWithOwner": "owner/repo", "owner": {"login": "owner"}}))
elif args[:2] == ["issue", "list"]:
    items = trusted(fixture.get("build_issues", [])) if option("--label") else trusted(fixture.get("issues", []))
    limit = int(option("--limit") or 0)
    print(json.dumps(items[:limit] if limit else items))
elif args[:2] == ["issue", "view"]:
    number = int(args[2])
    item = next((i for i in fixture.get("issues", []) + fixture.get("build_issues", []) if i["number"] == number), {})
    fields = option("--json")
    if fields == "comments":
        if number in fixture.get("fail_comment_issues", []):
            print("comment query failed", file=sys.stderr)
            raise SystemExit(1)
        if option("--jq"):
            marker = "<!-- factory:plan -->" if "factory:plan" in option("--jq") else "<!-- factory:build -->"
            print("true" if any(marker in (c.get("body") or "") for c in item.get("comments", [])) else "false")
        else:
            comments = item.get("comments", [])
            print(json.dumps({"comments": comments}))
    elif fields == "labels":
        for label in item.get("labels", []):
            print(label["name"])
    elif fields == "body":
        print(item.get("body", ""))
    else:
        print(json.dumps(item))
elif args[:2] == ["pr", "list"]:
    if fixture.get("fail_pr_list"):
        print("pr list failed", file=sys.stderr)
        raise SystemExit(1)
    head = option("--head")
    prs = fixture.get("prs", [])
    if head:
        prs = [pr for pr in prs if pr.get("headRefName") == head]
        if option("--jq"):
            print(prs[0]["number"] if prs else "")
        else:
            print(json.dumps(prs))
    else:
        print(json.dumps(prs))
elif args[:2] == ["pr", "view"]:
    number = int(args[2])
    if number in fixture.get("fail_pr_comment_prs", []):
        print("pr comment query failed", file=sys.stderr)
        raise SystemExit(1)
    item = next((pr for pr in fixture.get("prs", []) if pr["number"] == number), {})
    fields = option("--json")
    if fields == "comments":
        print(json.dumps({"comments": item.get("comments", [])}))
    else:
        print(json.dumps(item))
elif args[:2] == ["label", "list"]:
    print(json.dumps([{"name": "owner approved"}, {"name": "plan-task"}]))
elif args[:2] == ["api", "graphql"]:
    print(json.dumps({"data": {"user": {"projectsV2": {"nodes": []}}, "organization": {"projectsV2": {"nodes": []}}}}))
elif args and args[0] == "api" and any("/timeline" in arg for arg in args):
    import re as _re
    m = _re.search(r'/issues/(\d+)/timeline', " ".join(args))
    num = int(m.group(1)) if m else 0
    item = next((i for i in fixture.get("issues", []) + fixture.get("build_issues", []) if i.get("number") == num), {})
    timeline = item.get("timeline", [{"event": "labeled", "label": {"name": "owner approved"}, "actor": {"login": "owner"}}])
    print(json.dumps(timeline))
elif args and args[0] == "api" and any("issues?" in arg for arg in args):
    print(json.dumps(trusted(fixture.get("issues", []))))
else:
    print("[]")
PY

cat > "$stubs/opencode" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$OPENCODE_LOG"
if [[ "${1:-}" == "--version" ]]; then printf 'test\n'; fi
exit 0
SH
chmod +x "$stubs/gh" "$stubs/opencode"

setup_origin() {
  local origin="$1" seed="$2"
  "$git_bin" init -q --bare "$origin"
  "$git_bin" -C "$origin" symbolic-ref HEAD refs/heads/main
  "$git_bin" init -q "$seed"
  "$git_bin" -C "$seed" config user.email "idempotency-test@example.invalid"
  "$git_bin" -C "$seed" config user.name "idempotency-test"
  mkdir -p "$seed/.opencode/agents" "$seed/dev-ops/scripts"
  printf '# builder\n' > "$seed/.opencode/agents/builder.md"
  printf '{"approved": true}\n' > "$seed/opencode.jsonc"
  printf '# repo rules\n' > "$seed/AGENTS.md"
  cp "$SCRIPT_DIR/../check-acceptance-criteria.sh" "$seed/dev-ops/scripts/check-acceptance-criteria.sh"
  "$git_bin" -C "$seed" add -A
  "$git_bin" -C "$seed" commit -qm "idempotency fixture"
  "$git_bin" -C "$seed" branch -M main
  "$git_bin" -C "$seed" remote add origin "$origin"
  "$git_bin" -C "$seed" push -q origin main
  python3 "$SCRIPT_DIR/../../factory/lib/factory.py" guardrail-manifest "$seed" HEAD > "$seed.guardrail-manifest.json"
  "$git_bin" -C "$seed" checkout -q -b factory-guardrail-approved
  cp "$seed.guardrail-manifest.json" "$seed/guardrail-manifest.json"
  "$git_bin" -C "$seed" add guardrail-manifest.json
  "$git_bin" -C "$seed" commit -qm "guardrail manifest"
  "$git_bin" -C "$seed" push -q origin factory-guardrail-approved
  "$git_bin" -C "$seed" checkout -q main
}

run_tick() {
  local name="$1" fixture="$2" expected_rc="${3:-0}"
  local origin="$tmp/$name-origin.git" seed="$tmp/$name-seed" worktree="$tmp/$name-worktree"
  local events="$tmp/$name-events.jsonl" output="$tmp/$name-output.log"
  setup_origin "$origin" "$seed"
  "$git_bin" clone -q "$origin" "$worktree"
  : > "$gh_log"; : > "$opencode_log"
  set +e
  PATH="$stubs:$PATH" \
    PYTHONDONTWRITEBYTECODE=1 \
    FACTORY_WORKTREE="$worktree" \
    FACTORY_LOG_FILE="$events" \
    FACTORY_METRICS_DIR="$tmp/$name-metrics" \
    FACTORY_SESSION_LOG_DIR="$tmp/$name-sessions" \
    FACTORY_CLAIM_DIR="$tmp/$name-claims" \
    FACTORY_LOGIN="${FACTORY_LOGIN_OVERRIDE:-factory-bot}" \
    FACTORY_TRUSTED_LOGINS="owner" \
    FACTORY_GH_RETRIES=1 \
    FACTORY_OTLP_TRACES_ENDPOINT="" \
    GH_FIXTURE="$fixture" GH_LOG="$gh_log" OPENCODE_LOG="$opencode_log" \
    bash "$TICK" --dry-run >"$output" 2>&1
  RC=$?
  set -e
  if [[ "$RC" -ne "$expected_rc" ]]; then
    fail "$name: tick exited $RC, expected $expected_rc"
    cat "$output" >&2
    return 1
  fi
  return 0
}

# Assert an event with a field value exists. Usage:
#   assert_event_field <name> <events> <event> <field> <value>
assert_event_field() {
  local label="$1" events="$2" event="$3" field="$4" value="$5"
  if python3 - "$events" "$event" "$field" "$value" <<'PY'
import json
import sys

path, event, field, value = sys.argv[1:]
with open(path, encoding="utf-8") as source:
    events = [json.loads(line) for line in source if line.strip()]
raise SystemExit(0 if any(e.get("event") == event and str(e.get(field)) == value for e in events) else 1)
PY
  then
    pass
  else
    fail "$label: missing $event event with $field=$value"
  fi
}

assert_no_dry_build() {
  local label="$1" events="$2"
  if python3 - "$events" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    events = [json.loads(line) for line in source if line.strip()]
raise SystemExit(0 if not any(e.get("event") == "dry_run" and e.get("kind") == "build" for e in events) else 1)
PY
  then
    pass
  else
    fail "$label: unexpected build dry-run"
  fi
}

assert_has_dry_build() {
  local label="$1" events="$2" issue="$3"
  if python3 - "$events" "$issue" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    events = [json.loads(line) for line in source if line.strip()]
expected = int(sys.argv[2])
raise SystemExit(0 if any(e.get("event") == "dry_run" and e.get("kind") == "build" and int(e.get("issue", 0)) == expected for e in events) else 1)
PY
  then
    pass
  else
    fail "$label: missing build dry-run for issue $issue"
  fi
}

# A failing gh comments query must skip the build candidate, not treat it as a
# missing marker, and must surface as a discovery failure in the parent shell.
cat > "$tmp/comment-infra.json" <<'JSON'
{
  "issues": [],
  "build_issues": [
    {"number": 10, "createdAt": "2026-01-01", "labels": [{"name": "owner approved"}], "body": "## Acceptance Criteria\n- [ ] Build issue\n", "comments": []}
  ],
  "fail_comment_issues": [10],
  "prs": []
}
JSON
if run_tick comment-infra "$tmp/comment-infra.json" 1; then
  assert_event_field comment-infra "$tmp/comment-infra-events.jsonl" marker_skip reason "build marker state unknown"
  assert_event_field comment-infra "$tmp/comment-infra-events.jsonl" discovery_failed infra_failure "1"
  assert_no_dry_build comment-infra "$tmp/comment-infra-events.jsonl"
fi

# A failing open-factory-PR query must skip the candidate and set INFRA_FAILURE
# in the parent shell so discovery_failed is emitted.
cat > "$tmp/open-pr-infra.json" <<'JSON'
{
  "issues": [],
  "build_issues": [
    {"number": 11, "createdAt": "2026-01-01", "labels": [{"name": "owner approved"}], "body": "## Acceptance Criteria\n- [ ] Build issue\n", "comments": []}
  ],
  "fail_pr_list": true,
  "prs": []
}
JSON
if run_tick open-pr-infra "$tmp/open-pr-infra.json" 1; then
  assert_event_field open-pr-infra "$tmp/open-pr-infra-events.jsonl" marker_skip reason "open factory PR state unknown"
  assert_event_field open-pr-infra "$tmp/open-pr-infra-events.jsonl" discovery_failed infra_failure "1"
  assert_no_dry_build open-pr-infra "$tmp/open-pr-infra-events.jsonl"
fi

# A build marker from another login is ignored; a factory-login marker skips.
cat > "$tmp/build-marker-author.json" <<'JSON'
{
  "issues": [],
  "build_issues": [
    {"number": 12, "createdAt": "2026-01-01", "labels": [{"name": "owner approved"}], "body": "## Acceptance Criteria\n- [ ] Outsider marker\n", "comments": [{"author": {"login": "owner"}, "body": "<!-- factory:build -->"}]}
  ],
  "prs": []
}
JSON
if run_tick build-marker-author "$tmp/build-marker-author.json"; then
  assert_has_dry_build build-marker-author "$tmp/build-marker-author-events.jsonl" 12
fi

cat > "$tmp/build-marker-factory.json" <<'JSON'
{
  "issues": [],
  "build_issues": [
    {"number": 13, "createdAt": "2026-01-01", "labels": [{"name": "owner approved"}], "body": "## Acceptance Criteria\n- [ ] Factory marker\n", "comments": [{"author": {"login": "factory-bot"}, "body": "<!-- factory:build -->"}]}
  ],
  "prs": []
}
JSON
if run_tick build-marker-factory "$tmp/build-marker-factory.json"; then
  assert_event_field build-marker-factory "$tmp/build-marker-factory-events.jsonl" marker_skip reason "already built"
  assert_no_dry_build build-marker-factory "$tmp/build-marker-factory-events.jsonl"
fi

# A failing PR comments query must skip the fix candidate and surface the
# infrastructure failure instead of treating the fix marker as absent.
cat > "$tmp/pr-marker-infra.json" <<'JSON'
{
  "issues": [],
  "build_issues": [],
  "prs": [
    {"number": 100, "headRefName": "factory/issue-20", "headRefOid": "sha-20", "mergeable": "MERGEABLE", "reviewDecision": "", "statusCheckRollup": [{"state": "FAILURE"}], "isDraft": false, "createdAt": "2026-01-01", "isCrossRepository": false, "author": {"login": "owner"}, "headRepositoryOwner": {"login": "owner"}, "body": "pr body", "comments": []}
  ],
  "fail_pr_comment_prs": [100]
}
JSON
if run_tick pr-marker-infra "$tmp/pr-marker-infra.json" 1; then
  assert_event_field pr-marker-infra "$tmp/pr-marker-infra-events.jsonl" marker_skip reason "PR marker state unknown"
  assert_event_field pr-marker-infra "$tmp/pr-marker-infra-events.jsonl" discovery_failed infra_failure "1"
fi

echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
