# Temporal orchestration spike (Phase 0)

This directory is the **Phase 0 spike** for issue #498: evaluating Temporal as
the software factory orchestrator. It is a standalone, reversible proof of the
workflow/activity building blocks. It does **not** modify `tick.sh`, the
production tick path, cron, claims, markers, or the Docker/DinD runtime.

## Provisional decisions

The migration plan leaves the worker language and location open. For this
spike the smallest reversible choice is used:

- **Language: Python.** A Python worker service can import
  [`lib/factory.py`](../lib/factory.py) directly for stream parsing, usage
  detection, and failure classification instead of duplicating those rules in
  bash. The worker is a long-running service, not a bash tick script, which is
  why `dev-ops/factory/temporal/` adds Python service code despite the bash
  convention for dev-ops scripts. Go remains a valid later choice (matches the
  backend and produces a static binary); the workflow and activity contracts
  here are small enough to port.
- **Location: `dev-ops/factory/temporal/`.** It sits next to the factory it
  will eventually orchestrate and can be removed without touching the existing
  path.
- **Local runtime: `temporal server start-dev`.** No compose stack, production
  cluster, or Docker/DinD integration is added in Phase 0.

Both choices are provisional pending the open decisions in #498.

## What is here

- `factory_temporal/models.py` - typed workflow/activity payloads.
- `factory_temporal/workflows.py` - `TickWorkflow`: selects one ref
  deterministically, calls the `RunSession` activity with explicit
  `StartToCloseTimeout` and heartbeat timeout, and records a typed result
  (also available through the `result` query).
- `factory_temporal/activities.py` - `RunSession` activity: runs a
  configurable command (default: the fake script), emits heartbeats, enforces
  the session timeout, and kills the whole process group on timeout or
  cancellation. Raw output stays inside the activity; only the typed result
  crosses the workflow boundary.
- `worker.py` - long-running worker service skeleton.
- `fixtures/fake-opencode` - fake opencode CLI with scripted JSON streams and
  exit codes (`success`, `failure`, `usage_filled`, `structured_error`,
  `sleep`). No network and no secrets.
- `fixtures/tick_success_history.json` - recorded workflow history for replay.
- `tests/` - workflow, activity, and replay tests.
- `validate.sh` - runs syntax/compile checks and the test suite.
- `requirements.txt` - Temporal Python SDK pin.

## Install dependencies

From the repository root:

```sh
python3 -m pip install -r dev-ops/factory/temporal/requirements.txt
```

## Run the local dev server

Install the Temporal CLI, then start a local dev server with the factory
namespace:

```sh
temporal server start-dev --namespace factory --port 7233 --ui-port 8233
```

The dev server uses local SQLite/ephemeral state and is not production
infrastructure. The Temporal UI is at <http://127.0.0.1:8233>. Use
`--db-filename` if local persistence across restarts is useful.

## Run the worker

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

## Start one tick workflow

With the dev server and worker running:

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

With the default success scenario the typed result has `status: ok` and
`session_id: ses_fake_success`. With `failure` or `usage_filled` the result is
still a normal workflow completion with the typed status and `failure_class`.

## Run the tests

The tests need no Temporal server, no Docker, and no GitHub access. Workflow
tests use the Temporal time-skipping test environment with mocked activities;
activity tests use `ActivityEnvironment`; the replay test uses the SDK
`Replayer` against the checked-in history fixture.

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

## Deliberately out of scope

- No changes to `tick.sh`, cron, locks, claims, markers, prompts, or
  `lib/factory.py`.
- No GitHub API calls, App token minting, or labels.
- No Docker/DinD, compose stack, production Temporal cluster, or deployment.
- No real `opencode` invocation or secrets in workflow history or fixtures.
- No shadow-mode orchestration or Phase 1+ entity workflows.
