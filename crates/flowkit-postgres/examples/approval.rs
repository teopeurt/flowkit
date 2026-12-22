//! End-to-end PostgreSQL example for the native Rust runtime.
//!
//! Run with:
//! `FLOWKIT_DATABASE_URL=postgres://postgres:postgres@localhost:5432/flowkit_test cargo run -p flowkit-postgres --example approval`

use std::sync::Arc;
use std::thread;
use std::time::Duration;

use flowkit_postgres::PostgresStore;
use flowkit_runtime::{
    ActivityCall, ActivityRegistry, DurableDefinition, ExecutionStore, Runtime, Status, SystemClock,
};
use serde_json::{json, Value};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let url = match std::env::var("FLOWKIT_DATABASE_URL") {
        Ok(url) => url,
        Err(_) => {
            eprintln!(
                "Set FLOWKIT_DATABASE_URL=postgres://postgres:postgres@localhost:5432/flowkit_test to run this example."
            );
            std::process::exit(2);
        }
    };
    let store = PostgresStore::connect(url, "flowkit_example")?;

    let mut registry = ActivityRegistry::new("handlers-v1");
    registry.register("prepare.v1", |call: ActivityCall| {
        let request = call.input.get("request").cloned().unwrap_or(Value::Null);
        Ok(json!({ "prepared": request, "activityId": call.external_activity_id }))
    });
    registry.register("publish.v1", |call: ActivityCall| {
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
    runtime.poll_and_execute_in(namespace, "default", "worker-1")?;
    runtime.signal(
        namespace,
        run_id,
        "approval-1",
        "prepare:approval",
        "approval.received",
        run_id,
        json!({ "approved": true }),
    )?;

    thread::sleep(Duration::from_millis(1_100));
    for work in runtime.store.due_work(namespace, runtime.clock.now_ms())? {
        if work.kind != "activity" {
            runtime.tick(&work.key.namespace, &work.key.run_id)?;
        }
    }
    runtime.poll_and_execute_in(namespace, "default", "worker-1")?;

    let finished = runtime.query_in(namespace, run_id)?;
    assert_eq!(finished.status, Status::Completed);
    println!("{}", serde_json::to_string(&finished.terminal_output)?);
    Ok(())
}
