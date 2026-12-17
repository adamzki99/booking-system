# Temporal orchestration (Phase 0 spike and Phase 1 shadow mode)

This directory holds the Temporal orchestration work for issue #498.

- **Phase 0** proved the workflow/activity building blocks with a local dev
  server and a fake `opencode` CLI. It does not modify `tick.sh`, the
  production tick path, cron, claims, markers, or the Docker/DinD runtime.
- **Phase 1** adds the opt-in Temporal compose stack and a read-only shadow
  orchestrator behind `FACTORY_ORCHESTRATOR`. `tick.sh` remains the only
  mutating path; the shadow workflow discovers candidates, records what it
  would select, and never starts a session or edits GitHub.

## Provisional decisions

The migration plan leaves several decisions open. For Phase 1 the smallest
reversible choices are used and remain provisional:

- **Language: Python.** The worker is a long-running Python service that can
  import [`lib/factory.py`](../lib/factory.py) directly for trust filtering,
  issue prioritization, marker checks, and model selection instead of
  duplicating those rules in bash. The worker is a service, not a bash tick
  script, which is why `dev-ops/factory/temporal/` adds Python service code
  despite the bash convention for dev-ops scripts. Go remains a valid later
  choice (matches the backend and produces a static binary); the workflow and
  activity contracts here are small enough to port.
- **Location: `dev-ops/factory/temporal/`.** It sits next to the factory it
  will eventually orchestrate and can be removed without touching the existing
  path.
- **Compose layout: separate `docker-compose.temporal.yml`.** The default
  `docker-compose.yml` stays unchanged. Operators opt in by passing both files
  to `docker compose`. The stack includes PostgreSQL, Temporal server
  (`temporalio/auto-setup`), Temporal UI, and a one-shot namespace job that
  creates namespace `factory`.
- **Shadow record schema: JSONL v1.** One record per schedule run written to
  `FACTORY_TEMPORAL_SHADOW_LOG` (not the production event log). Fields are
  described below.
- **Extraction point: `lib/factory.py`.** The unlabeled-issue selection from
  `tick.sh` moved into `unlabeled_issue_numbers` plus paginated JSON parsing
  helpers. `tick.sh` calls the same helper so both paths select the same
  candidates; behavior is covered by the existing tick tests.
- **Runtime: self-hosted Temporal in compose.** Temporal Cloud remains a valid
  later alternative; nothing in the workflow code depends on self-hosting.
- **Markers remain the gate in Phase 1.** Shadow mode only reads markers,
  comments, labels, and open PRs. It never writes them.

## What is here

- `factory_temporal/models.py` - typed workflow/activity payloads for Phase 0
  and Phase 1 shadow mode.
- `factory_temporal/workflows.py` - `TickWorkflow` (Phase 0) and
  `ShadowTickWorkflow` (Phase 1 discovery only).
- `factory_temporal/activities.py` - `RunSession` activity from Phase 0
  (heartbeats, timeout, process-group cancellation).
- `factory_temporal/discovery.py` - shadow discovery activities wrapping
  `discover_build_candidates.py`, `discover_fix_candidates.py`, and the shared
  unlabeled-issue selection; read-only shadow selection; JSONL decision record
  writer.
- `worker.py` - Phase 0 spike worker skeleton.
- `shadow_worker.py` - Phase 1 shadow worker service. Ensures the hourly
  Schedule with overlap `SKIP`, registers only shadow workflows/activities, and
  does not register `RunSession`.
- `compare_shadow.sh` - compares shadow decisions against a captured
  `tick.sh --dry-run` event log (or its event log) and prints a divergence
  report.
- `fixtures/fake-opencode` - fake opencode CLI with scripted JSON streams.
- `fixtures/tick_success_history.json` - Phase 0 replay history.
- `fixtures/shadow_tick_history.json` - Phase 1 shadow replay history.
- `fixtures/shadow_decisions_ok.jsonl`,
  `fixtures/tick_events_ok.jsonl`,
  `fixtures/tick_events_divergent.jsonl` - comparison fixtures.
- `tests/` - workflow, activity, shadow safety, orchestrator switch,
  comparison, and replay tests.
- `validate.sh` - syntax/compile checks, compose config validation, and tests.
- `requirements.txt` - Temporal Python SDK pin.

## Install dependencies

From the repository root:

```sh
python3 -m pip install -r dev-ops/factory/temporal/requirements.txt
```

The factory ticker image also installs these requirements so shadow mode can
run inside the compose stack.

## Orchestrator switch

`FACTORY_ORCHESTRATOR` selects the factory orchestration path. The wrapper is
[`orchestrator.sh`](../orchestrator.sh), used by
[`docker/ticker-entrypoint.sh`](../docker/ticker-entrypoint.sh).

| Value            | Behavior                                                                                                                                                                                              |
| ---------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `tick` (default) | `tick.sh` runs exactly as before. No Temporal worker or Schedule is started.                                                                                                                          |
| `shadow`         | `tick.sh` remains the only mutating path. The ticker also starts `shadow_worker.py`, which creates/uses the hourly Schedule with overlap `SKIP` and runs read-only discovery plus decision recording. |
| `active`         | Deliberately refused in Phase 1 (exit 2). Active Temporal orchestration is later work.                                                                                                                |
| anything else    | Refused with a clear error (exit 2).                                                                                                                                                                  |

Shadow mode never invokes `RunSession`, never acquires claims, never writes
markers, comments, labels, or PRs, and never edits issues. It reuses the
existing `lib/mint_github_app_token.py` path only when discovery actually needs
GitHub access (trusted logins configured and no ambient `GH_TOKEN`/
`GITHUB_TOKEN`). With no trusted logins, discovery returns empty without
minting or querying GitHub.

## Temporal stack in Docker (opt-in)

Start the Temporal stack together with the factory ticker:

```sh
cd dev-ops/factory/docker
cp .env.example .env
# edit .env with GitHub App and model credentials
FACTORY_ORCHESTRATOR=shadow \
  docker compose -f docker-compose.yml -f docker-compose.temporal.yml \
  up -d --build
```

Logs:

```sh
docker compose -f docker-compose.yml -f docker-compose.temporal.yml logs -f ticker temporal
```

Stop and remove the Temporal stack and its volumes:

```sh
docker compose -f docker-compose.yml -f docker-compose.temporal.yml down -v --remove-orphans
```

The Temporal UI is at <http://127.0.0.1:8233> (namespace `factory`). The
one-shot `temporal-namespace` service creates the `factory` namespace before
the ticker starts. The shadow Schedule `factory-shadow-tick` runs hourly
(`0 * * * *`) on task queue `factory-control` with overlap `SKIP` and a
five-minute catchup window.

Resource expectations for the opt-in stack (provisional, small single-host
deployment):

- `temporal-postgresql`: about 256 to 512 MB RAM, small persistent volume.
- `temporal`: about 512 MB to 1 GB RAM.
- `temporal-ui`: about 64 to 128 MB RAM.
- `temporal-namespace`: short-lived one-shot container.
- Shadow decisions persist in the `temporal-shadow` volume mounted at
  `/var/lib/factory/temporal` in the ticker.

For local development without Docker, `temporal server start-dev` remains the
lightweight option (see Phase 0 below).

## Run the Phase 0 local dev server and worker

Install the Temporal CLI, then start a local dev server with the factory
namespace:

```sh
temporal server start-dev --namespace factory --port 7233 --ui-port 8233
```

The dev server uses local SQLite/ephemeral state and is not production
infrastructure. The Temporal UI is at <http://127.0.0.1:8233>. Use
`--db-filename` if local persistence across restarts is useful.

In a second terminal, from the repository root:

```sh
python3 dev-ops/factory/temporal/worker.py \
  --address localhost:7233 \
  --namespace factory \
  --task-queue factory-spike
```

By default `RunSession` wraps `dev-ops/factory/temporal/fixtures/fake-opencode`.
Select another fake scenario through the worker environment:

```sh
FAKE_OPENCODE_SCENARIO=usage_filled \
  python3 dev-ops/factory/temporal/worker.py --namespace factory
```

Or wrap a different command with `--command` (or
`FACTORY_TEMPORAL_SESSION_COMMAND`). The spike does not mint GitHub tokens or
run real agent sessions.

Start one Phase 0 tick workflow:

```sh
temporal workflow start \
  --namespace factory \
  --task-queue factory-spike \
  --type TickWorkflow \
  --workflow-id spike-tick-1 \
  --input '{"refs":["#498"]}'

temporal workflow show --namespace factory --workflow-id spike-tick-1
temporal workflow query --namespace factory --workflow-id spike-tick-1 --type result
```

## Run the shadow worker locally

Against the dev server or the compose Temporal server:

```sh
FACTORY_TRUSTED_LOGINS=owner \
FACTORY_LOGIN=your-factory-app[bot] \
GH_TOKEN=... \
FACTORY_TEMPORAL_SHADOW_LOG=/tmp/shadow-decisions.jsonl \
  python3 dev-ops/factory/temporal/shadow_worker.py \
  --address localhost:7233 \
  --namespace factory \
  --task-queue factory-control
```

The worker creates Schedule `factory-shadow-tick` if absent (triggering it
immediately on creation) and then runs the worker. The shadow Schedule sends
one `ShadowTickWorkflow` per hour. Each run calls the three discovery
activities, evaluates the same read-only selection checks as
`tick.sh --dry-run`, and appends one decision record.

## Shadow decision record format

One JSON object per schedule run is appended to
`FACTORY_TEMPORAL_SHADOW_LOG` (default
`/var/lib/factory/temporal-shadow-decisions.jsonl`, or
`/var/lib/factory/temporal/shadow-decisions.jsonl` in the compose override).
The file is mode `0600`. It is separate from the production
`FACTORY_LOG_FILE` event log.

Example record (schema v1, provisional):

```json
{
  "schema_version": 1,
  "timestamp": "2026-12-17T10:00:00+00:00",
  "workflow_id": "shadow-tick-2026-12-17T10:00:00Z",
  "candidates": {
    "plan": [5, 6],
    "build": [10],
    "fix": [
      {
        "pr": 20,
        "issue": 10,
        "head_sha": "abc123",
        "reasons": "conflicts",
        "marker": "<!-- factory:fix-pr:abc123:conflicts -->"
      }
    ]
  },
  "selected": { "plan": [6], "build": 10, "fix": [] },
  "skip_reasons": [
    { "kind": "plan", "ref": "5", "reason": "already planned" },
    { "kind": "fix", "ref": "20", "reason": "already attempted" }
  ],
  "models": {
    "plan:6": { "model": "m", "backup_model": "b", "tier_label": "default" },
    "build:10": {
      "model": "backend-model",
      "backup_model": "b",
      "tier_label": "backend"
    }
  },
  "mutated_github": false
}
```

Fields:

- `timestamp`, `workflow_id`: when and which shadow workflow ran.
- `candidates`: read-only discovery results for plan, build, and fix queues.
- `selected`: what `tick.sh` would select this tick (plan can include the
  fallback slot when no build was selected; fix is bounded by
  `FACTORY_MAX_FIX_SESSIONS`).
- `skip_reasons`: per-candidate skip reasons matching `tick.sh` reasons
  (`already planned`, `missing acceptance criteria`, `already built`,
  `open factory PR`, `already attempted`, and so on).
- `models`: model tier `tick.sh` would use for each selected ref.
- `mutated_github`: always `false` in Phase 1.

No prompts, raw GitHub context, session output, or tokens appear in the record.

## Compare shadow decisions with tick.sh

`compare_shadow.sh` aligns shadow records with a captured `tick.sh --dry-run`
event log (or an event log that contains selection events) and prints a
readable report:

```sh
bash dev-ops/factory/temporal/compare_shadow.sh \
  --shadow /var/lib/factory/temporal/shadow-decisions.jsonl \
  --tick-events /path/to/tick-dry-run-events.jsonl
```

Options:

- `--align sequence` (default): pair shadow and tick records in timestamp
  order. Useful for a clean dry-run capture alongside the hourly shadow run.
- `--align hour`: pair records by UTC hour.
- Exit code `0` means no unexplained divergence; `1` means divergence;
  `2` means usage/input error.

The report shows selection differences, skip-reason differences, model-tier
differences, and unmatched records. Every reported difference is currently
treated as unexplained until an operator investigates and records the reason.
The comparison fixtures in `fixtures/` cover both a matching run and a
divergent run.

## One-week shadow runbook

Phase 1 exit criterion from #498: candidate selection matches `tick.sh` for a
week. Run the shadow path for at least seven consecutive days (168 hourly
runs) while `tick.sh` continues to do the real work.

1. **Prepare.** Merge the Phase 1 PR, deploy the updated ticker image, and
   start the opt-in stack with `FACTORY_ORCHESTRATOR=shadow`. Confirm the
   worker log says the Schedule was created and the Temporal UI shows
   `factory-shadow-tick` with overlap `SKIP`.
2. **Keep the mutating path unchanged.** Leave the existing ticker cron and
   `tick.sh` behavior in place. Do not enable `FACTORY_ORCHESTRATOR=active`.
3. **Capture comparison ticks.** Each hour, capture a read-only dry run in the
   same environment and write it to a separate event log, for example:

   ```sh
   FACTORY_LOG_FILE=/var/log/factory/tick-dry-run.jsonl \
   FACTORY_WORKTREE=/path/to/clean-worktree \
     bash dev-ops/factory/tick.sh --dry-run
   ```

   Do not point the dry run at the production event log or claim directory.
   Alternatively, compare against a production tick event log copy when a dry
   run is not available; note that production claims or sessions can create
   expected differences that must be explained.

4. **Run the comparison daily.** Run `compare_shadow.sh` against the shadow
   decision log and the captured dry-run event log. Archive the report with
   the date. Investigate any divergence the same day:
   - missing or extra candidate: check trusted logins, GitHub API errors, and
     discovery timing;
   - different selected ref: check markers, acceptance criteria, open PR state,
     and fix budget;
   - different model tier: check issue labels and `models.yaml` drift;
   - unmatched record: check whether the Schedule or the dry-run capture missed
     an hour.
5. **Record explanations.** Any divergence that is understood (for example a
   GitHub API outage or a timing race at the hour boundary) must be written
   down with the report. Unresolved or unexplained divergences fail the
   shadow period.
6. **Pass criterion.** After at least seven days, the shadow period passes
   when `compare_shadow.sh` reports zero unexplained divergence across the
   captured ticks. Then Phase 2 (retiring locks and claims) can be planned
   separately.

## Run the tests

The tests need no Temporal server, Docker, or GitHub access. Workflow tests
use the Temporal time-skipping test environment with mocked activities;
activity tests use `ActivityEnvironment`; the replay tests use the SDK
`Replayer` against the checked-in history fixtures. Shadow tests use a stub
`gh` and prove the shadow path never calls `RunSession` and never mutates
GitHub.

```sh
python3 -m pytest -q dev-ops/factory/temporal/tests
```

Or through the validation wiring:

```sh
bash dev-ops/factory/temporal/validate.sh
dev-ops/factory/validate.sh
```

## Phase 0 exit criteria proven

- **Timeout:** `test_run_session_timeout_kills_process_group` runs a sleeping
  fake session with a short timeout and verifies the typed `timeout` failure
  and that the whole process group is gone.
- **Heartbeat:** `test_run_session_emits_heartbeats_while_running` verifies
  heartbeats are emitted while the process is alive; the workflow sets
  `heartbeat_timeout` alongside `start_to_close_timeout`.
- **Cancellation:** `test_run_session_cancellation_kills_process_group`
  cancels the activity and verifies the parent and child processes are killed.
- **Replay:** `test_tick_workflow_history_replays_without_failure` replays the
  checked-in workflow history through the sandboxed `Replayer`.
- **Typed results:** success, failure, structured error with exit 0, and
  usage-filled streams map to `ok` / `failed` / `usage_filled` with
  `failure_class`, `session_id`, and `usage_reason`.

## Phase 1 exit criteria covered

- Temporal stack in compose validates with `docker compose config` (opt-in
  `docker-compose.temporal.yml`; namespace `factory` created).
- `FACTORY_ORCHESTRATOR=tick` remains the default and is tested.
- `FACTORY_ORCHESTRATOR=shadow` starts the worker and hourly Schedule with
  overlap `SKIP`, performs discovery, and writes decision records.
- Shadow mode never invokes `RunSession` and never mutates GitHub, asserted by
  workflow and activity tests.
- Comparison script reports zero unexplained divergence on matching fixtures
  and reports divergence on the divergent fixture.
- `temporal/validate.sh` and `dev-ops/factory/validate.sh` pass.

## Deliberately out of scope in Phase 1

- No active Temporal orchestration (`FACTORY_ORCHESTRATOR=active` is refused).
- No changes to `tick.sh` behavior, claims, markers, prompts, `models.yaml`,
  the sandbox, or the egress proxy.
- No retirement of locks or claims (Phase 2).
- No `IssueWorkflow`, `PrWorkflow`, `FixAttemptWorkflow`, webhook receiver, or
  entity workflows (Phase 3 and later).
- No real agent sessions from the Temporal worker.
- No GitHub writes from the shadow path and no secrets in workflow history,
  fixtures, or logs.
