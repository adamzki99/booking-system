#!/usr/bin/env bash
# Print a deterministic tree hash for an installed skill directory.
#
# The hash covers every file path and its content (symlinks by target) except
# .source itself, so a one-line change to a vendored SKILL.md changes the hash.
# Usage: bash dev-ops/scripts/skill-tree-hash.sh <skill-dir>
set -euo pipefail

[[ -d "${1:-}" ]] || { echo "usage: $0 <skill-dir>" >&2; exit 2; }

python3 - "$1" <<'PY'
import hashlib
import os
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
digest = hashlib.sha256()
for path in sorted(root.rglob("*")):
    rel = path.relative_to(root).as_posix()
    if rel == ".source":
        continue
    if path.is_symlink():
        payload = b"symlink:" + os.readlink(path).encode("utf-8", "surrogateescape")
    elif path.is_file():
        payload = path.read_bytes()
    else:
        continue
    digest.update(rel.encode("utf-8", "surrogateescape"))
    digest.update(b"\0")
    digest.update(hashlib.sha256(payload).hexdigest().encode("ascii"))
    digest.update(b"\n")
print(digest.hexdigest())
PY
