"""Replay test for ShadowTickWorkflow using a recorded history fixture."""

import asyncio
from pathlib import Path

from temporalio.client import WorkflowHistory
from temporalio.worker import Replayer

from factory_temporal.workflows import ShadowTickWorkflow

HISTORY_FIXTURE = (
    Path(__file__).resolve().parents[1]
    / "fixtures"
    / "shadow_tick_history.json"
)


def test_shadow_tick_workflow_history_replays_without_failure():
    async def scenario():
        history = WorkflowHistory.from_json(
            "shadow-replay-fixture",
            HISTORY_FIXTURE.read_text(encoding="utf-8"),
        )
        replayer = Replayer(workflows=[ShadowTickWorkflow])
        result = await replayer.replay_workflow(history)
        assert result.replay_failure is None, result.replay_failure

    asyncio.run(scenario())
