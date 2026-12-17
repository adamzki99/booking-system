"""Shadow-mode discovery and selection activities.

These activities reuse the existing factory logic instead of reimplementing it:

- ``DiscoverPlanCandidates`` wraps the unlabeled-issue selection shared with
  ``tick.sh`` through ``lib/factory.py``.
- ``DiscoverBuildCandidates`` wraps ``discover_build_candidates.py``.
- ``DiscoverFixCandidates`` wraps ``discover_fix_candidates.py``.
- ``EvaluateShadowSelection`` mirrors the read-only marker, acceptance
  criteria, open-PR, and model-tier checks that ``tick.sh --dry-run`` performs.
- ``RecordShadowDecision`` appends one JSONL decision record to
  ``FACTORY_TEMPORAL_SHADOW_LOG``.

Every GitHub interaction here is read-only. No labels, comments, markers,
claims, PRs, or issue edits are written, and no agent session is started.
"""

from __future__ import annotations

import dataclasses
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

from temporalio import activity

_FACTORY_LIB = Path(__file__).resolve().parents[2] / "lib"
if str(_FACTORY_LIB) not in sys.path:
    sys.path.insert(0, str(_FACTORY_LIB))

import factory as factory_lib  # noqa: E402

from .models import (  # noqa: E402
    FixCandidate,
    ModelChoice,
    ShadowCandidates,
    ShadowDecision,
    ShadowDiscoveryInput,
    ShadowSelected,
    ShadowSelection,
    ShadowSelectionInput,
    SkipReason,
)

FACTORY_DIR = Path(__file__).resolve().parents[2]
REPO_ROOT = Path(__file__).resolve().parents[4]
PLAN_MARKER = "<!-- factory:plan -->"
BUILD_MARKER = "<!-- factory:build -->"
MODELS_CONFIG = Path(
    os.environ.get("MODELS_CONFIG", str(FACTORY_DIR / "models.yaml"))
)


def _gh_env() -> dict[str, str]:
    """Return an environment for gh calls, minting a token only if required.

    Ambient GH_TOKEN/GITHUB_TOKEN is used when present. Otherwise the existing
    GitHub App minting script is reused; the token stays in the activity
    process environment and is never returned, logged, or put in workflow
    history. Discovery activities call this only after checking that trusted
    logins are configured, so an idle or unconfigured factory mints nothing.
    """
    env = os.environ.copy()
    if env.get("GH_TOKEN") or env.get("GITHUB_TOKEN"):
        return env
    app_id = env.get("FACTORY_GITHUB_APP_ID", "").strip()
    if not app_id:
        return env
    token = _mint_token(env, app_id)
    if token:
        env["GH_TOKEN"] = token
        env["GITHUB_TOKEN"] = token
    return env


def _mint_token(env: dict[str, str], app_id: str) -> str:
    key_file = env.get("FACTORY_GITHUB_APP_PRIVATE_KEY_FILE", "").strip()
    tmp_key = None
    if not key_file:
        inline_key = env.get("FACTORY_GITHUB_APP_PRIVATE_KEY", "")
        if inline_key:
            fd, tmp_key = tempfile.mkstemp(prefix="factory-temporal-key-")
            os.fchmod(fd, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(inline_key)
            key_file = tmp_key
    if not key_file or not os.path.isfile(key_file):
        if tmp_key:
            os.unlink(tmp_key)
        raise RuntimeError("FACTORY_GITHUB_APP_ID set but no readable private key")

    command = [
        sys.executable,
        str(FACTORY_LIB / "mint_github_app_token.py"),
        "--app-id",
        app_id,
        "--key-file",
        key_file,
        "--repo-root",
        str(REPO_ROOT),
    ]
    installation_id = env.get("FACTORY_GITHUB_INSTALLATION_ID", "").strip()
    if installation_id:
        command += ["--installation-id", installation_id]
    repo = env.get("GITHUB_REPOSITORY", "").strip()
    if repo:
        command += ["--repo", repo]
    try:
        result = subprocess.run(
            command,
            cwd=str(REPO_ROOT),
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
    finally:
        if tmp_key:
            try:
                os.unlink(tmp_key)
            except OSError:
                pass
    if result.returncode != 0:
        raise RuntimeError("failed to mint factory GitHub App token")
    token = result.stdout.strip()
    if not token:
        raise RuntimeError("minted empty factory GitHub App token")
    return token


def _run(command: list[str], env: dict[str, str]) -> subprocess.CompletedProcess:
    return subprocess.run(
        command,
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )


def _run_gh_json(env: dict[str, str], *args: str):
    result = _run(["gh", *args], env)
    if result.returncode != 0:
        raise RuntimeError((result.stderr or result.stdout or "").strip())
    return json.loads(result.stdout or "null")


def _discover_plan_candidates(env: dict[str, str], trusted: set[str]) -> list[int]:
    result = _run(
        [
            "gh",
            "api",
            "--paginate",
            "repos/{owner}/{repo}/issues?state=open&per_page=100",
        ],
        env,
    )
    if result.returncode != 0:
        raise RuntimeError((result.stderr or result.stdout or "").strip())
    documents = factory_lib.parse_json_documents(result.stdout)
    issues = factory_lib.flatten_issue_pages(documents)
    return factory_lib.unlabeled_issue_numbers(issues, trusted)


def _discover_build_candidates(
    env: dict[str, str], approved_label: str
) -> list[int]:
    result = _run(
        [
            sys.executable,
            str(FACTORY_DIR / "discover_build_candidates.py"),
            approved_label,
        ],
        env,
    )
    if result.returncode != 0:
        raise RuntimeError((result.stderr or result.stdout or "").strip())
    return [int(line.strip()) for line in result.stdout.splitlines() if line.strip()]


def _discover_fix_candidates(env: dict[str, str]) -> list[FixCandidate]:
    result = _run(
        [sys.executable, str(FACTORY_DIR / "discover_fix_candidates.py")], env
    )
    if result.returncode != 0:
        raise RuntimeError((result.stderr or result.stdout or "").strip())
    candidates = []
    for line in result.stdout.splitlines():
        if not line.strip():
            continue
        parts = line.split("\t")
        if len(parts) != 5:
            raise ValueError("unexpected fix candidate row")
        pr, issue, sha, reasons, marker = parts
        candidates.append(
            FixCandidate(
                pr=int(pr),
                issue=int(issue),
                head_sha=sha,
                reasons=reasons,
                marker=marker,
            )
        )
    return candidates


@activity.defn(name="DiscoverPlanCandidates")
async def discover_plan_candidates(
    input: ShadowDiscoveryInput,
) -> list[int]:
    """Discover trusted unlabeled issues, read-only."""
    trusted = factory_lib.trusted_logins_from_env()
    if not trusted:
        return []
    return _discover_plan_candidates(_gh_env(), trusted)


@activity.defn(name="DiscoverBuildCandidates")
async def discover_build_candidates(
    input: ShadowDiscoveryInput,
) -> list[int]:
    """Discover owner-approved build candidates via the existing script."""
    trusted = factory_lib.trusted_logins_from_env()
    if not trusted:
        return []
    return _discover_build_candidates(_gh_env(), input.approved_label)


@activity.defn(name="DiscoverFixCandidates")
async def discover_fix_candidates(
    input: ShadowDiscoveryInput,
) -> list[FixCandidate]:
    """Discover fix-PR candidates via the existing script."""
    trusted = factory_lib.trusted_logins_from_env()
    if not trusted:
        return []
    return _discover_fix_candidates(_gh_env())


def _comments(env: dict[str, str], kind: str, number: int) -> list[dict]:
    if kind == "issue":
        payload = _run_gh_json(env, "issue", "view", str(number), "--json", "comments")
    else:
        payload = _run_gh_json(env, "pr", "view", str(number), "--json", "comments")
    comments = (payload or {}).get("comments", [])
    return comments if isinstance(comments, list) else []


def _issue_labels(env: dict[str, str], number: int) -> list[str]:
    payload = _run_gh_json(env, "issue", "view", str(number), "--json", "labels")
    labels = (payload or {}).get("labels", [])
    return [
        item["name"]
        for item in labels
        if isinstance(item, dict) and isinstance(item.get("name"), str)
    ]


def _open_factory_pr(env: dict[str, str], issue: int) -> int | None:
    payload = _run_gh_json(
        env,
        "pr",
        "list",
        "--state",
        "open",
        "--head",
        f"factory/issue-{issue}",
        "--json",
        "number",
    )
    if isinstance(payload, list) and payload:
        number = payload[0].get("number") if isinstance(payload[0], dict) else None
        return int(number) if number is not None else None
    return None


def _check_acceptance_criteria(env: dict[str, str], issue: int) -> int:
    result = _run(
        [
            "bash",
            str(REPO_ROOT / "dev-ops/scripts/check-acceptance-criteria.sh"),
            "--issue",
            str(issue),
        ],
        env,
    )
    return result.returncode


def _load_model_entries() -> dict:
    import yaml

    config_path = Path(os.environ.get("MODELS_CONFIG", str(MODELS_CONFIG)))
    with open(config_path, encoding="utf-8") as handle:
        config = yaml.safe_load(handle) or {}
    return (config.get("labels") or {}) if isinstance(config, dict) else {}


def _model_choice(entries: dict, labels: list[str]) -> ModelChoice:
    model, backup, tier = factory_lib.model_for_labels(entries, labels)
    return ModelChoice(model=model, backup_model=backup, tier_label=tier)


def _evaluate(
    input: ShadowSelectionInput, env: dict[str, str]
) -> ShadowSelection:
    candidates = input.candidates
    entries = _load_model_entries()
    skip_reasons: list[SkipReason] = []
    models: dict[str, ModelChoice] = {}
    selected = ShadowSelected()

    # Fix candidates are evaluated first, matching tick.sh.
    fix_count = 0
    for candidate in candidates.fix:
        if fix_count >= input.max_fix_sessions:
            break
        try:
            comments = _comments(env, "pr", candidate.pr)
        except Exception:
            comments = []
        if factory_lib.has_marker_comments(comments, candidate.marker):
            skip_reasons.append(
                SkipReason(kind="fix", ref=str(candidate.pr), reason="already attempted")
            )
            continue
        try:
            comments = _comments(env, "issue", candidate.issue)
        except Exception:
            comments = []
        if factory_lib.has_marker_comments(comments, BUILD_MARKER):
            skip_reasons.append(
                SkipReason(kind="fix", ref=str(candidate.pr), reason="already built")
            )
            continue
        selected.fix.append(candidate.pr)
        fix_count += 1
        try:
            labels = _issue_labels(env, candidate.issue)
        except Exception:
            labels = []
        models[f"fix:{candidate.pr}"] = _model_choice(entries, labels)

    # Build selection.
    for issue in candidates.build:
        try:
            comments = _comments(env, "issue", issue)
        except Exception:
            comments = []
        if factory_lib.has_marker_comments(comments, BUILD_MARKER):
            skip_reasons.append(
                SkipReason(kind="build", ref=str(issue), reason="already built")
            )
            continue
        try:
            open_pr = _open_factory_pr(env, issue)
        except Exception:
            skip_reasons.append(
                SkipReason(
                    kind="build",
                    ref=str(issue),
                    reason="open factory PR state unknown",
                )
            )
            continue
        if open_pr is not None:
            skip_reasons.append(
                SkipReason(kind="build", ref=str(issue), reason="open factory PR")
            )
            continue
        selected.build = issue
        try:
            labels = _issue_labels(env, issue)
        except Exception:
            labels = []
        models[f"build:{issue}"] = _model_choice(entries, labels)
        break

    # Plan selection: one primary slot, plus the unused build slot when no
    # build was selected. Skipped candidates do not block later ones.
    plan_index = 0

    def next_plan() -> int | None:
        nonlocal plan_index
        while plan_index < len(candidates.plan):
            issue = candidates.plan[plan_index]
            plan_index += 1
            try:
                comments = _comments(env, "issue", issue)
            except Exception:
                skip_reasons.append(
                    SkipReason(
                        kind="plan", ref=str(issue), reason="plan marker state unknown"
                    )
                )
                continue
            if factory_lib.has_marker_comments(
                comments,
                PLAN_MARKER,
                env.get("FACTORY_LOGIN", os.environ.get("FACTORY_LOGIN", "")),
            ):
                skip_reasons.append(
                    SkipReason(kind="plan", ref=str(issue), reason="already planned")
                )
                continue
            rc = _check_acceptance_criteria(env, issue)
            if rc == 1:
                skip_reasons.append(
                    SkipReason(
                        kind="plan",
                        ref=str(issue),
                        reason="missing acceptance criteria",
                    )
                )
                continue
            if rc != 0:
                skip_reasons.append(
                    SkipReason(
                        kind="plan",
                        ref=str(issue),
                        reason="acceptance criteria checker error",
                    )
                )
                continue
            return issue
        return None

    primary = next_plan()
    if primary is not None:
        selected.plan.append(primary)
        models[f"plan:{primary}"] = _model_choice(entries, [])
        if selected.build is None:
            fallback = next_plan()
            if fallback is not None:
                selected.plan.append(fallback)
                models[f"plan:{fallback}"] = _model_choice(entries, [])

    return ShadowSelection(
        selected=selected, skip_reasons=skip_reasons, models=models
    )


@activity.defn(name="EvaluateShadowSelection")
async def evaluate_shadow_selection(
    input: ShadowSelectionInput,
) -> ShadowSelection:
    """Compute the selection tick.sh would make, using read-only queries."""
    candidates = input.candidates
    if not (candidates.plan or candidates.build or candidates.fix):
        return _evaluate(input, {})
    return _evaluate(input, _gh_env())


@activity.defn(name="RecordShadowDecision")
async def record_shadow_decision(decision: ShadowDecision) -> str:
    """Append one JSONL shadow decision record and return the log path."""
    configured = os.environ.get("FACTORY_TEMPORAL_SHADOW_LOG", "").strip()
    if configured:
        path = Path(configured)
    else:
        workdir = os.environ.get("FACTORY_WORKDIR", "/var/lib/factory")
        path = Path(workdir) / "temporal-shadow-decisions.jsonl"
    path.parent.mkdir(parents=True, exist_ok=True)
    line = json.dumps(dataclasses.asdict(decision), sort_keys=True, ensure_ascii=False)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    try:
        os.write(fd, (line + "\n").encode("utf-8"))
    finally:
        os.close(fd)
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass
    activity.logger.info(
        "recorded shadow decision workflow_id=%s selected_plan=%s selected_build=%s selected_fix=%s",
        decision.workflow_id,
        decision.selected.plan,
        decision.selected.build,
        decision.selected.fix,
    )
    return str(path)
