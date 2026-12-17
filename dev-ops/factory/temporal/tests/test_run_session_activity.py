"""RunSession activity tests against the fake opencode script.

These use the Temporal ActivityEnvironment (no Temporal server required) and
cover success/failure/usage classification, heartbeats, timeout, and
cancellation that kills the process group.
"""

import asyncio
import time
from pathlib import Path

from temporalio.testing import ActivityEnvironment

from factory_temporal.activities import run_session
from factory_temporal.models import RunSessionInput

FAKE_OPENCODE = str(
    Path(__file__).resolve().parents[1] / "fixtures" / "fake-opencode"
)


def _input(scenario, tmp_path=None, **kwargs):
    env = {
        "FAKE_OPENCODE_SCENARIO": scenario,
        "FAKE_OPENCODE_SESSION_ID": f"ses_fake_{scenario}",
    }
    if tmp_path is not None:
        env["FAKE_OPENCODE_PID_FILE"] = str(tmp_path / "pids")
    defaults = {
        "ref": "#498",
        "command": [FAKE_OPENCODE],
        "env": env,
        "timeout_seconds": 5,
        "heartbeat_seconds": 0.05,
        "kill_grace_seconds": 1,
    }
    defaults.update(kwargs)
    return RunSessionInput(**defaults)


def _pid_state(pid: int) -> str | None:
    stat_path = Path(f"/proc/{pid}/stat")
    try:
        content = stat_path.read_text()
    except FileNotFoundError:
        return None
    parts = content.rsplit(")", 1)[1].split()
    return parts[0]


def _pid_alive(pid: int) -> bool:
    state = _pid_state(pid)
    return state is not None and state != "Z"


async def _wait_for_pids(pid_file: Path, count: int = 2, timeout: float = 3.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if pid_file.exists():
            lines = [ln.strip() for ln in pid_file.read_text().splitlines() if ln.strip()]
            if len(lines) >= count:
                return [int(ln) for ln in lines[:count]]
        await asyncio.sleep(0.01)
    raise AssertionError(f"timed out waiting for {count} pids in {pid_file}")


async def _wait_until_dead(pids, timeout: float = 3.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if all(not _pid_alive(pid) for pid in pids):
            return
        await asyncio.sleep(0.01)
    raise AssertionError(f"process group still alive: {pids}")


def test_run_session_success():
    async def scenario():
        result = await ActivityEnvironment().run(run_session, _input("success"))
        assert result.status == "ok"
        assert result.failure_class is None
        assert result.session_id == "ses_fake_success"
        assert result.exit_code == 0
        assert result.duration_ms >= 0

    asyncio.run(scenario())


def test_run_session_failure():
    async def scenario():
        result = await ActivityEnvironment().run(run_session, _input("failure"))
        assert result.status == "failed"
        assert result.failure_class == "exit_nonzero"
        assert result.session_id == "ses_fake_failure"
        assert result.exit_code == 1

    asyncio.run(scenario())


def test_run_session_usage_filled():
    async def scenario():
        result = await ActivityEnvironment().run(
            run_session, _input("usage_filled")
        )
        assert result.status == "usage_filled"
        assert result.failure_class == "usage_filled"
        assert result.session_id == "ses_fake_usage_filled"
        assert result.exit_code == 1
        assert result.usage_reason == "usage limit"

    asyncio.run(scenario())


def test_run_session_structured_error_with_zero_exit_fails():
    async def scenario():
        result = await ActivityEnvironment().run(
            run_session, _input("structured_error")
        )
        assert result.status == "failed"
        assert result.failure_class == "opencode_error"
        assert result.session_id == "ses_fake_structured_error"
        assert result.exit_code == 1

    asyncio.run(scenario())


def test_run_session_emits_heartbeats_while_running():
    async def scenario():
        env = ActivityEnvironment()
        heartbeats = []
        env.on_heartbeat = lambda *args: heartbeats.append(args)
        result = await env.run(
            run_session,
            _input(
                "sleep",
                env={
                    "FAKE_OPENCODE_SCENARIO": "sleep",
                    "FAKE_OPENCODE_SLEEP_SECONDS": "0.3",
                },
                timeout_seconds=2,
                heartbeat_seconds=0.05,
            ),
        )
        assert result.status == "ok"
        assert len(heartbeats) >= 2

    asyncio.run(scenario())


def test_run_session_timeout_kills_process_group(tmp_path):
    async def scenario():
        pid_file = tmp_path / "pids"
        env = ActivityEnvironment()
        started = time.monotonic()
        result = await env.run(
            run_session,
            _input(
                "sleep",
                tmp_path=tmp_path,
                env={
                    "FAKE_OPENCODE_SCENARIO": "sleep",
                    "FAKE_OPENCODE_SLEEP_SECONDS": "30",
                    "FAKE_OPENCODE_PID_FILE": str(pid_file),
                },
                timeout_seconds=0.2,
                heartbeat_seconds=0.05,
            ),
        )
        elapsed = time.monotonic() - started
        assert result.status == "failed"
        assert result.failure_class == "timeout"
        assert result.session_id is None
        assert elapsed < 3
        pids = await _wait_for_pids(pid_file)
        await _wait_until_dead(pids)

    asyncio.run(scenario())


def test_run_session_cancellation_kills_process_group(tmp_path):
    async def scenario():
        pid_file = tmp_path / "pids"
        env = ActivityEnvironment()
        env.on_heartbeat = lambda *args: None
        task = asyncio.create_task(
            env.run(
                run_session,
                _input(
                    "sleep",
                    tmp_path=tmp_path,
                    env={
                        "FAKE_OPENCODE_SCENARIO": "sleep",
                        "FAKE_OPENCODE_SLEEP_SECONDS": "30",
                        "FAKE_OPENCODE_PID_FILE": str(pid_file),
                    },
                    timeout_seconds=30,
                    heartbeat_seconds=0.05,
                ),
            )
        )
        pids = await _wait_for_pids(pid_file)
        env.cancel()
        try:
            await task
        except asyncio.CancelledError:
            pass
        else:
            raise AssertionError("expected CancelledError")
        await _wait_until_dead(pids)

    asyncio.run(scenario())


def test_default_command_uses_fake_opencode():
    async def scenario():
        env = ActivityEnvironment()
        result = await env.run(
            run_session,
            RunSessionInput(
                ref="#498",
                command=None,
                env={"FAKE_OPENCODE_SCENARIO": "success"},
                timeout_seconds=5,
                heartbeat_seconds=0.05,
            ),
        )
        assert result.status == "ok"
        assert result.session_id == "ses_fake_success"

    asyncio.run(scenario())
