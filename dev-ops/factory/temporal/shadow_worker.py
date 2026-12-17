#!/usr/bin/env python3
"""Phase 1 shadow-mode Temporal worker service for the factory.

This is a long-running Python service, not a bash tick script. It connects to
Temporal, ensures the hourly shadow Schedule exists with overlap ``SKIP``, and
registers ``ShadowTickWorkflow`` plus the read-only discovery/selection/record
activities on the control task queue.

The shadow worker deliberately does not register ``RunSession``. It never
starts agent sessions and never mutates GitHub; ``tick.sh`` remains the only
mutating path.
"""

from __future__ import annotations

import argparse
import asyncio
import logging
import os
import sys
from datetime import timedelta
from pathlib import Path

from temporalio.client import (
    Client,
    Schedule,
    ScheduleActionStartWorkflow,
    ScheduleOverlapPolicy,
    SchedulePolicy,
    ScheduleSpec,
)
from temporalio.service import RPCError, RPCStatusCode
from temporalio.worker import Worker

_ROOT = Path(__file__).resolve().parent
if str(_ROOT) not in sys.path:
    sys.path.insert(0, str(_ROOT))

from factory_temporal.discovery import (  # noqa: E402
    discover_build_candidates,
    discover_fix_candidates,
    discover_plan_candidates,
    evaluate_shadow_selection,
    record_shadow_decision,
)
from factory_temporal.models import ShadowDiscoveryInput  # noqa: E402
from factory_temporal.workflows import ShadowTickWorkflow  # noqa: E402

DEFAULT_TASK_QUEUE = "factory-control"
DEFAULT_SCHEDULE_ID = "factory-shadow-tick"
DEFAULT_CRON = "0 * * * *"
DEFAULT_WORKFLOW_ID = "shadow-tick"


def build_shadow_schedule(
    *,
    task_queue: str,
    cron: str,
    workflow_input: ShadowDiscoveryInput,
    workflow_id: str = DEFAULT_WORKFLOW_ID,
    catchup_window: timedelta = timedelta(minutes=5),
) -> Schedule:
    """Build the hourly shadow Schedule with overlap SKIP."""
    return Schedule(
        action=ScheduleActionStartWorkflow(
            "ShadowTickWorkflow",
            args=[workflow_input],
            id=workflow_id,
            task_queue=task_queue,
        ),
        spec=ScheduleSpec(cron_expressions=[cron]),
        policy=SchedulePolicy(
            overlap=ScheduleOverlapPolicy.SKIP,
            catchup_window=catchup_window,
        ),
    )


async def ensure_shadow_schedule(
    client: Client,
    *,
    schedule_id: str,
    task_queue: str,
    cron: str,
    workflow_input: ShadowDiscoveryInput,
    workflow_id: str = DEFAULT_WORKFLOW_ID,
) -> bool:
    """Create the shadow Schedule if absent. Returns True when created."""
    handle = client.get_schedule_handle(schedule_id)
    try:
        await handle.describe()
        return False
    except RPCError as err:
        if err.status != RPCStatusCode.NOT_FOUND:
            raise
    schedule = build_shadow_schedule(
        task_queue=task_queue,
        cron=cron,
        workflow_input=workflow_input,
        workflow_id=workflow_id,
    )
    await client.create_schedule(
        schedule_id, schedule, trigger_immediately=True
    )
    return True


async def run_worker(args: argparse.Namespace) -> None:
    client = await Client.connect(args.address, namespace=args.namespace)
    workflow_input = ShadowDiscoveryInput(
        approved_label=args.approved_label,
        max_fix_sessions=args.max_fix_sessions,
    )
    created = await ensure_shadow_schedule(
        client,
        schedule_id=args.schedule_id,
        task_queue=args.task_queue,
        cron=args.cron,
        workflow_input=workflow_input,
    )
    print(
        f"factory temporal shadow schedule {args.schedule_id} "
        f"{'created' if created else 'already present'} "
        f"(cron={args.cron}, overlap=SKIP, task_queue={args.task_queue})",
        flush=True,
    )
    if args.ensure_schedule_only:
        return
    worker = Worker(
        client,
        task_queue=args.task_queue,
        workflows=[ShadowTickWorkflow],
        activities=[
            discover_plan_candidates,
            discover_build_candidates,
            discover_fix_candidates,
            evaluate_shadow_selection,
            record_shadow_decision,
        ],
    )
    print(
        f"factory temporal shadow worker connected to {args.address} "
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
        default=os.environ.get("TEMPORAL_TASK_QUEUE", DEFAULT_TASK_QUEUE),
        help=f"Control task queue (default: {DEFAULT_TASK_QUEUE})",
    )
    parser.add_argument(
        "--schedule-id",
        default=os.environ.get("TEMPORAL_SCHEDULE_ID", DEFAULT_SCHEDULE_ID),
        help=f"Shadow schedule id (default: {DEFAULT_SCHEDULE_ID})",
    )
    parser.add_argument(
        "--cron",
        default=os.environ.get("FACTORY_SHADOW_CRON", DEFAULT_CRON),
        help=f"Shadow schedule cron (default: {DEFAULT_CRON})",
    )
    parser.add_argument(
        "--approved-label",
        default="owner approved",
        help="Label required for build candidates (default: owner approved)",
    )
    parser.add_argument(
        "--max-fix-sessions",
        type=int,
        default=int(os.environ.get("FACTORY_MAX_FIX_SESSIONS", "1")),
        help="Maximum fix candidates the shadow selection would choose (default: 1)",
    )
    parser.add_argument(
        "--ensure-schedule-only",
        action="store_true",
        help="Create the Schedule if absent, then exit without running the worker",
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
