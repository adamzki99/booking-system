"""Shadow discovery, selection, and record activity tests with a stub gh.

No Temporal server, Docker, or GitHub access is needed. The stub gh returns
fixture data and logs every call so tests can assert the shadow path is
read-only.
"""

import asyncio
import json
import os
from pathlib import Path

from temporalio.testing import ActivityEnvironment

from factory_temporal import discovery
from factory_temporal.models import (
    FixCandidate,
    ShadowCandidates,
    ShadowDecision,
    ShadowDiscoveryInput,
    ShadowSelected,
    ShadowSelectionInput,
)

GH_STUB = r'''#!/usr/bin/env python3
import json
import os
import sys

args = sys.argv[1:]
with open(os.environ["GH_LOG"], "a", encoding="utf-8") as log:
    log.write(" ".join(args) + "\n")
with open(os.environ["GH_FIXTURE"], encoding="utf-8") as handle:
    fixture = json.load(handle)


def option(name):
    try:
        return args[args.index(name) + 1]
    except (ValueError, IndexError):
        return ""


issues = fixture.get("issues", {})
prs = fixture.get("prs", {})

if args[:2] == ["repo", "view"]:
    print(json.dumps({"owner": {"login": "owner"}, "nameWithOwner": "owner/repo"}))
elif args[0] == "api" and any("issues?" in arg for arg in args):
    print(json.dumps(fixture.get("plan_issues", [])))
elif args[:2] == ["api", "graphql"]:
    print(json.dumps({"data": {"user": {"projectsV2": {"nodes": []}}, "organization": {"projectsV2": {"nodes": []}}}}))
elif args[:2] == ["issue", "list"]:
    print(json.dumps(fixture.get("build_issues", [])))
elif args[:2] == ["pr", "list"]:
    head = option("--head")
    if head:
        print(json.dumps(fixture.get("open_prs", {}).get(head, [])))
    else:
        print(json.dumps(fixture.get("fix_prs", [])))
elif args[:2] == ["issue", "view"]:
    number = str(args[2])
    item = issues.get(number, {})
    fields = option("--json")
    if fields == "comments":
        print(json.dumps({"comments": item.get("comments", [])}))
    elif fields == "labels":
        print(json.dumps({"labels": [{"name": name} for name in item.get("labels", [])]}))
    elif fields == "body":
        if option("--jq"):
            print(item.get("body", ""))
        else:
            print(json.dumps({"body": item.get("body", "")}))
    else:
        print(json.dumps(item))
elif args[:2] == ["pr", "view"]:
    number = str(args[2])
    item = prs.get(number, {})
    print(json.dumps({"comments": item.get("comments", [])}))
else:
    print("[]")
'''


def _write_fixture(tmp_path):
    fixture = {
        "plan_issues": [
            {
                "number": 1,
                "created_at": "2026-01-01T00:00:00Z",
                "user": {"login": "owner"},
                "labels": [],
            },
            {
                "number": 2,
                "created_at": "2026-01-02T00:00:00Z",
                "user": {"login": "owner"},
                "labels": [],
            },
            {
                "number": 3,
                "created_at": "2026-01-03T00:00:00Z",
                "user": {"login": "owner"},
                "labels": [],
            },
            {
                "number": 4,
                "created_at": "2026-01-04T00:00:00Z",
                "user": {"login": "owner"},
                "labels": [],
            },
            {
                "number": 5,
                "created_at": "2026-01-05T00:00:00Z",
                "user": {"login": "outsider"},
                "labels": [],
            },
            {
                "number": 6,
                "created_at": "2026-01-06T00:00:00Z",
                "user": {"login": "owner"},
                "labels": [{"name": "bug"}],
            },
            {
                "number": 7,
                "created_at": "2026-01-07T00:00:00Z",
                "user": {"login": "owner"},
                "labels": [],
                "pull_request": {"url": "https://example.invalid/pr/7"},
            },
        ],
        "build_issues": [
            {
                "number": 10,
                "createdAt": "2026-01-01",
                "author": {"login": "owner"},
            },
            {
                "number": 11,
                "createdAt": "2026-01-02",
                "author": {"login": "owner"},
            },
        ],
        "open_prs": {"factory/issue-10": [{"number": 99}]},
        "issues": {
            "1": {
                "body": "## Acceptance Criteria\n- [ ] ok\n",
                "comments": [
                    {"author": {"login": "factory-bot"}, "body": "<!-- factory:plan -->"}
                ],
                "labels": [],
            },
            "2": {"body": "No acceptance criteria", "comments": [], "labels": []},
            "3": {
                "body": "## Acceptance Criteria\n- [ ] ok\n",
                "comments": [],
                "labels": [],
            },
            "4": {
                "body": "## Acceptance Criteria\n- [ ] ok\n",
                "comments": [],
                "labels": [],
            },
            "11": {
                "body": "## Acceptance Criteria\n- [ ] ok\n",
                "comments": [
                    {"author": {"login": "factory-bot"}, "body": "<!-- factory:build -->"}
                ],
                "labels": [],
            },
            "12": {
                "body": "## Acceptance Criteria\n- [ ] ok\n",
                "comments": [],
                "labels": ["trivial-task"],
            },
        },
        "fix_prs": [
            {
                "number": 20,
                "headRefName": "factory/issue-10",
                "headRefOid": "sha1",
                "mergeable": "CONFLICTING",
                "reviewDecision": "",
                "statusCheckRollup": [],
                "isDraft": False,
                "createdAt": "2026-01-01",
                "isCrossRepository": False,
                "author": {"login": "owner"},
                "headRepositoryOwner": {"login": "owner"},
            },
            {
                "number": 21,
                "headRefName": "factory/issue-11",
                "headRefOid": "sha2",
                "mergeable": "CONFLICTING",
                "reviewDecision": "",
                "statusCheckRollup": [],
                "isDraft": False,
                "createdAt": "2026-01-02",
                "isCrossRepository": False,
                "author": {"login": "owner"},
                "headRepositoryOwner": {"login": "owner"},
            },
            {
                "number": 22,
                "headRefName": "factory/issue-12",
                "headRefOid": "sha3",
                "mergeable": "CONFLICTING",
                "reviewDecision": "",
                "statusCheckRollup": [],
                "isDraft": False,
                "createdAt": "2026-01-03",
                "isCrossRepository": False,
                "author": {"login": "owner"},
                "headRepositoryOwner": {"login": "owner"},
            },
        ],
        "prs": {
            "20": {
                "comments": [
                    {
                        "author": {"login": "factory-bot"},
                        "body": "<!-- factory:fix-pr:sha1:conflicts -->",
                    }
                ]
            },
            "21": {"comments": []},
            "22": {"comments": []},
        },
    }
    path = tmp_path / "fixture.json"
    path.write_text(json.dumps(fixture), encoding="utf-8")
    return path


def _install_stub(tmp_path, monkeypatch, *, trusted="owner,factory-bot"):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    gh = bin_dir / "gh"
    gh.write_text(GH_STUB, encoding="utf-8")
    gh.chmod(0o755)
    gh_log = tmp_path / "gh.log"
    fixture = _write_fixture(tmp_path)
    monkeypatch.setenv("PATH", f"{bin_dir}{os.pathsep}{os.environ['PATH']}")
    monkeypatch.setenv("GH_LOG", str(gh_log))
    monkeypatch.setenv("GH_FIXTURE", str(fixture))
    monkeypatch.setenv("FACTORY_TRUSTED_LOGINS", trusted)
    monkeypatch.setenv("FACTORY_LOGIN", "factory-bot" if trusted else "")
    monkeypatch.delenv("GH_TOKEN", raising=False)
    monkeypatch.delenv("GITHUB_TOKEN", raising=False)
    monkeypatch.delenv("FACTORY_GITHUB_APP_ID", raising=False)
    return gh_log


def test_discovery_activities_do_not_query_or_mint_without_trusted_logins(tmp_path, monkeypatch):
    gh_log = _install_stub(tmp_path, monkeypatch, trusted="")
    monkeypatch.setenv("FACTORY_GITHUB_APP_ID", "12345")

    async def scenario():
        env = ActivityEnvironment()
        assert await env.run(discovery.discover_plan_candidates, ShadowDiscoveryInput()) == []
        assert await env.run(discovery.discover_build_candidates, ShadowDiscoveryInput()) == []
        assert await env.run(discovery.discover_fix_candidates, ShadowDiscoveryInput()) == []

    asyncio.run(scenario())
    assert not gh_log.exists() or gh_log.read_text(encoding="utf-8") == ""


def test_gh_env_reuses_existing_token_without_minting(monkeypatch):
    monkeypatch.setenv("GH_TOKEN", "existing-token")
    monkeypatch.setenv("FACTORY_GITHUB_APP_ID", "12345")
    env = discovery._gh_env()
    assert env["GH_TOKEN"] == "existing-token"


def test_discovery_and_selection_reuse_existing_logic(tmp_path, monkeypatch):
    gh_log = _install_stub(tmp_path, monkeypatch)

    async def scenario():
        env = ActivityEnvironment()
        plans = await env.run(discovery.discover_plan_candidates, ShadowDiscoveryInput())
        builds = await env.run(discovery.discover_build_candidates, ShadowDiscoveryInput())
        fixes = await env.run(discovery.discover_fix_candidates, ShadowDiscoveryInput())
        assert plans == [1, 2, 3, 4]
        assert builds == [10, 11]
        assert [candidate.pr for candidate in fixes] == [20, 21, 22]
        assert isinstance(fixes[0], FixCandidate)

        selection = await env.run(
            discovery.evaluate_shadow_selection,
            ShadowSelectionInput(
                candidates=ShadowCandidates(plan=plans, build=builds, fix=fixes),
                max_fix_sessions=1,
            ),
        )
        return selection

    selection = asyncio.run(scenario())
    assert selection.selected.plan == [3, 4]
    assert selection.selected.build is None
    assert selection.selected.fix == [22]
    skip = {(item.kind, item.ref, item.reason) for item in selection.skip_reasons}
    assert skip == {
        ("fix", "20", "already attempted"),
        ("fix", "21", "already built"),
        ("build", "10", "open factory PR"),
        ("build", "11", "already built"),
        ("plan", "1", "already planned"),
        ("plan", "2", "missing acceptance criteria"),
    }
    assert selection.models["plan:3"].tier_label == "default"
    assert selection.models["plan:4"].tier_label == "default"
    assert selection.models["fix:22"].tier_label == "trivial-task"

    calls = gh_log.read_text(encoding="utf-8").splitlines()
    assert calls
    for call in calls:
        assert "label create" not in call
        assert "issue comment" not in call
        assert "pr comment" not in call
        assert "issue edit" not in call
        assert "pr create" not in call
        assert "pr merge" not in call


def test_record_shadow_decision_appends_jsonl(tmp_path, monkeypatch):
    log_path = tmp_path / "shadow" / "decisions.jsonl"
    monkeypatch.setenv("FACTORY_TEMPORAL_SHADOW_LOG", str(log_path))
    decision = ShadowDecision(
        schema_version=1,
        timestamp="2026-12-17T10:00:00+00:00",
        workflow_id="shadow-tick-1",
        candidates=ShadowCandidates(plan=[1], build=[], fix=[]),
        selected=ShadowSelected(plan=[1], build=None, fix=[]),
        skip_reasons=[],
        models={},
        mutated_github=False,
    )

    async def scenario():
        env = ActivityEnvironment()
        first = await env.run(discovery.record_shadow_decision, decision)
        second = await env.run(discovery.record_shadow_decision, decision)
        return first, second

    first, second = asyncio.run(scenario())
    assert first == str(log_path)
    assert second == str(log_path)
    lines = log_path.read_text(encoding="utf-8").splitlines()
    assert len(lines) == 2
    record = json.loads(lines[0])
    assert record["workflow_id"] == "shadow-tick-1"
    assert record["mutated_github"] is False
    assert record["selected"]["plan"] == [1]
    assert (log_path.stat().st_mode & 0o777) == 0o600
