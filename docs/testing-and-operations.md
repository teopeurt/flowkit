# Testing and Operations

Fast validation requires only Bun:

```bash
bun run --cwd packages/flowkit-demo typecheck
bun run --cwd packages/flowkit-demo test
bun run --cwd packages/flowkit-demo build
```

The real stack is disposable and uses PostgreSQL on `5441`, the API on `3011`, the internal
workflow runtime on `7233`, and Mailpit on `8025`. Start it with
`bun run --cwd packages/flowkit-demo stack:up` only after the disposable migration/seed operation
has been explicitly approved. Stop with `stack:down`.

With the healthy stack already running, the browser proof is:

```bash
bun run --cwd packages/flowkit-demo test:browser
```

The suite is intentionally black-box: it signs in through the development-only selector, creates
and submits a five-day request, has the assigned manager claim then approve/reject it, verifies the
final Flowkit flow state and immutable timeline, waits for a durable inbox entry and worker
heartbeats, and queries Mailpit for an approval email. It never invokes a runtime-engine endpoint
or applies migrations. Use `FLOWKIT_DEMO_URL` and `FLOWKIT_DEMO_MAILPIT_URL` for overridden host
ports.

All three specs passed against the live stack on July 30, 2026, and passed again immediately
afterwards without a database reset. Getting there required fixing four defects the Bun suites
could not see, because each only appears once a real runtime and a real database are involved:

- the command side sent an anonymous workflow value as the workflow type, so no flow could start;
  the registered export name is now sent instead
- the workflow module read configuration at import time, which throws in the deterministic sandbox
  where `process` does not exist
- an interpreter operation id is unique only within its flow, so the globally unique operation keys
  collided and only the first flow ever could auto-route; ids are now qualified by flow
- `jsonb` columns were written as `JSON.stringify(...)::jsonb`, which stores a JSON *string*, so
  every `->`/`->>` read of them silently returned null — this broke transition dedupe and the
  delivery list; `src/db/jsonb.ts` now binds real `jsonb`

The Compose `api` service also had no `TEMPORAL_ADDRESS`, so it resolved the runtime as `localhost`
inside its container.

Tests must not call external identity, business, or email services. Time-skipping semantics are
represented by deterministic tests; Docker black-box testing is an operational gate and is not
run automatically by the unit suite. Never upload cookies, credentials, SMTP bodies, or database
dumps as CI artifacts — Playwright traces hold session cookies and are gitignored for that reason.

## Durable execution operations

Record `workflow_id`, `run_id`, definition ID and version, definition hash, handler registry version,
last transition, revision, wait reason/deadline, attempt number, retry classification, and terminal
outcome in structured operational logs. These fields support replay and incident correlation without
requiring workflow payloads. Metrics should distinguish running, waiting, retrying, completed, failed,
cancelled, and terminated runs, plus stale-lease rejections, duplicate operations, late events,
contention, retry exhaustion, and uncertain external effects. Alert on age of the oldest waiting run,
recovery backlog, and missing handler versions.

Redact input, event, command, checkpoint, activity-result, authorization, cookie, token, SMTP, and
database fields by default. Log byte counts, hashes, stable identifiers, and error classes rather than
payload contents. Do not put secrets or full payloads into traces, CI artifacts, crash reports, or
provider metadata. If an operator needs a payload for reconciliation, retrieve it through an audited,
access-controlled path and record only the access event.

Migrations are forward-only for live stores. Quiesce or isolate the target, take a verified backup,
apply the forward migration, run the PostgreSQL or SQLite store contract against the migrated schema,
and retain the old schema until active runs and the retention window have drained. Rollback restores
the prior compatible application and schema from the verified backup; it does not destructively
downgrade a live store or replace the pinned handler for an in-flight run. On restart, resume the
pinned handler version or fail closed. Reconcile any effect that may have happened before a crash
using the stable activity/idempotency key before retrying. Fencing a stale claim prevents a second
logical completion but cannot undo an external effect.
