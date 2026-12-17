# Factory Docker (DinD)

This runs the factory ticker in a long-running Docker container. The ticker uses Docker-in-Docker to launch one disposable worker container per factory session (plan/build/fix). Each worker clones the repo, runs the OpenCode agent, pushes issue/PR/branch updates to GitHub, then exits and is removed (`--rm`).

## What stays on the host

- The Docker engine and this compose stack.
- Docker named volumes for DinD state and TLS certs (removed with `docker compose down -v`).

No host repo checkout, worktree, session log directory, or factory state files are required by this mode. Worker containers are removed after each session.

## Start

```sh
cd dev-ops/factory/docker
cp .env.example .env
# edit .env with GitHub App and model credentials
docker compose up -d --build
```

Logs:

```sh
docker compose logs -f ticker
```

Stop and remove all trace from Docker:

```sh
docker compose down -v --remove-orphans
```

## How it works

- `ticker` (long-running): internal cron, refreshes `origin/main`, runs `dev-ops/factory/tick.sh` through `orchestrator.sh` (default `FACTORY_ORCHESTRATOR=tick`).
- `docker` (`docker:dind`): Docker daemon used by ticker for worker containers.
- Worker container: fresh clone, GitHub App token auth, OpenCode agent run, pushes to GitHub, exits. Started with `--rm`.

## Temporal shadow mode (opt-in)

Temporal orchestration can be enabled in shadow mode without changing the
default ticker path. The stack lives in `docker-compose.temporal.yml` next to
the base compose file and is opt-in:

```sh
cd dev-ops/factory/docker
FACTORY_ORCHESTRATOR=shadow \
  docker compose -f docker-compose.yml -f docker-compose.temporal.yml \
  up -d --build
```

This starts PostgreSQL, Temporal (`temporalio/auto-setup`), Temporal UI on
<http://127.0.0.1:8233>, a one-shot job that creates namespace `factory`, and
the ticker in shadow mode. In shadow mode `tick.sh` remains the only mutating
path; the ticker also runs `dev-ops/factory/temporal/shadow_worker.py`, which
creates the hourly Schedule `factory-shadow-tick` with overlap `SKIP` and
records read-only discovery decisions to `FACTORY_TEMPORAL_SHADOW_LOG`
(`/var/lib/factory/temporal/shadow-decisions.jsonl` by default in the override
volume). The shadow workflow never runs an agent session and never writes to
GitHub.

Stop the stack and remove its volumes:

```sh
docker compose -f docker-compose.yml -f docker-compose.temporal.yml down -v --remove-orphans
```

Resource expectations are small for a single host: about 256 to 512 MB for
PostgreSQL, 512 MB to 1 GB for Temporal, and 64 to 128 MB for the UI, plus
persistent volumes for PostgreSQL and shadow decisions. Set
`FACTORY_ORCHESTRATOR=tick` (the default) or omit the override file to keep the
original ticker-only behavior. `FACTORY_ORCHESTRATOR=active` is refused in
Phase 1.

See [`../temporal/README.md`](../temporal/README.md) for the switch details,
shadow record format, comparison tooling (`compare_shadow.sh`), and the
one-week shadow runbook.

## Notes

- Set `FACTORY_SESSION_RUNTIME=docker` (default in this compose).
- `FACTORY_WORKER_IMAGE` defaults to `booking-system-factory:latest` and is built into the DinD daemon on ticker startup when missing.
- Provider credentials are passed through to workers via `FACTORY_WORKER_ENV_PASSTHROUGH`.
- Tick/session logs default to container stdout / external observability (`FACTORY_LOG_FILE=/dev/null`, OTLP optional).
