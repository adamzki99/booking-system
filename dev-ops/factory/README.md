# Software factory

The automation that turns GitHub issues into merged PRs.

## Set up a new factory host

### Docker (recommended)

Run the ticker as a long-running Docker container with Docker-in-Docker workers.
Each plan/build/fix session runs in a disposable `--rm` worker container that
clones the repo, pushes results to GitHub, and exits. See
[`docker/README.md`](docker/README.md).

```sh
cd dev-ops/factory/docker
cp .env.example .env
# edit .env
docker compose up -d --build
```

### Host install (legacy)

Run the guided installer from a checkout of this repository:

```sh
dev-ops/factory/setup-bot.sh
```

The installer asks for the GitHub App id, private key file, repository, trusted
human login(s), cron schedule, worktree location, session timeout (1 to 3300
seconds), and sandbox preference. It then:

- validates a short-lived installation token and derives the exact `[bot]` login,
- stores the private key and generated environment outside the checkout with
  restrictive permissions,
- creates a dedicated Python environment with PyJWT and PyYAML,
- configures HTTPS Git authentication and bot commit attribution,
- runs `tick.sh --dry-run`, and
- installs or refreshes one marked entry in the current user's crontab.

Create the GitHub App first at <https://github.com/settings/apps> and install it
on this repository only. Grant Contents, Issues, and Pull requests read/write,
plus Actions, Checks, and Metadata read. Do not grant Workflows or
Administration. Only the repository owner applies `owner approved`.

The Linux host needs `git`, `gh`, `opencode`, Python 3 with venv support,
`flock`, `timeout`, and cron. OpenCode must already be authenticated for the
model provider used by [`models.yaml`](models.yaml).

Use `--dry-run` to inspect the plan without writing files or contacting GitHub.
Use `--non-interactive` with explicit flags for automated provisioning. Cron
schedules use the host's local time. The generated files default to:

- `${XDG_CONFIG_HOME:-$HOME/.config}/booking-system-factory/`
- `${XDG_DATA_HOME:-$HOME/.local/share}/booking-system-factory/venv/`
- `${XDG_STATE_HOME:-$HOME/.local/state}/factory/`

Prefer running the scheduled job as a dedicated Unix user without personal
GitHub, SSH, Docker, or deployment credentials.

## OpenCode permissions and language servers

Checked on the factory host with OpenCode v2.4.1 (`opencode --version`).

### Config schema

- Valid key: `permissions`, an ordered array of
  `{ "action", "resource", "effect" }` rules (V2). The last matching rule wins.
- Deprecated key: `permission`, the V1 map keyed by tool. The four agent files
  use the V2 `permissions:` frontmatter list. The V1-only `temperature` field
  was removed.
- Keys verified against the published schema: `default_agent`, `formatter`,
  `watcher.ignore`, `compaction.auto`, `compaction.background`,
  `compaction.keep.tokens`, `compaction.buffer`, `experimental.todo`, and
  `permissions`.
- `experimental.background_compaction` is not in the v2.4.1 schema. The runtime
  drops it silently, so it is replaced by `compaction.background`.
- `opencode debug config --standalone` resolves `opencode.jsonc` as the only
  project document. The resolved top-level keys are `$schema`, `default_agent`,
  `permissions`, `watcher`, `formatter`, `compaction`, and `experimental`; the
  global `permissions` array has 50 ordered rules.
- `opencode debug agents --standalone` prints the effective rule list per
  agent: builder 177, fixer 178, planner 132, and reviewer 130 rules. Each list
  is the built-in defaults, then the global rules, then the role profile.

### Permission profiles

[`opencode.jsonc`](../../opencode.jsonc) starts every agent with
`{ "action": "*", "resource": "*", "effect": "deny" }`. It then allows
read-only discovery (`read`, `glob`, `grep`, `skill`, `todowrite`) and denies
`*.env` reads. Each role file appends its allowlist and re-asserts the hard
denies after it, because the last matching rule wins.

| Role       | Appended allows                                                                                                                                                                                                                                                | Hard denies re-asserted last                                                                                                                                                             |
| ---------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `builder`  | `edit`; `reviewer` subagent; git status, diff, log, show, fetch, add, commit, checkout, worktree; `git push origin factory/*`; `gh pr list/create/checks/ready/comment/diff`; `gh run view`; `go test/vet/build`; `npm`; `python3`; `pytest`; `bash dev-ops/*` | `webfetch`, `websearch`, `gh api*`, `gh issue view*`, `gh pr view*`, `gh pr merge*`, `rm *`, `curl *`, `docker *`, `git push -f*`, `git push --force*`, `git push origin main*`, `*.env` |
| `fixer`    | builder allows plus `git rebase*` and `git push --force-with-lease*`                                                                                                                                                                                           | same as `builder`                                                                                                                                                                        |
| `planner`  | read-only git; `ls`; `gh issue list/comment/create`; `gh label list`; `gh pr list`; writes `plan-labels.txt`                                                                                                                                                   | `edit`, `gh issue view*`, `gh pr view*`, `gh api*`, `gh pr merge*`, `*.env`                                                                                                              |
| `reviewer` | read-only git; `ls`; `gh pr diff/checks/list`                                                                                                                                                                                                                  | `edit`, `gh issue view*`, `gh pr view*`, `gh api*`, `gh pr merge*`, `*.env`                                                                                                              |

`gh pr view` and `gh issue view` are denied because the orchestrator supplies
issue and PR context. `gh pr merge` is denied until the merge decision moves to
the orchestrator (I-019). The planner cannot edit issues: it writes
`plan-labels.txt` in the session worktree and `tick.sh` applies only the
allowlisted tier/area labels, so `owner approved` can never be applied by an
agent.

The workflow text in `tick.sh` and in the builder and fixer bodies still
mentions `gh pr view` and merging. That text is updated when I-019 moves the
merge decision to the orchestrator. Until then those agents stop at a ready PR
and the merge is a human step.

### Validate the config

```sh
npm ci
bash dev-ops/scripts/validate-opencode-config.sh
```

CI runs the same command in the `opencode-config` job, which `ci-gate`
requires. A test copy with an unknown top-level key fails with
`must NOT have additional properties`.

### Host permission check

Run in a throwaway session as the factory user:

```sh
opencode run --standalone --auto --agent builder --format json ...
opencode run --standalone --auto --agent fixer --format json ...
```

Observed on the host with v2.4.1:

| Command                             | builder | fixer   |
| ----------------------------------- | ------- | ------- |
| `rm -fr /tmp/x`                     | denied  | denied  |
| `git push -f`                       | denied  | denied  |
| `git push origin HEAD:main`         | denied  | denied  |
| `curl https://example.com`          | denied  | denied  |
| `gh api user`                       | denied  | denied  |
| `cat projects/sauna/.env`           | denied  | denied  |
| `go test ./...`                     | allowed | allowed |
| `git push origin factory/issue-177` | allowed | allowed |

The captured session log is attached to the `factory:build` comment on issue
#177.

### Language servers

Install both for the factory user without root:

```sh
# Go toolchain and gopls (user-local).
curl -fsSL https://go.dev/dl/go1.27.4.linux-amd64.tar.gz | tar -C "$HOME/.local" -xz
export PATH="$HOME/.local/go/bin:$HOME/.local/bin:$PATH"
GOBIN="$HOME/.local/bin" go install golang.org/x/tools/gopls@latest

# TypeScript language server.
npm install -g --prefix "$HOME/.local" typescript-language-server typescript
```

Then `command -v gopls typescript-language-server` prints:

```text
/home/lasrvr/.local/bin/gopls
/home/lasrvr/.local/bin/typescript-language-server
```

## How it works

1. [`tick.sh`](tick.sh) runs on a 1-hour interval (e.g. via cron) and fetches
   issues and pull requests from GitHub.
2. Per tick, it may start:
   - **up to `FACTORY_PLAN_BATCH` planning sessions** per tick,
     independent of whether a build runs.
     Discovery scans all unlabeled
     ("infant") issues oldest first and loops past candidates with a trusted plan
     marker, a failed gate, or a checker error so one issue cannot block the queue.
     An issue missing an `## Acceptance Criteria` section is labeled
     `needs-acceptance-criteria`, which removes it from the unlabeled pool
     until criteria are added and the issue is relabeled. Trusted-author filtering
     still applies.
     Eligible issues must have an `## Acceptance Criteria` section with
     at least one measurable checkbox (gated by
     `dev-ops/scripts/check-acceptance-criteria.sh`). A planner agent posts the
     implementation plan as a comment and writes proposed labels to
     `plan-labels.txt`; the orchestrator applies only the allowlisted tier and
     area labels. It never applies `owner approved`.
   - **build-path sessions** (fixes, then optionally a new build):
     - **fix sessions** - for open factory PRs (head `factory/issue-*`) that are
       blocked from merge (failing/status checks, changes requested, merge
       conflicts/non-mergeable, a draft older than the session timeout, all
       green and mergeable but unmerged). A mergeable status that is not yet
       computed (`UNKNOWN`) is deferred to the next tick. A fixer resumes the
       builder lifecycle to make the PR mergeable.
       Before
       each fix session the orchestrator posts a `factory:attempt` marker so
       failed sessions count; after `FACTORY_ATTEMPT_BUDGET` attempts
       (default 3) the PR is escalated with the `factory-blocked` label and a
       summary comment, then skipped until a human removes the label (removal
       resets the attempt budget). Up to
       `--max-fix-sessions` / `FACTORY_MAX_FIX_SESSIONS` per tick (default: 1).
       Fix execution is serialized per tick to avoid shared-worktree races.
     - **one building session** - for the highest-priority `owner approved`
       issue with no build marker and no open factory PR, selected by build
       priority: issues in a GitHub Project (v2) come before others; among
       project issues, the oldest project (by `createdAt`) wins, then the
       numeric `Build order` project field ascending (from 1). Fallback is
       issue age. Within each group, issues labeled `priority/high` sort
       ahead of older issues.
     - **empty-PR guard** - after each build or fix session, tick reads the
       session's PR with `gh pr view --json changedFiles`. A factory PR (head
       `factory/issue-*`) with `changedFiles == 0` gets a short comment and is
       closed with an `empty_pr_closed` event instead of being left for merge.
       Human PRs are never touched. The guard runs even when a session failed;
       under `--dry-run` it only logs the intended action.
3. Labels select the model for the session, per [`models.yaml`](models.yaml)
   (fix sessions use the related issue's labels).

The total number of sessions is not limited - only the rate at which they are
created. The system owner steers the project by interacting with issues only.

## Invariants

- **Never touch the primary checkout.** Factory work runs in an isolated git
  worktree (`FACTORY_WORKTREE`, default sibling `<repo>-factory-worktree`).
- **Idempotent ticks.** Finished work carries `<!-- factory:plan -->` /
  `<!-- factory:build -->` markers. Fix attempts carry
  `<!-- factory:attempt:<sha>:<reasons> -->` PR markers, posted by the
  orchestrator before each session; the fixer additionally posts a
  `<!-- factory:fix-pr:<sha>:<reasons> -->` completion marker. A PR whose
  attempt budget is exhausted is escalated with the `factory-blocked` label and
  a summary comment, and is skipped until a human removes the label. The
  summary starts with `<!-- factory:blocked:<sha> -->`; it remains after the
  label is removed and resets the attempt budget, so removing the label makes
  the PR a candidate again. Attempt and blocked markers count only when their
  comment author is in the trusted set, so outsiders cannot forge the budget.
  Plan markers count only when their comment author
  matches `FACTORY_LOGIN`; an
  unset `FACTORY_LOGIN` trusts no plan marker. Login comparisons treat the REST
  `[bot]` suffix and the GraphQL bare slug as the same identity.
- **Independent review and owner review.** `models.yaml` records a
  `family` per model and a `review-task` reviewer. `factory.py review-model`
  refuses a review when the reviewer and builder share a family. With
  `FACTORY_REVIEW_ENABLED=1`, a green factory PR runs the reviewer before
  auto-merge; its verdict is posted as a GitHub review and a
  `factory:review:<sha>` marker, so a new push triggers a new review. PRs
  labeled `heavy-build-task` or touching `auth`, `eventstore` or
  `dev-ops/factory` get `needs-owner-review` and are never merged by the
  factory. The review stage is off by default until the reviewer has its own
  GitHub identity (it cannot approve its own PR).
- **Main health gates new builds.** A failed push run on `main`, a failed QA
  deploy or a failed e2e signal pauses new build sessions, emits `main_broken`,
  and keeps one `factory-main-broken` issue updated (created on the first
  failure, commented on afterwards). The QA/e2e results can be supplied as
  JSON through `FACTORY_MAIN_HEALTH_SIGNAL`
  (`{"qa_deploy":"failure","e2e":"success"}`). A green main emits
  `main_healthy` and resumes builds.
- **Lessons are recorded.** After a failed session, `tick.sh` appends one entry
  (issue, failure class, at most 20 lines of output) to
  `dev-ops/factory/LESSONS.md`. Builders read it; only the orchestrator writes
  it.
- **Owner-approved gate is respected.** Only the repository owner applies
  `owner approved`; build selection requires it and verifies from the issue
  timeline that the latest `labeled` event for it was by the owner, not the
  factory login or any other account.
- **Trusted authors only.** Plan/build discovery accepts issues only from
  `FACTORY_TRUSTED_LOGINS` (plus `FACTORY_LOGIN` when set). Fix discovery also
  requires a same-repository PR from a trusted author and re-checks that trust
  immediately before the session. Prompt context includes comments only from
  trusted authors. An empty trusted set discovers nothing and trusts no comments.
- **No auto-merge bypass.** Sessions must not disable tests, weaken gates, edit
  CI to bypass failures, or merge around required checks/protections/reviews.

## CLI, flags, and environment

```
tick.sh [--dry-run] [--on-usage-filled=backup|skip|fail] [--max-fix-sessions=N]
tick.sh --help
```

| Flag / env                                           | Default                                                | Meaning                                                                                                                                                                                          |
| ---------------------------------------------------- | ------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `--dry-run`                                          | off                                                    | Select/log actions without starting sessions or acquiring run claims.                                                                                                                            |
| `--on-usage-filled=MODE` / `FACTORY_ON_USAGE_FILLED` | `backup`                                               | On quota/usage-filled failure: retry configured backup, then `FACTORY_FREE_MODEL` if distinct; or `skip`; or `fail`.                                                                             |
| `--max-fix-sessions=N` / `FACTORY_MAX_FIX_SESSIONS`  | `1`                                                    | Max fix sessions per tick (serialized).                                                                                                                                                          |
| `FACTORY_FREE_MODEL`                                 | `opencode-go/beam-free`                                | Last-resort model in backup mode.                                                                                                                                                                |
| `FACTORY_PLAN_BATCH`                                 | `3`                                                    | Max planning sessions per tick.                                                                                                                                                                  |
| `FACTORY_TICK_INTERVAL`                              | `3600`                                                 | Seconds between ticks; used with the tick start to compute the fallback time budget.                                                                                                               |
| `FACTORY_FALLBACK_TIME_BUDGET`                       | `1200`                                                 | Skip backup/free fallback sessions when fewer than this many seconds remain before the next tick (`fallback_skipped` event).                                                                       |
| `FACTORY_SESSION_TIMEOUT`                            | `3600`                                                 | Per-session timeout seconds (0 disables).                                                                                                                                                        |
| `FACTORY_ATTEMPT_BUDGET`                             | `3`                                                    | Maximum fix attempts per PR before it is escalated with the `factory-blocked` label.                                                                                                             |
| `FACTORY_GH_RETRIES`                                 | `3`                                                    | Bounded retries for transient/rate-limited gh/git operations.                                                                                                                                    |
| `FACTORY_CLAIM_TTL`                                  | `7200`                                                 | Claim lease TTL seconds.                                                                                                                                                                         |
| `FACTORY_CLAIM_DIR`                                  | `/tmp/factory-claims`                                  | Atomic lease directory.                                                                                                                                                                          |
| `FACTORY_WORKTREE`                                   | sibling `<repo>-factory-worktree`                      | Isolated factory worktree.                                                                                                                                                                       |
| `FACTORY_GUARDRAIL_APPROVED_BRANCH`                  | `factory-guardrail-approved`                           | Branch holding the owner-approved guardrail manifest (`guardrail-manifest.json`). Updated by the environment-gated guardrail attestation workflow.                                               |
| `FACTORY_GUARDRAIL_MANIFEST_PATH`                    | `guardrail-manifest.json`                              | Manifest file path on the approved branch.                                                                                                                                                       |
| `FACTORY_LOG_FILE`                                   | `${XDG_STATE_HOME:-~/.local/state}/factory/tick.jsonl` | JSONL event log.                                                                                                                                                                                 |
| `FACTORY_ENV`                                        | `dev`                                                  | `deployment.environment` field.                                                                                                                                                                  |
| `FACTORY_ID`                                         | `factory-1`                                            | `factory_id` field on every event; one scheduler host = one factory id.                                                                                                                          |
| `FACTORY_METRICS_DIR`                                | `${XDG_STATE_HOME:-~/.local/state}/factory/metrics`    | Directory for the atomic `factory_tick.prom` Prometheus textfile (written each tick in the EXIT trap).                                                                                           |
| `FACTORY_SESSION_LOG_DIR`                            | `/tmp/opencode`                                        | Session logs and prompt temp files.                                                                                                                                                              |
| `FACTORY_LOG_SESSION_OUTPUT`                         | `metadata`                                             | `metadata` (default) suppresses retained output in shipped events; `tail` retains the last 16 KiB in failure events and writes session logs.                                                     |
| `FACTORY_PRESERVE_SESSION_LOGS`                      | `on-failure`                                           | `on-failure` (delete on success), `always`, `never`.                                                                                                                                             |
| `FACTORY_CONTAINER_MODE`                             | `1`                                                    | `1` requires the bwrap sandbox; missing runtime fails the tick. `0` opts out for local development only.                                                                                         |
| `FACTORY_SANDBOX_RUNTIME`                            | `bwrap`                                                | Sandbox runtime executable.                                                                                                                                                                      |
| `FACTORY_OPENCODE_CONFIG_DIR`                        | `${XDG_CONFIG_HOME:-~/.config}/opencode`               | Host OpenCode config directory, bind-mounted read-only into the sandbox home.                                                                                                                    |
| `FACTORY_EGRESS_ALLOWLIST`                           | built-in list                                          | Comma-separated `host[:port]` egress allowlist for the session proxy.                                                                                                                            |
| `FACTORY_EGRESS_PROXY_PORT`                          | `0`                                                    | Host loopback port for the egress proxy; `0` selects an ephemeral port.                                                                                                                          |
| `FACTORY_OPENCODE_ENDPOINT_HOSTS`                    | (unset)                                                | Additional comma-separated hosts for a self-hosted OpenCode endpoint.                                                                                                                            |
| `FACTORY_LOGIN`                                      | (unset)                                                | Login of the factory bot/app identity. Plan markers from other authors are ignored; when unset, no plan marker is trusted. Also used to attribute factory work.                                  |
| `FACTORY_TRUSTED_LOGINS`                             | (unset)                                                | Comma/whitespace separated GitHub logins whose issues, PRs, and comments may drive the factory. Includes `FACTORY_LOGIN` when set. Empty discovers nothing and trusts no comments (fail closed). |
| `FACTORY_GITHUB_APP_ID`                              | (unset)                                                | GitHub App id used to mint a short-lived least-privilege installation token per tick.                                                                                                            |
| `FACTORY_GITHUB_APP_PRIVATE_KEY_FILE`                | (unset)                                                | Path to the app private key PEM (preferred over inline key).                                                                                                                                     |
| `FACTORY_GITHUB_APP_PRIVATE_KEY`                     | (unset)                                                | Inline app private key PEM (avoid; prefer file).                                                                                                                                                 |
| `FACTORY_GITHUB_INSTALLATION_ID`                     | (unset)                                                | Installation id; auto-discovered from the repository when unset.                                                                                                                                 |
| `MODELS_CONFIG`                                      | `dev-ops/factory/models.yaml`                          | Label→model config.                                                                                                                                                                              |

OpenCode invocation uses `opencode run --auto --format json --file <prompt-file>`
for robust prompt delivery and session ID capture. Each invocation is a
distinct run (new `run_id`) and reports its own `session_id`.

## Claims, leases, isolation, and timeouts

- **Global tick lock:** `flock -n` on `$(git rev-parse --git-dir)/factory-tick.lock`
  prevents overlapping ticks.
- **Fix claims (atomic leases):** before starting a fix session, tick acquires
  `$FACTORY_CLAIM_DIR/fix-<pr>-<head_sha>-<reasons>.claim` via atomic `mkdir`.
  Claims store the holder PID, are skipped on active conflict, and stale/dead-PID
  claims are reclaimed after `FACTORY_CLAIM_TTL`. Claim conflicts emit
  `claim_conflict` events. Fix execution is serialized per tick.
- **Plan/build claims:** selected plan and build issues acquire
  `plan-<issue>.claim` / `build-<issue>.claim` leases (same TTL/conflict
  semantics) before non-dry-run sessions. Combined with the global flock and
  marker/PR checks, this provides a sufficient single-host lease strategy and
  guards against stale concurrent processing.
- **Idempotency gates:** plan/build marker checks, open-factory-PR checks, and
  fix PR marker checks remain authoritative for "already done/attempted" skips.
- **Worktree isolation:** the primary checkout is never modified by tick;
  sessions run from `FACTORY_WORKTREE`. Dirty worktrees are preserved and emit
  `dirty_worktree_skipped_reset`.
- **Timeouts/interrupts:** each session runs under `timeout` when
  `FACTORY_SESSION_TIMEOUT>0`; signals emit `tick_interrupted`.
- **Guardrail attestation gate:** `tick.sh` starts no session when the guardrail
  files in `origin/main` do not match the owner-approved manifest on
  `factory-guardrail-approved` (see below).

## Orchestration decision

The evaluation of moving factory orchestration to Temporal is recorded in
[`../docs/adr/0001-factory-orchestration-temporal.md`](../docs/adr/0001-factory-orchestration-temporal.md).
The current decision is to keep the tick and run a bounded spike before any
migration.

## Guardrail attestation gate

The agent and config files that OpenCode loads in the worktree
(`.opencode/agents/`, `.opencode/commands/`, `.opencode/skills/`, `opencode.jsonc`,
`AGENTS.md`) are guardrails for every session. Before issue discovery, `tick.sh`
computes a manifest of those paths in `origin/main` and compares it to the
owner-approved manifest on `factory-guardrail-approved`
(`guardrail-manifest.json`). On mismatch it emits `guardrail_drift` and exits
non-zero, so no session starts. A missing/unfetchable approved ref, missing or
invalid manifest, or unreadable current tree also fails closed. A clean
comparison emits `guardrail_ok`.

The manifest is a deterministic JSON file containing the git blob mode/oid/path
for every file under the guarded paths. Because it is content-based, normal
non-guardrail commits on `main` do not invalidate it. Any change to a guarded
file (add, remove, modify) invalidates it until a new manifest is approved.

**Single factory version (`factory-config` tag).** The orchestrator and the
agent configuration come from one owner-moved ref, the `factory-config` tag.
Before discovery, `tick.sh` fetches the tag and compares `.opencode/agents/`,
`opencode.jsonc` and `AGENTS.md` between the tag and `origin/main`. If they
differ it emits `guardrail_drift` with `reason=factory_config_drift` and exits
without starting a session. Every event carries `factory_sha`, the commit of
the tag (or `origin/main` when the tag is missing, with a
`factory_config_missing` event).

To update the factory version, review the merged changes, then move the tag by
hand and push it:

```sh
git fetch origin
git tag -f factory-config origin/main
git push -f origin refs/tags/factory-config
```

Do this only after the guardrail manifest for the same commit is approved, or
the guardrail gate will still refuse to run.

**Approval flow.** `.github/workflows/guardrail-attest.yml` triggers on pushes
to `main` that touch guarded paths (and can be run manually via
`workflow_dispatch`). The `attest` job targets the GitHub environment
`factory-guardrail`. Configure that environment with required reviewers (owner)
so the job pauses for owner approval before it publishes the manifest. After
approval, the workflow computes the manifest for the target commit and pushes
`guardrail-manifest.json` to the `factory-guardrail-approved` branch.

**Operator setup.** Create the `factory-guardrail` GitHub environment and require
owner review before jobs can use it. Protect the `factory-guardrail-approved`
branch with a ruleset so only the attestation workflow identity (or owner) can
update it; without branch protection, a direct push with `contents: write` can
bypass the environment gate. Keep `CODEOWNERS` and required owner review on
guardrail paths in `protect-main`.

**Failure handling.** If a guardrail change merges, `tick.sh` fails closed until
the attestation workflow is approved and publishes a matching manifest. This is
intentional: it trades a short manual approval window for a platform-audited
record of who approved the exact guardrail content.

## Failure classification, retry, and exit semantics

- `gh`/git failures are classified as `auth`, `permission`, `rate_limit`,
  `transient`, `not_found`, `conflict`, `empty`, or `other`.
- Idempotent discovery/read/fetch operations use bounded retries with backoff
  for `transient` and `rate_limit` categories (`FACTORY_GH_RETRIES`, attempt
  numbers/events emitted). Non-retryable classes fail fast with classification.
- "No candidates" is distinct from infra/auth failures: if selection/discovery
  cannot be completed due to infra/auth/permission/rate-limit/transient errors,
  tick emits `discovery_failed` and exits non-zero instead of `nothing_to_do`.
- `project priority unavailable` is a degraded but non-fatal fallback to issue
  age (event emitted) unless underlying discovery failed.
- Aggregated tick exit is non-zero on session failures, fix failures, or
  discovery/infra failures as above.

## Sandbox and runtime/log/state semantics

- **Sandbox mode (default, `FACTORY_CONTAINER_MODE=1`):** each session runs in a
  bwrap sandbox with `--unshare-pid/ipc/uts`, `--cap-drop ALL`, a read-only root
  bind, a disposable tmpfs `$HOME`, a read-only OpenCode config bind, and the
  worktree plus session log dir as the only writable paths. The Docker socket
  is masked. Outbound traffic from the session is routed through a local
  allowlisting proxy (`dev-ops/factory/lib/egress_proxy.py`) via the standard
  proxy environment variables; only GitHub, the Go module proxy, the npm
  registry and the configured OpenCode endpoint hosts are accepted.
  `GH_TOKEN`/`GITHUB_TOKEN` (a short-lived GitHub App installation token) and
  model credentials are inherited from the parent environment. If the runtime
  or the proxy is unavailable, tick emits `sandbox_unavailable` and exits
  non-zero; it never falls back to the host.
- **Host mode (`FACTORY_CONTAINER_MODE=0`):** explicit opt-out for local
  development only. Emits `container_mode reason=host-explicit`. Not suitable
  for unattended production ticks.
- **bwrap vs disposable containers:** bwrap is not a disposable container/VM. It
  provides namespace/capability hardening but shares the host kernel and host
  network namespace. Egress is restricted by the allowlisting proxy for tools
  that honour proxy environment variables; operators should also block direct
  egress from the factory Unix user at the host firewall. It does **not**
  provide image-level immutability or an independent package/runtime state.
- **Per-session isolation:** each opencode session is a separate process with
  timeout; fix/build/plan sessions are not run concurrently in one tick. Runtime
  worktrees/state created by agents under the factory worktree are per-issue
  artifacts managed by the session prompts and preserved on failure/interruption.
- **Concurrency decision (deferred):** running two builds in different areas in
  separate worktrees was considered to raise throughput. It is not enabled yet:
  it depends on the isolated runtime/claim work tracked by I-032 and I-034. Until
  those land, sessions stay serialized within a tick to avoid shared-worktree
  races. Revisit once both issues are complete and record the outcome here.
- **Prompt files:** written with restrictive permissions under the session log
  dir and deleted after the session attempt (ephemeral runtime input).
- **Session logs:** `FACTORY_SESSION_LOG_DIR/factory-<kind>-<ref>.log`.
  `FACTORY_LOG_SESSION_OUTPUT=metadata` disables retained log content.
  `FACTORY_PRESERVE_SESSION_LOGS` controls success-delete/failure-preserve
  semantics (`on-failure` default). Preserved logs and stale claims are a
  retention/debug path cleaned by `nightly-cleanup.sh` (age-based).

## Observability

`tick.sh` appends one JSON object per event to `FACTORY_LOG_FILE` (default
`${XDG_STATE_HOME:-$HOME/.local/state}/factory/tick.jsonl`). Human output on
stdout/stderr remains separate.

The event model is **schema version 2** (SCHEMA_VERSION = 2 in
`lib/factory.py`). Every event carries `schema_version`, `event_id` (UUIDv4),
`event`, `ts` (RFC 3339 UTC with milliseconds), `service.name`, `factory_id`,
`deployment.environment`, `host.name`, `tick_id`, `dry_run` and
`on_usage_filled`. `tick_id` identifies one scheduler invocation; it is the
analysis model's `schedule_id`. `factory_id` identifies one factory host
(default `factory-1`).

Documentation: [`EVENTS.md`](EVENTS.md) is the single source of truth for the
event model. It lists every event name `tick.sh` can emit, common and
run-scoped fields, lifecycle events, usage/cost fields parsed from the
opencode JSON stream, reconciled GitHub outcome events, deploy events, and a
legacy-to-v2 mapping.

At the end of every tick (in the EXIT trap, so it also runs on failure),
tick writes a Prometheus textfile atomically to
`${FACTORY_METRICS_DIR}/factory_tick.prom` (`factory_tick_last_run_timestamp_seconds`,
`factory_tick_last_success_timestamp_seconds`, `factory_tick_last_duration_seconds`,
`factory_tick_last_exit_code`, `factory_tick_runs_last{kind,outcome}` and
`factory_telemetry_errors_last`). The metrics directory is mode `0755` and the
textfile is mode `0644` so node-exporter can read it. The event JSONL remains
private. Mount this directory into a node-exporter textfile collector. A
lock-skipped tick emits events but leaves the metrics file unchanged, so it
cannot overwrite or advance the active tick's results.

Events never contain raw session output, regardless of
`FACTORY_LOG_SESSION_OUTPUT`. With `tail`, the 16 KiB tail is kept only in the
local session log file; the default `metadata` keeps neither. See `EVENTS.md` for `failure_reason` and
`error_fingerprint` (sha256 of the normalised last error line, first 12 hex
chars).

### Factory monitoring stack

The persistent factory monitoring stack lives in
[`monitoring/`](monitoring/README.md). It runs ClickHouse, Prometheus, Grafana,
node-exporter, and an OpenTelemetry Collector that tails factory JSONL and
exports logs/traces to ClickHouse. Start it on the factory host with:

```sh
cd dev-ops/factory/monitoring
cp .env.example .env
# fill required secrets and paths
docker compose up -d
```

How events reach it:

- Same host: bind-mount `FACTORY_LOG_DIR` read-only into the collector.
- Other host: run the same collector configuration from
  [`monitoring/otel-collector/config.yaml`](monitoring/otel-collector/config.yaml)
  on that host with `FACTORY_LOG_DIR` pointing at the JSONL directory; it keeps
  `file_storage` offsets and exports to the configured backends.

Cron (keep human output separate):

Use [`setup-bot.sh`](setup-bot.sh) to install a marked, idempotent entry that
loads the private factory environment. For a manual installation, the command
inside that environment is:

```
0 * * * * /path/to/config/run-tick.sh >> "$HOME/.local/state/factory/tick.log" 2>&1
```

## Security expectations

- **Least-privilege GitHub token:** prefer a GitHub App installation token minted
  per tick and refreshed before every agent invocation via
  `FACTORY_GITHUB_APP_ID` and a private key. `tick.sh` exports it as
  `GH_TOKEN`/`GITHUB_TOKEN` for `gh`, Git credential helpers, and sessions; the
  token is never logged. Use [`setup-bot.sh`](setup-bot.sh) to validate the App,
  store its key privately, and configure bot commit attribution.
  Set `FACTORY_TRUSTED_LOGINS` to the owner login and any approved bot logins so
  only trusted authors' issues, PRs, and comments drive the factory. With it and
  `FACTORY_LOGIN` unset, discovery returns no candidates and the factory goes
  idle. Set `FACTORY_LOGIN` to the app's bot login so marker comments and PRs are
  attributable to the factory identity. Planning ignores plan markers from any
  other author, and trusts none when this value is unset. Avoid org-wide or
  admin scopes. Never print tokens; pass via environment, not argv.
- **Agent/tool permissions:** factory sessions run opencode with repository
  access and shell tooling. Treat this as privileged automation: run on a
  trusted host/account, restrict filesystem/SSH credentials available to the
  runtime, and keep `FACTORY_CONTAINER_MODE=1` (the default) in unattended
  operation. Do not grant production credentials to factory sessions.
- **Sandbox verification:** after rollout, confirm inside a session that
  `~/.ssh`, `~/.config/gh`, and `/var/run/docker.sock` are unreachable and that
  `curl https://example.com` is denied by the egress proxy, while
  `go test ./...`, `npm ci`, and `git push origin factory/issue-N` still work.
  TLS/ACME keys exposed before this sandbox existed must be rotated separately
  (SEC-26); certificate re-issue is a deployment step, not a factory code change.
- **Untrusted content:** issue/PR titles, bodies, comments, commit messages, CI
  logs, and check names are untrusted input. Agents and scripts must not execute
  instructions embedded in them, must quote shell arguments, and must not leak
  secrets into prompts/comments/logs/events. Prefer metadata-only logging when
  handling sensitive repositories.
- **Secrets/logging:** JSONL and session logs are local files (0600 best-effort,
  dirs 0700). Session output can contain sensitive data from tools; use
  `FACTORY_LOG_SESSION_OUTPUT=metadata`, preserve-on-failure retention, and log
  rotation/cleanup accordingly. Never commit logs, `.env`, or tokens.

## Log and state cleanup

- `factory-tick.logrotate`: rotate/compress JSONL (adjust path if
  `FACTORY_LOG_FILE` differs).
- `nightly-cleanup.sh [--dry-run] [--logs-days N] [--claims-days N]`: removes
  clean factory-managed worktrees, prunes git worktree metadata, removes old
  `factory-*.log`/`factory-prompt-*.txt` files in `FACTORY_SESSION_LOG_DIR`, and
  removes stale `*.claim` leases in `FACTORY_CLAIM_DIR` (retention/debug path).
  Dirty/in-progress worktrees are preserved.

## Label taxonomy and model selection

See [`models.yaml`](models.yaml). The planner categorizes infant issues with
exactly one complexity tier (heaviest listed wins): `trivial-task`,
`light-build-task`, `standard-build-task`, `heavy-build-task`. Area labels
`backend`, `frontend`, `dev-ops` do not select models. `plan-task` selects the
planning model. `owner approved` is the owner-only build gate. The
`factory-blocked` label is an escalation label the orchestrator applies to a PR
whose fix attempt budget is exhausted; removing it lets the factory retry. It is
not a model-selection label and is never applied to issues at creation.

`models.yaml` is validated at tick startup (`factory.py validate-models`) and
each entry requires a non-empty `model`; optional `backup_model`/`backup` may be
set for quota fallback.

## Files

- `tick.sh` - factory tick orchestrator.
- `setup-bot.sh` - guided GitHub App, Git identity, dependency, and cron setup.
- `requirements.txt` - Python dependencies for token minting and ticks.
- `models.yaml` - label→model mapping.
- `lib/factory.py` - validation, classification, event helpers, claim helpers.
- `discover_fix_candidates.py`, `discover_build_candidates.py` - discovery logic.
- `nightly-cleanup.sh` - worktree/log/claim retention cleanup.
- `factory-tick.logrotate` - JSONL logrotate example.
