"""Temporal factory workflows.

``TickWorkflow`` is the Phase 0 minimal workflow: it selects one ref
deterministically, invokes the RunSession activity with explicit timeouts, and
records the typed result. ``ShadowTickWorkflow`` is the Phase 1 shadow path: it
performs discovery only, records what tick.sh would select, and never calls
RunSession. All I/O stays inside activities.
"""

import asyncio
from datetime import timedelta

from temporalio import workflow
from temporalio.common import RetryPolicy

with workflow.unsafe.imports_passed_through():
    from .models import (
        FixCandidate,
        RunSessionInput,
        RunSessionResult,
        ShadowCandidates,
        ShadowDecision,
        ShadowDiscoveryInput,
        ShadowSelection,
        ShadowSelectionInput,
        TickInput,
        TickResult,
    )


def select_ref(refs: list[str]) -> str | None:
    """Return the first non-empty trimmed ref, or None when there is none."""
    for ref in refs:
        candidate = ref.strip()
        if candidate:
            return candidate
    return None


@workflow.defn
class TickWorkflow:
    """Select one ref, run one session activity, and record the result."""

    def __init__(self) -> None:
        self._result: TickResult | None = None

    @workflow.run
    async def run(self, tick: TickInput) -> TickResult:
        selected = select_ref(tick.refs)
        if selected is None:
            self._result = TickResult(selected_ref=None, session=None)
            workflow.logger.info("tick found no ref to run")
            return self._result

        session = await workflow.execute_activity(
            "RunSession",
            RunSessionInput(
                ref=selected,
                timeout_seconds=tick.timeout_seconds,
                heartbeat_seconds=tick.heartbeat_seconds,
            ),
            start_to_close_timeout=timedelta(seconds=tick.timeout_seconds + 60),
            heartbeat_timeout=timedelta(seconds=max(tick.heartbeat_seconds * 2, 10)),
            retry_policy=RetryPolicy(maximum_attempts=1),
            result_type=RunSessionResult,
        )
        self._result = TickResult(selected_ref=selected, session=session)
        workflow.logger.info(
            "tick session finished: ref=%s status=%s failure_class=%s"
            % (
                selected,
                session.status,
                session.failure_class or "none",
            )
        )
        return self._result

    @workflow.query
    def result(self) -> TickResult | None:
        """Return the last recorded typed result, if any."""
        return self._result


@workflow.defn
class ShadowTickWorkflow:
    """Read-only shadow tick: discover candidates, select, record the decision.

    The workflow never invokes ``RunSession``. ``tick.sh`` remains the only
    mutating path; this workflow exists to compare what Temporal would select
    against what tick.sh selects during the shadow period.
    """

    def __init__(self) -> None:
        self._decision: ShadowDecision | None = None

    @workflow.run
    async def run(self, input: ShadowDiscoveryInput) -> ShadowDecision:
        retry = RetryPolicy(maximum_attempts=3)
        timeout = timedelta(minutes=2)
        plan_candidates, build_candidates, fix_candidates = await asyncio.gather(
            workflow.execute_activity(
                "DiscoverPlanCandidates",
                input,
                start_to_close_timeout=timeout,
                retry_policy=retry,
                result_type=list[int],
            ),
            workflow.execute_activity(
                "DiscoverBuildCandidates",
                input,
                start_to_close_timeout=timeout,
                retry_policy=retry,
                result_type=list[int],
            ),
            workflow.execute_activity(
                "DiscoverFixCandidates",
                input,
                start_to_close_timeout=timeout,
                retry_policy=retry,
                result_type=list[FixCandidate],
            ),
        )
        candidates = ShadowCandidates(
            plan=list(plan_candidates),
            build=list(build_candidates),
            fix=list(fix_candidates),
        )
        selection = await workflow.execute_activity(
            "EvaluateShadowSelection",
            ShadowSelectionInput(
                candidates=candidates,
                max_fix_sessions=input.max_fix_sessions,
            ),
            start_to_close_timeout=timeout,
            retry_policy=retry,
            result_type=ShadowSelection,
        )
        decision = ShadowDecision(
            schema_version=1,
            timestamp=workflow.now().isoformat(),
            workflow_id=workflow.info().workflow_id,
            candidates=candidates,
            selected=selection.selected,
            skip_reasons=selection.skip_reasons,
            models=selection.models,
            mutated_github=False,
        )
        await workflow.execute_activity(
            "RecordShadowDecision",
            decision,
            start_to_close_timeout=timedelta(seconds=30),
            retry_policy=retry,
        )
        self._decision = decision
        workflow.logger.info(
            "shadow tick recorded: plan=%s build=%s fix=%s"
            % (
                decision.selected.plan,
                decision.selected.build,
                decision.selected.fix,
            )
        )
        return decision

    @workflow.query
    def decision(self) -> ShadowDecision | None:
        """Return the last recorded shadow decision, if any."""
        return self._decision
