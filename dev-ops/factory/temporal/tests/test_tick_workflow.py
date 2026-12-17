"""TickWorkflow tests using the Temporal time-skipping test environment.

Activities are mocked with a local fake activity, so these tests need no
Temporal server and no subprocess.
"""

import asyncio

from temporalio import activity
from temporalio.testing import WorkflowEnvironment
from temporalio.worker import Worker

from factory_temporal.models import RunSessionInput, RunSessionResult, TickInput
from factory_temporal.workflows import TickWorkflow


def _make_mock_activity(calls, result):
    @activity.defn(name="RunSession")
    async def fake_run_session(input: RunSessionInput) -> RunSessionResult:
        calls.append(input)
        return result

    return fake_run_session


async def _run_workflow(tick_input, activity_result, calls):
    async with await WorkflowEnvironment.start_time_skipping() as env:
        fake_activity = _make_mock_activity(calls, activity_result)
        async with Worker(
            env.client,
            task_queue="tick-test",
            workflows=[TickWorkflow],
            activities=[fake_activity],
        ):
            result = await env.client.execute_workflow(
                TickWorkflow.run,
                tick_input,
                id="tick-workflow-test",
                task_queue="tick-test",
            )
            handle = env.client.get_workflow_handle("tick-workflow-test")
            query_result = await handle.query(TickWorkflow.result)
    return result, query_result


def test_tick_workflow_selects_ref_and_records_ok_result():
    calls = []
    expected = RunSessionResult(
        status="ok",
        failure_class=None,
        session_id="ses_mock_ok",
        exit_code=0,
        duration_ms=42,
    )

    async def scenario():
        result, query_result = await _run_workflow(
            TickInput(
                refs=["", "  #498  ", "#499"],
                timeout_seconds=30,
                heartbeat_seconds=5,
            ),
            expected,
            calls,
        )
        assert result.selected_ref == "#498"
        assert result.session == expected
        assert query_result == result
        assert len(calls) == 1
        assert calls[0].ref == "#498"
        assert calls[0].timeout_seconds == 30
        assert calls[0].heartbeat_seconds == 5

    asyncio.run(scenario())


def test_tick_workflow_records_usage_filled_result():
    calls = []
    expected = RunSessionResult(
        status="usage_filled",
        failure_class="usage_filled",
        session_id="ses_mock_quota",
        exit_code=1,
        duration_ms=100,
        usage_reason="usage limit",
    )

    async def scenario():
        result, _ = await _run_workflow(
            TickInput(refs=["#498"]), expected, calls
        )
        assert result.selected_ref == "#498"
        assert result.session is not None
        assert result.session.status == "usage_filled"
        assert result.session.failure_class == "usage_filled"
        assert result.session.session_id == "ses_mock_quota"
        assert len(calls) == 1

    asyncio.run(scenario())


def test_tick_workflow_records_failed_result():
    calls = []
    expected = RunSessionResult(
        status="failed",
        failure_class="exit_nonzero",
        session_id="ses_mock_failed",
        exit_code=1,
        duration_ms=100,
    )

    async def scenario():
        result, _ = await _run_workflow(
            TickInput(refs=["#498"]), expected, calls
        )
        assert result.selected_ref == "#498"
        assert result.session == expected
        assert len(calls) == 1

    asyncio.run(scenario())


def test_tick_workflow_with_no_refs_skips_activity():
    calls = []
    expected = RunSessionResult(
        status="ok",
        failure_class=None,
        session_id="unused",
        exit_code=0,
        duration_ms=0,
    )

    async def scenario():
        result, query_result = await _run_workflow(
            TickInput(refs=["", "   "]), expected, calls
        )
        assert result.selected_ref is None
        assert result.session is None
        assert query_result == result
        assert calls == []

    asyncio.run(scenario())
