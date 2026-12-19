#!/usr/bin/env bash
# Replay the benchmark manifest in a scratch clone and append scored rows.
#
# Usage: replay.sh [--issue N]... [--manifest FILE] [--results FILE] [--agent-cmd CMD]
#                  [--check-cmd CMD] [--arch-cmd CMD] [--stub-gh]
#
# The agent command runs inside the scratch clone; it must not push. With
# --stub-gh a logging gh stub is placed first on PATH and any write call is
# recorded in <scratch>/gh-writes.log.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." >/dev/null && pwd)"
MANIFEST="$ROOT/dev-ops/factory/bench/manifest.yaml"
RESULTS="$ROOT/dev-ops/factory/bench/results.tsv"
AGENT_CMD="true"
CHECK_CMD="true"
ARCH_CMD=""
STUB_GH=0
ONLY=()
SCRATCH_ROOT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --issue) ONLY+=("$2"); shift 2 ;;
    --results) RESULTS="$2"; shift 2 ;;
    --manifest) MANIFEST="$2"; shift 2 ;;
    --agent-cmd) AGENT_CMD="$2"; shift 2 ;;
    --check-cmd) CHECK_CMD="$2"; shift 2 ;;
    --arch-cmd) ARCH_CMD="$2"; shift 2 ;;
    --stub-gh) STUB_GH=1; shift ;;
    --scratch) SCRATCH_ROOT="$2"; shift 2 ;;
    -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

[[ -f "$MANIFEST" ]] || { echo "missing manifest: $MANIFEST" >&2; exit 2; }
mkdir -p "$(dirname "$RESULTS")"
if [[ ! -f "$RESULTS" ]]; then
  printf 'issue\tbase_sha\thidden_pass\ttier\tcheck_pass\tdiff_lines\tarch_violations\ttokens\twall_ms\n' > "$RESULTS"
fi

entries="$(python3 - "$MANIFEST" "${ONLY[@]}" <<'PY'
import sys, yaml
with open(sys.argv[1], encoding="utf-8") as f:
    data = yaml.safe_load(f) or {}
only = {str(n) for n in sys.argv[2:]}
for item in data.get("benchmarks") or []:
    if only and str(item["issue"]) not in only:
        continue
    tests = "\x1f".join(item.get("hidden_tests") or [])
    print("\x1f".join(str(item.get(k) or "") for k in
                      ("issue", "base_sha", "solution_sha", "tier", "area")) + "\x1f" + tests)
PY
)"

runs=0
while IFS=$'\x1f' read -r issue base solution tier area tests; do
  [[ -n "$issue" ]] || continue
  # A shallow CI checkout may not contain the historical commits.
  for commit in "$base" "$solution"; do
    if ! git -C "$ROOT" cat-file -e "${commit}^{tree}" 2>/dev/null; then
      git -C "$ROOT" fetch -q origin "$commit" \
        || { echo "cannot fetch benchmark commit $commit" >&2; exit 1; }
    fi
  done
  scratch="$(mktemp -d ${SCRATCH_ROOT:+-p "$SCRATCH_ROOT"} replay-$issue-XXXXXX)"
  repo="$scratch/repo"
  git clone -q --no-checkout "$ROOT" "$repo"
  git -C "$repo" checkout -q "$base"

  IFS=$'\x1f' read -ra test_files <<< "$tests"
  for test_file in "${test_files[@]}"; do
    [[ -n "$test_file" ]] || continue
    mkdir -p "$repo/$(dirname "$test_file")"
    git -C "$ROOT" show "$solution:$test_file" > "$repo/$test_file" 2>/dev/null || true
  done

  start_ms="$(date +%s%3N)"
  if [[ "$STUB_GH" == 1 ]]; then
    mkdir -p "$scratch/bin"
    cat > "$scratch/bin/gh" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" issue create "*|*" issue comment "*|*" pr create "*|*" pr merge "*|*" pr edit "*|*" issue edit "*|*" push "*)
    printf '%s\n' "$*" >> "$GH_WRITES_LOG" ;;
esac
printf '[]\n'
SH
    chmod +x "$scratch/bin/gh"
  fi
  ( cd "$repo" && PATH="$scratch/bin:$PATH" GH_WRITES_LOG="$scratch/gh-writes.log" \
      timeout "${REPLAY_TIMEOUT:-1800}" bash -c "$AGENT_CMD" ) > "$scratch/agent.log" 2>&1 || true
  wall_ms=$(( $(date +%s%3N) - start_ms ))

  diff_lines="$(git -C "$repo" add -A >/dev/null 2>&1; git -C "$repo" diff --cached --numstat | awk '{a+=$1; d+=$2} END {print a+d+0}')"
  arch_violations=0
  if [[ -n "$ARCH_CMD" ]]; then
    out="$( cd "$repo" && bash -c "$ARCH_CMD" 2>/dev/null || true )"
    arch_violations="$(printf '%s\n' "$out" | grep -c . || true)"
  fi
  tokens=0
  if [[ -f "$repo/factory-events.jsonl" ]]; then
    tokens="$(python3 - "$repo/factory-events.jsonl" <<'PY'
import json, sys
total = 0
for line in open(sys.argv[1], encoding="utf-8"):
    try:
        event = json.loads(line)
    except ValueError:
        continue
    for key in ("input_tokens", "output_tokens"):
        try:
            total += int(event.get(key) or 0)
        except (TypeError, ValueError):
            pass
print(total)
PY
)"
  fi
  check_pass=0
  if ( cd "$repo" && bash -c "$CHECK_CMD" ) > "$scratch/check.log" 2>&1; then check_pass=1; fi

  hidden_pass=0
  if [[ ${#test_files[@]} -gt 0 ]]; then
    passed=0; total=0
    for test_file in "${test_files[@]}"; do
      [[ -n "$test_file" && -f "$repo/$test_file" ]] || continue
      total=$((total + 1))
      if ( cd "$repo" && case "$test_file" in
            *.py) python3 -m pytest -q "$test_file" ;;
            *.sh) bash "$test_file" ;;
            *) true ;;
          esac ) > "$scratch/hidden.log" 2>&1; then
        passed=$((passed + 1))
      fi
    done
    [[ "$total" -gt 0 ]] && hidden_pass="$(python3 -c "print(round($passed/$total, 3))")"
  fi

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$issue" "$base" "$hidden_pass" "$tier" "$check_pass" "$diff_lines" "$arch_violations" "$tokens" "$wall_ms" >> "$RESULTS"
  echo "replayed #$issue ($tier/$area): hidden=$hidden_pass check=$check_pass diff=$diff_lines arch=$arch_violations tokens=$tokens wall_ms=$wall_ms"
  runs=$((runs + 1))
done <<< "$entries"

[[ "$runs" -gt 0 ]] || { echo "no benchmark entries selected" >&2; exit 1; }
