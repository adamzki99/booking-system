#!/usr/bin/env bash
# Collector fixture for dev-ops/factory/otel-collector.yaml (issue #192).
#
# Feeds one factory JSONL line through the real filelog pipeline with a file
# exporter override, then asserts the exported record timestamp equals the
# fixture's. Requires docker; skipped with an explicit message when absent.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." >/dev/null && pwd)"
CONFIG="$ROOT/dev-ops/factory/otel-collector.yaml"
IMAGE="${OTELCOL_IMAGE:-otel/opentelemetry-collector-contrib:0.165.0}"

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  echo "SKIP: docker is not available"
  exit 0
fi

tmp="$(mktemp -d)"
container=""
cleanup() {
  [[ -n "$container" ]] && docker rm -f "$container" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

mkdir -p "$tmp/logs" "$tmp/out" "$tmp/storage"
chmod 777 "$tmp/out" "$tmp/storage"
fixture_ts="2026-01-02T03:04:05.678Z"
printf '{"ts":"%s","event":"tick_start","service.name":"factory-tick","deployment.environment":"dev"}\n' \
  "$fixture_ts" > "$tmp/logs/tick.jsonl"

cat > "$tmp/override.yaml" <<'EOF'
exporters:
  file/factory:
    path: /out/records.json
service:
  pipelines:
    logs:
      exporters: [file/factory]
EOF

container="$(docker run -d --rm --name "otelcol-fixture-$$" \
  -e FACTORY_LOG_DIR=/logs \
  -e FILE_STORAGE_DIR=/storage \
  -e FACTORY_OTLP_ENDPOINT=http://127.0.0.1:1 \
  -e HOST_NAME=test-host \
  -v "$CONFIG:/etc/otelcol/config.yaml:ro" \
  -v "$tmp/override.yaml:/etc/otelcol/override.yaml:ro" \
  -v "$tmp/logs:/logs:ro" \
  -v "$tmp/out:/out" \
  -v "$tmp/storage:/storage" \
  "$IMAGE" --config /etc/otelcol/config.yaml --config /etc/otelcol/override.yaml)"

for _ in $(seq 1 30); do
  [[ -s "$tmp/out/records.json" ]] && break
  sleep 1
done
if [[ ! -s "$tmp/out/records.json" ]]; then
  echo "FAIL: collector produced no record" >&2
  docker logs "$container" >&2 || true
  exit 1
fi

python3 - "$tmp/out/records.json" "$fixture_ts" <<'PY'
import datetime, json, sys
path, fixture = sys.argv[1:]
expected = int(datetime.datetime.fromisoformat(fixture.replace("Z", "+00:00")).timestamp() * 1_000_000_000)
found = []
text = open(path, encoding="utf-8").read()
decoder = json.JSONDecoder()
idx = 0
while idx < len(text):
    while idx < len(text) and text[idx].isspace():
        idx += 1
    if idx >= len(text):
        break
    doc, idx = decoder.raw_decode(text, idx)
    for rl in doc.get("resourceLogs") or []:
        for sl in rl.get("scopeLogs") or []:
            for record in sl.get("logRecords") or []:
                if record.get("timeUnixNano"):
                    found.append(int(record["timeUnixNano"]))
assert found, "no timestamped log records exported"
assert any(abs(value - expected) < 1_000_000 for value in found), (found, expected)
print("PASS: collector record timestamp matches the fixture")
PY
