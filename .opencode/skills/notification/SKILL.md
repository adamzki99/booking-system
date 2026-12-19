---
name: notification
description: "Enqueue notifications through the outbox and let the worker retry them."
disable-model-invocation: true
---

Notifications are written to the outbox in the same transaction as the
projection change, then delivered by the worker.

## Where

- Outbox: `product/backend/internal/notification/outbox.go`
- Worker: `product/backend/internal/notification/worker.go`
- Postgres store: `product/backend/internal/notification/postgres.go`
- Table: `product/backend/migrations/0010_create_notification_outbox.sql`
- Tests: `product/backend/internal/notification/worker_test.go` and
  `product/backend/internal/notification/postgres_integration_test.go`

## Rules

1. Enqueue with the outbox, never send directly from an HTTP handler or a
   projection.
2. The enqueue is part of the same transaction as the state change it reports.
3. The worker owns delivery and retries: keep attempts, exponential backoff
   (`DefaultMaxAttempts`, `DefaultBaseDelay`, `DefaultMaxDelay` in `worker.go`)
   and a terminal failed state.
4. Delivery is at-least-once: make the handler idempotent with a stable key.
5. Do not log secrets or personal data from the payload.

## Verification checklist

- [ ] The outbox row is committed with the projection change.
- [ ] Retries back off and stop at the maximum attempt count.
- [ ] A duplicate delivery does not produce a duplicate notification.
- [ ] Worker and Postgres integration tests pass.
