"""Typed payloads shared by the Temporal factory workflows and activities.

The worker is a Python service (provisional choice for the spike) so that the
activity can reuse the existing parsing and failure classification helpers in
``dev-ops/factory/lib/factory.py`` instead of duplicating them in bash.

Phase 1 adds shadow-mode payloads. Shadow decisions carry candidate refs,
selected refs, skip reasons, and model choices only; no prompts, raw GitHub
context, tokens, or session output ever cross the workflow boundary.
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


@dataclass
class FixCandidate:
    """One fix-PR candidate discovered by the existing discovery script."""

    pr: int
    issue: int
    head_sha: str
    reasons: str
    marker: str


@dataclass
class ShadowCandidates:
    """Candidate lists returned by read-only discovery activities."""

    plan: list[int] = field(default_factory=list)
    build: list[int] = field(default_factory=list)
    fix: list[FixCandidate] = field(default_factory=list)


@dataclass
class ShadowDiscoveryInput:
    """Discovery parameters. Kept small; no prompts or GitHub context."""

    approved_label: str = "owner approved"
    max_fix_sessions: int = 1


@dataclass
class SkipReason:
    """Why a candidate would be skipped by tick.sh selection."""

    kind: str
    ref: str
    reason: str


@dataclass
class ModelChoice:
    """The model tier tick.sh would select for a ref."""

    model: str = ""
    backup_model: str = ""
    tier_label: str = "default"


@dataclass
class ShadowSelected:
    """Refs the shadow workflow would select in this tick."""

    plan: list[int] = field(default_factory=list)
    build: int | None = None
    fix: list[int] = field(default_factory=list)


@dataclass
class ShadowSelectionInput:
    """Candidate lists plus selection limits for the evaluation activity."""

    candidates: ShadowCandidates
    max_fix_sessions: int = 1


@dataclass
class ShadowSelection:
    """Read-only selection result produced by the evaluation activity."""

    selected: ShadowSelected = field(default_factory=ShadowSelected)
    skip_reasons: list[SkipReason] = field(default_factory=list)
    models: dict[str, ModelChoice] = field(default_factory=dict)


@dataclass
class ShadowDecision:
    """One JSONL decision record written per shadow schedule run.

    Provisional schema v1. Kept flat and small so the comparison script and a
    human reading the shadow log can see what tick.sh would have done.
    """

    schema_version: int
    timestamp: str
    workflow_id: str
    candidates: ShadowCandidates
    selected: ShadowSelected
    skip_reasons: list[SkipReason]
    models: dict[str, ModelChoice]
    mutated_github: bool = False
