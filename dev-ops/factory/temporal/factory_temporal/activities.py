"""RunSession activity for the Phase 0 Temporal spike.

Wraps a configurable command (the fake opencode script by default), emits
heartbeats while the process runs, enforces the session timeout, and kills the
whole process group on timeout or cancellation. Parsing and classification are
reused from dev-ops/factory/lib/factory.py.
"""

import asyncio
import os
import shlex
import signal
import sys
import time
from pathlib import Path

from temporalio import activity

_FACTORY_LIB = Path(__file__).resolve().parents[2] / "lib"
if str(_FACTORY_LIB) not in sys.path:
    sys.path.insert(0, str(_FACTORY_LIB))

import factory as factory_lib  # noqa: E402

from .models import RunSessionInput, RunSessionResult  # noqa: E402

DEFAULT_FAKE_OPENCODE = (
    Path(__file__).resolve().parent.parent / "fixtures" / "fake-opencode"
)
OUTPUT_LIMIT_BYTES = 4 * 1024 * 1024


def default_command() -> list[str]:
    """Return the configured session command or the fake opencode fixture."""
    configured = os.environ.get("FACTORY_TEMPORAL_SESSION_COMMAND", "").strip()
    if configured:
        return shlex.split(configured)
    return [str(DEFAULT_FAKE_OPENCODE)]


def _truncate_output(text: str) -> str:
    """Keep the head and tail when output exceeds the in-memory limit."""
    encoded = text.encode("utf-8", errors="replace")
    if len(encoded) <= OUTPUT_LIMIT_BYTES:
        return text
    head = OUTPUT_LIMIT_BYTES // 2
    tail = OUTPUT_LIMIT_BYTES - head
    return (
        encoded[:head].decode("utf-8", errors="replace")
        + "\n[truncated]\n"
        + encoded[-tail:].decode("utf-8", errors="replace")
    )


def classify_result(
    output: str,
    exit_code: int | None,
    duration_ms: int,
    timed_out: bool,
) -> RunSessionResult:
    """Build the typed result from parsed output and exit status.

    Mirrors tick.sh semantics: a structured OpenCode error record fails the
    invocation even when the CLI exits 0, and usage/quota detection maps to the
    typed usage_filled outcome rather than an activity error.
    """
    session_id = factory_lib.session_id_from_stream(output)

    if timed_out:
        return RunSessionResult(
            status="failed",
            failure_class="timeout",
            session_id=session_id,
            exit_code=exit_code,
            duration_ms=duration_ms,
        )

    if exit_code is None:
        return RunSessionResult(
            status="failed",
            failure_class="spawn_error",
            session_id=session_id,
            exit_code=None,
            duration_ms=duration_ms,
        )

    summary = factory_lib.parse_opencode_stream(output)
    effective_code = exit_code
    if effective_code == 0 and summary.get("error_type") is not None:
        effective_code = 1

    filled, usage_reason = factory_lib.is_usage_filled(output)
    if filled:
        return RunSessionResult(
            status="usage_filled",
            failure_class="usage_filled",
            session_id=session_id,
            exit_code=effective_code,
            duration_ms=duration_ms,
            usage_reason=usage_reason or "usage filled",
        )

    if effective_code == 0:
        return RunSessionResult(
            status="ok",
            failure_class=None,
            session_id=session_id,
            exit_code=0,
            duration_ms=duration_ms,
        )

    failure_class = factory_lib.classify_failure(output, effective_code)
    return RunSessionResult(
        status="failed",
        failure_class=failure_class,
        session_id=session_id,
        exit_code=effective_code,
        duration_ms=duration_ms,
    )


def _signal_group(pid: int, sig: int) -> None:
    try:
        os.killpg(pid, sig)
    except ProcessLookupError:
        return
    except PermissionError:
        return


async def _terminate_group(
    proc: asyncio.subprocess.Process, kill_grace_seconds: float
) -> None:
    if proc.returncode is not None:
        return
    _signal_group(proc.pid, signal.SIGTERM)
    try:
        await asyncio.wait_for(proc.wait(), timeout=kill_grace_seconds)
    except asyncio.TimeoutError:
        _signal_group(proc.pid, signal.SIGKILL)
        await proc.wait()


async def _heartbeat_loop(
    interval_seconds: float, stop: asyncio.Event, heartbeat
) -> None:
    if interval_seconds <= 0:
        return
    while not stop.is_set():
        heartbeat()
        try:
            await asyncio.wait_for(stop.wait(), timeout=interval_seconds)
        except asyncio.TimeoutError:
            continue


async def run_command(
    command: list[str],
    *,
    cwd: str | None = None,
    env: dict[str, str] | None = None,
    timeout_seconds: float = 3600.0,
    heartbeat_seconds: float = 60.0,
    kill_grace_seconds: float = 5.0,
    heartbeat=None,
) -> tuple[str, int | None, bool]:
    """Run a command in its own process group and return output, code, timeout.

    Raises asyncio.CancelledError after killing the process group when the
    calling activity is cancelled.
    """
    all_env = os.environ.copy()
    if env:
        all_env.update(env)

    try:
        proc = await asyncio.create_subprocess_exec(
            *command,
            cwd=cwd,
            env=all_env,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.STDOUT,
            start_new_session=True,
        )
    except OSError:
        return "", None, False

    stop = asyncio.Event()
    heartbeat_task: asyncio.Task | None = None
    if heartbeat is not None:
        heartbeat_task = asyncio.create_task(
            _heartbeat_loop(heartbeat_seconds, stop, heartbeat)
        )

    comm_task = asyncio.create_task(proc.communicate())
    timed_out = False
    try:
        try:
            timeout = timeout_seconds if timeout_seconds > 0 else None
            stdout, _ = await asyncio.wait_for(
                asyncio.shield(comm_task), timeout=timeout
            )
        except asyncio.TimeoutError:
            timed_out = True
            await _terminate_group(proc, kill_grace_seconds)
            stdout, _ = await comm_task
    except asyncio.CancelledError:
        await _terminate_group(proc, kill_grace_seconds)
        try:
            await comm_task
        except asyncio.CancelledError:
            pass
        raise
    finally:
        stop.set()
        if heartbeat_task is not None:
            heartbeat_task.cancel()
            await asyncio.gather(heartbeat_task, return_exceptions=True)
        if proc.returncode is None:
            await _terminate_group(proc, kill_grace_seconds)

    output = stdout.decode("utf-8", errors="replace") if stdout else ""
    return _truncate_output(output), proc.returncode, timed_out


@activity.defn(name="RunSession")
async def run_session(input: RunSessionInput) -> RunSessionResult:
    """Activity wrapping one opencode-like command invocation."""
    started = time.monotonic()
    command = input.command or default_command()
    output, exit_code, timed_out = await run_command(
        command,
        cwd=input.cwd,
        env=input.env,
        timeout_seconds=input.timeout_seconds,
        heartbeat_seconds=input.heartbeat_seconds,
        kill_grace_seconds=input.kill_grace_seconds,
        heartbeat=activity.heartbeat,
    )
    duration_ms = int((time.monotonic() - started) * 1000)
    result = classify_result(output, exit_code, duration_ms, timed_out)
    activity.logger.info(
        "RunSession ref=%s status=%s failure_class=%s",
        input.ref,
        result.status,
        result.failure_class or "none",
    )
    return result
