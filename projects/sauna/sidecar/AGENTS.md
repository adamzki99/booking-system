# AGENTS.md (sauna sidecar)

## Scope

Deployment-specific, stateless rules service for the sauna booking
deployment. It is called over REST by the generic backend.

## Package map

- `projects/sauna/sidecar/` - the Go service (see `go.mod` and `README.md`).
- `product/backend/internal/sidecar/client.go` - the only backend entry point.
- `product/backend/internal/sidecar/client_test.go` - the client contract.

## Golden path

1. Define the request/response in the sidecar handler and README.
2. Implement the rule with no persistent state.
3. Convert times at the boundary; answers use Europe/Stockholm.
4. Update the backend client and its contract tests in the same change.
5. Verify with the `sidecar-rule` skill checklist.

## Rules

- No database, files or in-memory state between requests.
- No deployment-specific logic in `product/`.
- Errors are typed; a timeout is never read as "allowed".
