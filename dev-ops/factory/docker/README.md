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

- `ticker` (long-running): internal cron, refreshes `origin/main`, runs `dev-ops/factory/tick.sh`.
- `docker` (`docker:dind`): Docker daemon used by ticker for worker containers.
- Worker container: fresh clone, GitHub App token auth, OpenCode agent run, pushes to GitHub, exits. Started with `--rm`.

## Notes

- Set `FACTORY_SESSION_RUNTIME=docker` (default in this compose).
- `FACTORY_WORKER_IMAGE` defaults to `booking-system-factory:latest` and is built into the DinD daemon on ticker startup when missing.
- Provider credentials are passed through to workers via `FACTORY_WORKER_ENV_PASSTHROUGH`.
- Tick/session logs default to container stdout / external observability (`FACTORY_LOG_FILE=/dev/null`, OTLP optional).
