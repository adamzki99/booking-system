"""Factory orchestration helpers (testable, no network)."""

import datetime
import hashlib
import json
import math
import os
import re
import shutil
import subprocess
import sys
import uuid

SCHEMA_VERSION = 2

# JSON type coercion for well-known event fields. tick.sh passes every field
# as a k=v string, so the library coerces the typed ones here so the emitted
# JSONL carries real JSON types (ints, bools, floats, arrays).
_INT_FIELDS = {
    "schema_version",
    "exit_code",
    "duration_ms",
    "attempt",
    "pr_number",
    "issue_id",
    "tool_calls",
    "tool_errors",
    "files_changed",
    "input_tokens",
    "output_tokens",
    "reasoning_tokens",
    "cache_read_tokens",
    "cache_write_tokens",
    "steps",
    "telemetry_errors",
    "fix_failures",
    "attempts",
    # reconcile/queue/deploy outcome fields
    "commits",
    "additions",
    "deletions",
    "changed_files",
    "review_comments",
    "human_commits",
    "infant",
    "planned",
    "approved_waiting",
    "in_pr",
    "blocked_pr",
    "needs_info",
}
_FLOAT_FIELDS = {"cost_usd"}
_BOOL_FIELDS = {"dry_run", "draft", "reviewer_is_owner"}
_ARRAY_FIELDS = {"skills_loaded", "area_labels", "failed_checks"}


def normalize_model(model):
    if not model:
        return model
    base = model.split("#", 1)[0]
    if base == "opencode-go/beam-free":
        return "opencode-go/beam-free#high"
    return model


def validate_models(config):
    """Validate models.yaml structure. Raises ValueError on invalid config."""
    if not isinstance(config, dict):
        raise ValueError("models config must be a mapping")
    allowed_top = {"labels"}
    unknown_top = set(config.keys()) - allowed_top
    if unknown_top:
        raise ValueError(f"unknown top-level keys: {sorted(unknown_top)}")
    labels = config.get("labels")
    if not isinstance(labels, dict) or not labels:
        raise ValueError("models config must contain non-empty 'labels' mapping")
    if "default" not in labels:
        raise ValueError("models config must define a 'default' entry")
    allowed_entry = {"model", "backup_model", "backup", "family"}
    for name, cfg in labels.items():
        if not isinstance(name, str) or not name.strip():
            raise ValueError("label names must be non-empty strings")
        if not isinstance(cfg, dict):
            raise ValueError(f"label entry '{name}' must be a mapping")
        unknown = set(cfg.keys()) - allowed_entry
        if unknown:
            raise ValueError(f"label entry '{name}' has unknown keys: {sorted(unknown)}")
        model = cfg.get("model")
        if not isinstance(model, str) or not model.strip():
            raise ValueError(f"label entry '{name}' missing/invalid 'model'")
        backup = cfg.get("backup_model", cfg.get("backup"))
        if backup is not None and (not isinstance(backup, str) or not backup.strip()):
            raise ValueError(f"label entry '{name}' invalid backup_model")
        if "backup_model" in cfg and "backup" in cfg and cfg.get("backup_model") != cfg.get("backup"):
            raise ValueError(f"label entry '{name}' has conflicting backup_model/backup")
    return True


def model_for_labels(entries, have):
    """Return (model, backup, tier_label) for a set of labels."""
    have = set(have or [])
    model = ""
    backup = ""
    tier_label = "default"
    # preserve insertion order (YAML order) for priority
    for name, cfg in (entries or {}).items():
        if name != "default" and name in have and isinstance(cfg, dict):
            model = cfg.get("model") or ""
            backup = cfg.get("backup_model") or cfg.get("backup") or ""
            if model:
                tier_label = name
                break
    if not model:
        default = (entries or {}).get("default") or {}
        model = default.get("model") or ""
        backup = backup or default.get("backup_model") or default.get("backup") or ""
        tier_label = "default"
    if not backup:
        default = (entries or {}).get("default") or {}
        backup = default.get("backup_model") or default.get("backup") or ""
    return model, backup, tier_label


def model_family(entries, model):
    """Return the configured family for a model, or an empty string."""
    target = normalize_model(model)
    if not target:
        return ""
    for cfg in (entries or {}).values():
        if not isinstance(cfg, dict):
            continue
        candidates = {
            normalize_model(cfg.get("model")),
            normalize_model(cfg.get("backup_model") or cfg.get("backup")),
        }
        if target in candidates:
            return str(cfg.get("family") or "")
    return ""


def review_model(entries):
    """Return the configured independent reviewer model."""
    cfg = (entries or {}).get("review-task") or {}
    return cfg.get("model") or "" if isinstance(cfg, dict) else ""


def can_review(entries, builder_model):
    """Decide whether an independent review may run.

    Returns (allowed, reason, reviewer_model). The reviewer must be configured
    and come from a different model family than the builder.
    """
    reviewer = review_model(entries)
    if not reviewer:
        return False, "no-review-model", reviewer
    builder_family = model_family(entries, builder_model)
    reviewer_family = model_family(entries, reviewer)
    if not builder_family or not reviewer_family:
        return False, "unknown-family", reviewer
    if builder_family == reviewer_family:
        return False, f"same-family:{builder_family}", reviewer
    return True, "", reviewer


def owner_review_required(labels=(), files=()):
    """Return why the factory must not merge, or an empty string.

    Heavy work and changes to authentication, the event store or the factory
    itself always need the owner.
    """
    if "heavy-build-task" in set(labels or []):
        return "heavy-build-task"
    for path in files or []:
        if str(path).startswith((
            "product/backend/internal/auth/",
            "product/backend/internal/eventstore/",
            "dev-ops/factory/",
        )):
            return str(path)
    return ""


def review_marker(sha):
    """Marker keyed by head SHA, so a new push triggers a new review."""
    return f"factory:review:{sha}"


def review_allows_merge(verdict):
    return str(verdict or "").strip().upper() == "APPROVE"


TIER_ORDER = ("trivial-task", "light-build-task", "standard-build-task", "heavy-build-task")
_TIER_RANK = {name: rank for rank, name in enumerate(TIER_ORDER)}
_STANDARD_PATHS = (
    "product/backend/migrations/",
    "product/backend/internal/auth/",
    "product/backend/internal/eventstore/",
)
_HEAVY_PATHS = (
    "product/backend/internal/eventstore/",
    "product/backend/internal/projection/",
    "product/backend/internal/command/",
    "dev-ops/factory/",
)


def configured_models(entries):
    """Return every model and backup model configured in models.yaml."""
    models = []
    for cfg in (entries or {}).values():
        if not isinstance(cfg, dict):
            continue
        for key in ("model", "backup_model", "backup"):
            value = cfg.get(key)
            if isinstance(value, str) and value.strip():
                models.append(normalize_model(value.strip()))
    return models


def validate_model_ids(entries, available):
    """Return configured model IDs missing from the provider's model list."""
    names = set()
    for item in available or []:
        first = str(item).strip().split()[0] if str(item).strip() else ""
        if first:
            names.add(normalize_model(first))
    missing = []
    for model in configured_models(entries):
        if model not in names and model.split("#", 1)[0] not in names:
            missing.append(model)
    return sorted(set(missing))


def tier_floor(tier, paths=()):
    """Raise a complexity tier based on the paths a change touches.

    Migrations, auth and the event store need at least a standard model;
    event store, projections, commands and factory code need the strongest.
    """
    current = tier if tier in _TIER_RANK else "light-build-task"
    floor = current
    for path in paths or []:
        value = str(path)
        if value.startswith(_HEAVY_PATHS):
            floor = "heavy-build-task"
        elif value.startswith(_STANDARD_PATHS):
            if _TIER_RANK[floor] < _TIER_RANK["standard-build-task"]:
                floor = "standard-build-task"
    return floor


def model_for_fix(entries, labels, reasons):
    """Return (model, backup, tier) for a fix session.

    Ordinary CI fixes use the mid-tier fix-task entry; a changes-requested fix
    keeps the issue's own tier because it may be a risky change.
    """
    reason_set = {str(r).strip() for r in (reasons or [])}
    if "changes-requested" in reason_set:
        return model_for_labels(entries, labels)
    cfg = (entries or {}).get("fix-task")
    if isinstance(cfg, dict) and cfg.get("model"):
        backup = cfg.get("backup_model") or cfg.get("backup") or ""
        if not backup:
            backup = ((entries or {}).get("default") or {}).get("backup_model") or ""
        return cfg["model"], backup, "fix-task"
    return model_for_labels(entries, labels)


def classify_gh_error(text):
    t = (text or "").lower()
    if "rate limit" in t or "429" in t or "secondary rate" in t or "abuse detection" in t:
        return "rate_limit"
    if "bad credentials" in t or "token" in t and ("invalid" in t or "expired" in t or "revoked" in t):
        return "auth"
    if "auth" in t or "401" in t or "not logged" in t or "gh auth" in t or "authentication" in t:
        return "auth"
    if "forbidden" in t or "permission" in t or "saml" in t or "403" in t:
        return "permission"
    if any(x in t for x in (
        "timeout", "timed out", "connection", "network", "502", "503", "504",
        "econnreset", "econnrefused", "tls", "dns", "ssl", "temporary failure",
        "temporarily unavailable", "service unavailable", "try again", "reset by peer",
        "broken pipe", "unexpected eof", "could not resolve host",
        "failed to connect", "unable to connect", "name or service not known",
        "no address associated", "connection refused", "connection reset",
    )):
        return "transient"
    if "not found" in t or "404" in t or "could not resolve to" in t:
        return "not_found"
    if "conflict" in t or "409" in t or "merge conflict" in t:
        return "conflict"
    if t.strip() == "":
        return "empty"
    return "other"


def classify_git_error(text):
    t = (text or "").lower()
    if "authentication failed" in t or "could not read username" in t or "terminal prompts disabled" in t:
        return "auth"
    if "permission denied" in t and "publickey" in t:
        return "auth"
    if "permission denied" in t or "403" in t:
        return "permission"
    if "repository not found" in t or "does not appear to be a git repository" in t:
        return "not_found"
    return classify_gh_error(text)


def should_retry_category(category):
    return category in ("transient", "rate_limit")


def classify_pr_changes(changed_files):
    """Classify a PR's changedFiles value as empty, changes, or unknown.

    There is deliberately no merge-ready verdict: a PR with no changed files
    can never be classified as mergeable by this function. Missing,
    non-integer, and negative values are unknown so callers fail safe instead
    of acting on data they cannot trust.
    """
    if isinstance(changed_files, bool):
        return "unknown"
    if isinstance(changed_files, int) and changed_files >= 0:
        return "empty" if changed_files == 0 else "changes"
    return "unknown"


QUOTA_PATTERNS = [
    "usage limit", "limit exceeded", "rate limit", "quota",
]


def is_usage_filled(text):
    out = (text or "").lower()
    if "usage limit" in out:
        return True, "usage limit"
    if "limit exceeded" in out:
        return True, "limit exceeded"
    if "rate limit" in out:
        return True, "rate limit"
    if "quota" in out and "exceed" in out:
        return True, "quota exceeded"
    if "usage" in out and "exceed" in out:
        return True, "usage exceeded"
    summary = parse_opencode_stream(text)
    error_type = str(summary.get("error_type") or "").lower()
    error_status = summary.get("error_status")
    if "limit" in error_type or "quota" in error_type:
        return True, error_type
    if error_status in (402, 429):
        return True, f"http {error_status}"
    return False, ""


REQUIRED_EVENT_FIELDS = [
    "schema_version",
    "event_id",
    "event",
    "ts",
    "service.name",
    "factory_id",
    "deployment.environment",
    "host.name",
    "tick_id",
    "dry_run",
    "on_usage_filled",
]


def validate_event(obj):
    if not isinstance(obj, dict):
        raise ValueError("event must be an object")
    for key in REQUIRED_EVENT_FIELDS:
        if key not in obj:
            raise ValueError(f"event missing required field: {key}")
    version = obj.get("schema_version")
    if not isinstance(version, int) or version != SCHEMA_VERSION:
        raise ValueError(f"unsupported schema_version: {version!r}")
    if not isinstance(obj.get("event_id"), str) or not obj["event_id"]:
        raise ValueError("event_id must be a non-empty string")
    if not isinstance(obj.get("event"), str) or not obj["event"]:
        raise ValueError("event name must be a non-empty string")
    if not isinstance(obj.get("tick_id"), str):
        raise ValueError("tick_id must be a string")
    if not isinstance(obj.get("dry_run"), bool):
        raise ValueError("dry_run must be boolean")
    return True


def _coerce_value(key, value):
    if key in _INT_FIELDS:
        try:
            return int(value)
        except (TypeError, ValueError):
            return value
    if key in _FLOAT_FIELDS:
        try:
            return float(value)
        except (TypeError, ValueError):
            return value
    if key in _BOOL_FIELDS:
        if isinstance(value, bool):
            return value
        if isinstance(value, str):
            return value.strip().lower() in ("1", "true", "yes", "on")
        return bool(value)
    if key in _ARRAY_FIELDS:
        if isinstance(value, list):
            return value
        if isinstance(value, str):
            try:
                loaded = json.loads(value)
                if isinstance(loaded, list):
                    return loaded
            except (TypeError, ValueError):
                pass
            return [v.strip() for v in value.split(",") if v.strip()]
        return value
    return value


def make_event(event, tick_id, dry_run, on_usage_filled, env, host,
               factory_id="factory-1", repo="", **fields):
    obj = {}
    obj["schema_version"] = SCHEMA_VERSION
    obj["event_id"] = fields.pop("event_id", None) or str(uuid.uuid4())
    obj["ts"] = fields.pop("ts", None) or datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")
    obj["service.name"] = "factory-tick"
    obj["factory_id"] = factory_id or "factory-1"
    obj["deployment.environment"] = env or "dev"
    obj["host.name"] = host or "unknown"
    obj["tick_id"] = tick_id
    obj["dry_run"] = bool(dry_run)
    obj["on_usage_filled"] = on_usage_filled
    obj["event"] = event
    obj["factory_sha"] = fields.pop("factory_sha", None) or os.environ.get("FACTORY_SHA", "")
    if repo:
        obj["repo"] = repo
    for k, v in fields.items():
        if isinstance(v, str) and v == "" and k in (_INT_FIELDS | _FLOAT_FIELDS):
            continue
        obj[k] = _coerce_value(k, v)
    validate_event(obj)
    return obj


FAIL_STATES = {"FAILURE", "FAILED", "ERROR", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE", "STALE"}


def check_state(item):
    if not isinstance(item, dict):
        return ""
    st = (item.get("state") or item.get("conclusion") or item.get("status") or "").upper()
    if item.get("__typename") == "CheckRun" and (item.get("status") or "").upper() not in ("COMPLETED", ""):
        return "PENDING"
    return st


def _login_of(candidate):
    if isinstance(candidate, dict):
        candidate = candidate.get("login")
    return candidate if isinstance(candidate, str) else ""


def normalize_login(candidate):
    """Canonicalise a GitHub login for trust comparisons.

    The REST API reports app bot logins with a ``[bot]`` suffix while GraphQL
    returns the bare slug. Normalising both sides keeps marker and author
    checks working across the two API shapes.
    """
    login = _login_of(candidate).strip().lower()
    if login.endswith("[bot]"):
        login = login[:-5].rstrip()
    return login


def parse_trusted_logins(raw):
    """Parse a comma/whitespace separated login list into normalised logins.

    An empty or missing value yields an empty set so callers fail closed.
    """
    if raw is None:
        return set()
    if isinstance(raw, (list, tuple, set, frozenset)):
        values = []
        for item in raw:
            if isinstance(item, dict):
                item = item.get("login")
            if isinstance(item, str):
                values.append(item)
    else:
        values = re.split(r"[,\s]+", str(raw))
    return {login for login in (normalize_login(value) for value in values) if login}


def trusted_logins_from_env(environ=None):
    """Load trusted logins from the environment, including FACTORY_LOGIN."""
    env = os.environ if environ is None else environ
    raw = env.get("FACTORY_TRUSTED_LOGINS", "")
    login = env.get("FACTORY_LOGIN", "")
    if login:
        raw = f"{raw},{login}"
    return parse_trusted_logins(raw)


def is_trusted_login(candidate, trusted):
    """Return whether a login or GitHub author object is explicitly trusted."""
    login = normalize_login(candidate)
    return bool(login) and login in parse_trusted_logins(trusted)


def filter_trusted_issues(issues, trusted):
    """Keep only issues whose author is in the trusted login set.

    Accepts the GraphQL ``author`` field and the REST ``user`` field, since
    callers use both GitHub API shapes.
    """
    return [
        issue for issue in issues or []
        if isinstance(issue, dict)
        and is_trusted_login(issue.get("author") or issue.get("user"), trusted)
    ]


PLAN_LABEL_ALLOWLIST = (
    "heavy-build-task",
    "standard-build-task",
    "light-build-task",
    "trivial-task",
    "backend",
    "frontend",
    "dev-ops",
)


def filter_plan_labels(labels, allowlist=PLAN_LABEL_ALLOWLIST):
    """Split planner-proposed labels into (kept, rejected).

    The planner writes labels to a file instead of editing the issue. The
    orchestrator applies only the allowlisted ones, so ``owner approved`` and
    any unknown label can never be applied by an agent.
    """
    allowed = set(allowlist)
    kept, rejected = [], []
    for label in labels or []:
        name = str(label).strip()
        if not name:
            continue
        if name in allowed:
            if name not in kept:
                kept.append(name)
        elif name not in rejected:
            rejected.append(name)
    return kept, rejected


ROLE_SKILLS = {
    "plan": ["domain-modeling", "investigate-first", "factory-code-review"],
    "build": ["factory-tdd", "factory-pr", "surgical-patch", "verify-and-stop"],
    "fix": ["factory-diagnosing-bugs", "surgical-patch", "verify-and-stop"],
}
AREA_SKILLS = {
    "backend": "es-feature",
    "frontend": "ui-conventions",
    "dev-ops": "lean-build",
}


def skills_for_role(role, areas=()):
    """Return the small curated skill set for a factory role.

    Area labels add at most one area skill, and the result is capped at five
    so a factory session never loads the whole installed catalogue.
    """
    skills = list(ROLE_SKILLS.get(str(role), []))
    for area in areas or []:
        extra = AREA_SKILLS.get(str(area).strip())
        if extra and extra not in skills:
            skills.append(extra)
    return skills[:5]


def tail_lines(text, limit=200):
    """Return at most the last ``limit`` lines of ``text``."""
    try:
        limit = int(limit)
    except (TypeError, ValueError):
        limit = 200
    if limit <= 0:
        return ""
    return "\n".join((text or "").splitlines()[-limit:])


def latest_label_actor(timeline, label):
    """Return the actor of the most recent ``labeled`` event for ``label``.

    Returns an empty string when no such event exists so callers fail closed.
    """
    actor = ""
    for event in timeline or []:
        if not isinstance(event, dict) or event.get("event") != "labeled":
            continue
        raw_label = event.get("label")
        name = raw_label.get("name") if isinstance(raw_label, dict) else raw_label
        if str(name or "") != str(label):
            continue
        actor = _login_of(event.get("actor"))
    return actor


def approval_actor_allowed(actor, owner, factory_login=""):
    """Check that the approval label was applied by the owner, not an agent.

    Until the owner and factory identities are separated both logins are the
    same account, so the factory check only rejects a distinct factory login.
    """
    actor_login = normalize_login(actor)
    owner_login = normalize_login(owner)
    factory_normalized = normalize_login(factory_login)
    if not actor_login or not owner_login or actor_login != owner_login:
        return False
    if factory_normalized and factory_normalized != owner_login and actor_login == factory_normalized:
        return False
    return True


def build_prompt_context(body, comments, trusted):
    """Return a body plus trusted-author comments with attribution headers."""
    parts = [str(body).rstrip()] if body is not None and str(body).strip() else []
    for comment in comments or []:
        if not isinstance(comment, dict) or not is_trusted_login(comment.get("author"), trusted):
            continue
        login = _login_of(comment.get("author"))
        created = comment.get("createdAt") or comment.get("created_at") or ""
        header = f"--- Comment by {login}" + (f" at {created}" if created else "") + " ---"
        text = comment.get("body")
        parts.append(header + ("\n" + str(text) if text is not None else ""))
    return "\n\n".join(parts).strip()


def pr_is_trusted(pr, trusted, repo_owner):
    """Require explicit same-repository metadata and a trusted PR author."""
    if not isinstance(pr, dict) or pr.get("isCrossRepository") is not False:
        return False
    if not is_trusted_login(pr.get("author"), trusted):
        return False
    owner = normalize_login(repo_owner)
    head_owner = normalize_login(pr.get("headRepositoryOwner"))
    return bool(owner) and bool(head_owner) and head_owner == owner


# ---------------------------------------------------------------------------
# Stalled-PR detection and escalation (I-029)
# ---------------------------------------------------------------------------

BLOCKED_LABEL = "factory-blocked"
BLOCKED_MARKER = "factory:blocked"
ATTEMPT_MARKER = "factory:attempt"
FIX_PR_MARKER = "factory:fix-pr"
DEFAULT_ATTEMPT_BUDGET = 3
DEFAULT_SESSION_TIMEOUT = 3600
GREEN_STATES = {"SUCCESS", "NEUTRAL", "SKIPPED"}


def _env_int(name, default):
    """Read a non-negative integer environment value, falling back safely."""
    try:
        value = int(os.environ.get(name, ""))
    except (TypeError, ValueError):
        return default
    return value if value >= 0 else default


def _comment_author(comment):
    return comment.get("author") or comment.get("user")


def _is_trusted_comment(comment, trusted):
    """Return True when a comment author is trusted (or has no author field).

    GitHub always attaches an author to a comment. Comments without author
    metadata are synthetic fixtures or legacy shapes and are accepted so the
    helpers keep working on them. Real comments must match the trusted login
    set, so outsiders cannot forge attempt markers or reset the budget.
    """
    author = _comment_author(comment)
    if author is None:
        return True
    return is_trusted_login(author, trusted)


def _starts_with_marker(comment, marker):
    """Return True when the comment body starts with the given factory marker."""
    return (comment.get("body") or "").lstrip().startswith(f"<!-- {marker}")


def _blocked_reset_hint(body):
    """Return True for the escalation summary that starts a fresh budget.

    The orchestrator posts this summary after applying the blocked label. It
    stays on the PR after a human removes the label, so later attempts are
    counted from that point instead of keeping the PR permanently blocked.
    """
    text = (body or "").lstrip()
    if text.startswith(f"<!-- {BLOCKED_MARKER}"):
        return True
    lower = text.lower()
    return lower.startswith("factory fix attempts") and (
        "blocked" in lower or "exhaust" in lower or "budget" in lower
    )


def parse_iso_datetime(value):
    """Parse an ISO-8601 timestamp (or date) into an aware UTC datetime.

    Returns None for missing or unparseable values so callers fail safe.
    """
    if not isinstance(value, str) or not value.strip():
        return None
    text = value.strip()
    try:
        dt = datetime.datetime.fromisoformat(text.replace("Z", "+00:00"))
    except ValueError:
        try:
            dt = datetime.datetime.strptime(text[:10], "%Y-%m-%d")
        except ValueError:
            return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    return dt


def _now_aware(now):
    if now is None:
        return datetime.datetime.now(datetime.timezone.utc)
    if isinstance(now, (int, float)):
        return datetime.datetime.fromtimestamp(now, datetime.timezone.utc)
    if isinstance(now, str):
        parsed = parse_iso_datetime(now)
        return parsed if parsed is not None else datetime.datetime.now(datetime.timezone.utc)
    if getattr(now, "tzinfo", None) is None:
        return now.replace(tzinfo=datetime.timezone.utc)
    return now


def pr_age_seconds(created_at, now=None):
    """Age of a PR in seconds, or None when the timestamp is unparseable."""
    created = parse_iso_datetime(created_at)
    if created is None:
        return None
    return (_now_aware(now) - created).total_seconds()


def has_pr_label(pr, label):
    """Return whether a PR carries a label by name (REST or GraphQL shape)."""
    labels = pr.get("labels") if isinstance(pr, dict) else None
    if not labels:
        return False
    for item in labels:
        name = item.get("name") if isinstance(item, dict) else item
        if name == label:
            return True
    return False


def count_attempt_markers(comments, trusted=None):
    """Count prior fix attempts recorded by the factory on a PR.

    The orchestrator posts a factory:attempt marker before every fix session,
    so those are the authoritative attempt count. Legacy factory:fix-pr markers
    (posted by the fixer) count only before the first attempt marker, for PRs
    created before the orchestrator started posting attempt markers.

    Only comments that start with the marker and come from a trusted author
    count. A blocked-escalation summary resets the count. The summary remains
    after a human removes the factory-blocked label, which is the signal that
    the budget should start over instead of blocking the PR forever.
    """
    ordered = list(comments or [])
    if ordered and all(
        isinstance(comment, dict) and comment.get("createdAt") for comment in ordered
    ):
        ordered.sort(key=lambda comment: comment.get("createdAt") or "")
    attempts = 0
    legacy = 0
    saw_attempt = False
    for comment in ordered:
        if not isinstance(comment, dict):
            continue
        if not _is_trusted_comment(comment, trusted):
            continue
        body = comment.get("body") or ""
        if _blocked_reset_hint(body):
            attempts = 0
            legacy = 0
            saw_attempt = False
        elif _starts_with_marker(comment, ATTEMPT_MARKER):
            attempts += 1
            saw_attempt = True
        elif not saw_attempt and _starts_with_marker(comment, FIX_PR_MARKER):
            legacy += 1
    return attempts + legacy


def _all_checks_green(rollup):
    """Return True only when every reported check is in a success state."""
    if not isinstance(rollup, list):
        return False
    for item in rollup:
        if check_state(item) not in GREEN_STATES:
            return False
    return True


def _iter_fix_prs(prs, trusted, repo_owner):
    """Yield (pr, issue, sha, created_at) for trusted same-repo factory PRs."""
    for pr in prs or []:
        if not isinstance(pr, dict):
            continue
        if not pr_is_trusted(pr, trusted, repo_owner):
            continue
        head = pr.get("headRefName") or ""
        m = re.match(r"^factory/issue-(\d+)$", head)
        if not m:
            continue
        issue = int(m.group(1))
        sha = (pr.get("headRefOid") or "").strip()
        if not sha:
            continue
        yield pr, issue, sha, (pr.get("createdAt") or "9999")


def _fix_pr_reasons(pr, session_timeout, now=None):
    """Return the blocking reason list for a PR, or None to skip it.

    None is returned for a fresh (not yet stale) draft and for transient states
    such as an UNKNOWN mergeable value, which is retried on the next tick.
    Otherwise the returned list is non-empty for every candidate.
    """
    reasons = []
    is_draft = bool(pr.get("isDraft"))
    timeout = int(session_timeout)
    if is_draft:
        age = pr_age_seconds(pr.get("createdAt"), now)
        # A zero timeout means the session timeout is disabled, so a draft is
        # never stale.
        if timeout > 0 and age is not None and age > timeout:
            reasons.append("stale-draft")
        else:
            return None

    rollup = pr.get("statusCheckRollup") or []
    if isinstance(rollup, list):
        for item in rollup:
            st = check_state(item)
            if st in FAIL_STATES:
                reasons.append("failing-checks")
                break

    rd = (pr.get("reviewDecision") or "").upper()
    if rd == "CHANGES_REQUESTED":
        reasons.append("changes-requested")

    mergeable = (pr.get("mergeable") or "").upper()
    if mergeable == "CONFLICTING":
        reasons.append("conflicts")

    if not reasons and not is_draft:
        if mergeable == "MERGEABLE" and _all_checks_green(rollup):
            reasons.append("unmerged-green")
        # UNKNOWN (and any other transient mergeable state) is not a fix
        # reason: defer it to the next tick instead of burning an attempt.

    return reasons


def fix_candidates_from_prs(prs, trusted, repo_owner,
                            session_timeout=None,
                            attempt_budget=None,
                            now=None):
    """Return fix candidate rows for trusted same-repo factory PRs.

    Each row is (createdAt, number, issue, sha, reasons_key, marker). PRs that
    carry the factory-blocked label, have exhausted their attempt budget, or
    have no blocking reason are excluded. Fresh drafts (younger than the
    session timeout) are excluded; stale drafts yield the stale-draft reason.

    ``session_timeout`` and ``attempt_budget`` default to the effective
    FACTORY_SESSION_TIMEOUT / FACTORY_ATTEMPT_BUDGET values when omitted, so
    callers that only pass the GitHub data still honour the factory settings.
    """
    if session_timeout is None:
        session_timeout = _env_int("FACTORY_SESSION_TIMEOUT", DEFAULT_SESSION_TIMEOUT)
    if attempt_budget is None:
        attempt_budget = _env_int("FACTORY_ATTEMPT_BUDGET", DEFAULT_ATTEMPT_BUDGET)
    rows = []
    for pr, issue, sha, created in _iter_fix_prs(prs, trusted, repo_owner):
        if has_pr_label(pr, BLOCKED_LABEL):
            continue
        reasons = _fix_pr_reasons(pr, session_timeout, now)
        if not reasons:
            continue
        if count_attempt_markers(pr.get("comments"), trusted) >= int(attempt_budget):
            continue
        reasons = sorted(set(reasons))
        rkey = ",".join(reasons)
        marker = f"<!-- {FIX_PR_MARKER}:{sha}:{rkey} -->"
        rows.append((created, pr.get("number"), issue, sha, rkey, marker))
    rows.sort()
    return rows


def blocked_fix_prs(prs, trusted, repo_owner,
                    session_timeout=None,
                    attempt_budget=None,
                    now=None):
    """Return PRs whose attempt budget is exhausted and need escalation.

    Each row is (createdAt, number, issue, sha, attempts). PRs already carrying
    the factory-blocked label are excluded (they are already blocked). Only PRs
    that are current fix candidates are escalated, so a fresh draft or a
    transient mergeable state is never labeled. ``session_timeout`` and
    ``attempt_budget`` default to the effective environment values when omitted.
    """
    if session_timeout is None:
        session_timeout = _env_int("FACTORY_SESSION_TIMEOUT", DEFAULT_SESSION_TIMEOUT)
    if attempt_budget is None:
        attempt_budget = _env_int("FACTORY_ATTEMPT_BUDGET", DEFAULT_ATTEMPT_BUDGET)
    blocked = []
    for pr, issue, sha, created in _iter_fix_prs(prs, trusted, repo_owner):
        if has_pr_label(pr, BLOCKED_LABEL):
            continue
        if not _fix_pr_reasons(pr, session_timeout, now):
            continue
        attempts = count_attempt_markers(pr.get("comments"), trusted)
        if attempts >= int(attempt_budget):
            blocked.append((created, pr.get("number"), issue, sha, attempts))
    blocked.sort()
    return blocked


PRIORITY_HIGH_LABEL = "priority/high"


def _label_names(issue):
    """Return the label names from a GitHub issue dict (CLI object or string)."""
    names = []
    for label in (issue.get("labels") or []):
        name = label.get("name") if isinstance(label, dict) else label
        if isinstance(name, str):
            names.append(name)
    return names


def prioritize_issues(issues, prio):
    """Sort issue numbers: project order, then priority/high, then age.

    A ``priority/high`` label sorts ahead of age among issues that are not on
    the build-order project board, and acts as a tie-breaker inside the board.
    """
    import math
    def key(it):
        n = it["number"]
        created = it.get("createdAt") or "9999"
        high = 0 if PRIORITY_HIGH_LABEL in _label_names(it) else 1
        if n in (prio or {}):
            pc, pn, bo = prio[n]
            return (0, pc, pn, bo, high, created, n)
        return (1, "9999", math.inf, math.inf, high, created, n)
    return [it["number"] for it in sorted(issues or [], key=key)]


def has_marker_comments(comments, marker, author=None):
    expected = normalize_login(author) if author is not None else None
    if author is not None and not expected:
        return False
    return any(
        marker in (c.get("body") or "")
        and (expected is None or normalize_login(c.get("author")) == expected)
        for c in (comments or [])
    )


def claim_status(claim_dir, ttl, now_ts, pid_alive_fn=None):
    """Return (state, detail).

    state: free|active|stale
    pid_alive_fn takes pid string/int and returns bool.
    """
    if pid_alive_fn is None:
        pid_alive_fn = lambda p: False
    if not os.path.isdir(claim_dir):
        return "free", ""
    try:
        mtime = int(os.stat(claim_dir).st_mtime)
    except Exception:
        mtime = 0
    age = max(0, int(now_ts) - mtime)
    if age > int(ttl):
        return "stale", str(age)
    pid = ""
    try:
        with open(os.path.join(claim_dir, "pid"), "r", encoding="utf-8") as f:
            pid = f.read().strip()
    except Exception:
        pid = ""
    if pid and pid_alive_fn(pid):
        return "active", pid
    # no live pid evidence but not expired: treat as active-within-ttl to be safe
    if pid == "":
        return "active", "unknown-pid"
    return "stale", f"dead-pid:{pid}"


def acquire_claim(claim_dir, ttl, now_ts, pid, pid_alive_fn=None):
    state, detail = claim_status(claim_dir, ttl, now_ts, pid_alive_fn=pid_alive_fn)
    if state == "stale":
        release_claim(claim_dir)
        state = "free"
    if state == "active":
        return False, "active", detail
    try:
        os.mkdir(claim_dir)
    except FileExistsError:
        return False, "conflict", "mkdir-race"
    except Exception as e:
        return False, "error", str(e)
    try:
        with open(os.path.join(claim_dir, "pid"), "w", encoding="utf-8") as f:
            f.write(str(pid))
    except Exception:
        pass
    return True, "acquired", ""


def release_claim(claim_dir):
    try:
        shutil.rmtree(claim_dir)
        return True
    except FileNotFoundError:
        return True
    except Exception:
        return False


def _pid_alive(pid):
    try:
        os.kill(int(pid), 0)
        return True
    except Exception:
        return False


# ---------------------------------------------------------------------------
# Session id parsing (F-01)
# ---------------------------------------------------------------------------

SESSION_ID_RE = re.compile(r'"sessionID"\s*:\s*"([^"]+)"')


def session_id_from_stream(text):
    """Return the first sessionID found in an opencode JSON stream, or None.

    Tolerates malformed lines: each line is parsed independently and a line
    that fails to parse is skipped (never a crash).
    """
    if not text:
        return None
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        m = SESSION_ID_RE.search(line)
        if m:
            return m.group(1)
        try:
            obj = json.loads(line)
        except (ValueError, TypeError):
            continue
        if isinstance(obj, dict):
            sid = obj.get("sessionID") or obj.get("session_id")
            if isinstance(sid, str) and sid:
                return sid
    return None


# ---------------------------------------------------------------------------
# Guardrail attestation (stronger alternative to mutable tag gate)
# ---------------------------------------------------------------------------

GUARDRAIL_MANIFEST_SCHEMA_VERSION = 1
GUARDRAIL_MANIFEST_TYPE = "factory-guardrail-manifest"
GUARDRAIL_APPROVED_BRANCH = "factory-guardrail-approved"
GUARDRAIL_APPROVED_REF = f"refs/heads/{GUARDRAIL_APPROVED_BRANCH}"
GUARDRAIL_MANIFEST_PATH = "guardrail-manifest.json"
GUARDRAIL_PATHS = [
    ".opencode/agents",
    ".opencode/commands",
    ".opencode/skills",
    "AGENTS.md",
    "opencode.jsonc",
]


def guardrail_paths(paths=None):
    if paths is None:
        return list(GUARDRAIL_PATHS)
    return list(paths)


def _run_git(repo_dir, args, check=True):
    proc = subprocess.run(
        ["git", "-C", str(repo_dir), *args],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=False,
    )
    if check and proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()
        raise ValueError(f"git {' '.join(args)} failed: {err}")
    return proc


def guardrail_entries(repo_dir, ref, paths=None):
    """Return sorted git tree entries for guardrail paths at ref.

    Each entry is {"mode": ..., "oid": ..., "path": ...}. Missing paths are
    represented by no entries; callers compare manifests so additions/removals
    are detected.
    """
    paths = guardrail_paths(paths)
    proc = _run_git(repo_dir, ["ls-tree", "-r", "--full-tree", str(ref), "--", *paths])
    entries = []
    for line in proc.stdout.splitlines():
        # "<mode> <type> <oid>\t<path>"
        if not line.strip():
            continue
        meta, sep, path = line.partition("\t")
        if not sep:
            continue
        parts = meta.split()
        if len(parts) != 3:
            continue
        mode, typ, oid = parts
        if typ != "blob":
            continue
        entries.append({"mode": mode, "oid": oid, "path": path})
    entries.sort(key=lambda e: e["path"])
    return entries


def build_guardrail_manifest(repo_dir, ref, paths=None, approved_commit=None, approved_at=None):
    paths = guardrail_paths(paths)
    entries = guardrail_entries(repo_dir, ref, paths=paths)
    commit = approved_commit
    if not commit:
        proc = _run_git(repo_dir, ["rev-parse", "--verify", f"{ref}^{{commit}}"], check=False)
        if proc.returncode == 0:
            commit = proc.stdout.strip()
        else:
            commit = str(ref)
    manifest = {
        "schema_version": GUARDRAIL_MANIFEST_SCHEMA_VERSION,
        "type": GUARDRAIL_MANIFEST_TYPE,
        "approved_commit": commit,
        "approved_at": approved_at or datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z"),
        "guardrail_paths": paths,
        "entries": entries,
    }
    return manifest


def load_guardrail_manifest(source):
    if isinstance(source, dict):
        obj = source
    elif isinstance(source, str):
        if os.path.isfile(source):
            with open(source, "r", encoding="utf-8") as f:
                obj = json.load(f)
        else:
            obj = json.loads(source)
    else:
        raise ValueError("manifest must be dict, JSON string, or file path")
    if not isinstance(obj, dict):
        raise ValueError("manifest must be an object")
    if obj.get("type") != GUARDRAIL_MANIFEST_TYPE:
        raise ValueError(f"manifest type must be {GUARDRAIL_MANIFEST_TYPE!r}")
    if obj.get("schema_version") != GUARDRAIL_MANIFEST_SCHEMA_VERSION:
        raise ValueError(f"unsupported guardrail manifest schema_version: {obj.get('schema_version')!r}")
    entries = obj.get("entries")
    if not isinstance(entries, list):
        raise ValueError("manifest entries must be a list")
    norm_entries = []
    for e in entries:
        if not isinstance(e, dict):
            raise ValueError("manifest entry must be an object")
        path = e.get("path")
        oid = e.get("oid")
        mode = e.get("mode")
        if not isinstance(path, str) or not isinstance(oid, str) or not isinstance(mode, str):
            raise ValueError("manifest entry must contain string mode, oid, path")
        norm_entries.append({"mode": mode, "oid": oid, "path": path})
    norm_entries.sort(key=lambda e: e["path"])
    obj = dict(obj)
    obj["entries"] = norm_entries
    paths = obj.get("guardrail_paths")
    if paths is not None:
        if not isinstance(paths, list) or not all(isinstance(p, str) for p in paths):
            raise ValueError("manifest guardrail_paths must be a list of strings")
        obj["guardrail_paths"] = list(paths)
    return obj


def verify_guardrail_manifest(manifest, repo_dir, ref, paths=None):
    """Compare approved manifest entries against current ref.

    Returns (ok, reason, details).
    """
    try:
        manifest = load_guardrail_manifest(manifest)
    except Exception as e:
        return False, "manifest_invalid", str(e)
    expected_paths = paths if paths is not None else manifest.get("guardrail_paths")
    try:
        current = guardrail_entries(repo_dir, ref, paths=expected_paths)
    except Exception as e:
        return False, "current_unreadable", str(e)
    approved = manifest.get("entries", [])
    if current == approved:
        return True, "ok", ""
    # Build a small deterministic diff summary.
    approved_map = {e["path"]: e for e in approved}
    current_map = {e["path"]: e for e in current}
    changes = []
    for p in sorted(set(approved_map) | set(current_map)):
        a = approved_map.get(p)
        c = current_map.get(p)
        if a == c:
            continue
        if a is None:
            changes.append(f"added:{p}")
        elif c is None:
            changes.append(f"removed:{p}")
        else:
            changes.append(f"changed:{p}")
    detail = ",".join(changes[:20])
    if len(changes) > 20:
        detail += f",...(+{len(changes)-20})"
    return False, "manifest_mismatch", detail


# ---------------------------------------------------------------------------
# Opencode stream parsing (Part B usage/cost)
# ---------------------------------------------------------------------------

SKILL_LOAD_RE = re.compile(r"(?:loading|load|using|loaded)\s+(?:the\s+)?(?:skill\s+)?['\"]?([A-Za-z0-9_.\-]+)['\"]?", re.IGNORECASE)


def parse_opencode_stream(text):
    """Parse an opencode run --format json stream into a typed summary dict.

    Missing fields are simply absent from the result; a malformed stream never
    raises. Returns keys: session_id, steps, input_tokens, output_tokens,
    reasoning_tokens, cache_read_tokens, cache_write_tokens, cost_usd,
    tool_calls, tool_errors, skills_loaded, error_type, error_status.
    """
    result = {}
    if not text:
        return result
    session_id = None
    steps = 0
    input_tokens = 0
    output_tokens = 0
    reasoning_tokens = 0
    cache_read_tokens = 0
    cache_write_tokens = 0
    cost_usd = 0.0
    tool_calls = 0
    tool_errors = 0
    skills_loaded = []
    seen_skills = set()
    error_type = None
    error_status = None

    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except (ValueError, TypeError):
            # try regex fallback for session id on raw line
            if session_id is None:
                m = SESSION_ID_RE.search(line)
                if m:
                    session_id = m.group(1)
            continue
        if not isinstance(obj, dict):
            continue
        if session_id is None:
            sid = obj.get("sessionID") or obj.get("session_id")
            if isinstance(sid, str) and sid:
                session_id = sid
        otype = obj.get("type")
        part = obj.get("part") or {}
        if otype == "error" and error_type is None:
            error = obj.get("error") or {}
            if isinstance(error, dict):
                error_type = str(error.get("type") or "unknown")
                status = error.get("status")
                if isinstance(status, int) and not isinstance(status, bool):
                    error_status = status
                elif isinstance(status, str) and status.isdigit():
                    error_status = int(status)
            else:
                error_type = "unknown"
        if otype == "step_finish":
            steps += 1
            tokens = part.get("tokens") or {}
            if isinstance(tokens, dict):
                input_tokens += int(tokens.get("input") or 0)
                output_tokens += int(tokens.get("output") or 0)
                reasoning_tokens += int(tokens.get("reasoning") or 0)
                cache = tokens.get("cache") or {}
                if isinstance(cache, dict):
                    cache_read_tokens += int(cache.get("read") or 0)
                    cache_write_tokens += int(cache.get("write") or 0)
            c = part.get("cost")
            if isinstance(c, (int, float)):
                cost_usd += float(c)
        if otype in ("tool_use", "tool"):
            tool_calls += 1
            state = part.get("state") or {}
            status = (state.get("status") or "") if isinstance(state, dict) else ""
            err = part.get("error") or state.get("error") if isinstance(state, dict) else None
            if status == "error" or err:
                tool_errors += 1
        text_blob = obj.get("text") or ""
        if isinstance(text_blob, str):
            for m in SKILL_LOAD_RE.finditer(text_blob):
                name = m.group(1)
                if name not in seen_skills:
                    seen_skills.add(name)
                    skills_loaded.append(name)

    if session_id:
        result["session_id"] = session_id
    if steps:
        result["steps"] = steps
    if input_tokens:
        result["input_tokens"] = input_tokens
    if output_tokens:
        result["output_tokens"] = output_tokens
    if reasoning_tokens:
        result["reasoning_tokens"] = reasoning_tokens
    if cache_read_tokens:
        result["cache_read_tokens"] = cache_read_tokens
    if cache_write_tokens:
        result["cache_write_tokens"] = cache_write_tokens
    if cost_usd:
        result["cost_usd"] = cost_usd
    if tool_calls:
        result["tool_calls"] = tool_calls
    if tool_errors:
        result["tool_errors"] = tool_errors
    if skills_loaded:
        result["skills_loaded"] = skills_loaded
    if error_type is not None:
        result["error_type"] = error_type
    if error_status is not None:
        result["error_status"] = error_status
    return result


def parse_tool_calls(text):
    """Return a list of tool-call dicts from an opencode JSON stream.

    Each dict has: tool, status, and optionally duration_ms, skill_name.
    Skill loads are represented as tool="skill" with skill_name when a skill
    name can be determined. Malformed lines are skipped; never raises.
    """
    calls = []
    if not text:
        return calls
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except (ValueError, TypeError):
            continue
        if not isinstance(obj, dict):
            continue
        otype = obj.get("type")
        if otype not in ("tool_use", "tool"):
            continue
        part = obj.get("part") or {}
        tool = part.get("tool") or obj.get("tool") or "unknown"
        state = part.get("state") or {}
        status = ""
        duration_ms = None
        if isinstance(state, dict):
            status = state.get("status") or ""
            t = state.get("time") or {}
            if isinstance(t, dict):
                start = t.get("start")
                end = t.get("end")
                try:
                    if start is not None and end is not None:
                        duration_ms = int(end) - int(start)
                except (TypeError, ValueError):
                    duration_ms = None
        err = part.get("error")
        if err and not status:
            status = "error"
        rec = {"tool": str(tool), "status": str(status or "unknown")}
        if duration_ms is not None and duration_ms >= 0:
            rec["duration_ms"] = duration_ms
        # Skill loads: tool name "skill" or input contains skill/name.
        inp = {}
        if isinstance(state, dict):
            inp = state.get("input") or {}
        if not isinstance(inp, dict):
            inp = {}
        skill_name = inp.get("name") or inp.get("skill") or inp.get("skill_name")
        if str(tool).lower() in ("skill", "opencode_skill", "load_skill"):
            rec["tool"] = "skill"
            if skill_name:
                rec["skill_name"] = str(skill_name)
        elif skill_name and str(tool).lower().endswith("skill"):
            rec["tool"] = "skill"
            rec["skill_name"] = str(skill_name)
        calls.append(rec)
    return calls


def session_usage(text):
    """Return token, cost, tool and skill usage for an opencode stream."""
    summary = parse_opencode_stream(text)
    tool_counts = {}
    skills = []
    for call in parse_tool_calls(text):
        tool = str(call.get("tool") or "unknown")
        tool_counts[tool] = tool_counts.get(tool, 0) + 1
        skill = call.get("skill_name")
        if tool == "skill" and skill and skill not in skills:
            skills.append(skill)
    usage = {
        "session_id": summary.get("session_id"),
        "steps": summary.get("steps", 0),
        "input_tokens": summary.get("input_tokens", 0),
        "output_tokens": summary.get("output_tokens", 0),
        "reasoning_tokens": summary.get("reasoning_tokens", 0),
        "cache_read_tokens": summary.get("cache_read_tokens", 0),
        "cache_write_tokens": summary.get("cache_write_tokens", 0),
        "cost_usd": summary.get("cost_usd", 0.0),
        "tool_calls": sum(tool_counts.values()),
        "tool_counts": tool_counts,
        "skills_loaded": skills,
    }
    # Short aliases used by dashboards and the shipped event schema.
    usage["tokens_in"] = usage["input_tokens"]
    usage["tokens_out"] = usage["output_tokens"] + usage["reasoning_tokens"]
    usage["cost"] = usage["cost_usd"]
    return usage


def new_trace_id():
    """Return a 32-hex-char W3C trace id."""
    return uuid.uuid4().hex



# ---------------------------------------------------------------------------
# Failure classification (F-08)
# ---------------------------------------------------------------------------

def classify_failure(text, exit_code):
    """Classify a failed session into a short failure_reason string.

    Returns one of: timeout, usage_filled, exit_nonzero, opencode_error,
    interrupted.
    """
    try:
        code = int(exit_code)
    except (TypeError, ValueError):
        code = 1
    if code in (124, 137, 143) or "timed out" in (text or "").lower():
        return "timeout"
    if is_usage_filled(text)[0]:
        return "usage_filled"
    low = (text or "").lower()
    if "opencode" in low and ("error" in low or "failed" in low or "panic" in low):
        return "opencode_error"
    if code in (130, 143) or "interrupt" in low or "signal" in low:
        return "interrupted"
    return "exit_nonzero"


def error_fingerprint(text):
    """sha256 of the normalised last error line, first 12 hex chars.

    Returns None when there is no usable error line.
    """
    if not text:
        return None
    lines = [ln.strip() for ln in text.splitlines() if ln.strip()]
    if not lines:
        return None
    last = lines[-1]
    # normalise: drop leading "Error:"/"error:" prefixes and surrounding punctuation
    norm = re.sub(r"^(error|error:)\s*", "", last, flags=re.IGNORECASE).strip()
    norm = re.sub(r"\s+", " ", norm).strip(" .,:;!\"'")
    if not norm:
        return None
    return hashlib.sha256(norm.encode("utf-8")).hexdigest()[:12]


# ---------------------------------------------------------------------------
# Agent version hashing (Part B run-scoped fields)
# ---------------------------------------------------------------------------

def agent_version_for(agent_id, agents_dir=None):
    """First 12 hex chars of sha256 of .opencode/agents/<agent>.md.

    Returns None when the file cannot be read. Deterministic per file content.
    """
    if not agent_id:
        return None
    base = agents_dir or os.path.join(os.getcwd(), ".opencode", "agents")
    path = os.path.join(base, f"{agent_id}.md")
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = f.read()
    except (OSError, IOError):
        return None
    return hashlib.sha256(data.encode("utf-8")).hexdigest()[:12]


# ---------------------------------------------------------------------------
# CLI subcommands
# ---------------------------------------------------------------------------

def _emit_cli(argv):
    # factory.py emit <event> <logfile> <tick_id> <dry_run> <on_usage_filled>
    #   <env> <host> <factory_id> <repo> [k=v ...]
    if len(argv) < 10:
        print("usage: factory.py emit <event> <logfile> <tick_id> <dry_run> "
              "<on_usage_filled> <env> <host> <factory_id> <repo> [k=v ...]",
              file=sys.stderr)
        return 2
    event = argv[2]
    logfile = argv[3]
    tick_id = argv[4]
    dry_run = argv[5] == "1"
    on_usage_filled = argv[6]
    env = argv[7]
    host = argv[8]
    factory_id = argv[9]
    repo = argv[10] if len(argv) > 10 else ""
    fields = {}
    for a in argv[11:]:
        if "=" in a:
            k, v = a.split("=", 1)
            fields[k] = v
    obj = make_event(event, tick_id, dry_run, on_usage_filled, env, host,
                     factory_id, repo, **fields)
    line = json.dumps(obj, ensure_ascii=False)
    try:
        with open(logfile, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except OSError:
        # Report the failure to the caller. tick.sh keeps telemetry non-fatal.
        return 1
    return 0


def _session_id_cli(argv):
    # factory.py session-id <file|->
    if len(argv) < 3:
        print("usage: factory.py session-id <file|->", file=sys.stderr)
        return 2
    path = argv[2]
    if path == "-":
        text = sys.stdin.read()
    else:
        try:
            with open(path, "r", encoding="utf-8") as f:
                text = f.read()
        except OSError:
            return 1
    sid = session_id_from_stream(text)
    # A stream without a session ID is not an error: the caller emits an empty
    # session_id field rather than failing the session.
    print(sid or "")
    return 0


def main(argv):
    # CLI subcommands for shell integration
    if len(argv) < 2:
        print(
            "usage: factory.py <validate-models|validate-event|normalize-model|"
            "classify-gh|classify-git|should-retry|is-usage-filled|"
            "model-for-labels|claim-acquire|claim-release|emit|session-id|stream-error|"
            "classify-failure|error-fingerprint|trace-id|parse-tool-calls|export-trace|export-tick-trace|"
            "trusted-logins|filter-plan-labels|review-model|role-skills|session-usage|validate-model-ids|tier-floor|model-for-fix|tail-lines|guardrail-paths|guardrail-manifest|guardrail-verify> ...",
            file=sys.stderr,
        )
        return 2
    cmd = argv[1]
    if cmd == "trusted-logins":
        print(",".join(sorted(trusted_logins_from_env())))
        return 0
    if cmd == "validate-model-ids":
        # validate-model-ids <models.yaml> <available-file|->
        import yaml
        with open(argv[2], encoding="utf-8") as f:
            entries = ((yaml.safe_load(f) or {}).get("labels") or {})
        available = sys.stdin.read().splitlines() if argv[3] == "-" else open(argv[3], encoding="utf-8").read().splitlines()
        missing = validate_model_ids(entries, available)
        if missing:
            print("\n".join(missing))
            return 1
        print("OK: all configured models are available")
        return 0
    if cmd == "tier-floor":
        # tier-floor <tier> [path ...]
        tier = argv[2] if len(argv) > 2 else ""
        print(tier_floor(tier, argv[3:]))
        return 0
    if cmd == "model-for-fix":
        # model-for-fix <models.yaml> <reasons-csv> [label ...]
        import yaml
        with open(argv[2], encoding="utf-8") as f:
            entries = ((yaml.safe_load(f) or {}).get("labels") or {})
        reasons = (argv[3] or "").split(",") if len(argv) > 3 else []
        model, backup, tier = model_for_fix(entries, argv[4:], reasons)
        print(f"{model}\t{backup}\t{tier}")
        return 0
    if cmd == "review-model":
        # review-model <models.yaml> <builder-model>
        import yaml
        with open(argv[2], encoding="utf-8") as f:
            entries = ((yaml.safe_load(f) or {}).get("labels") or {})
        allowed, reason, reviewer = can_review(entries, argv[3] if len(argv) > 3 else "")
        print(("allowed" if allowed else "refused") + "\t" + reviewer + "\t" + reason)
        return 0 if allowed else 1
    if cmd == "session-usage":
        path = argv[2] if len(argv) > 2 else "-"
        if path == "-":
            text = sys.stdin.read()
        else:
            try:
                with open(path, "r", encoding="utf-8") as f:
                    text = f.read()
            except OSError as e:
                print(f"cannot read session log: {e}", file=sys.stderr)
                return 1
        print(json.dumps(session_usage(text), sort_keys=True))
        return 0
    if cmd == "role-skills":
        role = argv[2] if len(argv) > 2 else ""
        print(" ".join(skills_for_role(role, argv[3:])))
        return 0
    if cmd == "tail-lines":
        limit = argv[2] if len(argv) > 2 else "200"
        sys.stdout.write(tail_lines(sys.stdin.read(), limit))
        return 0
    if cmd == "filter-plan-labels":
        path = argv[2] if len(argv) > 2 else "-"
        if path == "-":
            text = sys.stdin.read()
        else:
            try:
                with open(path, "r", encoding="utf-8") as f:
                    text = f.read()
            except OSError as e:
                print(f"cannot read labels file: {e}", file=sys.stderr)
                return 1
        kept, rejected = filter_plan_labels(text.splitlines())
        print(",".join(kept))
        if rejected:
            print(",".join(rejected), file=sys.stderr)
        return 0
    if cmd == "validate-models":
        path = argv[2] if len(argv) > 2 else "-"
        import yaml
        with (open(path) if path != "-" else sys.stdin) as f:
            cfg = yaml.safe_load(f)
        validate_models(cfg)
        print("OK: models.yaml valid")
        return 0
    if cmd == "validate-event":
        path = argv[2] if len(argv) > 2 else "-"
        with (open(path) if path != "-" else sys.stdin) as f:
            obj = json.load(f)
        validate_event(obj)
        print("OK: event valid")
        return 0
    if cmd == "normalize-model":
        print(normalize_model(argv[2] if len(argv) > 2 else ""), end="")
        return 0
    if cmd == "classify-gh":
        arg = argv[2] if len(argv) > 2 else "-"
        text = sys.stdin.read() if arg == "-" else arg
        print(classify_gh_error(text))
        return 0
    if cmd == "classify-git":
        arg = argv[2] if len(argv) > 2 else "-"
        text = sys.stdin.read() if arg == "-" else arg
        print(classify_git_error(text))
        return 0
    if cmd == "should-retry":
        arg = argv[2] if len(argv) > 2 else "-"
        cat = sys.stdin.read().strip() if arg == "-" else arg.strip()
        print("true" if should_retry_category(cat) else "false")
        return 0
    if cmd == "classify-pr-changes":
        value = argv[2] if len(argv) > 2 else ""
        # parse int when possible
        try:
            parsed = int(value)
        except (TypeError, ValueError):
            parsed = value
        print(classify_pr_changes(parsed))
        return 0
    if cmd == "is-usage-filled":
        arg = argv[2] if len(argv) > 2 else "-"
        text = sys.stdin.read() if arg == "-" else arg
        filled, reason = is_usage_filled(text)
        print(("true" if filled else "false") + "\t" + reason)
        return 0
    if cmd == "model-for-labels":
        # argv[2]=config path, rest labels
        import yaml
        with open(argv[2]) as f:
            cfg = yaml.safe_load(f)
        entries = (cfg or {}).get("labels") or {}
        model, backup, tier_label = model_for_labels(entries, argv[3:])
        print(f"{model}\t{backup}\t{tier_label}")
        return 0
    if cmd == "claim-acquire":
        # claim-acquire <claim_dir> <ttl> <now_ts> <pid>
        claim_dir = argv[2]
        ttl = int(argv[3])
        now_ts = int(argv[4])
        pid = argv[5]
        ok, state, detail = acquire_claim(claim_dir, ttl, now_ts, pid, pid_alive_fn=_pid_alive)
        print(("acquired" if ok else state) + "\t" + (detail or ""))
        return 0 if ok else 1
    if cmd == "claim-release":
        ok = release_claim(argv[2])
        print("released" if ok else "missing")
        return 0
    if cmd == "emit":
        return _emit_cli(argv)
    if cmd == "session-id":
        return _session_id_cli(argv)
    if cmd == "stream-error":
        path = argv[2] if len(argv) > 2 else "-"
        if path == "-":
            text = sys.stdin.read()
        else:
            try:
                with open(path, "r", encoding="utf-8") as f:
                    text = f.read()
            except OSError:
                return 1
        summary = parse_opencode_stream(text)
        if not summary.get("error_type"):
            return 1
        print(summary["error_type"])
        return 0
    if cmd == "classify-failure":
        # classify-failure <exit_code> [text|-]; text from stdin when "-" or omitted
        if len(argv) < 3:
            print("usage: factory.py classify-failure <exit_code> [text|-]", file=sys.stderr)
            return 2
        exit_code = argv[2]
        arg = argv[3] if len(argv) > 3 else "-"
        text = sys.stdin.read() if arg == "-" else arg
        print(classify_failure(text, exit_code))
        return 0
    if cmd == "error-fingerprint":
        arg = argv[2] if len(argv) > 2 else "-"
        text = sys.stdin.read() if arg == "-" else arg
        fp = error_fingerprint(text)
        if fp:
            print(fp)
        return 0
    if cmd == "trace-id":
        print(new_trace_id())
        return 0
    if cmd == "parse-tool-calls":
        # parse-tool-calls <file|->  -> JSON array of tool call dicts
        path = argv[2] if len(argv) > 2 else "-"
        if path == "-":
            text = sys.stdin.read()
        else:
            try:
                with open(path, "r", encoding="utf-8") as f:
                    text = f.read()
            except OSError:
                print("[]")
                return 1
        print(json.dumps(parse_tool_calls(text), ensure_ascii=False))
        return 0
    if cmd == "export-trace":
        # export-trace <trace_id> <run_id> <endpoint|-> [k=v ...]
        # Reads opencode JSON stream from stdin. Metadata as k=v. endpoint "-"
        # or empty uses FACTORY_OTLP_TRACES_ENDPOINT/OTEL_EXPORTER_OTLP_ENDPOINT.
        if len(argv) < 4:
            print(
                "usage: factory.py export-trace <trace_id> <run_id> <endpoint|-> [k=v ...]",
                file=sys.stderr,
            )
            return 2
        trace_id = argv[2]
        run_id = argv[3]
        endpoint = argv[4] if len(argv) > 4 else "-"
        if endpoint == "-":
            endpoint = os.environ.get("FACTORY_OTLP_TRACES_ENDPOINT", "") or os.environ.get("OTEL_EXPORTER_OTLP_ENDPOINT", "")
        metadata = {}
        for a in argv[5:]:
            if "=" in a:
                k, v = a.split("=", 1)
                metadata[k] = v
        stream_text = sys.stdin.read()
        try:
            from factory_trace import export_run_trace
        except Exception:
            # allow running from repo root with lib on path
            lib_dir = os.path.dirname(os.path.abspath(__file__))
            if lib_dir not in sys.path:
                sys.path.insert(0, lib_dir)
            from factory_trace import export_run_trace
        ok, msg = export_run_trace(
            trace_id=trace_id,
            run_id=run_id,
            endpoint=endpoint,
            stream_text=stream_text,
            metadata=metadata,
        )
        if ok:
            print(f"OK: {msg}")
            return 0
        print(f"ERR: {msg}", file=sys.stderr)
        return 1
    if cmd == "export-tick-trace":
        # export-tick-trace <trace_id> <span_id> <endpoint|-> <start_ns> <end_ns> [k=v ...]
        if len(argv) < 7:
            print("usage: factory.py export-tick-trace <trace_id> <span_id> <endpoint|-> <start_ns> <end_ns> [k=v ...]", file=sys.stderr)
            return 2
        trace_id, span_id = argv[2], argv[3]
        endpoint = argv[4]
        if endpoint == "-":
            endpoint = os.environ.get("FACTORY_OTLP_TRACES_ENDPOINT", "") or os.environ.get("OTEL_EXPORTER_OTLP_ENDPOINT", "")
        try:
            start_ns, end_ns = int(argv[5]), int(argv[6])
        except ValueError:
            print("start_ns and end_ns must be integers", file=sys.stderr)
            return 2
        metadata = {}
        for a in argv[7:]:
            if "=" in a:
                k, v = a.split("=", 1)
                metadata[k] = v
        lib_dir = os.path.dirname(os.path.abspath(__file__))
        if lib_dir not in sys.path:
            sys.path.insert(0, lib_dir)
        from factory_trace import export_tick_trace
        ok, msg = export_tick_trace(
            trace_id=trace_id, span_id=span_id, endpoint=endpoint,
            start_ns=start_ns, end_ns=end_ns, metadata=metadata,
        )
        if ok:
            print(f"OK: {msg}")
            return 0
        print(f"ERR: {msg}", file=sys.stderr)
        return 1
    if cmd == "guardrail-paths":
        for p in guardrail_paths():
            print(p)
        return 0
    if cmd == "guardrail-manifest":
        # guardrail-manifest <repo_dir> <ref> [approved_commit] [approved_at]
        if len(argv) < 4:
            print("usage: factory.py guardrail-manifest <repo_dir> <ref> [approved_commit] [approved_at]", file=sys.stderr)
            return 2
        repo_dir = argv[2]
        ref = argv[3]
        approved_commit = argv[4] if len(argv) > 4 and argv[4] != "-" else None
        approved_at = argv[5] if len(argv) > 5 and argv[5] != "-" else None
        try:
            manifest = build_guardrail_manifest(repo_dir, ref, approved_commit=approved_commit, approved_at=approved_at)
        except Exception as e:
            print(f"ERR: {e}", file=sys.stderr)
            return 1
        print(json.dumps(manifest, indent=2, sort_keys=True))
        return 0
    if cmd == "guardrail-verify":
        # guardrail-verify <manifest_file|-> <repo_dir> <ref>
        if len(argv) < 5:
            print("usage: factory.py guardrail-verify <manifest_file|-> <repo_dir> <ref>", file=sys.stderr)
            return 2
        manifest_source = argv[2]
        repo_dir = argv[3]
        ref = argv[4]
        try:
            if manifest_source == "-":
                manifest = json.load(sys.stdin)
            else:
                with open(manifest_source, "r", encoding="utf-8") as f:
                    manifest = json.load(f)
        except Exception as e:
            print(f"drift\tmanifest_unreadable\t{e}")
            return 1
        ok, reason, detail = verify_guardrail_manifest(manifest, repo_dir, ref)
        if ok:
            print("ok\tok\t")
            return 0
        print(f"drift\t{reason}\t{detail}")
        return 1
    print(f"unknown command: {cmd}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
