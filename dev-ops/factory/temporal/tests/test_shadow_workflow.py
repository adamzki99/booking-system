"""ShadowTickWorkflow tests with mocked discovery/selection/record activities.

These use the Temporal time-skipping test environment and need no Temporal
server, Docker, GitHub, or agent session. They also prove the shadow workflow
never invokes RunSession.
"""

import asyncio

from temporalio import activity
from temporalio.testing import WorkflowEnvironment
from temporalio.worker import Worker

from factory_temporal.models import (
    FixCandidate,
    ModelChoice,
    RunSessionInput,
    RunSessionResult,
    ShadowCandidates,
    ShadowDecision,
    ShadowDiscoveryInput,
    ShadowSelected,
    ShadowSelection,
    ShadowSelectionInput,
    SkipReason,
)
from factory_temporal.workflows import ShadowTickWorkflow


def _mock_activities(calls, session_calls):
    fix_candidate = FixCandidate(
        pr=20,
        issue=10,
        head_sha="abc123",
        reasons="conflicts",
        marker="<!-- factory:fix-pr:abc123:conflicts -->",
    )

    @activity.defn(name="DiscoverPlanCandidates")
    async def fake_plan(input: ShadowDiscoveryInput) -> list[int]:
        calls.append(("plan", input))
        return [5, 6]

    @activity.defn(name="DiscoverBuildCandidates")
    async def fake_build(input: ShadowDiscoveryInput) -> list[int]:
        calls.append(("build", input))
        return [10]

    @activity.defn(name="DiscoverFixCandidates")
    async def fake_fix(input: ShadowDiscoveryInput) -> list[FixCandidate]:
        calls.append(("fix", input))
        return [fix_candidate]

    @activity.defn(name="EvaluateShadowSelection")
    async def fake_eval(input: ShadowSelectionInput) -> ShadowSelection:
        calls.append(("eval", input))
        return ShadowSelection(
            selected=ShadowSelected(plan=[6], build=10, fix=[]),
            skip_reasons=[
                SkipReason(kind="plan", ref="5", reason="already planned"),
                SkipReason(kind="fix", ref="20", reason="already attempted"),
            ],
            models={
                "plan:6": ModelChoice(model="m", backup_model="b", tier_label="default"),
                "build:10": ModelChoice(
                    model="backend-model", backup_model="b", tier_label="backend"
                ),
            },
        )

    @activity.defn(name="RecordShadowDecision")
    async def fake_record(decision: ShadowDecision) -> str:
        calls.append(("record", decision))
        return "/tmp/shadow.jsonl"

    @activity.defn(name="RunSession")
    async def fake_run_session(input: RunSessionInput) -> RunSessionResult:
        session_calls.append(input)
        return RunSessionResult(
            status="ok",
            failure_class=None,
            session_id="ses_should_not_run",
            exit_code=0,
            duration_ms=0,
        )

    return [
        fake_plan,
        fake_build,
        fake_fix,
        fake_eval,
        fake_record,
        fake_run_session,
    ]


async def _run_shadow_workflow(shadow_input, calls, session_calls):
    async with await WorkflowEnvironment.start_time_skipping() as env:
        activities = _mock_activities(calls, session_calls)
        async with Worker(
            env.client,
            task_queue="shadow-test",
            workflows=[ShadowTickWorkflow],
            activities=activities,
        ):
            result = await env.client.execute_workflow(
                ShadowTickWorkflow.run,
                shadow_input,
                id="shadow-workflow-test",
                task_queue="shadow-test",
            )
            handle = env.client.get_workflow_handle("shadow-workflow-test")
            query_result = await handle.query(ShadowTickWorkflow.decision)
    return result, query_result


def test_shadow_workflow_records_decision_and_never_runs_session():
    calls = []
    session_calls = []

    async def scenario():
        result, query_result = await _run_shadow_workflow(
            ShadowDiscoveryInput(approved_label="owner approved", max_fix_sessions=1),
            calls,
            session_calls,
        )
        assert result.schema_version == 1
        assert result.workflow_id == "shadow-workflow-test"
        assert result.mutated_github is False
        assert result.candidates.plan == [5, 6]
        assert result.candidates.build == [10]
        assert len(result.candidates.fix) == 1
        assert result.selected.plan == [6]
        assert result.selected.build == 10
        assert result.selected.fix == []
        assert [(s.kind, s.ref, s.reason) for s in result.skip_reasons] == [
            ("plan", "5", "already planned"),
            ("fix", "20", "already attempted"),
        ]
        assert result.models["plan:6"].tier_label == "default"
        assert result.models["build:10"].tier_label == "backend"
        assert query_result == result
        assert session_calls == []
        assert [name for name, _ in calls].count("record") == 1
        recorded = [payload for name, payload in calls if name == "record"][0]
        assert recorded == result
        assert result.timestamp

    asyncio.run(scenario())


def test_shadow_workflow_with_empty_candidates_records_empty_selection():
    calls = []
    session_calls = []

    async def scenario():
        async with await WorkflowEnvironment.start_time_skipping() as env:
            @activity.defn(name="DiscoverPlanCandidates")
            async def empty_plan(input: ShadowDiscoveryInput) -> list[int]:
                return []

            @activity.defn(name="DiscoverBuildCandidates")
            async def empty_build(input: ShadowDiscoveryInput) -> list[int]:
                return []

            @activity.defn(name="DiscoverFixCandidates")
            async def empty_fix(input: ShadowDiscoveryInput) -> list[FixCandidate]:
                return []

            @activity.defn(name="EvaluateShadowSelection")
            async def empty_eval(input: ShadowSelectionInput) -> ShadowSelection:
                calls.append(("eval", input))
                return ShadowSelection()

            @activity.defn(name="RecordShadowDecision")
            async def record(decision: ShadowDecision) -> str:
                calls.append(("record", decision))
                return "/tmp/shadow.jsonl"

            @activity.defn(name="RunSession")
            async def fake_run_session(input: RunSessionInput) -> RunSessionResult:
                session_calls.append(input)
                return RunSessionResult(
                    status="ok",
                    failure_class=None,
                    session_id=None,
                    exit_code=0,
                    duration_ms=0,
                )

            async with Worker(
                env.client,
                task_queue="shadow-empty-test",
                workflows=[ShadowTickWorkflow],
                activities=[
                    empty_plan,
                    empty_build,
                    empty_fix,
                    empty_eval,
                    record,
                    fake_run_session,
                ],
            ):
                result = await env.client.execute_workflow(
                    ShadowTickWorkflow.run,
                    ShadowDiscoveryInput(),
                    id="shadow-empty-test",
                    task_queue="shadow-empty-test",
                )
        assert result.candidates.plan == []
        assert result.candidates.build == []
        assert result.candidates.fix == []
        assert result.selected.plan == []
        assert result.selected.build is None
        assert result.selected.fix == []
        assert session_calls == []
        assert [name for name, _ in calls] == ["eval", "record"]

    asyncio.run(scenario())
