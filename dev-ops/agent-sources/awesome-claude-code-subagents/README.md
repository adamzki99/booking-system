# awesome-claude-code-subagents (vendored subagent prompts)

- Source: https://github.com/VoltAgent/awesome-claude-code-subagents
- Commit: d58092ecba03def44ffe690bd7deeecef6f01a07
- License: MIT (see `LICENSE`)

The subagent prompts were converted into OpenCode agent files under
`.opencode/agents/`. Conversion keeps the original role prompt and replaces the
Claude Code frontmatter:

- `name` becomes the file name.
- `description` is kept.
- `mode: subagent` is added.
- `tools` becomes explicit OpenCode V2 permission rules (deny by default,
  allow the matching read/grep/glob/edit actions and a curated shell list).
- `model` is dropped; the factory routes models through `models.yaml`.
- The inter-agent "Communication Protocol" block is removed.

Imported: accessibility-tester, api-designer, code-reviewer, context-manager,
debugger, dependency-manager, devops-engineer, docker-expert,
documentation-engineer, golang-pro, postgres-pro, prompt-engineer,
refactoring-specialist, test-automator, typescript-pro,
workflow-orchestrator.

These are interactive/general subagents. They are not named by the factory
prompts, so factory sessions do not load them.
