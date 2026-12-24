//! End-to-end SQLite example for the native Rust runtime.
//!
//! Run with:
//! `cargo run -p flowkit-sqlite --example approval -- flowkit-approval.sqlite`

use std::sync::Arc;
use std::thread;
use std::time::Duration;

use flowkit_runtime::{
    ActivityCall, ActivityRegistry, DurableDefinition, ExecutionStore, Runtime, Status, SystemClock,
};
use flowkit_sqlite::SqliteStore;
use serde_json::{json, Value};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let database = std::env::args()
        .nth(1)
        .unwrap_or_else(|| "flowkit-approval.sqlite".into());
    let store = SqliteStore::open(&database)?;

    let mut registry = ActivityRegistry::new("handlers-v1");
    registry.register("prepare.v1", |call: ActivityCall| {
        let request = call.input.get("request").cloned().unwrap_or(Value::Null);
        Ok(json!({ "prepared": request, "activityId": call.external_activity_id }))
    });
    registry.register("publish.v1", |call: ActivityCall| {
        // The external activity id is stable across retries; pass it to the
        // downstream system as an idempotency key.
        let prepared = call.input.get("prepared").cloned().unwrap_or(Value::Null);
        Ok(json!({ "published": prepared }))
    });

    let runtime = Runtime::new(store, Arc::new(SystemClock::new()), registry);
    let definition: DurableDefinition = serde_json::from_str(include_str!(
        "../../../test/conformance/fixtures/portable-approval.json"
    ))?;

    let namespace = "default";
    let run_id = "approval-demo";
    runtime.start(
        definition,
        run_id,
        json!({ "request": "purchase-42" }),
        namespace,
    )?;

    // 1. A worker claims the prepare task, runs the handler and moves the run
    //    to the approval wait.
    runtime.poll_and_execute_in(namespace, "default", "worker-1")?;

    // 2. Deliver the correlated approval event for the `prepare:approval` wait.
    runtime.signal(
        namespace,
        run_id,
        "approval-1",
        "prepare:approval",
        "approval.received",
        run_id,
        json!({ "approved": true }),
    )?;

    // 3. The run is now waiting on the 1000 ms cooldown timer. Once it is due,
    //    tick() advances the timer and queues the publish activity.
    thread::sleep(Duration::from_millis(1_100));
    for work in runtime.store.due_work(namespace, runtime.clock.now_ms())? {
        if work.kind != "activity" {
            runtime.tick(&work.key.namespace, &work.key.run_id)?;
        }
    }

    // 4. The worker runs publish.v1; the terminal stage completes the run.
    runtime.poll_and_execute_in(namespace, "default", "worker-1")?;

    let finished = runtime.query_in(namespace, run_id)?;
    assert_eq!(finished.status, Status::Completed);
    println!("{}", serde_json::to_string(&finished.terminal_output)?);
    Ok(())
}
