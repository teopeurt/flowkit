# Native Rust durable runtime

Status: native crates are workspace crates at version **1.3.0** (`crates/flowkit-*`).
They are not published to crates.io yet; depend on them by path or Git. The local SQL,
memory and PostgreSQL stores are integration-tested; no hosted service is required.

This guide covers how to embed the native `flowkit.durable/v1` runtime in a Rust service.
For the cross-engine capability matrix and limits, see [Durable execution](./durable-execution.md).

## Crates

| Crate | Purpose |
| --- | --- |
| `flowkit-core` | Deterministic kernel: `FlowDefinition` transitions, canonical JSON, snapshot hashing |
| `flowkit-runtime` | Durable interpreter: `Runtime`, `ExecutionStore`, `MemoryStore`, `ActivityRegistry`, clocks, signals, waits, timers, leases, recovery |
| `flowkit-sqlite` | File-backed SQLite `ExecutionStore` (`SqliteStore::open`) |
| `flowkit-postgres` | PostgreSQL `ExecutionStore` (`PostgresStore::connect`) |

The workspace has runnable examples:

- `crates/flowkit-sqlite/examples/approval.rs`
- `crates/flowkit-postgres/examples/approval.rs`

## Add the dependency

```toml
[dependencies]
flowkit-runtime = { path = "path/to/flowkit/crates/flowkit-runtime" }
flowkit-sqlite = { path = "path/to/flowkit/crates/flowkit-sqlite" }
serde_json = "1"
```

Use `flowkit-postgres` instead of `flowkit-sqlite` for PostgreSQL, and optionally
`flowkit-core` if you evaluate kernel transitions directly.

## Quickstart (SQLite)

This is the full flow from `crates/flowkit-sqlite/examples/approval.rs`. It runs the portable
approval fixture (`test/conformance/fixtures/portable-approval.json`): a retrying `prepare.v1`
activity, a correlated `approval.received` wait, a durable sleep, then `publish.v1`.

```rust
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use flowkit_runtime::{
    ActivityCall, ActivityRegistry, DurableDefinition, ExecutionStore, Runtime, Status, SystemClock,
};
use flowkit_sqlite::SqliteStore;
use serde_json::{json, Value};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let store = SqliteStore::open("flowkit-approval.sqlite")?;

    let mut registry = ActivityRegistry::new("handlers-v1");
    registry.register("prepare.v1", |call: ActivityCall| {
        let request = call.input.get("request").cloned().unwrap_or(Value::Null);
        Ok(json!({ "prepared": request, "activityId": call.external_activity_id }))
    });
    registry.register("publish.v1", |call: ActivityCall| {
        // The external activity id is stable across retries; use it as an
        // idempotency key for downstream side effects.
        let prepared = call.input.get("prepared").cloned().unwrap_or(Value::Null);
        Ok(json!({ "published": prepared }))
    });

    let runtime = Runtime::new(store, Arc::new(SystemClock::new()), registry);
    let definition: DurableDefinition = serde_json::from_str(include_str!(
        "test/conformance/fixtures/portable-approval.json"
    ))?;

    let namespace = "default";
    let run_id = "approval-demo";
    runtime.start(definition, run_id, json!({ "request": "purchase-42" }), namespace)?;

    // 1. Claim the prepare task, run the handler, move to the approval wait.
    runtime.poll_and_execute_in(namespace, "default", "worker-1")?;

    // 2. Deliver the correlated approval for the `prepare:approval` wait.
    runtime.signal(
        namespace,
        run_id,
        "approval-1",
        "prepare:approval",
        "approval.received",
        run_id,
        json!({ "approved": true }),
    )?;

    // 3. After the 1000 ms cooldown timer is due, tick() advances it and
    //    queues the publish activity.
    thread::sleep(Duration::from_millis(1_100));
    for work in runtime.store.due_work(namespace, runtime.clock.now_ms())? {
        if work.kind != "activity" {
            runtime.tick(&work.key.namespace, &work.key.run_id)?;
        }
    }

    // 4. Run publish.v1; the terminal stage marks the run Completed.
    runtime.poll_and_execute_in(namespace, "default", "worker-1")?;

    let finished = runtime.query_in(namespace, run_id)?;
    assert_eq!(finished.status, Status::Completed);
    println!("{}", serde_json::to_string(&finished.terminal_output)?);
    Ok(())
}
```

Run the bundled example end to end:

```sh
cargo run -p flowkit-sqlite --example approval -- flowkit-approval.sqlite
```

The output is the terminal snapshot payload, for example
`{"published":{"activityId":"default:approval-demo:prepare:prepare:0","prepared":"purchase-42"}}`.

### What each call does

| Call | Effect |
| --- | --- |
| `Runtime::new(store, clock, registry)` | Wires a store, a `Clock` (`SystemClock` for wall time, `ManualClock` for tests) and a handler registry version |
| `runtime.start(definition, run_id, input, namespace)` | Validates the definition and input, pins the definition snapshot/hash and registry version, stores the run, and pumps to queue the first activity task |
| `poll_and_execute_in(namespace, queue, worker)` | Claims one due task for the queue (recovering expired leases), runs its handler, and commits the result/retry/failure plus queued follow-up work; returns `None` when there is no task |
| `signal(namespace, run_id, event_id, occurrence_id, event_type, correlation, payload)` | Delivers an event envelope with idempotent `event_id`. Early events are buffered in the run's signal inbox; matching events wake the wait and pump the next stage |
| `tick(namespace, run_id)` | Advances an expired wait (to `onExpiry`) or a due timer (to `next`), then pumps the next stage |
| `query_in(namespace, run_id)` | Reads the current `RunSnapshot` |
| `store.due_work(namespace, now)` | Lists due work for schedulers: activity tasks plus due waits (`kind = "wait"`) and timers (`kind = "timer"`) |

## Storage backends

### SQLite (file-backed)

```rust
use flowkit_sqlite::SqliteStore;

let store = SqliteStore::open("var/flowkit.sqlite")?;
```

`open` creates the file and applies the schema if needed. Connections enable foreign keys,
WAL journaling and a bounded `busy_timeout`; contention retries return `RuntimeError::Contention`.
Use one file per environment; every run is addressed by `(namespace, run_id)`.

### PostgreSQL

```rust
use flowkit_postgres::PostgresStore;

let store = PostgresStore::connect("postgres://user:password@host:5432/flowkit", "flowkit_app")?;
// In tests, drop the isolated schema when done:
// store.drop_schema()?;
```

`connect(url, schema)` creates the named schema (validated identifier) and its tables with
`CREATE ... IF NOT EXISTS`, so it is idempotent on restart. Migrations are applied forward only;
see [Durable execution](./durable-execution.md#migrations-rollback-and-recovery). Run one schema per
environment or test instead of sharing the `public` schema between unrelated apps.

Run the PostgreSQL example against a disposable database:

```sh
FLOWKIT_DATABASE_URL=postgres://postgres:postgres@localhost:5432/flowkit_test \
  cargo run -p flowkit-postgres --example approval
```

### Memory (tests)

`MemoryStore::default()` is available from `flowkit-runtime` for unit tests. It implements the
same `ExecutionStore` contract and is cloned/shared behind an `Arc<Mutex<_>>`; it is not durable
across processes. The shared contract suite lives in
`crates/flowkit-runtime/tests/shared/sql_contract.rs` and runs against all three stores.

## Running workers

`Runtime` is cheap to clone and does not hold store locks while a handler runs, so several
`poll_and_execute_in` workers (threads or processes) can share a store. A minimal worker loop:

```rust
use std::thread;
use std::time::Duration;
use flowkit_runtime::{ExecutionStore, RuntimeError};

fn worker_loop<S: flowkit_runtime::ExecutionStore>(
    runtime: &flowkit_runtime::Runtime<S>,
    namespace: &str,
) -> Result<(), RuntimeError> {
    // Recover runs left at an operation boundary by a previous crash.
    runtime.recover_in(namespace)?;
    loop {
        if runtime
            .poll_and_execute_in(namespace, "default", "worker-1")?
            .is_some()
        {
            continue;
        }
        for work in runtime
            .store
            .due_work(namespace, runtime.clock.now_ms())?
        {
            if work.kind != "activity" {
                runtime.tick(&work.key.namespace, &work.key.run_id)?;
            }
        }
        thread::sleep(Duration::from_millis(250));
    }
}
```

Notes:

- **Queues:** `pump_in` currently queues every activity on the `default` queue. The store/`Task`
  API accepts a queue name, and `poll_and_execute_in` filters by it, but durable definitions do
  not yet expose a per-activity queue field.
- **Leases:** claimed tasks carry a lease (`runtime.lease_ms`, default 30,000 ms). A worker that
  crashes loses the lease; the next claim recovers the expired lease, increments `attempt`, and
  reruns the handler. A stale worker's late completion is rejected with
  `RuntimeError::LeaseLost`, and a handler is not invoked if the run was cancelled/terminated or
  the activity is no longer active when its task is claimed.
- **Handler registry pinning:** a run pins its `ActivityRegistry` version at `start`. A worker
  built with a different registry version fails with `RuntimeError::HandlerRegistryMismatch`
  before any handler I/O. Keep the pinned version available during rolling deploys or fail
  closed.
- **`poll_and_execute` / `poll_and_execute_on`:** convenience wrappers that target the `test`
  namespace; prefer `poll_and_execute_in` in application code.
- **Recovery:** `Runtime::recover_in(namespace)` scans `list_running(namespace)` and re-pumps
  runs left `Running` at an operation boundary with no queued task, wait or timer (for example a
  crash between a durable commit and its follow-up pump). It is safe to call while handlers are
  active; pending activity occurrences are left untouched.

## Activities, retries and timeouts

- A handler is `Fn(ActivityCall) -> Result<Value, ActivityError> + Send + Sync`, registered by
  name and registry version: `registry.register("prepare.v1", handler)`.
- `ActivityCall { external_activity_id, input }`: `input` is the resolved binding map; `input` is
  omitted from the definition means `{}`. `external_activity_id` is stable for an occurrence
  across attempts (`namespace:runId:occurrenceId`, e.g. `default:approval-demo:prepare:prepare:0`).
  Use it as the downstream idempotency key because activities are at-least-once:
  a crash after the external effect and before the commit causes a retry.
- `ActivityError::Failed { message, retryable }`: retryable failures follow the activity's `retry`
  policy (`maxAttempts`, `backoffMs`, `maxBackoffMs`, optional `multiplier`); non-retryable
  failures fail the run immediately.
- `ActivityError::Timeout(message)` records `ACTIVITY_TIMEOUT`; `timeoutMs` is enforced against
  the injected `Clock` around the handler call (a synchronous handler that blocks past the
  deadline is classified as timed out when it returns; there is no preemptive interruption).
- `ActivityError::ReconciliationRequired(message)` marks `reconciliation_required` on a failed
  run for operator follow-up (for example an uncertain external effect).
- Exhausted retries record `RETRY_EXHAUSTED` with the original cause; successful completion
  reuses the stored result and keeps the occurrence identity stable.
- Inputs, event envelopes and activity-result records are size-checked against `RuntimeLimits`
  (1 MiB defaults, configurable on `runtime.limits`). Handler return values must be canonical
  JSON values.

## Signals, waits and timers

`signal(namespace, run_id, event_id, occurrence_id, event_type, correlation, payload)`:

- `event_id` is the idempotency key. Replaying the same event returns the original outcome; the
  same id with different content fails.
- `occurrence_id` names the wait occurrence: the first visit to a `waitForEvent` in stage `s`
  with id `op` is `s:op` (for the portable fixture: `prepare:approval`); a loop revisit is
  `s:op:1`, `s:op:2`, and so on, matching the occurrence counters stored on the run.
- `correlation` must equal the wait's resolved `correlation` binding (the portable fixture binds
  `$.run.runId`, so pass the run id).
- An event arriving before its wait exists is buffered in `signal_inbox` and applied when the
  wait opens. An event arriving after the deadline or after a terminal state is rejected with an
  error and never reopens the run. At the exact deadline the wait expires (`WAIT_EXPIRED`) and
  the event is not applied.
- `received_at`/deadline comparisons use the runtime's `Clock`; with `SystemClock` they use the
  process wall clock.
- The returned snapshot from `signal` is the event transition commit; call `query_in` for the
  settled run state after pumping.

Timers (`sleep`, `sleepUntil`) and awaited waits (`waitForEvent`) are not pushed by background
threads; drivers call `tick` when `store.due_work(namespace, now)` reports a due `wait`/`timer`.
A run becomes `Waiting` while an active wait or timer is pending. A reopened runtime after
restart reads the same persisted deadlines.

## Queries, kernel updates, cancellation and cleanup

- `query_in(namespace, run_id)` returns the `RunSnapshot`: `status`, `stage`, `operation_index`,
  `revision`, `activities` (`occurrence_id`, `attempt`, `result`, `last_error`), `wait`, `timer`,
  `history` (append-only), `projections`, `terminal_output`, `reconciliation_required`,
  `signal_inbox`, and the pinned `pin` (`definition_id`, `version`, `definition_hash`, registry
  version, definition snapshot).
- **Kernel updates:** pin a `FlowDefinition` with
  `start_with_kernel(durable_definition, run_id, input, namespace, kernel_definition)`, then call
  `runtime.update(KernelUpdateRequest { key, operation_id, expected_revision, definition,
  command, subject, trusted_facts, trusted_actor, guards, policies })`. Updates are applied by
  the deterministic kernel, recorded in history/projections, CAS-checked on `expected_revision`,
  and idempotent by `operation_id`.
- `cancel(namespace, run_id)` and `terminate(namespace, run_id)` commit an immediate terminal
  fencing state (`Cancelled` / `Terminated`; `terminate` sets `reconciliation_required` when
  work is still outstanding). They are not cooperative interruption: a handler already running
  may still finish its external I/O, and its completion cannot advance the run.
- **Cleanup/retention:** `runtime.store.cleanup(now)` (trait `ExecutionStore` in scope) deletes
  terminal runs older than 30 days together with their operations, snapshots and tasks. Call it
  from a periodic maintenance task. Dedupe/signal receipts live in the run snapshot and are
  removed with the run.
- **Versioning/pinning:** `runtime.start` validates the definition before creating the run
  (stable IDs, required capabilities, retry bounds, binding refs, stage targets, input size)
  and pins `definition_hash`. Every pump and claim verifies the stored snapshot hash against
  the pin before handler I/O; a tampered or outdated snapshot fails with
  `RuntimeError::PinMismatch`.

## Binding references

The native runtime resolves these binding refs in `input`, `correlation`, and `until`:

| Reference | Resolves to |
| --- | --- |
| `$.input.<field>...` | Nested fields of the run input |
| `$.run.runId`, `$.run.workflowId`, `$.run.definitionId`, `$.run.definitionVersion`, `$.run.namespace` | Pinned run metadata |
| `$.activities.<activityId>.result` | The latest occurrence result for a declared activity |

Any other root (`$.events.*`, `$.run.attemptCount`) or an undeclared activity id is rejected by
validation before a run is created. A binding literal is an object with a single string `ref`
field; other JSON values (including objects/arrays) are copied into activity input as literals.

## Errors and statuses

`RuntimeError` separates validation/storage failures from execution outcomes: `InvalidDefinition`,
`InvalidBinding`, `LimitExceeded`, `PinMismatch`, `HandlerRegistryMismatch`, `LeaseLost`,
`Conflict { expected, actual }`, `DuplicateOperationConflict`, `DuplicateEventConflict`,
`WrongEvent`, `DeadlineExpired`, `Unsupported`, `ActivityFailed`, `RetryExhausted`,
`CrossRunEnqueue`, `UnauthorizedUpdate`, `Contention`, `Storage`, `NotFound`.

`Status`: `Running`, `Waiting`, `Completed`, `Failed`, `Cancelling`, `Cancelled`, `Terminated`.

## Verify the native runtime

```sh
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --locked -- -D warnings
cargo test --locked --workspace                      # memory, SQLite and runtime unit tests
FLOWKIT_TEST_POSTGRES_URL=postgres://postgres:postgres@localhost:5432/flowkit_test \
  cargo test --locked --workspace                    # also runs the PostgreSQL store contract
```

The workspace CI job runs the same commands against a `postgres:16` service. See
[Testing and operations](./testing-and-operations.md) and
[Durable execution](./durable-execution.md) for the shared cross-engine conformance suite,
limits, and known limitations.
