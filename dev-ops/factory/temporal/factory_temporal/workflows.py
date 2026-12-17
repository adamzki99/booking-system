"""Phase 0 Minimal TickWorkflow.

The workflow is decision-only: it selects one ref deterministically, invokes
the RunSession activity with explicit timeouts, and records the typed result.
All I/O stays inside activities.
"""

from datetime import timedelta

from temporalio import workflow
from temporalio.common import RetryPolicy

with workflow.unsafe.imports_passed_through():
    from .models import RunSessionInput, RunSessionResult, TickInput, TickResult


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
