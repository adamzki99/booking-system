---
name: db-migration
description: "Add an idempotent Postgres migration without mutating the event store."
disable-model-invocation: true
---

Migrations are numbered SQL files embedded by
`product/backend/migrations/migrations.go`.

## Rules

1. Add the next number: `product/backend/migrations/NNNN_short_name.sql`
   (canonical example: `product/backend/migrations/0010_create_notification_outbox.sql`).
2. **Every file reruns**, so DDL is idempotent: `CREATE TABLE IF NOT EXISTS`,
   `CREATE INDEX IF NOT EXISTS`, `ALTER TABLE ... ADD COLUMN IF NOT EXISTS`.
   Guard constraints and types with a `DO $$` block when Postgres has no
   `IF NOT EXISTS` form.
3. The `events` table is append-only: **no `UPDATE` or `DELETE` on `events`**
   in a migration (or anywhere else).
4. Projection tables may be rebuilt from events, so prefer a new table and a
   backfill projection over destructive edits.
5. Do not edit an applied migration; add a new one.
6. Canonical checkpoint example: `product/backend/migrations/0002_create_projection_checkpoints.sql`.

## How to test

- Apply the migration twice against a throwaway Postgres:
  `go test ./... -run Integration` in `product/backend` with the test database
  configured (`product/backend/migrations/migrations.go` is the entry point).
- Confirm the second run is a no-op and the projection still rebuilds.
- For a new read model, replay events and compare the row count.

## Verification checklist

- [ ] The file uses `IF NOT EXISTS` for every object it creates.
- [ ] The file contains no `UPDATE events` or `DELETE FROM events`.
- [ ] Running the migration twice succeeds.
- [ ] `product/backend/migrations/migrations.go` embeds the new file.
- [ ] Backend integration tests pass.
