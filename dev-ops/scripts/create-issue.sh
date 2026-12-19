#!/usr/bin/env bash
# Create a GitHub issue only after its body passes the agentic template check.
#
# Usage: create-issue.sh --title "Title" --body-file /path/to/body.md
#
# Exits non-zero with the validator's message when the body is not valid, and
# makes no gh call in that case.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null && pwd)"
VALIDATOR="$SCRIPT_DIR/validate-issue-body.sh"

title=""
body_file=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --title)
      [[ $# -ge 2 ]] || { echo "--title requires a value" >&2; exit 2; }
      title="$2"; shift 2 ;;
    --body-file)
      [[ $# -ge 2 ]] || { echo "--body-file requires a value" >&2; exit 2; }
      body_file="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *)
      echo "unknown argument: $1" >&2
      exit 2 ;;
  esac
done

[[ -n "$title" ]] || { echo "--title is required" >&2; exit 2; }
[[ -n "$body_file" ]] || { echo "--body-file is required" >&2; exit 2; }
[[ -f "$body_file" ]] || { echo "body file not found: $body_file" >&2; exit 2; }

if ! bash "$VALIDATOR" "$body_file"; then
  echo "issue body failed validation; not creating the issue" >&2
  exit 1
fi

exec gh issue create --title "$title" --body-file "$body_file"
