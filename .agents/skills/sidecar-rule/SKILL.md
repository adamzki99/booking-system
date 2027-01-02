---
name: sidecar-rule
description: "Put deployment-specific rules in the stateless sidecar behind a REST contract."
disable-model-invocation: true
---

The product is generic; deployment rules live in the sidecar and are reached
over REST. The backend never imports the sidecar's code.

## Where

- Sidecar: `projects/sauna/sidecar/` (see `projects/sauna/sidecar/README.md`)
- Backend client: `product/backend/internal/sidecar/client.go`
- Client contract tests: `product/backend/internal/sidecar/client_test.go`

## Rules

1. Define the REST request and response in the sidecar README or handler, then
   implement both sides in the same change.
2. The sidecar is stateless: no database, no files, no memory between calls.
   All state belongs to the backend.
3. Times and dates are `Europe/Stockholm` in the sidecar's answers; convert
   at the boundary and keep storage in UTC.
4. The backend treats sidecar errors as typed failures: a timeout or non-2xx
   must not be read as "allowed".
5. Contract tests cover both sides: a fixture request produces the same
   response shape the backend client parses.
6. Never put deployment-specific rules into `product/`.

## Verification checklist

- [ ] The sidecar handler and the backend client agree on the payload.
- [ ] The sidecar keeps no state between requests.
- [ ] Timezone conversion is tested around a DST boundary.
- [ ] Client tests cover a non-2xx response and a timeout.
- [ ] `go test ./...` passes in `projects/sauna/sidecar` and `product/backend`.
