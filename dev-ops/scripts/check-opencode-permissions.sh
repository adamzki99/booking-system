#!/usr/bin/env bash
# Resolve OpenCode V2 permissions per agent and compare them with expected
# outcomes, so a config change that locks agents out (or lets them past a
# hard deny) fails CI. validate-opencode-config.sh only checks the schema;
# this checks what each agent may actually do.
#
# Usage: bash dev-ops/scripts/check-opencode-permissions.sh [repo-root] [cases-file]
#
# Cases file: one case per line, tab-separated:
#   <agent> <action> <resource> <expected: allow|ask|deny>
# Blank lines and lines starting with # are ignored. Use single commands
# only: the checker does not emulate OpenCode's shell scanner, which splits
# compound commands into several checks.
#
# Shared hard-deny rules are copied into every factory agent because OpenCode
# does not merge permissions across files. They sit between the
# "BEGIN shared hard denies" and "END shared hard denies" markers and must be
# identical in every agent file; this script fails and names the file when
# they drift. Role-specific rules go after the END marker and are covered by
# the cases table instead.
#
# Rule order follows https://opencode.ai/docs/permissions: OpenCode defaults,
# then the built-in agent's own policy, then opencode.jsonc "permissions",
# then the agent file's "permissions". The last matching rule wins.
set -euo pipefail

ROOT="${1:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
CASES="${2:-$ROOT/dev-ops/scripts/opencode-permission-cases.tsv}"
PYTHON="${PYTHON:-python3}"

[[ -f "$ROOT/opencode.jsonc" ]] || { echo "missing $ROOT/opencode.jsonc" >&2; exit 2; }
[[ -f "$CASES" ]] || { echo "missing cases file $CASES" >&2; exit 2; }

"$PYTHON" -I - "$ROOT" "$CASES" <<'PY'
import json, pathlib, re, sys

root = pathlib.Path(sys.argv[1])
cases_path = pathlib.Path(sys.argv[2])
errors = []

def strip_jsonc(text):
    """Remove // and /* */ comments and trailing commas, outside strings."""
    out, i, n, in_str = [], 0, len(text), False
    while i < n:
        c = text[i]
        if in_str:
            out.append(c)
            if c == "\\" and i + 1 < n:
                out.append(text[i + 1]); i += 2; continue
            if c == '"':
                in_str = False
            i += 1; continue
        if c == '"':
            in_str = True; out.append(c); i += 1; continue
        if text.startswith("//", i):
            j = text.find("\n", i); i = n if j < 0 else j; continue
        if text.startswith("/*", i):
            j = text.find("*/", i + 2); i = n if j < 0 else j + 2; continue
        out.append(c); i += 1
    return re.sub(r",(\s*[\]}])", r"\1", "".join(out))

config = json.loads(strip_jsonc((root / "opencode.jsonc").read_text(encoding="utf-8")))
global_rules = config.get("permissions", [])
if not isinstance(global_rules, list):
    sys.exit("opencode.jsonc: permissions must be a V2 rule array")

for rule in global_rules:
    if rule.get("action") == "*" and rule.get("resource") == "*" and rule.get("effect") == "deny":
        errors.append("opencode.jsonc: global '*' deny found. It applies to the built-in build/plan "
                      "agents too and locks normal sessions out; put it at the top of each factory "
                      "agent file instead.")

RULE_RE = re.compile(r'^\s*-\s*\{\s*action:\s*"?([^",}]+?)"?\s*,\s*resource:\s*"([^"]*)"\s*,\s*effect:\s*(allow|ask|deny)\s*\}\s*$')

SHARED_BEGIN = "BEGIN shared hard denies"
SHARED_END = "END shared hard denies"

parsed_agents = {}

def parse_agent(name):
    """Parse one agent file once: all rules, the marked shared block, markers."""
    if name in parsed_agents:
        return parsed_agents[name]
    path = root / ".opencode" / "agents" / f"{name}.md"
    result = {"path": path, "exists": path.exists(), "rules": [], "shared": [], "begin": 0, "end": 0}
    parsed_agents[name] = result
    if not result["exists"]:
        return result
    lines = path.read_text(encoding="utf-8").splitlines()
    if not lines or lines[0].strip() != "---":
        errors.append(f"{path}: no frontmatter"); return result
    in_perm = in_shared = False
    for no, line in enumerate(lines[1:], start=2):
        if line.strip() == "---":
            break
        if re.match(r"^permissions:\s*$", line):
            in_perm = True; continue
        if not in_perm or not line.strip():
            continue
        if line.strip().startswith("#"):
            if SHARED_BEGIN in line:
                in_shared = True; result["begin"] += 1
            elif SHARED_END in line:
                in_shared = False; result["end"] += 1
            continue
        if not line.startswith(" "):
            in_perm = False; continue
        m = RULE_RE.match(line)
        if not m:
            errors.append(f"{path}:{no}: rule not in the '- {{ action: x, resource: \"y\", effect: z }}' form this checker reads")
            continue
        rule = {"action": m.group(1), "resource": m.group(2), "effect": m.group(3)}
        result["rules"].append(rule)
        if in_shared:
            result["shared"].append((rule["action"], rule["resource"], rule["effect"]))
    if in_shared:
        errors.append(f"{path}: shared hard-deny block is not closed with '{SHARED_END}'")
    return result

def agent_rules(name):
    parsed = parse_agent(name)
    return parsed["rules"] if parsed["exists"] else None

# OpenCode's base policy and the shipped agents' additions (docs: Defaults).
BASE = [("*", "*", "allow"), ("read", "*.env", "ask"), ("read", "*.env.*", "ask"), ("read", "*.env.example", "allow")]
BUILTIN = {
    "build": [("question", "*", "allow")],
    "plan": [("question", "*", "allow"), ("edit", "*", "deny"), ("edit", "~/.opencode/plan/*", "allow")],
    "general": [("question", "*", "deny"), ("subagent", "*", "deny")],
}

def glob_match(pattern, value):
    rx = "".join(".*" if ch == "*" else "." if ch == "?" else re.escape(ch) for ch in pattern)
    return re.fullmatch(rx, value, re.S) is not None

def matches(rule, action, resource):
    ra, rr, _ = rule
    if not glob_match(ra, action):
        return False
    if glob_match(rr, resource):
        return True
    # A shell pattern ending in " *" also matches the bare command.
    return action == "shell" and rr.endswith(" *") and glob_match(rr[:-2], resource)

cache = {}
def ruleset(agent):
    if agent not in cache:
        own = agent_rules(agent)
        if own is None and agent not in BUILTIN:
            errors.append(f"unknown agent '{agent}' (no .opencode/agents/{agent}.md and not a modelled built-in)")
            own = []
        rules = list(BASE) + BUILTIN.get(agent, [])
        rules += [(r["action"], r["resource"], r["effect"]) for r in global_rules]
        rules += [(r["action"], r["resource"], r["effect"]) for r in (own or [])]
        cache[agent] = rules
    return cache[agent]

def resolve(agent, action, resource):
    effect, why = "ask", "no rule matched"
    for rule in ruleset(agent):
        if matches(rule, action, resource):
            effect, why = rule[2], f'{rule[0]} "{rule[1]}" {rule[2]}'
    return effect, why

# Factory agents must start from deny-all so unattended runs never ask.
for path in sorted((root / ".opencode" / "agents").glob("*.md")):
    rules = agent_rules(path.stem) or []
    if not rules or (rules[0]["action"], rules[0]["resource"], rules[0]["effect"]) != ("*", "*", "deny"):
        errors.append(f"{path}: first permission rule must be {{ action: \"*\", resource: \"*\", effect: deny }}")

# OpenCode does not merge permissions across files, so the shared hard-deny
# rules are copied into every factory agent. Compare the marked copies so an
# edit to one file cannot silently drift from the others. Role-specific rules
# belong after the END marker and are covered by the cases table instead.
factory_agents = sorted(p.stem for p in (root / ".opencode" / "agents").glob("*.md"))
shared_blocks = {}
for name in factory_agents:
    parsed = parse_agent(name)
    if parsed["begin"] != 1 or parsed["end"] != 1:
        errors.append(f'{parsed["path"]}: expected one "{SHARED_BEGIN}" and one "{SHARED_END}" marker, found {parsed["begin"]} and {parsed["end"]}')
    if not parsed["shared"]:
        errors.append(f'{parsed["path"]}: the shared hard-deny block is empty')
    shared_blocks[name] = tuple(parsed["shared"])

if shared_blocks:
    from collections import Counter
    counts = Counter(shared_blocks.values())
    reference = counts.most_common(1)[0][0]
    ref_name = next(n for n in factory_agents if shared_blocks[n] == reference)
    for name in factory_agents:
        block = shared_blocks[name]
        if block == reference:
            continue
        ref_count, block_count = Counter(reference), Counter(block)
        missing = list((ref_count - block_count).elements())
        extra = list((block_count - ref_count).elements())
        detail = []
        if missing: detail.append(f"missing {missing}")
        if extra: detail.append(f"extra {extra}")
        if not detail: detail.append("same rules in a different order")
        errors.append(f'{root / ".opencode" / "agents" / (name + ".md")}: shared hard-deny block differs from {ref_name}.md: ' + "; ".join(detail))

passed = failed = 0
for no, raw in enumerate(cases_path.read_text(encoding="utf-8").splitlines(), start=1):
    if not raw.strip() or raw.lstrip().startswith("#"):
        continue
    parts = raw.split("\t")
    if len(parts) != 4 or parts[3] not in ("allow", "ask", "deny"):
        errors.append(f"{cases_path}:{no}: expected 4 tab-separated fields ending in allow|ask|deny")
        continue
    agent, action, resource, expected = parts
    got, why = resolve(agent, action, resource)
    if got == expected:
        passed += 1
    else:
        failed += 1
        print(f"FAIL {agent:<9} {action} {resource!r}: expected {expected}, got {got} (last match: {why})")

for e in errors:
    print(f"ERROR {e}")
print(f"{passed} passed, {failed} failed, {len(errors)} errors")
sys.exit(1 if failed or errors else 0)
PY
