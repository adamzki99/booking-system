"""Orchestrator switch tests for the wrapper used by the ticker entrypoint."""

import os
import subprocess
from pathlib import Path

FACTORY_DIR = Path(__file__).resolve().parents[2]
ORCHESTRATOR = FACTORY_DIR / "orchestrator.sh"


def run_orchestrator(args, env_overrides=None, extra_path=None):
    env = os.environ.copy()
    env.pop("FACTORY_ORCHESTRATOR", None)
    if env_overrides:
        env.update(env_overrides)
    if extra_path:
        env["PATH"] = f"{extra_path}{os.pathsep}{env['PATH']}"
    return subprocess.run(
        ["bash", str(ORCHESTRATOR), *args],
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )


def test_default_orchestrator_is_tick():
    result = run_orchestrator(["run", "--help"])
    assert result.returncode == 0, result.stderr
    assert "Usage: tick.sh" in result.stdout


def test_tick_orchestrator_is_tick():
    result = run_orchestrator(["run", "--help"], {"FACTORY_ORCHESTRATOR": "tick"})
    assert result.returncode == 0, result.stderr
    assert "Usage: tick.sh" in result.stdout


def test_shadow_orchestrator_still_uses_tick_for_mutations():
    result = run_orchestrator(["run", "--help"], {"FACTORY_ORCHESTRATOR": "shadow"})
    assert result.returncode == 0, result.stderr
    assert "Usage: tick.sh" in result.stdout


def test_active_orchestrator_is_refused():
    result = run_orchestrator(["run", "--help"], {"FACTORY_ORCHESTRATOR": "active"})
    assert result.returncode == 2
    assert "not implemented in Phase 1" in result.stderr


def test_invalid_orchestrator_is_refused():
    result = run_orchestrator(["run", "--help"], {"FACTORY_ORCHESTRATOR": "bogus"})
    assert result.returncode == 2
    assert "invalid FACTORY_ORCHESTRATOR" in result.stderr


def test_shadow_worker_requires_shadow_orchestrator():
    result = run_orchestrator(["shadow-worker", "--help"], {"FACTORY_ORCHESTRATOR": "tick"})
    assert result.returncode == 2
    assert "requires FACTORY_ORCHESTRATOR=shadow" in result.stderr


def test_shadow_worker_invokes_shadow_worker_script(tmp_path):
    stub_dir = tmp_path / "bin"
    stub_dir.mkdir()
    log = tmp_path / "python.log"
    stub = stub_dir / "python3"
    stub.write_text(
        "#!/usr/bin/env bash\n"
        "printf '%s\\n' \"$*\" >> \"$PYTHON_LOG\"\n",
        encoding="utf-8",
    )
    stub.chmod(0o755)
    env = os.environ.copy()
    env.update(
        {
            "FACTORY_ORCHESTRATOR": "shadow",
            "PATH": f"{stub_dir}{os.pathsep}{env['PATH']}",
            "PYTHON_LOG": str(log),
        }
    )
    result = subprocess.run(
        ["bash", str(ORCHESTRATOR), "shadow-worker", "--namespace", "factory"],
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    recorded = log.read_text(encoding="utf-8")
    assert "temporal/shadow_worker.py" in recorded
    assert "--namespace factory" in recorded
