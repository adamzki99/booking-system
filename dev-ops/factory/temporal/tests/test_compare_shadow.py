"""Comparison script tests against checked-in fixtures."""

import subprocess
from pathlib import Path

TEMPORAL_ROOT = Path(__file__).resolve().parents[1]
COMPARE = TEMPORAL_ROOT / "compare_shadow.sh"
FIXTURES = TEMPORAL_ROOT / "fixtures"


def run_compare(*args):
    return subprocess.run(
        ["bash", str(COMPARE), *args],
        capture_output=True,
        text=True,
        check=False,
    )


def test_compare_reports_no_unexplained_divergence_on_matching_fixtures():
    result = run_compare(
        "--shadow",
        str(FIXTURES / "shadow_decisions_ok.jsonl"),
        "--tick-events",
        str(FIXTURES / "tick_events_ok.jsonl"),
    )
    assert result.returncode == 0, result.stdout + result.stderr
    assert "PASS: no unexplained divergence" in result.stdout
    assert "Divergences: 0 (unexplained: 0)" in result.stdout
    assert "Aligned pairs: 2" in result.stdout


def test_compare_supports_hour_alignment():
    result = run_compare(
        "--shadow",
        str(FIXTURES / "shadow_decisions_ok.jsonl"),
        "--tick-events",
        str(FIXTURES / "tick_events_ok.jsonl"),
        "--align",
        "hour",
    )
    assert result.returncode == 0, result.stdout + result.stderr
    assert "Alignment: hour" in result.stdout
    assert "PASS: no unexplained divergence" in result.stdout


def test_compare_reports_selection_divergence():
    result = run_compare(
        "--shadow",
        str(FIXTURES / "shadow_decisions_ok.jsonl"),
        "--tick-events",
        str(FIXTURES / "tick_events_divergent.jsonl"),
    )
    assert result.returncode == 1, result.stdout + result.stderr
    assert "FAIL: unexplained divergence found" in result.stdout
    assert "plan selection: shadow=[7, 8] tick=[7]" in result.stdout
    assert "DIVERGENCE #1" in result.stdout


def test_compare_requires_inputs():
    result = run_compare()
    assert result.returncode == 2
    assert "usage" in (result.stdout + result.stderr).lower()
