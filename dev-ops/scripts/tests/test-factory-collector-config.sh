#!/usr/bin/env bash
# Factory events reach the existing collector with the right timestamp (#211).
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." >/dev/null && pwd)"
CONFIG="$ROOT/dev-ops/factory/monitoring/otel-collector/config.yaml"
COMPOSE="$ROOT/dev-ops/factory/monitoring/docker-compose.yml"
OLD_SHIPPER="$ROOT/dev-ops/factory/otel-collector.yaml"
IMAGE="${OTELCOL_IMAGE:-otel/opentelemetry-collector-contrib:0.165.0}"
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); }
fail() { echo "FAIL: $*" >&2; FAIL=$((FAIL + 1)); }

[[ ! -e "$OLD_SHIPPER" ]] && pass "old remote shipper config removed" || fail "dev-ops/factory/otel-collector.yaml still exists"
grep -q 'FACTORY_LOG_DIR' "$COMPOSE" && pass "factory log dir is configurable" || fail "compose does not read FACTORY_LOG_DIR"
grep -q ':/var/log/factory:ro' "$COMPOSE" && pass "factory log dir is mounted read-only" || fail "factory log dir mount missing"
grep -q 'storage: file_storage' "$CONFIG" && pass "receiver stores offsets" || fail "receiver has no file_storage"
grep -q 'start_at: beginning' "$CONFIG" && pass "receiver backfills" || fail "receiver does not backfill"
grep -q 'layout: "2006-01-02T15:04:05.000Z07:00"' "$CONFIG" && pass "receiver uses the millisecond gotime layout" || fail "gotime layout missing"

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  echo "SKIP: docker is not available (collector fixture)"
else
  tmp="$(mktemp -d)"
  container=""
  cleanup() {
    [[ -n "$container" ]] && docker rm -f "$container" >/dev/null 2>&1 || true
    rm -rf "$tmp"
  }
  trap cleanup EXIT
  mkdir -p "$tmp/logs" "$tmp/out" "$tmp/storage"
  chmod 777 "$tmp/out" "$tmp/storage"
  fixture_ts="2026-01-02T11:00:55.123Z"
  printf '{"ts":"%s","event":"tick_start","service.name":"factory-tick","deployment.environment":"dev"}\n' \
    "$fixture_ts" > "$tmp/logs/tick.jsonl"
  cat > "$tmp/override.yaml" <<'EOF'
exporters:
  file/factory:
    path: /out/records.json
service:
  pipelines:
    logs/factory:
      exporters: [file/factory]
    logs/otlp:
      exporters: [file/factory]
    traces/otlp:
      exporters: [file/factory]
EOF
  container="$(docker run -d --name "factory-collector-$$" \
    -e FACTORY_LOG_DIR=/logs -e HOST_NAME=test-host \
    -e CLICKHOUSE_ENDPOINT=tcp://127.0.0.1:9000 -e CLICKHOUSE_COLLECTOR_PASSWORD=test \
    -e LANGFUSE_OTLP_ENDPOINT=http://127.0.0.1:1 \
    -e LANGFUSE_OTLP_AUTH_HEADER='Basic ZGlzYWJsZWQ6ZGlzYWJsZWQ=' \
    -v "$CONFIG:/etc/otelcol/config.yaml:ro" \
    -v "$tmp/override.yaml:/etc/otelcol/override.yaml:ro" \
    -v "$tmp/logs:/logs:ro" -v "$tmp/out:/out" \
    -v "$tmp/storage:/var/lib/otelcol/file_storage" \
    "$IMAGE" --config /etc/otelcol/config.yaml --config /etc/otelcol/override.yaml)"
  for _ in $(seq 1 60); do
    [[ -s "$tmp/out/records.json" ]] && break
    sleep 1
  done
  if [[ ! -s "$tmp/out/records.json" ]]; then
    fail "collector produced no record"
    docker inspect --format 'status={{.State.Status}} exit={{.State.ExitCode}}' "$container" >&2 || true
    docker logs "$container" >&2 || true
  else
    python3 - "$tmp/out/records.json" "$fixture_ts" <<'PY' && pass "collector timestamp equals the fixture" || fail "collector timestamp mismatch"
import datetime, json, sys
path, fixture = sys.argv[1:]
expected = int(datetime.datetime.fromisoformat(fixture.replace("Z", "+00:00")).timestamp() * 1_000_000_000)
text = open(path, encoding="utf-8").read()
decoder = json.JSONDecoder(); idx = 0; found = []
while idx < len(text):
    while idx < len(text) and text[idx].isspace(): idx += 1
    if idx >= len(text): break
    doc, idx = decoder.raw_decode(text, idx)
    for rl in doc.get("resourceLogs") or []:
        resource = {a["key"]: list((a.get("value") or {}).values())[0]
                    for a in (rl.get("resource") or {}).get("attributes") or []}
        assert resource.get("deployment.environment") == "dev", resource
        assert resource.get("host.name") == "test-host", resource
        for sl in rl.get("scopeLogs") or []:
            for record in sl.get("logRecords") or []:
                if record.get("timeUnixNano"):
                    found.append(int(record["timeUnixNano"]))
assert found, "no timestamped records"
assert any(abs(value - expected) < 1_000_000 for value in found), (found, expected)
PY
  fi
fi

echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
