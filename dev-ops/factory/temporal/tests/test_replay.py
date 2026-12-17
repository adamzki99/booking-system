"""Replay test for TickWorkflow using a recorded history fixture.

The fixture was produced from a time-skipping test-environment run with a
mocked RunSession activity. Replaying needs no Temporal server, activity, or
subprocess. Any non-determinism in workflow code fails this test.
"""

import asyncio
from pathlib import Path

from temporalio.client import WorkflowHistory
from temporalio.worker import Replayer

from factory_temporal.workflows import TickWorkflow

HISTORY_FIXTURE = (
    Path(__file__).resolve().parents[1]
    / "fixtures"
    / "tick_success_history.json"
)


def test_tick_workflow_history_replays_without_failure():
    async def scenario():
        history = WorkflowHistory.from_json(
            "tick-replay-success",
            HISTORY_FIXTURE.read_text(encoding="utf-8"),
        )
        replayer = Replayer(workflows=[TickWorkflow])
        result = await replayer.replay_workflow(history)
        assert result.replay_failure is None, result.replay_failure

    asyncio.run(scenario())
