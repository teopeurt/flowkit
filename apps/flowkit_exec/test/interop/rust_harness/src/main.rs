//! Mixed-fleet interop harness for the E10 proof.
//!
//! Three phases, each a separate OS process against ONE shared PostgreSQL
//! schema created by the Elixir migration (`FlowkitStore.connect/3`):
//!
//! - `prepare <schema> <namespace> <run_id> <fixture.json>` — the Rust
//!   worker starts the pinned durable approval run, executes `prepare.v1`
//!   and parks the run on the `approval.received` wait. It exits without
//!   signalling: the run stays waiting for the other engine.
//! - `resume <schema> <namespace> <run_id> <fixture.json>` — the Rust worker
//!   reads an existing run (created by the Elixir worker), verifies the pin,
//!   signals the open wait, fires the cooldown timer and drives the run to
//!   `Completed` through `publish.v1`.
//! - `branch-attempt <schema> <namespace> <run_id> <fixture.json>` — the E15
//!   boundary probe (Elixir-opened branch plan): the legacy v1 peer attempts
//!   to claim/execute a branch task on the branch queue and to recover branch
//!   executions. Every surface must refuse typed; the phase reports the
//!   diagnostics as JSON and exits 0 either way, so the ExUnit test can assert
//!   the exact refusal (and flunk if the peer ever executes branch work).
//!
//! Build (scratch target dir, `--locked`, the reference worktree is never
//! written): `test/interop/build_harness.sh`. Environment:
//! `FLOWKIT_DATABASE_URL=postgres://postgres@127.0.0.1:<port>/postgres`.

use std::sync::Arc;
use std::time::Duration;

use flowkit_postgres::PostgresStore;
use flowkit_runtime::{
    ActivityCall, ActivityRegistry, DurableDefinition, ExecutionStore, Runtime, RuntimeError,
    Status, SystemClock,
};
use serde_json::{json, Value};

/// The stranded-claim lease of the refused branch attempt: short, so the peer
/// engine can resume the plan as soon as it expires.
const BRANCH_WORKER_LEASE_MS: u64 = 400;

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() != 6
        || (args[1] != "prepare" && args[1] != "resume" && args[1] != "branch-attempt")
    {
        eprintln!(
            "usage: flowkit-interop-harness <prepare|resume|branch-attempt> <schema> <namespace> <run_id> <fixture.json>"
        );
        std::process::exit(2);
    }

    let url = match std::env::var("FLOWKIT_DATABASE_URL") {
        Ok(url) => url,
        Err(_) => {
            eprintln!("Set FLOWKIT_DATABASE_URL=postgres://postgres@127.0.0.1:<port>/postgres");
            std::process::exit(2);
        }
    };

    let phase = args[1].as_str();
    let schema = args[2].as_str();
    let namespace = args[3].as_str();
    let run_id = args[4].as_str();
    let fixture_path = args[5].as_str();

    let definition: DurableDefinition = match std::fs::read_to_string(fixture_path) {
        Ok(text) => match serde_json::from_str(&text) {
            Ok(definition) => definition,
            Err(error) => {
                eprintln!("definition fixture {fixture_path} is not a durable definition: {error}");
                std::process::exit(1);
            }
        },
        Err(error) => {
            eprintln!("cannot read definition fixture {fixture_path}: {error}");
            std::process::exit(1);
        }
    };

    let store = match PostgresStore::connect(url, schema) {
        Ok(store) => store,
        Err(error) => {
            eprintln!("store connect failed: {error}");
            std::process::exit(1);
        }
    };

    let mut registry = ActivityRegistry::new("handlers-v1");
    registry.register("prepare.v1", |call: ActivityCall| {
        let request = call.input.get("request").cloned().unwrap_or(Value::Null);
        Ok(json!({ "prepared": request, "activityId": call.external_activity_id }))
    });
    registry.register("publish.v1", |call: ActivityCall| {
        let prepared = call.input.get("prepared").cloned().unwrap_or(Value::Null);
        Ok(json!({ "published": prepared }))
    });

    let runtime = Runtime::new(store.clone(), Arc::new(SystemClock::new()), registry);

    let result = match phase {
        "prepare" => prepare(&runtime, definition, namespace, run_id),
        "resume" => resume(&runtime, namespace, run_id),
        _ => branch_attempt(&runtime, namespace, run_id),
    };

    let report = match result {
        Ok(report) => report,
        Err(error) => {
            eprintln!("{phase} failed: {error}");
            std::process::exit(1);
        }
    };

    println!("{}", serde_json::to_string(&report).expect("report serializes"));
}

fn prepare(
    runtime: &Runtime<PostgresStore>,
    definition: DurableDefinition,
    namespace: &str,
    run_id: &str,
) -> Result<Value, String> {
    runtime
        .start(definition, run_id, json!({ "request": "purchase-42" }), namespace)
        .map_err(|error| format!("start failed: {error}"))?;

    runtime
        .poll_and_execute_in(namespace, "default", "rust-worker")
        .map_err(|error| format!("prepare poll failed: {error}"))?;

    let running = runtime
        .query_in(namespace, run_id)
        .map_err(|error| format!("prepare query failed: {error}"))?;

    if running.status != Status::Waiting {
        return Err(format!(
            "expected the run to park on the approval wait, got status {:?}",
            running.status
        ));
    }

    let wait = running
        .wait
        .as_ref()
        .ok_or_else(|| "waiting run has no wait state".to_string())?;

    Ok(json!({
        "phase": "prepare",
        "status": status_name(&running.status),
        "wait_occurrence_id": wait.occurrence_id,
        "wait_event_type": wait.event_type,
        "wait_correlation": wait.correlation,
    }))
}

fn resume(runtime: &Runtime<PostgresStore>, namespace: &str, run_id: &str) -> Result<Value, String> {
    // The Rust worker reloads the run the Elixir worker created: this is the
    // cross-engine read of the persisted run snapshot.
    let reloaded = runtime
        .query_in(namespace, run_id)
        .map_err(|error| format!("query failed: {error}"))?;

    if reloaded.status != Status::Waiting {
        return Err(format!(
            "expected the Elixir-created run to wait on the approval event, got status {:?}",
            reloaded.status
        ));
    }

    let wait = reloaded
        .wait
        .as_ref()
        .ok_or_else(|| "waiting run has no wait state".to_string())?
        .clone();

    let mut registry = ActivityRegistry::new("handlers-v1");
    registry.register("prepare.v1", |call: ActivityCall| {
        let request = call.input.get("request").cloned().unwrap_or(Value::Null);
        Ok(json!({ "prepared": request, "activityId": call.external_activity_id }))
    });
    registry.register("publish.v1", |call: ActivityCall| {
        let prepared = call.input.get("prepared").cloned().unwrap_or(Value::Null);
        Ok(json!({ "published": prepared }))
    });

    // Rebuild the runtime so `signal`/`tick` run through the same registry
    // version the pin carries.
    let worker = Runtime::new(runtime.store.clone(), Arc::new(SystemClock::new()), registry);

    worker
        .signal(
            namespace,
            run_id,
            "approval-1",
            &wait.occurrence_id,
            &wait.event_type,
            &wait.correlation,
            json!({ "approved": true }),
        )
        .map_err(|error| format!("signal failed: {error}"))?;

    std::thread::sleep(Duration::from_millis(1_100));

    let now = worker.clock.now_ms();
    for work in worker
        .store
        .due_work(namespace, now)
        .map_err(|error| format!("due_work failed: {error}"))?
    {
        if work.kind != "activity" {
            worker
                .tick(&work.key.namespace, &work.key.run_id)
                .map_err(|error| format!("tick failed: {error}"))?;
        }
    }

    worker
        .poll_and_execute_in(namespace, "default", "rust-worker")
        .map_err(|error| format!("resume poll failed: {error}"))?;

    let finished = worker
        .query_in(namespace, run_id)
        .map_err(|error| format!("resume query failed: {error}"))?;

    if finished.status != Status::Completed {
        return Err(format!(
            "expected the run to complete on the Rust worker, got status {:?}",
            finished.status
        ));
    }

    Ok(json!({
        "phase": "resume",
        "status": "Completed",
        "terminal_output": finished.terminal_output,
    }))
}

/// The E15 boundary probe: the legacy v1 peer attempts the Elixir-opened
/// branch work. Both surfaces run against the legacy posture exactly as a
/// mixed-fleet worker operates — `PostgresStore::connect` (legacy v1
/// persistence gate) and a legacy runtime — and both must refuse typed.
fn branch_attempt(
    runtime: &Runtime<PostgresStore>,
    namespace: &str,
    _run_id: &str,
) -> Result<Value, String> {
    // The registry version and handler the branch tasks carry: if the peer
    // could ever execute branch work, this handler would run and the report
    // would say so (the ExUnit test flunks on that).
    let mut registry = ActivityRegistry::new("handlers-v1");
    registry.register("branch.v1", |call: ActivityCall| {
        let task_id = call.input.get("taskId").cloned().unwrap_or(Value::Null);
        Ok(json!({ "did": format!("done-rust:{task_id}") }))
    });

    let mut worker = Runtime::new(runtime.store.clone(), Arc::new(SystemClock::new()), registry);
    worker.lease_ms = BRANCH_WORKER_LEASE_MS;

    // Surface 1: the mixed-fleet worker path — claim and execute the next task
    // on the branch queue.
    let claim = match worker.poll_and_execute_in(namespace, "default", "rust-worker") {
        Ok(Some(run)) => json!({
            "surface": "claim-branch-task",
            "result": "claimed",
            "run_status": status_name(&run.status),
        }),
        Ok(None) => json!({ "surface": "claim-branch-task", "result": "no-task" }),
        Err(error) => surface_refusal("claim-branch-task", &error),
    };

    // Surface 2: the branch-execution surface — recover branch executions.
    let recover = match worker.recover_branches_in(namespace) {
        Ok(report) => json!({
            "surface": "recover-branches",
            "result": "recovered",
            "inspected": report.inspected,
            "resumed": report.resumed,
            "joined": report.joined,
        }),
        Err(error) => surface_refusal("recover-branches", &error),
    };

    let refused = claim["result"] == "refused" && recover["result"] == "refused";

    Ok(json!({
        "phase": "branch-attempt",
        "status": if refused { "refused" } else { "not-refused" },
        "attempts": [claim, recover],
    }))
}

fn surface_refusal(surface: &str, error: &RuntimeError) -> Value {
    let diagnostic = match error {
        RuntimeError::UnsupportedCapability(diagnostic) => json!({
            "kind": "UnsupportedCapability",
            "engine": diagnostic.engine,
            "feature": diagnostic.feature,
            "path": diagnostic.path,
            "reason": diagnostic.reason,
        }),
        other => json!({ "kind": format!("{other:?}"), "message": other.to_string() }),
    };

    json!({ "surface": surface, "result": "refused", "error": diagnostic })
}

fn status_name(status: &Status) -> &'static str {
    match status {
        Status::Running => "Running",
        Status::Waiting => "Waiting",
        Status::Completed => "Completed",
        Status::Failed => "Failed",
        Status::Cancelling => "Cancelling",
        Status::Cancelled => "Cancelled",
        Status::Terminated => "Terminated",
    }
}
