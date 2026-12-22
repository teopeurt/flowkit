use flowkit_postgres::PostgresStore;
use flowkit_runtime::store_contract::run;
use flowkit_runtime::{
    ActivityRegistry, CommitRequest, ExecutionStore, ManualClock, RunKey, RunSnapshot, Runtime,
    RuntimeError, Status, Task,
};
use postgres::{Client, NoTls};
use serde_json::json;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

fn test_context() -> (String, String, PostgresStore) {
    let url = std::env::var("FLOWKIT_TEST_POSTGRES_URL")
        .expect("FLOWKIT_TEST_POSTGRES_URL must point to disposable PostgreSQL16");
    let suffix = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("clock")
        .as_nanos();
    let schema = format!(
        "flowkit_test_{}_{}",
        std::process::id(),
        suffix % 1_000_000_000
    );
    let store = PostgresStore::connect(url.clone(), schema.clone()).expect("connect and migrate");
    (url, schema, store)
}

fn initial_run() -> (RunSnapshot, Task) {
    let definition: flowkit_runtime::DurableDefinition = serde_json::from_str(include_str!(
        "../../../test/conformance/fixtures/portable-approval.json"
    ))
    .expect("fixture");
    let clock = ManualClock::new(1_000);
    let registry = ActivityRegistry::new("handlers-v1");
    let runtime = Runtime::new(
        flowkit_runtime::MemoryStore::default(),
        Arc::new(clock),
        registry,
    );
    let mut run = runtime
        .start(
            definition,
            "contract-run",
            json!({"request":"x"}),
            "contract",
        )
        .expect("memory fixture start");
    run.revision = 0;
    run.activities.clear();
    run.history.clear();
    let task = Task {
        namespace: "contract".into(),
        run_id: "contract-run".into(),
        queue: "default".into(),
        occurrence_id: "prepare:prepare:0".into(),
        external_activity_id: "contract:contract-run:prepare:prepare:0".into(),
        handler: "prepare.v1".into(),
        registry_version: "handlers-v1".into(),
        input: json!({"request":"x"}),
        attempt: 1,
        available_at: 1_000,
        lease: None,
    };
    (run, task)
}

#[test]
fn postgres_store_contract_uses_independent_connections_and_isolated_schema() {
    let (url, schema, store) = test_context();
    let (initial, task) = initial_run();
    let factory =
        || PostgresStore::connect(url.clone(), schema.clone()).expect("independent connection");
    let result = run::<PostgresStore, _>(factory, initial, task, 1_000);
    store.drop_schema().expect("drop isolated schema");
    result.expect("postgres store contract");
}

#[test]
fn runtime_portable_approval_replays_and_completes_on_postgres() {
    let (_url, _schema, store) = test_context();
    let clock = ManualClock::new(1_000);
    let mut registry = ActivityRegistry::new("handlers-v1");
    registry.register("prepare.v1", |input| Ok(json!({"prepared": input})));
    registry.register("publish.v1", |_| Ok(json!({"published": true})));
    let runtime = Runtime::new(store.clone(), Arc::new(clock.clone()), registry);
    let definition: flowkit_runtime::DurableDefinition = serde_json::from_str(include_str!(
        "../../../test/conformance/fixtures/portable-approval.json"
    ))
    .expect("fixture");
    let started = runtime
        .start(definition, "runtime-run", json!({"request":"x"}), "runtime")
        .expect("start");
    runtime
        .poll_and_execute_in("runtime", "default", "worker-a")
        .expect("prepare");
    let waiting = runtime.query_in("runtime", "runtime-run").expect("query");
    assert_eq!(waiting.status, flowkit_runtime::Status::Waiting);
    let first = runtime
        .signal(
            "runtime",
            "runtime-run",
            "event-1",
            "prepare:approval",
            "approval.received",
            "runtime-run",
            json!({"approved":true}),
        )
        .expect("signal");
    let replay = runtime
        .signal(
            "runtime",
            "runtime-run",
            "event-1",
            "prepare:approval",
            "approval.received",
            "runtime-run",
            json!({"approved":true}),
        )
        .expect("signal replay");
    assert_eq!(first, replay);
    clock.advance(1_000);
    runtime.tick("runtime", "runtime-run").expect("timer");
    runtime
        .poll_and_execute_in("runtime", "default", "worker-b")
        .expect("publish");
    let completed = runtime
        .query_in("runtime", "runtime-run")
        .expect("completed query");
    assert_eq!(completed.status, flowkit_runtime::Status::Completed);
    assert_eq!(started.pin.namespace, "runtime");
    store.drop_schema().expect("drop isolated schema");
}

#[test]
fn postgres_edges_prove_fencing_atomic_rollback_claim_race_and_retention() {
    let (url, schema, store) = test_context();
    let (initial, task) = initial_run();
    store
        .create_run(initial.clone(), "start", "edge-start")
        .expect("create edge run");
    let mut changed = initial.clone();
    changed.revision = 1;
    let request = CommitRequest {
        run_id: initial.pin.run_id.clone(),
        expected_revision: 0,
        operation_id: "triggered-insert".into(),
        fingerprint: "triggered-insert".into(),
        run: changed.clone(),
        add_tasks: vec![task.clone()],
        result: Some(json!({"never":"commits"})),
    };
    let mut client = Client::connect(&url, NoTls).expect("postgres connection");
    client
        .batch_execute(&format!(
            "CREATE FUNCTION \"{schema}\".fail_operation_insert() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'injected operation failure'; END; $$; CREATE TRIGGER fail_operation_insert BEFORE INSERT ON \"{schema}\".operations FOR EACH ROW EXECUTE FUNCTION \"{schema}\".fail_operation_insert();"
        ))
        .expect("install operation trigger");
    let failed = store.commit(request.clone());
    assert!(matches!(failed, Err(RuntimeError::Storage(_))));
    assert_eq!(
        store
            .read_run(&RunKey::new("contract", "contract-run"))
            .unwrap()
            .revision,
        0
    );
    assert!(store.due_work("contract", 1_000).unwrap().is_empty());
    assert!(store
        .replay_operation(
            &RunKey::new("contract", "contract-run"),
            "triggered-insert",
            "triggered-insert"
        )
        .unwrap()
        .is_none());
    client
        .batch_execute(&format!(
            "DROP TRIGGER fail_operation_insert ON \"{schema}\".operations; DROP FUNCTION \"{schema}\".fail_operation_insert();"
        ))
        .expect("remove operation trigger");
    store.commit(request).expect("retry after trigger removal");

    let barrier = Arc::new(std::sync::Barrier::new(2));
    let claims = ["worker-a", "worker-b"].map(|owner| {
        let worker = store.clone();
        let barrier = barrier.clone();
        std::thread::spawn(move || {
            barrier.wait();
            worker
                .claim_task("contract", "default", owner, 1_000, 10)
                .unwrap()
        })
    });
    let winners = claims
        .into_iter()
        .map(|handle| handle.join().unwrap())
        .filter(|claim| claim.is_some())
        .count();
    assert_eq!(winners, 1);
    assert_eq!(store.due_work("contract", 1_000).unwrap().len(), 0);
    let old = store
        .claim_task("contract", "default", "worker-c", 1_010, 10)
        .unwrap();
    assert!(old.is_some());
    store.recover_expired(1_020).expect("recover stale lease");
    let current = store
        .claim_task("contract", "default", "worker-d", 1_020, 10)
        .unwrap()
        .unwrap();
    let run = store
        .read_run(&RunKey::new("contract", "contract-run"))
        .unwrap();
    let mut completed = run.clone();
    completed.status = Status::Completed;
    completed.revision += 1;
    let denied = store.commit(CommitRequest {
        run_id: completed.pin.run_id.clone(),
        expected_revision: run.revision,
        operation_id: "cross-run".into(),
        fingerprint: "cross-run".into(),
        run: completed.clone(),
        add_tasks: vec![Task {
            run_id: "other-run".into(),
            ..current.clone()
        }],
        result: None,
    });
    assert!(matches!(denied, Err(RuntimeError::CrossRunEnqueue)));
    let stale = store.complete_task(flowkit_runtime::CompleteTaskRequest {
        task: old.unwrap(),
        now: 1_020,
        expected_revision: run.revision,
        run: completed.clone(),
        operation_id: "stale-edge".into(),
        fingerprint: "stale-edge".into(),
        add_tasks: vec![],
        result: None,
    });
    assert!(matches!(stale, Err(RuntimeError::LeaseLost)));
    store
        .commit(CommitRequest {
            run_id: run.pin.run_id.clone(),
            expected_revision: run.revision,
            operation_id: "terminal-edge".into(),
            fingerprint: "terminal-edge".into(),
            run: completed,
            add_tasks: vec![],
            result: None,
        })
        .expect("terminal commit");
    assert_eq!(store.cleanup(1_000 + 30 * 86_400_000).unwrap(), 1);
    assert!(matches!(
        store.read_run(&RunKey::new("contract", "contract-run")),
        Err(RuntimeError::NotFound)
    ));
    PostgresStore::connect(url, schema)
        .expect("migration is idempotent")
        .drop_schema()
        .expect("drop isolated schema");
}

#[test]
fn concurrent_operation_ids_replay_identically_and_conflicts_are_typed() {
    let (url, schema, store) = test_context();
    let (mut initial, _) = initial_run();
    initial.pin.run_id = "same-operation".into();
    store
        .create_run(initial.clone(), "start", "start-fingerprint")
        .expect("create identical-id run");
    let mut next = initial.clone();
    next.revision = 1;
    let barrier = Arc::new(std::sync::Barrier::new(2));
    let results = [0_u8, 1].map(|_| {
        let worker = store.clone();
        let barrier = barrier.clone();
        let next = next.clone();
        std::thread::spawn(move || {
            barrier.wait();
            worker.commit(CommitRequest {
                run_id: next.pin.run_id.clone(),
                expected_revision: 0,
                operation_id: "same-id".into(),
                fingerprint: "same-fingerprint".into(),
                run: next,
                add_tasks: vec![],
                result: Some(json!({"winner":true})),
            })
        })
    });
    let results = results.map(|handle| handle.join().unwrap());
    assert_eq!(results.iter().filter(|result| result.is_ok()).count(), 2);
    assert_eq!(
        results
            .iter()
            .filter(|result| result.as_ref().unwrap().replayed)
            .count(),
        1
    );

    let (mut conflicting, _) = initial_run();
    conflicting.pin.run_id = "conflicting-operation".into();
    store
        .create_run(conflicting.clone(), "start", "start-fingerprint")
        .expect("create conflicting-id run");
    let mut conflict_next = conflicting.clone();
    conflict_next.revision = 1;
    let first = store
        .commit(CommitRequest {
            run_id: conflict_next.pin.run_id.clone(),
            expected_revision: 0,
            operation_id: "same-id".into(),
            fingerprint: "fingerprint-a".into(),
            run: conflict_next.clone(),
            add_tasks: vec![],
            result: Some(json!({"winner":"a"})),
        })
        .expect("first conflicting-id commit");
    assert!(!first.replayed);
    assert!(matches!(
        store.commit(CommitRequest {
            run_id: conflict_next.pin.run_id.clone(),
            expected_revision: 0,
            operation_id: "same-id".into(),
            fingerprint: "fingerprint-b".into(),
            run: conflict_next,
            add_tasks: vec![],
            result: Some(json!({"winner":"b"})),
        }),
        Err(RuntimeError::DuplicateOperationConflict)
    ));
    PostgresStore::connect(url, schema)
        .expect("migration after concurrent operations")
        .drop_schema()
        .expect("drop isolated schema");
}
