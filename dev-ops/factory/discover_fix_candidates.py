#!/usr/bin/env python3
import json, os, re, subprocess, sys
sys.path.insert(0, "/".join(__file__.split("/")[:-1]) + "/lib")
import factory


def gh_json(*args):
    r = subprocess.run(["gh", *args], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError((r.stderr or r.stdout or "").strip())
    return json.loads(r.stdout or "null")


def env_int(name, default):
    raw = os.environ.get(name, "")
    try:
        return int(raw)
    except (TypeError, ValueError):
        return default


def main():
    trusted = factory.trusted_logins_from_env()
    if not trusted:
        sys.stderr.write("[factory-tick] FACTORY_TRUSTED_LOGINS empty; no fix candidates\n")
        raise SystemExit(0)
    try:
        repo = gh_json("repo", "view", "--json", "owner")
        repo_owner = (repo.get("owner") or {}).get("login")
        if not repo_owner:
            raise ValueError("repository owner missing")
    except Exception as e:
        sys.stderr.write(f"[factory-tick] fix-pr discovery unavailable: {e}\n")
        raise SystemExit(1)
    try:
        prs = gh_json("pr", "list", "--state", "open", "--limit", "100", "--json",
                      "number,headRefName,headRefOid,mergeable,reviewDecision,"
                      "statusCheckRollup,isDraft,createdAt,isCrossRepository,"
                      "author,headRepositoryOwner,comments,labels")
    except Exception as e:
        sys.stderr.write(f"[factory-tick] fix-pr discovery unavailable: {e}\n")
        raise SystemExit(1)

    session_timeout = env_int("FACTORY_SESSION_TIMEOUT", factory.DEFAULT_SESSION_TIMEOUT)
    attempt_budget = env_int("FACTORY_ATTEMPT_BUDGET", factory.DEFAULT_ATTEMPT_BUDGET)

    for _created, prnum, issue, sha, rkey, marker in factory.fix_candidates_from_prs(
            prs, trusted, repo_owner,
            session_timeout=session_timeout, attempt_budget=attempt_budget):
        print(f"{prnum}\t{issue}\t{sha}\t{rkey}\t{marker}")

    # Escalation candidates: attempt budget exhausted but not yet labeled.
    for _created, prnum, issue, sha, attempts in factory.blocked_fix_prs(
            prs, trusted, repo_owner,
            session_timeout=session_timeout, attempt_budget=attempt_budget):
        print(f"blocked\t{prnum}\t{issue}\t{sha}\t{attempts}")


if __name__ == "__main__":
    raise SystemExit(main())
