#!/usr/bin/env bash
# create-issue.sh validates before calling gh (issue #204).
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." >/dev/null && pwd)"
SCRIPT="$ROOT/dev-ops/scripts/create-issue.sh"
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); }
fail() { echo "FAIL: $*" >&2; FAIL=$((FAIL + 1)); }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
gh_log="$tmp/gh.log"
: > "$gh_log"
cat > "$tmp/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
printf 'https://github.com/owner/repo/issues/1\n'
SH
chmod +x "$tmp/bin/gh"

printf '# Not a valid issue body\n\nJust some text.\n' > "$tmp/invalid.md"
set +e
PATH="$tmp/bin:$PATH" GH_LOG="$gh_log" bash "$SCRIPT" --title "Bad" --body-file "$tmp/invalid.md" >"$tmp/invalid.out" 2>&1
rc=$?
set -e
[[ "$rc" -ne 0 ]] && pass "invalid body exits non-zero" || fail "invalid body accepted"
[[ ! -s "$gh_log" ]] && pass "invalid body makes no gh call" || fail "gh was called for an invalid body"
grep -qi "acceptance" "$tmp/invalid.out" && pass "validator message is shown" || fail "validator message missing"

cat > "$tmp/valid.md" <<'MD'
## Problem Statement

Something is wrong.

## Motivation

It matters.

## Relevant Repository Context

- `README.md`

## Functional Requirements

- Fix it.

## Acceptance Criteria

- [ ] It is fixed.

## Implementation Tasks

1. Fix it.

## Testing and Validation

Run the tests.

## Constraints and Considerations

- None.
MD
PATH="$tmp/bin:$PATH" GH_LOG="$gh_log" bash "$SCRIPT" --title "Good issue" --body-file "$tmp/valid.md" >/dev/null
grep -q 'issue create --title Good issue --body-file' "$gh_log" \
  && pass "valid body reaches gh issue create" || fail "gh issue create not called"

echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
