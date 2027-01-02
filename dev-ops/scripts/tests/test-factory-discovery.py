import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

FACTORY_DIR = Path(__file__).resolve().parents[2] / "factory"


def run_discovery(tmp_path, name, fixture, trusted="owner", factory_login="factory-bot"):
    tmp = tmp_path / name
    bin_dir = tmp / "bin"
    bin_dir.mkdir(parents=True)
    gh_log = tmp / "gh.log"
    fixture_path = tmp / "fixture.json"
    fixture_path.write_text(json.dumps(fixture), encoding="utf-8")
    gh = bin_dir / "gh"
    gh.write_text(
        """#!/usr/bin/env python3
import json
import os
import sys

args = sys.argv[1:]
with open(os.environ["GH_LOG"], "a", encoding="utf-8") as log:
    log.write(" ".join(args) + "\\n")
with open(os.environ["GH_FIXTURE"], encoding="utf-8") as source:
    fixture = json.load(source)


def option(name):
    try:
        return args[args.index(name) + 1]
    except (ValueError, IndexError):
        return ""


if args[:2] == ["repo", "view"]:
    print(json.dumps({"owner": {"login": "owner"}, "nameWithOwner": "owner/repo"}))
elif args[:2] == ["issue", "list"]:
    print(json.dumps(fixture.get("issues", [])))
elif args[:2] == ["pr", "list"]:
    print(json.dumps(fixture.get("prs", [])))
elif args[:2] == ["api", "graphql"]:
    print(json.dumps({"data": {"user": {"projectsV2": {"nodes": []}}, "organization": {"projectsV2": {"nodes": []}}}}))
elif args and args[0] == "api" and any(arg.endswith("/timeline") for arg in args):
    print(json.dumps(fixture.get("timeline", [])))
else:
    print("[]")
""",
        encoding="utf-8",
    )
    gh.chmod(0o755)
    env = os.environ.copy()
    env.update(
        PATH=f"{bin_dir}{os.pathsep}{env['PATH']}",
        GH_FIXTURE=str(fixture_path),
        GH_LOG=str(gh_log),
        FACTORY_TRUSTED_LOGINS=trusted,
        FACTORY_LOGIN=factory_login,
        PYTHONDONTWRITEBYTECODE="1",
    )
    result = subprocess.run(
        [sys.executable, str(FACTORY_DIR / name)],
        cwd=FACTORY_DIR.parents[1],
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    return result, gh_log.read_text(encoding="utf-8") if gh_log.exists() else ""


@pytest.mark.parametrize(
    "script",
    ["discover_build_candidates.py", "discover_fix_candidates.py"],
)
def test_discovery_without_trusted_logins_queries_nothing(tmp_path, script):
    result, gh_log = run_discovery(
        tmp_path,
        script,
        {"issues": [{"number": 1, "author": {"login": "owner"}}], "prs": []},
        trusted="",
        factory_login="",
    )

    assert result.returncode == 0, result.stderr
    assert result.stdout == ""
    assert gh_log == ""


OWNER_APPROVAL = [
    {"event": "labeled", "label": {"name": "owner approved"}, "actor": {"login": "owner"}}
]


def test_build_discovery_keeps_only_trusted_authors(tmp_path):
    data = {
        "issues": [
            {"number": 1, "createdAt": "2026-01-01", "author": {"login": "outsider"}},
            {"number": 2, "createdAt": "2026-01-02", "author": {"login": "OWNER"}},
            {"number": 3, "createdAt": "2026-01-03", "author": {"login": "factory-bot"}},
        ],
        "timeline": OWNER_APPROVAL,
    }

    result, gh_log = run_discovery(tmp_path, "discover_build_candidates.py", data)

    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ["2", "3"]
    assert "number,createdAt,author,labels" in gh_log


def test_build_discovery_sorts_priority_high_before_age(tmp_path):
    data = {
        "issues": [
            {
                "number": 1,
                "createdAt": "2026-01-01",
                "author": {"login": "owner"},
                "labels": [],
            },
            {
                "number": 2,
                "createdAt": "2026-12-01",
                "author": {"login": "owner"},
                "labels": [{"name": "priority/high"}],
            },
        ],
        "timeline": OWNER_APPROVAL,
    }

    result, gh_log = run_discovery(tmp_path, "discover_build_candidates.py", data)

    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ["2", "1"]


def test_build_discovery_accepts_owner_applied_approval(tmp_path):
    data = {
        "issues": [{"number": 1, "createdAt": "2026-01-01", "author": {"login": "owner"}}],
        "timeline": OWNER_APPROVAL,
    }

    result, gh_log = run_discovery(tmp_path, "discover_build_candidates.py", data)

    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ["1"]
    assert "issues/1/timeline" in gh_log


@pytest.mark.parametrize("actor", ["factory-bot", "factory-bot[bot]", "outsider"])
def test_build_discovery_rejects_non_owner_approval(tmp_path, actor):
    data = {
        "issues": [{"number": 1, "createdAt": "2026-01-01", "author": {"login": "owner"}}],
        "timeline": [
            {"event": "labeled", "label": {"name": "owner approved"}, "actor": {"login": actor}}
        ],
    }

    result, _ = run_discovery(tmp_path, "discover_build_candidates.py", data)

    assert result.returncode == 0, result.stderr
    assert result.stdout == ""
    assert "not the owner" in result.stderr


def test_build_discovery_rejects_missing_approval_event(tmp_path):
    data = {
        "issues": [{"number": 1, "createdAt": "2026-01-01", "author": {"login": "owner"}}],
        "timeline": [],
    }

    result, _ = run_discovery(tmp_path, "discover_build_candidates.py", data)

    assert result.returncode == 0, result.stderr
    assert result.stdout == ""


def test_build_discovery_uses_latest_approval_event(tmp_path):
    data = {
        "issues": [{"number": 1, "createdAt": "2026-01-01", "author": {"login": "owner"}}],
        "timeline": [
            {"event": "labeled", "label": {"name": "owner approved"}, "actor": {"login": "factory-bot"}},
            {"event": "labeled", "label": {"name": "owner approved"}, "actor": {"login": "owner"}},
        ],
    }

    result, _ = run_discovery(tmp_path, "discover_build_candidates.py", data)

    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ["1"]


def test_fix_discovery_keeps_only_trusted_same_repo_prs(tmp_path):
    def pr(number, **overrides):
        value = {
            "number": number,
            "headRefName": f"factory/issue-{number}",
            "headRefOid": f"sha-{number}",
            "mergeable": "CONFLICTING",
            "reviewDecision": "",
            "statusCheckRollup": [],
            "isDraft": False,
            "createdAt": f"2026-01-{number:02d}",
            "isCrossRepository": False,
            "author": {"login": "owner"},
            "headRepositoryOwner": {"login": "owner"},
        }
        value.update(overrides)
        return value

    data = {
        "prs": [
            pr(1),
            pr(2, isCrossRepository=True),
            pr(3, author={"login": "outsider"}),
            pr(4, headRepositoryOwner={"login": "fork-owner"}),
        ]
    }

    result, gh_log = run_discovery(tmp_path, "discover_fix_candidates.py", data)

    assert result.returncode == 0, result.stderr
    assert [line.split("\t")[:2] for line in result.stdout.splitlines()] == [["1", "1"]]
    assert "isCrossRepository,author,headRepositoryOwner" in gh_log


def test_fix_discovery_reports_blocked_pr(tmp_path):
    pr = {
        "number": 5,
        "headRefName": "factory/issue-5",
        "headRefOid": "sha-5",
        "mergeable": "CONFLICTING",
        "reviewDecision": "",
        "statusCheckRollup": [],
        "isDraft": False,
        "createdAt": "2026-01-05",
        "isCrossRepository": False,
        "author": {"login": "owner"},
        "headRepositoryOwner": {"login": "owner"},
        "comments": [
            {"author": {"login": "factory-bot"}, "body": f"<!-- factory:attempt:sha-5:conflicts:{i} -->"}
            for i in range(3)
        ],
        "labels": [],
    }

    result, gh_log = run_discovery(tmp_path, "discover_fix_candidates.py", {"prs": [pr]})

    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ["blocked\t5\t5\tsha-5\t3"]


def test_fix_discovery_ignores_outsider_attempt_markers(tmp_path):
    pr = {
        "number": 6,
        "headRefName": "factory/issue-6",
        "headRefOid": "sha-6",
        "mergeable": "CONFLICTING",
        "reviewDecision": "",
        "statusCheckRollup": [],
        "isDraft": False,
        "createdAt": "2026-01-06",
        "isCrossRepository": False,
        "author": {"login": "owner"},
        "headRepositoryOwner": {"login": "owner"},
        "comments": [
            {"author": {"login": "outsider"}, "body": f"<!-- factory:attempt:sha-6:conflicts:{i} -->"}
            for i in range(3)
        ],
        "labels": [],
    }

    result, _gh_log = run_discovery(tmp_path, "discover_fix_candidates.py", {"prs": [pr]})

    assert result.returncode == 0, result.stderr
    rows = result.stdout.splitlines()
    assert len(rows) == 1
    assert rows[0].split("\t")[:4] == ["6", "6", "sha-6", "conflicts"]
