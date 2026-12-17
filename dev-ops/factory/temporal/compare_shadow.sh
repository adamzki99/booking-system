#!/usr/bin/env bash
# Compare Temporal shadow decision records against a captured tick.sh
# --dry-run event log. Prints a readable divergence report and exits non-zero
# when any unexplained divergence is found.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: compare_shadow.sh --shadow <shadow.jsonl> --tick-events <events.jsonl> [--align sequence|hour]

Options:
  --shadow FILE        Shadow decision JSONL (FACTORY_TEMPORAL_SHADOW_LOG).
  --tick-events FILE   Event log JSONL captured from tick.sh --dry-run.
  --align MODE         sequence (default) or hour.
  -h, --help           Show this help.

Exit codes: 0 = no unexplained divergence, 1 = divergence, 2 = usage/input error.
USAGE
}

args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --shadow|--tick-events|--align)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      args+=("$1" "$2")
      shift 2
      ;;
    --shadow=*|--tick-events=*|--align=*)
      args+=("$1")
      shift
      ;;
    *)
      printf 'compare_shadow.sh: unknown argument: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

exec python3 - "${args[@]}" <<'PY'
import argparse
import datetime
import json
import sys
from collections import OrderedDict


def parse_args(argv):
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--shadow", required=True)
    parser.add_argument("--tick-events", required=True)
    parser.add_argument("--align", choices=["sequence", "hour"], default="sequence")
    return parser.parse_args(argv)


def load_jsonl(path, label):
    records = []
    try:
        with open(path, encoding="utf-8") as handle:
            for line_no, line in enumerate(handle, 1):
                text = line.strip()
                if not text:
                    continue
                try:
                    obj = json.loads(text)
                except ValueError as err:
                    raise SystemExit(
                        f"compare_shadow.sh: {label} line {line_no} is not valid JSON: {err}"
                    )
                if not isinstance(obj, dict):
                    raise SystemExit(
                        f"compare_shadow.sh: {label} line {line_no} is not an object"
                    )
                records.append(obj)
    except OSError as err:
        raise SystemExit(f"compare_shadow.sh: cannot read {label}: {err}")
    return records


def parse_ts(value):
    if not value:
        return None
    text = str(value)
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        parsed = datetime.datetime.fromisoformat(text)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=datetime.timezone.utc)
    return parsed.astimezone(datetime.timezone.utc)


def hour_key(value):
    parsed = parse_ts(value)
    if parsed is None:
        return ""
    return parsed.strftime("%Y-%m-%dT%H")


def infer_skip_kind(event):
    if event.get("kind"):
        return event["kind"]
    name = event.get("event")
    if name == "plan_skipped":
        return "plan"
    if "pr" in event and event.get("pr") not in (None, ""):
        return "fix"
    reason = str(event.get("reason") or "")
    if reason in ("already planned", "plan marker state unknown"):
        return "plan"
    if "issue" in event and event.get("issue") not in (None, ""):
        return "build"
    return "unknown"


def to_int(value):
    try:
        return int(value)
    except (TypeError, ValueError):
        return None


def tick_summaries(events):
    grouped = OrderedDict()
    for event in events:
        tick_id = str(event.get("tick_id") or "unknown")
        grouped.setdefault(tick_id, []).append(event)
    summaries = []
    for tick_id, items in grouped.items():
        ts = str(items[0].get("ts") or "")
        dry = [e for e in items if e.get("event") == "dry_run"]
        if dry:
            plans = sorted(
                n for n in (to_int(e.get("issue")) for e in dry if e.get("kind") == "plan") if n is not None
            )
            builds = sorted(
                n for n in (to_int(e.get("issue")) for e in dry if e.get("kind") == "build") if n is not None
            )
            fixes = sorted(
                n for n in (to_int(e.get("pr")) for e in dry if e.get("kind") == "fix") if n is not None
            )
        else:
            plans = sorted(
                n for n in (to_int(e.get("issue")) for e in items if e.get("event") == "plan_selected") if n is not None
            )
            builds = sorted(
                n for n in (to_int(e.get("issue")) for e in items if e.get("event") == "build_selected") if n is not None
            )
            fixes = sorted(
                n for n in (to_int(e.get("pr")) for e in items if e.get("event") == "fix_selected") if n is not None
            )
        skip_reasons = set()
        models = {}
        for event in items:
            name = event.get("event")
            if name in ("marker_skip", "plan_skipped", "claim_conflict"):
                kind = infer_skip_kind(event)
                if kind == "fix":
                    ref = event.get("pr")
                else:
                    ref = event.get("issue", event.get("pr"))
                if ref is not None:
                    skip_reasons.add((kind, str(ref), str(event.get("reason") or "")))
            if name == "plan_selected" and event.get("tier_label"):
                models[f"plan:{event.get('issue')}"] = str(event["tier_label"])
            if name == "fix_selected" and event.get("tier_label"):
                models[f"fix:{event.get('pr')}"] = str(event["tier_label"])
        summaries.append(
            {
                "tick_id": tick_id,
                "timestamp": ts,
                "plans": plans,
                "builds": builds,
                "fixes": fixes,
                "skip_reasons": skip_reasons,
                "models": models,
            }
        )
    summaries.sort(key=lambda item: (parse_ts(item["timestamp"]) or datetime.datetime.min.replace(tzinfo=datetime.timezone.utc), item["tick_id"]))
    return summaries


def shadow_summary(record):
    selected = record.get("selected") or {}
    plans = sorted(
        n for n in (to_int(v) for v in (selected.get("plan") or [])) if n is not None
    )
    build = to_int(selected.get("build"))
    builds = [] if build is None else [build]
    fixes = sorted(
        n for n in (to_int(v) for v in (selected.get("fix") or [])) if n is not None
    )
    skip_reasons = set()
    for item in record.get("skip_reasons") or []:
        if not isinstance(item, dict):
            continue
        skip_reasons.add(
            (
                str(item.get("kind") or ""),
                str(item.get("ref") or ""),
                str(item.get("reason") or ""),
            )
        )
    models = {}
    for key, value in (record.get("models") or {}).items():
        if not key.startswith(("plan:", "fix:")):
            continue
        if isinstance(value, dict):
            models[key] = str(value.get("tier_label") or "default")
    return {
        "workflow_id": str(record.get("workflow_id") or "unknown"),
        "timestamp": str(record.get("timestamp") or ""),
        "plans": plans,
        "builds": builds,
        "fixes": fixes,
        "skip_reasons": skip_reasons,
        "models": models,
        "candidates": record.get("candidates") or {},
    }


def align(shadows, ticks, mode):
    if mode == "hour":
        def buckets(items):
            out = OrderedDict()
            for item in items:
                out.setdefault(hour_key(item["timestamp"]), []).append(item)
            return out
        sb = buckets(shadows)
        tb = buckets(ticks)
        pairs = []
        extras_shadow = []
        extras_tick = []
        for key in sorted(set(sb) | set(tb)):
            s_items = sb.get(key, [])
            t_items = tb.get(key, [])
            for idx in range(min(len(s_items), len(t_items))):
                pairs.append((s_items[idx], t_items[idx]))
            extras_shadow.extend(s_items[len(t_items):])
            extras_tick.extend(t_items[len(s_items):])
        return pairs, extras_shadow, extras_tick
    shadows_sorted = sorted(
        shadows,
        key=lambda item: (parse_ts(item["timestamp"]) or datetime.datetime.min.replace(tzinfo=datetime.timezone.utc), item["workflow_id"]),
    )
    ticks_sorted = sorted(
        ticks,
        key=lambda item: (parse_ts(item["timestamp"]) or datetime.datetime.min.replace(tzinfo=datetime.timezone.utc), item["tick_id"]),
    )
    pairs = list(zip(shadows_sorted, ticks_sorted))
    extras_shadow = shadows_sorted[len(ticks_sorted):]
    extras_tick = ticks_sorted[len(shadows_sorted):]
    return pairs, extras_shadow, extras_tick


def compare_pair(shadow, tick):
    findings = []
    if shadow["plans"] != tick["plans"]:
        findings.append(
            f"plan selection: shadow={shadow['plans']} tick={tick['plans']}"
        )
    if shadow["builds"] != tick["builds"]:
        findings.append(
            f"build selection: shadow={shadow['builds']} tick={tick['builds']}"
        )
    if shadow["fixes"] != tick["fixes"]:
        findings.append(
            f"fix selection: shadow={shadow['fixes']} tick={tick['fixes']}"
        )
    if shadow["skip_reasons"] != tick["skip_reasons"]:
        only_shadow = sorted(shadow["skip_reasons"] - tick["skip_reasons"])
        only_tick = sorted(tick["skip_reasons"] - shadow["skip_reasons"])
        findings.append(
            "skip reasons: "
            f"only_shadow={only_shadow} only_tick={only_tick}"
        )
    tick_models = tick["models"]
    for key in sorted(tick_models):
        if shadow["models"].get(key) != tick_models[key]:
            findings.append(
                f"model tier {key}: shadow={shadow['models'].get(key)} tick={tick_models[key]}"
            )
    return findings


def main(argv):
    args = parse_args(argv)
    shadow_records = load_jsonl(args.shadow, "shadow log")
    tick_events = load_jsonl(args.tick_events, "tick event log")
    shadows = [shadow_summary(record) for record in shadow_records]
    ticks = tick_summaries(tick_events)
    pairs, extras_shadow, extras_tick = align(shadows, ticks, args.align)

    divergences = []
    for shadow, tick in pairs:
        findings = compare_pair(shadow, tick)
        if findings:
            divergences.append((shadow, tick, findings))
    for shadow in extras_shadow:
        divergences.append(
            (
                shadow,
                None,
                ["shadow record has no matching tick.sh dry-run tick"],
            )
        )
    for tick in extras_tick:
        divergences.append(
            (
                None,
                tick,
                ["tick.sh dry-run tick has no matching shadow record"],
            )
        )

    print("Shadow comparison report")
    print(f"Alignment: {args.align}")
    print(f"Shadow records: {len(shadows)}")
    print(f"Tick records: {len(ticks)}")
    print(f"Aligned pairs: {len(pairs)}")
    print(f"Divergences: {len(divergences)} (unexplained: {len(divergences)})")
    for index, (shadow, tick, findings) in enumerate(divergences, 1):
        workflow_id = shadow["workflow_id"] if shadow else "none"
        tick_id = tick["tick_id"] if tick else "none"
        print("")
        print(f"DIVERGENCE #{index} workflow_id={workflow_id} tick_id={tick_id}")
        for finding in findings:
            print(f"  - {finding}")
        if shadow:
            print(f"  shadow timestamp: {shadow['timestamp']}")
            print(f"  shadow candidates: {json.dumps(shadow['candidates'], sort_keys=True)}")
        if tick:
            print(f"  tick timestamp: {tick['timestamp']}")
    if divergences:
        print("")
        print("FAIL: unexplained divergence found")
        return 1
    print("PASS: no unexplained divergence")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
PY
