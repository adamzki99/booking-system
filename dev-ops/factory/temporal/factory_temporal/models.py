"""Typed payloads shared by the Phase 0 Temporal spike workflow and activity.

The worker is a Python service (provisional choice for the spike) so that the
activity can reuse the existing parsing and failure classification helpers in
``dev-ops/factory/lib/factory.py`` instead of duplicating them in bash.
"""

from dataclasses import dataclass, field
from typing import Literal

SessionStatus = Literal["ok", "failed", "usage_filled"]


@dataclass
class RunSessionInput:
    """Input for one RunSession activity invocation.

    ``command`` is optional so the worker configuration (or the default fake
    opencode script) controls the executable instead of workflow inputs.
    """

    ref: str
    command: list[str] | None = None
    cwd: str | None = None
    env: dict[str, str] = field(default_factory=dict)
    timeout_seconds: float = 3600.0
    heartbeat_seconds: float = 60.0
    kill_grace_seconds: float = 5.0


@dataclass
class RunSessionResult:
    """Typed result returned across the activity boundary.

    Raw process output never crosses this boundary; callers only receive the
    classified outcome, failure class, parsed session id, and exit status.
    """

    status: SessionStatus
    failure_class: str | None
    session_id: str | None
    exit_code: int | None
    duration_ms: int
    usage_reason: str | None = None


@dataclass
class TickInput:
    """Input for TickWorkflow: candidate refs plus session timing controls."""

    refs: list[str]
    timeout_seconds: float = 3600.0
    heartbeat_seconds: float = 60.0


@dataclass
class TickResult:
    """Typed result recorded by TickWorkflow for the selected ref."""

    selected_ref: str | None
    session: RunSessionResult | None
