# Durable execution

Status: version 1.3.0 includes the native Rust crates (`crates/flowkit-*`, unpublished workspace
crates) and the private, unreleased Cloudflare adapter package. This document describes the public
contract and the evidence currently available; it does not claim a hosted Cloudflare verification or
a published Cloudflare package. See [Native Rust durable runtime](./durable-execution-rust.md) for
the Rust API guide and runnable examples.

## Capability matrix

| Capability | Native PostgreSQL | Native SQLite | Cloudflare Workflows (local adapter) | Existing Temporal |
| --- | --- | --- | --- | --- |
| Durable activities and bounded retries | Supported | Supported | Supported by local Miniflare tests | Existing adapter behavior |
| Events, correlated waits, and timers | Supported | Supported | Supported by local Miniflare tests | Existing adapter behavior |
| Successful output reuse and stable activity identity | Supported | Supported | Tested locally | Existing adapter behavior |
| Queries, synchronous updates, task queues, lease fencing | Supported by native runtime/store contract (single default task queue) | Supported by native runtime/store contract (single default task queue) | Not guaranteed; rejected when requested | Adapter-specific; not portable by assumption |
| Strict event-versus-deadline ordering | Native contract | Native contract | Not guaranteed as a hosted parity claim | Adapter-specific |
| Hosted provider verification | Not applicable | Not applicable | Not performed; no hosted verification | A Temporal server run is not part of this phase-7 gate |

Capability negotiation happens before a run is created. A backend must reject an unsupported capability;
it must not silently downgrade the definition.

## Exact API examples

The portable definition is a plain exported object. The following example uses the actual public core
symbols and the actual Cloudflare adapter factory:

```ts
/// <reference types="@cloudflare/workers-types" />

import {
  DURABLE_DEFINITION_FORMAT,
  PORTABLE_DURABLE_CAPABILITIES,
  validateDurableDefinition,
  type DurableDefinition,
} from '@teopeurt/flowkit-core';
import {
  createCloudflareWorkflowEntrypoint,
  type CloudflareActivityHandler,
} from '@teopeurt/flowkit-cloudflare';
import { WorkflowEntrypoint } from 'cloudflare:workers';

class ApprovalWorkflowBase extends WorkflowEntrypoint {}

const definition: DurableDefinition = {
  format: DURABLE_DEFINITION_FORMAT,
  workflowId: 'approval',
  definitionId: 'approval-v1',
  version: 1,
  initialStage: 'prepare',
  capabilities: [...PORTABLE_DURABLE_CAPABILITIES],
  stages: {
    prepare: {
      operations: [{
        kind: 'activity', id: 'prepare', handler: 'prepare.v1',
        input: { request: { ref: '$.input.request' } },
        retry: { maxAttempts: 2, backoffMs: 100, maxBackoffMs: 1000 },
        timeoutMs: 5000, next: 'approval',
      }],
    },
    approval: {
      operations: [{
        kind: 'waitForEvent', id: 'approval', eventType: 'approval.received',
        correlation: { ref: '$.run.runId' }, deadlineMs: 60_000,
        onSuccess: 'publish', onExpiry: 'expired',
      }],
    },
    publish: {
      operations: [{
        kind: 'activity', id: 'publish', handler: 'publish.v1',
        input: { prepared: { ref: '$.activities.prepare.result' } },
        retry: { maxAttempts: 1, backoffMs: 0, maxBackoffMs: 0 },
        timeoutMs: 5000, next: 'done',
      }],
    },
    done: { terminal: true },
    expired: { terminal: true },
  },
};

const checked = validateDurableDefinition(definition);
if (!checked.ok) throw new Error(`${checked.code}: ${checked.message}`);

const handlers: Record<string, CloudflareActivityHandler> = {
  'prepare.v1': async ({ request }) => ({ prepared: request }),
  'publish.v1': async ({ prepared }) => ({ published: prepared }),
};

export const ApprovalWorkflow = createCloudflareWorkflowEntrypoint(ApprovalWorkflowBase, {
  definition: checked.definition,
  handlerRegistryVersion: 'handlers-v1',
  handlers,
});
```

The handler registry, definition hash, definition version, and run identity are pinned at start. An
activity retry keeps its logical activity ID; an attempt number changes. External effects still need
downstream idempotency or reconciliation because a crash can occur after an effect and before commit.

### Native Rust runtime

```rust
use std::sync::Arc;

use flowkit_runtime::{ActivityRegistry, DurableDefinition, Runtime, SystemClock};
use flowkit_sqlite::SqliteStore;
use serde_json::json;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let store = SqliteStore::open("flowkit.sqlite")?;
    let mut registry = ActivityRegistry::new("handlers-v1");
    registry.register("prepare.v1", |call| Ok(json!({ "prepared": call.input["request"] })));
    registry.register("publish.v1", |call| Ok(json!({ "published": call.input["prepared"] })));

    let runtime = Runtime::new(store, Arc::new(SystemClock::new()), registry);
    let definition: DurableDefinition = serde_json::from_str(include_str!(
        "test/conformance/fixtures/portable-approval.json"
    ))?;

    runtime.start(
        definition,
        "approval-run",
        json!({ "request": "purchase-42" }),
        "default",
    )?;
    runtime.poll_and_execute_in("default", "default", "worker-1")?;
    runtime.signal(
        "default",
        "approval-run",
        "event-1",
        "prepare:approval",
        "approval.received",
        "approval-run",
        json!({ "approved": true }),
    )?;
    // After the cooldown timer is due, tick the run and poll the publish task.
    Ok(())
}
```

See [Native Rust durable runtime](./durable-execution-rust.md) for the complete walkthrough,
storage backends (SQLite, PostgreSQL, memory), worker loops, signals, timers, recovery and API
reference.

## Testing and CI

Run the public package gates locally:

```sh
mise exec -- bun run publish:shape
mise exec -- bun run version:check
mise exec -- bun run build
mise exec -- bun run typecheck
mise exec -- bun run pack:check
bun test test/conformance
bun test packages/cloudflare/test
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --locked -- -D warnings
FLOWKIT_TEST_POSTGRES_URL=postgres://postgres:postgres@localhost:5432/flowkit_test cargo test --workspace --locked
```

CI uses a real `postgres:16` service and fails if `FLOWKIT_TEST_POSTGRES_URL` is absent. The Rust
workspace command includes the PostgreSQL and SQLite `store_contract` and `cross_store` tests. The
Cloudflare job runs the local Miniflare emulator. No job treats a skipped suite as success, and no
local emulator result is presented as hosted-provider verification.

## Migrations, rollback, and recovery

Select PostgreSQL or SQLite once per run. There is no live store migration. Apply forward migrations
to a disposable or quiesced target, run the store contract against it, and keep the old schema until
all active runs and the documented retention window have drained. Rollback means restoring the prior
application and compatible schema, not destructively downgrading a live store.

Keep the pinned definition snapshot and handler versions for every active run. After an interruption,
resume the pinned handler or fail closed if it is unavailable; never substitute the newest handler and
never replay a completed preparation merely because a worker restarted. A stale lease, duplicate
completion, or late event after the wait has resolved is rejected with an error without advancing the
run; an event that arrives before its wait exists is buffered in the run's signal inbox and applied
only when the wait opens with a matching occurrence, type, and correlation. A crash after an
external effect is an uncertain effect: reconcile with the stable activity/idempotency key before
retrying or mark it for operator resolution. Termination fences work but does not reverse an external
effect; an in-flight handler may still finish its I/O at least once. Cancellation and termination are
immediate fencing states, not cooperative interruption of running handlers.

After a process crash a run may be left `Running` at an operation boundary with no queued task, wait,
or timer. Call `Runtime::recover_in(namespace)` (backed by `ExecutionStore::list_running`) once per
namespace; it re-pumps the committed state of such runs, schedules the next task, re-creates a wait or
timer from the current clock, or finishes a terminal stage. Re-pumping is safe alongside active
handlers because a pending activity occurrence is left untouched.

## Known limitations of the local engines

- Native binding refs support `$.input.*`, `$.run.{runId,workflowId,definitionId,definitionVersion,namespace}`,
  and `$.activities.<declared activity>.result` (deterministically selecting the latest occurrence).
  `$.events.*` and `$.run.attemptCount` refs are rejected at validation before any run is created.
- Native tasks are queued on the single `default` queue; the store API accepts a queue name, but
  definitions cannot route an activity to another queue.
- The Cloudflare local adapter waits on provider-level event types and checks correlation and event
  IDs after delivery; the durable event envelope has no wait-occurrence identifier, so a definition
  that loops back to a wait for the same event type is not occurrence-qualified on that adapter.
  It rejects same-stage self-loops at preflight and approximates retry backoff using the provider's
  constant/exponential mode without an exact `maxBackoffMs` or custom multiplier cap.
- Rust `RuntimeLimits` enforces input, event envelope, and activity-result record sizes, but the
  native stores keep terminal runs for 30 days (the portable profile's three-day window is a
  minimum guarantee for targets that cannot retain longer).
- Lease-expiry reclaim after a crash increments the task attempt and lets the pinned handler run
  again at least once (stable activity ID enables deduplication downstream); `maxAttempts` bounds
  retryable handler failures, not repeated process crashes.

## Limits and honest gaps

Portable definitions use these frozen conservative limits: 1 MiB each for complete input, event,
command, checkpoint, and activity-result envelopes; three days for deduplication records and terminal
run retention. Cloudflare free and paid profiles currently expose three and seven day defaults,
respectively, with a maximum of three and thirty days for explicit retention requests. Provider limits
can be lower and must be configured explicitly rather than exceeded or silently truncated.

The portable profile guarantees activities, retries, events, waits, timers, basic status, and terminal
output. Native adds queries, updates, task queues, lease fencing, and lifecycle controls. Cloudflare's
local adapter rejects unsupported requirements before run creation, but hosted ordering, retention,
checkpoint ceilings, billing-plan behavior, and production recovery have not been independently
verified. The adapter therefore remains private and unreleased. Temporal compatibility remains a
separate regression surface; a local test is not a Temporal-server certification.