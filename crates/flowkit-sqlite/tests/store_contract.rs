use flowkit_runtime::{
    store_contract, ActivityRegistry, CommitRequest, ExecutionStore, ManualClock, RunKey, RunPin,
    RunSnapshot, Runtime, RuntimeError, Stage, Status, Task,
};
use flowkit_sqlite::SqliteStore;
use serde_json::Value;
use std::collections::HashMap;
use std::sync::{Arc, Barrier};
use std::time::{SystemTime, UNIX_EPOCH};

fn path(label: &str) -> std::path::PathBuf {
    std::env::temp_dir().join(format!(
        "flowkit-sqlite-contract-{}-{}-{}",
        label,
        std::process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ))
}
fn run(namespace: &str, id: &str) -> RunSnapshot {
    RunSnapshot {
        pin: RunPin {
            namespace: namespace.into(),
            workflow_id: "approval".into(),
            run_id: id.into(),
            definition_id: "approval-v1".into(),
            version: 1,
            definition_hash: "hash".into(),
            handler_registry_version: "handlers-v1".into(),
            snapshot: flowkit_runtime::DurableDefinition {
                format: "durable".into(),
                workflow_id: "approval".into(),
                definition_id: "approval-v1".into(),
                version: 1,
                initial_stage: "start".into(),
                stages: [("start".into(), Stage::default())].into_iter().collect(),
                capabilities: vec![],
            },
        },
        input: Value::Null,
        status: Status::Running,
        stage: "start".into(),
        operation_index: 0,
        revision: 0,
        activities: HashMap::new(),
        wait: None,
        timer: None,
        history: vec![],
        projections: HashMap::new(),
        terminal_output: None,
        reconciliation_required: false,
        created_at: 1,
        updated_at: 1,
        kernel_definition: None,
        signal_inbox: vec![],
        occurrence_counters: HashMap::new(),
    }
}
fn task(namespace: &str, run_id: &str) -> Task {
    Task {
        namespace: namespace.into(),
        run_id: run_id.into(),
        queue: "default".into(),
        occurrence_id: "prepare:0".into(),
        external_activity_id: "approval:prepare".into(),
        handler: "prepare".into(),
        registry_version: "handlers-v1".into(),
        input: Value::Null,
        attempt: 1,
        available_at: 10,
        lease: None,
    }
}
fn cleanup(path: &std::path::Path) {
    let _ = std::fs::remove_file(path);
}

#[test]
fn store_contract_uses_file_connections_and_reopen() {
    let db = path("contract");
    let store = SqliteStore::open(&db).unwrap();
    store_contract::run(
        || store.clone(),
        run("tenant-a", "run-a"),
        task("tenant-a", "run-a"),
        10,
    )
    .unwrap();
    let reopened = SqliteStore::open(&db).unwrap();
    assert_eq!(
        reopened
            .read_run(&RunKey::new("tenant-a", "run-a"))
            .unwrap()
            .revision,
        2
    );
    cleanup(&db);
}

#[test]
fn replay_cas_namespace_and_denied_write_are_fenced() {
    let db = path("cas");
    let store = SqliteStore::open(&db).unwrap();
    let initial = run("a", "same");
    store.create_run(initial.clone(), "start", "f").unwrap();
    let mut next = initial.clone();
    next.revision = 1;
    let request = CommitRequest {
        run_id: "same".into(),
        expected_revision: 0,
        operation_id: "op".into(),
        fingerprint: "fp".into(),
        run: next.clone(),
        add_tasks: vec![],
        result: Some(serde_json::json!({"prepared":true})),
    };
    let first = store.commit(request.clone()).unwrap();
    assert!(!first.replayed);
    assert!(store.commit(request.clone()).unwrap().replayed);
    assert!(matches!(
        store.replay_operation(&RunKey::new("a", "same"), "op", "changed"),
        Err(RuntimeError::DuplicateOperationConflict)
    ));
    let denied = next;
    let foreign_task = task("b", "same");
    assert!(matches!(
        store.commit(CommitRequest {
            run_id: "same".into(),
            expected_revision: 1,
            operation_id: "denied".into(),
            fingerprint: "x".into(),
            run: denied,
            add_tasks: vec![foreign_task],
            result: None
        }),
        Err(RuntimeError::CrossRunEnqueue)
    ));
    cleanup(&db);
}

#[test]
fn migrations_are_idempotent_and_cleanup_is_retained_then_pruned() {
    let db = path("migration");
    let store = SqliteStore::open(&db).unwrap();
    let mut terminal = run("a", "old");
    terminal.status = Status::Completed;
    terminal.updated_at = 1;
    store.create_run(terminal, "start", "f").unwrap();
    let reopened = SqliteStore::open(&db).unwrap();
    assert_eq!(
        reopened
            .read_run(&RunKey::new("a", "old"))
            .unwrap()
            .revision,
        0
    );
    reopened
        .open_connection()
        .unwrap()
        .execute_batch("DELETE FROM schema_migrations")
        .unwrap();
    SqliteStore::open(&db).unwrap();
    assert!(store
        .replay_operation(&RunKey::new("a", "old"), "start", "f")
        .unwrap()
        .is_some());
    assert_eq!(store.cleanup(1), Ok(0));
    assert_eq!(store.cleanup(30 * 86_400_000 + 2), Ok(1));
    assert!(matches!(
        store.read_run(&RunKey::new("a", "old")),
        Err(RuntimeError::NotFound)
    ));
    cleanup(&db);
}

#[test]
fn injected_mid_transaction_failure_rolls_back_everything() {
    let db = path("trigger");
    let store = SqliteStore::open(&db).unwrap();
    let initial = run("a", "triggered");
    store.create_run(initial.clone(), "start", "f").unwrap();
    store.open_connection().unwrap().execute_batch("CREATE TRIGGER reject_snapshot BEFORE INSERT ON snapshots BEGIN SELECT RAISE(ABORT, 'injected'); END;").unwrap();
    let mut next = initial.clone();
    next.revision = 1;
    let error = store
        .commit(CommitRequest {
            run_id: "triggered".into(),
            expected_revision: 0,
            operation_id: "will-rollback".into(),
            fingerprint: "fp".into(),
            run: next,
            add_tasks: vec![task("a", "triggered")],
            result: Some(serde_json::json!({"never":"committed"})),
        })
        .unwrap_err();
    assert!(matches!(error, RuntimeError::Storage(_)));
    assert_eq!(
        store.read_run(&RunKey::new("a", "triggered")).unwrap(),
        initial
    );
    assert!(store
        .replay_operation(&RunKey::new("a", "triggered"), "will-rollback", "fp")
        .unwrap()
        .is_none());
    cleanup(&db);
}

#[test]
fn portable_approval_fixture_runs_prepare_signal_timer_publish_and_reopens() {
    let db = path("runtime");
    let store = SqliteStore::open(&db).unwrap();
    let clock = ManualClock::new(100);
    let mut registry = ActivityRegistry::new("handlers-v1");
    registry.register("prepare.v1", |call| {
        Ok(serde_json::json!({"prepared": call.input["request"]}))
    });
    registry.register("publish.v1", |call| {
        Ok(serde_json::json!({"published": call.input["prepared"]}))
    });
    let runtime = Runtime::new(store.clone(), Arc::new(clock.clone()), registry);
    let definition: flowkit_runtime::DurableDefinition = serde_json::from_str(include_str!(
        "../../../test/conformance/fixtures/portable-approval.json"
    ))
    .unwrap();
    let completed = runtime
        .start(
            definition,
            "approval-run",
            serde_json::json!({"request":"invoice-7"}),
            "tenant-a",
        )
        .unwrap();
    assert_eq!(completed.status, Status::Running);
    assert!(runtime
        .poll_and_execute_in("tenant-a", "default", "worker-a")
        .unwrap()
        .is_some());
    assert_eq!(
        store
            .read_run(&RunKey::new("tenant-a", "approval-run"))
            .unwrap()
            .status,
        Status::Waiting
    );
    runtime
        .signal(
            "tenant-a",
            "approval-run",
            "event-1",
            "prepare:approval",
            "approval.received",
            "approval-run",
            serde_json::json!({"approved":true}),
        )
        .unwrap();
    clock.advance(1000);
    runtime.tick("tenant-a", "approval-run").unwrap();
    let mut final_run = store
        .read_run(&RunKey::new("tenant-a", "approval-run"))
        .unwrap();
    for _ in 0..3 {
        if let Some(run) = runtime
            .poll_and_execute_in("tenant-a", "default", "worker-a")
            .unwrap()
        {
            final_run = run;
        }
        if final_run.status == Status::Completed {
            break;
        }
    }
    assert_eq!(final_run.status, Status::Completed);
    let reopened = SqliteStore::open(&db).unwrap();
    assert_eq!(
        reopened
            .read_run(&RunKey::new("tenant-a", "approval-run"))
            .unwrap()
            .status,
        Status::Completed
    );
    let history = reopened
        .read_run(&RunKey::new("tenant-a", "approval-run"))
        .unwrap()
        .history;
    assert!(history.iter().any(|entry| entry.kind == "event.received"));
    cleanup(&db);
}

#[test]
fn cleanup_boundary_removes_orphans_and_replay_at_exact_retention() {
    const RETENTION: u64 = 30 * 86_400_000;
    let db = path("cleanup-boundary");
    let store = SqliteStore::open(&db).unwrap();
    let mut initial = run("a", "boundary");
    initial.updated_at = 0;
    store.create_run(initial.clone(), "start", "f").unwrap();
    let mut terminal = initial.clone();
    terminal.status = Status::Completed;
    terminal.revision = 1;
    terminal.updated_at = 0;
    store
        .commit(CommitRequest {
            run_id: "boundary".into(),
            expected_revision: 0,
            operation_id: "finish".into(),
            fingerprint: "finish-fp".into(),
            run: terminal,
            add_tasks: vec![task("a", "boundary")],
            result: Some(serde_json::json!({"published":true})),
        })
        .unwrap();
    assert_eq!(store.cleanup(RETENTION - 1), Ok(0));
    assert!(store
        .replay_operation(&RunKey::new("a", "boundary"), "finish", "finish-fp")
        .unwrap()
        .is_some());
    assert_eq!(store.cleanup(RETENTION), Ok(1));
    assert!(matches!(
        store.read_run(&RunKey::new("a", "boundary")),
        Err(RuntimeError::NotFound)
    ));
    let connection = store.open_connection().unwrap();
    for table in ["operations", "tasks", "snapshots"] {
        let count: i64 = connection
            .query_row(
                &format!("SELECT COUNT(*) FROM {table} WHERE namespace='a' AND run_id='boundary'"),
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(count, 0, "orphan rows remain in {table}");
    }
    cleanup(&db);
}

#[test]
fn due_work_excludes_leased_and_terminal_tasks() {
    let db = path("due");
    let store = SqliteStore::open(&db).unwrap();
    let initial = run("a", "due");
    store.create_run(initial.clone(), "start", "f").unwrap();
    let mut queued = initial.clone();
    queued.revision = 1;
    store
        .commit(CommitRequest {
            run_id: "due".into(),
            expected_revision: 0,
            operation_id: "queue".into(),
            fingerprint: "queue".into(),
            run: queued,
            add_tasks: vec![task("a", "due")],
            result: None,
        })
        .unwrap();
    assert_eq!(store.due_work("a", 10).unwrap().len(), 1);
    store
        .claim_task("a", "default", "worker", 10, 100)
        .unwrap()
        .unwrap();
    assert!(store.due_work("a", 10).unwrap().is_empty());
    let mut terminal = store.read_run(&RunKey::new("a", "due")).unwrap();
    terminal.status = Status::Completed;
    terminal.revision += 1;
    store
        .commit(CommitRequest {
            run_id: "due".into(),
            expected_revision: 1,
            operation_id: "terminal".into(),
            fingerprint: "terminal".into(),
            run: terminal,
            add_tasks: vec![],
            result: None,
        })
        .unwrap();
    assert!(store.due_work("a", 1000).unwrap().is_empty());
    cleanup(&db);
}

#[test]
fn independent_cas_and_claims_are_serialized_on_real_file() {
    let db = path("concurrent");
    let store = SqliteStore::open(&db).unwrap();
    let initial = run("a", "same-id");
    store.create_run(initial.clone(), "start", "f").unwrap();
    let mut next = initial.clone();
    next.revision = 1;
    let left = store.clone();
    let right = store.clone();
    let barrier = Arc::new(Barrier::new(2));
    let left_barrier = barrier.clone();
    let right_barrier = barrier.clone();
    let first_handle = std::thread::spawn(move || {
        left_barrier.wait();
        left.commit(CommitRequest {
            run_id: "same-id".into(),
            expected_revision: 0,
            operation_id: "cas-a".into(),
            fingerprint: "a".into(),
            run: next,
            add_tasks: vec![],
            result: None,
        })
    });
    let mut next = initial.clone();
    next.revision = 1;
    let second_handle = std::thread::spawn(move || {
        right_barrier.wait();
        right.commit(CommitRequest {
            run_id: "same-id".into(),
            expected_revision: 0,
            operation_id: "cas-b".into(),
            fingerprint: "b".into(),
            run: next,
            add_tasks: vec![],
            result: None,
        })
    });
    let first = first_handle.join().unwrap();
    let second = second_handle.join().unwrap();
    assert_eq!(usize::from(first.is_ok()) + usize::from(second.is_ok()), 1);
    let mut queued = store.read_run(&RunKey::new("a", "same-id")).unwrap();
    queued.revision += 1;
    let mut first_task = task("a", "same-id");
    first_task.occurrence_id = "one".into();
    let mut second_task = task("a", "same-id");
    second_task.occurrence_id = "two".into();
    store
        .commit(CommitRequest {
            run_id: "same-id".into(),
            expected_revision: 1,
            operation_id: "tasks".into(),
            fingerprint: "tasks".into(),
            run: queued,
            add_tasks: vec![first_task, second_task],
            result: None,
        })
        .unwrap();
    let a = store.clone();
    let b = store.clone();
    let claim_a = std::thread::spawn(move || a.claim_task("a", "default", "a", 10, 100).unwrap());
    let claim_b = std::thread::spawn(move || b.claim_task("a", "default", "b", 10, 100).unwrap());
    let claimed = [claim_a.join().unwrap(), claim_b.join().unwrap()];
    assert!(claimed.iter().all(Option::is_some));
    assert_ne!(
        claimed[0].as_ref().unwrap().occurrence_id,
        claimed[1].as_ref().unwrap().occurrence_id
    );
    cleanup(&db);
}

#[test]
fn explicit_busy_is_typed_contention_and_integer_range_is_not_truncated() {
    let db = path("busy");
    let store = SqliteStore::open(&db).unwrap();
    let initial = run("a", "busy");
    store.create_run(initial.clone(), "start", "f").unwrap();
    let holder = store.open_connection().unwrap();
    holder.execute_batch("BEGIN IMMEDIATE").unwrap();
    let mut next = initial.clone();
    next.revision = 1;
    let result = store.commit(CommitRequest {
        run_id: "busy".into(),
        expected_revision: 0,
        operation_id: "blocked".into(),
        fingerprint: "blocked".into(),
        run: next.clone(),
        add_tasks: vec![],
        result: None,
    });
    assert!(matches!(result, Err(RuntimeError::Contention)));
    holder.execute_batch("ROLLBACK").unwrap();
    next.updated_at = u64::MAX;
    assert!(matches!(
        store.commit(CommitRequest {
            run_id: "busy".into(),
            expected_revision: 0,
            operation_id: "wide".into(),
            fingerprint: "wide".into(),
            run: next,
            add_tasks: vec![],
            result: None
        }),
        Err(RuntimeError::LimitExceeded(_))
    ));
    cleanup(&db);
}

#[test]
fn same_run_id_isolated_by_namespace() {
    let db = path("namespace");
    let store = SqliteStore::open(&db).unwrap();
    store.create_run(run("a", "same"), "start", "a").unwrap();
    store.create_run(run("b", "same"), "start", "b").unwrap();
    assert_eq!(
        store
            .read_run(&RunKey::new("a", "same"))
            .unwrap()
            .pin
            .namespace,
        "a"
    );
    assert_eq!(
        store
            .read_run(&RunKey::new("b", "same"))
            .unwrap()
            .pin
            .namespace,
        "b"
    );
    cleanup(&db);
}
