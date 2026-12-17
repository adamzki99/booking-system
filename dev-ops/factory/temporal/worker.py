#!/usr/bin/env python3
"""Phase 0 Temporal worker service skeleton for the factory spike.

This is a long-running service (not a bash tick script): it connects to a dev
Temporal server, registers TickWorkflow and the RunSession activity on the
spike task queue, and dispatches activity processes.

No GitHub calls, no Docker/DinD integration, and no production tick changes.
"""

import argparse
import asyncio
import logging
import os
import sys
from pathlib import Path

from temporalio.client import Client
from temporalio.worker import Worker

_ROOT = Path(__file__).resolve().parent
if str(_ROOT) not in sys.path:
    sys.path.insert(0, str(_ROOT))

from factory_temporal.activities import run_session  # noqa: E402
from factory_temporal.workflows import TickWorkflow  # noqa: E402


async def run_worker(args: argparse.Namespace) -> None:
    if args.command:
        os.environ["FACTORY_TEMPORAL_SESSION_COMMAND"] = args.command
    client = await Client.connect(args.address, namespace=args.namespace)
    worker = Worker(
        client,
        task_queue=args.task_queue,
        workflows=[TickWorkflow],
        activities=[run_session],
    )
    print(
        f"factory temporal spike worker connected to {args.address} "
        f"namespace={args.namespace} task_queue={args.task_queue}",
        flush=True,
    )
    await worker.run()


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--address",
        default=os.environ.get("TEMPORAL_ADDRESS", "localhost:7233"),
        help="Temporal frontend address (default: localhost:7233)",
    )
    parser.add_argument(
        "--namespace",
        default=os.environ.get("TEMPORAL_NAMESPACE", "factory"),
        help="Temporal namespace (default: factory)",
    )
    parser.add_argument(
        "--task-queue",
        default=os.environ.get("TEMPORAL_TASK_QUEUE", "factory-spike"),
        help="Task queue (default: factory-spike)",
    )
    parser.add_argument(
        "--command",
        default=None,
        help=(
            "Command to wrap in RunSession (default: FACTORY_TEMPORAL_SESSION_COMMAND "
            "or the fake opencode fixture)"
        ),
    )
    parser.add_argument(
        "--log-level",
        default=os.environ.get("TEMPORAL_LOG_LEVEL", "INFO"),
        help="Python log level (default: INFO)",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    logging.basicConfig(level=getattr(logging, args.log_level.upper(), logging.INFO))
    try:
        asyncio.run(run_worker(args))
    except KeyboardInterrupt:
        return 130
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
