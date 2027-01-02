#!/usr/bin/env bash
# Weekly factory delivery report (issue #209).
#
# Prints lead time, rework (fix attempts per merged PR), escaped defects and
# model/tier outcomes for the last seven days.
set -euo pipefail

DAYS=7
REPO=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --days) DAYS="$2"; shift 2 ;;
    --repo) REPO="$2"; shift 2 ;;
    -h|--help) sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

repo_args=()
[[ -n "$REPO" ]] && repo_args=(--repo "$REPO")
since="$(date -u -d "$DAYS days ago" +%Y-%m-%d 2>/dev/null || date -u -v-"${DAYS}"d +%Y-%m-%d)"

issues="$(gh issue list --state closed --search "closed:>=$since" --limit 500 \
  --json number,createdAt,closedAt "${repo_args[@]}")"
prs="$(gh pr list --state merged --search "merged:>=$since" --limit 500 \
  --json number,title,body,comments "${repo_args[@]}")"
bugs="$(gh issue list --label bug --state all --search "created:>=$since" --limit 500 \
  --json number "${repo_args[@]}")"

python3 - "$issues" "$prs" "$bugs" "$DAYS" <<'PY'
import datetime, json, re, statistics, sys

issues = json.loads(sys.argv[1] or "[]")
prs = json.loads(sys.argv[2] or "[]")
bugs = json.loads(sys.argv[3] or "[]")
days = sys.argv[4]

def parse(value):
    try:
        return datetime.datetime.fromisoformat((value or "").replace("Z", "+00:00"))
    except ValueError:
        return None

lead = []
for issue in issues:
    created, closed = parse(issue.get("createdAt")), parse(issue.get("closedAt"))
    if created and closed:
        lead.append((closed - created).total_seconds() / 3600)

print(f"# Factory delivery report (last {days} days)")
print()
print("## Lead time")
if lead:
    print(f"- Closed issues: {len(lead)}")
    print(f"- Median hours from creation to close: {statistics.median(lead):.1f}")
    print(f"- Average hours: {statistics.mean(lead):.1f}")
else:
    print("- No closed issues in the window")
print()
print("## Rework (fix attempts per merged PR)")
attempts = 0
for pr in prs:
    for comment in pr.get("comments") or []:
        if "factory:attempt" in (comment.get("body") or ""):
            attempts += 1
print(f"- Merged PRs: {len(prs)}")
print(f"- Fix attempts: {attempts}")
print(f"- Attempts per PR: {(attempts / len(prs)):.2f}" if prs else "- Attempts per PR: n/a")
print()
print("## Escaped defects")
print(f"- Bug issues created in the window: {len(bugs)}")
for bug in bugs[:20]:
    print(f"  - #{bug.get('number')}")
print()
print("## Model and tier outcomes")
groups = {}
for pr in prs:
    body = pr.get("body") or ""
    model = (re.search(r"^Model:\\s*(.+)$", body, re.M) or [None, "unknown"])[1].strip()
    tier = (re.search(r"^Tier:\\s*(.+)$", body, re.M) or [None, "unknown"])[1].strip()
    groups.setdefault((model, tier), 0)
    groups[(model, tier)] += 1
if groups:
    print("| Model | Tier | Merged PRs |")
    print("| --- | --- | --- |")
    for (model, tier), count in sorted(groups.items()):
        print(f"| {model} | {tier} | {count} |")
else:
    print("- No merged PRs in the window")
PY
