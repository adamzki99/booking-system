# ADR 0001: Temporal for factory orchestration

- Status: Proposed (owner decision required)
- Date: 2026-12-19
- Issue: #498
- Deciders: repository owner, factory maintainers

## Context

The software factory is an hourly bash tick (`dev-ops/factory/tick.sh`, about
2,700 lines plus `lib/factory.py`, about 1,900 lines). Each tick rediscovers
work on GitHub, applies gates, and runs at most two planning, one build and N
fix agent sessions in sequence. Coordination is hand-rolled:

- a global `flock` for tick mutual exclusion;
- `mkdir` claim leases with a TTL and dead-PID reclaim;
- comment markers (`factory:plan`, `factory:build`, `factory:attempt`,
  `factory:review:<sha>`) as idempotency keys;
- cron or supercronic for scheduling;
- JSONL events, OTel traces and a Prometheus textfile for observability.

Sessions are long-running (up to `FACTORY_SESSION_TIMEOUT`, default 3600 s) and
already have a primary/backup/free fallback chain. Work also waits on humans
and CI for days (`owner approved`, pull request checks, review). Today that
wait is only an hourly poll plus markers.

The question is whether to move orchestration onto Temporal (temporal.io), and
if so, in what order. This ADR records the evaluation. It deliberately does
not implement the migration.

## Decision

**Defer the production migration. Run a bounded Phase 0 spike first, and
revisit with the spike results and a one-week shadow comparison.**

The factory is a single-owner, low-throughput system that already has a tested
tick with explicit safety gates (trusted authors, owner-approved labels,
guardrail attestation, same-repository PR checks, attempt budgets, auto-merge
gating). Temporal would remove real complexity, but it also adds a durable
service, a database, a UI and a new worker language to a repository whose
dev-ops rule is bash-first. The payoff only exists if the lock, claim and
marker machinery is actually retired, which is a multi-step migration that
needs an owner decision on the worker stack.

Phase 0 is accepted; Phases 1-4 are not yet approved.

## Evaluation

### What Temporal would replace

| Factory mechanism today                      | Temporal primitive                                       |
| -------------------------------------------- | -------------------------------------------------------- |
| cron/supercronic tick                        | Schedule                                                 |
| global `flock`                               | one workflow per tick or per entity                      |
| `mkdir` claim lease with TTL and PID reclaim | workflow ID uniqueness and run retention                 |
| comment markers as idempotency keys          | deterministic workflow history and activity retries      |
| hourly poll for owner approval or CI         | signals, durable timers, `wait_condition`                |
| session timeout and fallback chain           | activity start-to-close timeout, retries, heartbeats     |
| `reconcile_outcomes.py` repair               | queries and visibility, keeping reconciliation as repair |
| JSONL events and traces                      | keep as business events, add workflow and activity IDs   |

### Benefits

- Waiting for owner approval or CI no longer occupies a tick or a worker.
- Sessions become cancellable, heartbeat-monitored and retried after a worker
  crash without reimplementing leases.
- Per-issue and per-PR workflows are a natural fit for the existing queue.
- Replay tests from exported histories would give the factory something it
  lacks today: deterministic orchestration tests.
- Visibility replaces several ad hoc snapshots.

### Costs and risks

- Operational weight: a Temporal cluster (or Cloud), a database, upgrades, and
  a UI, for a factory that runs a few sessions per hour.
- Language and location: a worker is a service, not a bash script. The dev-ops
  rule requires bash scripts, so the worker stack needs an owner decision.
- Migration risk: the safety gates are spread across `tick.sh`, discovery
  scripts, agent prompts and CI. A partial migration can leave two sources of
  truth and weaken a gate.
- Secrets: the GitHub App token is minted inside the session activity and must
  never enter workflow history.
- Replay compatibility: activities must stay deterministic at the boundary;
  agent output is inherently non-deterministic and belongs in activity
  results, not workflow code.
- The existing machinery is not obviously the bottleneck. The review findings
  about stalls and head-of-line blocking are addressable inside the tick as
  well (several were fixed in this queue).

### Alternatives

1. **Keep the bash tick and improve it.** Lower risk, no new service. Does not
   remove the lease and marker machinery.
2. **Extract a small orchestrator library** (Python or Go) with a queue and
   durable timers, without Temporal. Medium cost, bespoke durability.
3. **Temporal** (this ADR). Highest capability, highest operational cost.
4. **Hybrid:** keep the tick as the scheduler and put only long-running
   sessions under Temporal activities. Smaller surface, but two runtimes.

## Phase 0 spike (accepted scope)

A time-boxed spike, delivered as a separate PR, that:

- runs a Temporal dev server in the factory Docker setup;
- implements one `RunSession` activity around a fake `opencode`, with a
  start-to-close timeout, heartbeats and cancellation;
- has a workflow test with time skipping and one replay test from an exported
  history;
- keeps `FACTORY_ORCHESTRATOR=tick` as the default, with `temporal` behind a
  flag;
- records the results here and leaves a one-page comparison in this ADR.

Exit criteria for continuing:

- the spike runs a real session-shaped activity with timeout, heartbeat,
  cancellation and replay;
- a one-week shadow run shows Temporal candidate selection matching the tick
  with no unexplained divergence;
- the owner approves the worker stack and the migration phases.

## Consequences

- No production behavior changes today. The factory keeps the tick.
- The evaluation and spike criteria are recorded so a later migration starts
  from evidence rather than from scratch.
- The existing `flock`, claim and marker code stays until the shadow
  comparison and owner approval exist.

## References

- `dev-ops/factory/tick.sh`, `dev-ops/factory/lib/factory.py`
- `dev-ops/factory/README.md`, `dev-ops/factory/EVENTS.md`
- `dev-ops/factory/docker/README.md`
- `dev-ops/docs/booking-system-repo-reports/02-software-factory.md`
