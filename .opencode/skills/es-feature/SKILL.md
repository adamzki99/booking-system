---
name: es-feature
description: "Add an event-sourced backend feature: command, event, projection, migration, HTTP handler and tests."
disable-model-invocation: true
---

The system records events; state is a projection. Add a feature by following
one canonical example file per step.

## 1. Command

Write the command and its validation as a pure function.

- Canonical example: `product/backend/internal/booking/commands.go`
- A command decides, validates and returns events. It never writes state.
- Validation errors are typed and returned to the HTTP layer.

## 2. Event

Define the event with an explicit name and a versioned payload.

- Canonical example: `product/backend/internal/booking/events.go`
- Name events `<domain>.<past-tense-verb>` (for example
  `booking.created`). Never rename or repurpose an existing event: add a new
  event or a new payload version.
- Payload fields are only added with a default for old events.
- Register the event type in `product/backend/internal/registry/registry.go`.

## 3. Projection

Fold the event into the read model.

- Canonical example: `product/backend/internal/booking/projection.go`
- The runner and checkpoints live in `product/backend/internal/projection/runner.go`
  and `product/backend/internal/projection/checkpoint_postgres.go`.
- Projections are idempotent: replaying the same event must not duplicate a row.
- **Never read the event stream from a query.** HTTP handlers read the
  projection only.

## 4. Read-model migration

Add a numbered migration for the projection table.

- Canonical example: `product/backend/migrations/0006_create_bookings.sql`
- Use `IF NOT EXISTS`; every migration file may rerun.
- See the `db-migration` skill for the full rules.

## 5. HTTP handler

Wire the command and the query.

- Canonical examples: `product/backend/internal/booking/http.go` and
  `product/backend/internal/server/server.go`
- Handlers decode, call the command service, and return typed errors. Queries
  read the projection.

## 6. Tests

- Command and handler: `product/backend/internal/booking/commands_test.go`
  and `product/backend/internal/booking/http_test.go`
- Integration: `product/backend/internal/booking/integration_test.go`
- Cover the happy path, a validation error, and replaying the projection.

## Verification checklist

- [ ] `go build ./...` and `go test ./...` pass in `product/backend`.
- [ ] The event is registered and an unknown event fails loudly.
- [ ] Replaying the projection twice produces the same read model.
- [ ] The migration reruns without error.
- [ ] No query handler reads the event store.
- [ ] Old events still project after the payload change.
