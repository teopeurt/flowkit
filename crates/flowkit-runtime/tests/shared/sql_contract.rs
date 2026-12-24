use flowkit_runtime::{
    ActivityError, ActivityRegistry, Clock, CommitRequest, CompleteTaskRequest, ExecutionStore,
    ManualClock, RunKey, Runtime, RuntimeError, Status,
};
use serde_json::json;
use std::sync::{Arc, Barrier, Mutex};
use std::thread;

fn fixture() -> flowkit_runtime::DurableDefinition {
    serde_json::from_str(include_str!(
        "../../../../test/conformance/fixtures/portable-approval.json"
    ))
    .expect("portable approval fixture must remain valid")
}

fn runtime<S: ExecutionStore>(
    store: S,
    clock: &ManualClock,
    prepare_calls: Arc<Mutex<Vec<String>>>,
    publish_calls: Arc<Mutex<Vec<String>>>,
    fail_prepare_once: bool,
) -> Runtime<S> {
    let failed = Arc::new(Mutex::new(!fail_prepare_once));
    let mut registry = ActivityRegistry::new("handlers-v1");
    let prepare_calls_for_handler = prepare_calls.clone();
    let failed_for_handler = failed.clone();
    registry.register("prepare.v1", move |call| {
        prepare_calls_for_handler
            .lock()
            .expect("prepare effects lock")
            .push(call.external_activity_id.clone());
        let mut failed = failed_for_handler.lock().expect("prepare failure lock");
        if !*failed {
            *failed = true;
            return Err(ActivityError::Failed {
                message: "transient prepare failure".into(),
                retryable: true,
            });
        }
        Ok(json!({"prepared": call.input}))
    });
    let publish_calls_for_handler = publish_calls.clone();
    registry.register("publish.v1", move |call| {
        publish_calls_for_handler
            .lock()
            .expect("publish effects lock")
            .push(call.external_activity_id);
        Ok(json!({"published": true}))
    });
    Runtime::new(store, Arc::new(clock.clone()), registry)
}

fn assert_namespace_isolation<S: ExecutionStore>(store: &S) {
    let definition = fixture();
    let clock = ManualClock::new(50_000);
    let runtime = Runtime::new(
        store.clone(),
        Arc::new(clock),
        ActivityRegistry::new("handlers-v1"),
    );
    runtime
        .start(
            definition.clone(),
            "same-run",
            json!({"request": "a"}),
            "tenant-a",
        )
        .expect("tenant-a start");
    runtime
        .start(definition, "same-run", json!({"request": "b"}), "tenant-b")
        .expect("tenant-b start");
    assert_eq!(
        runtime
            .query_in("tenant-a", "same-run")
            .expect("tenant-a read")
            .input["request"],
        "a"
    );
    assert_eq!(
        runtime
            .query_in("tenant-b", "same-run")
            .expect("tenant-b read")
            .input["request"],
        "b"
    );
}

fn assert_cas_and_replay<S: ExecutionStore>(store: &S) {
    let definition = fixture();
    let clock = ManualClock::new(60_000);
    let runtime = Runtime::new(
        store.clone(),
        Arc::new(clock),
        ActivityRegistry::new("handlers-v1"),
    );
    let initial = runtime
        .start(definition, "cas-run", json!({"request": "cas"}), "cas")
        .expect("cas start");
    let mut next = initial.clone();
    next.revision += 1;
    let request = CommitRequest {
        run_id: "cas-run".into(),
        expected_revision: initial.revision,
        operation_id: "cas-op".into(),
        fingerprint: "cas-fingerprint".into(),
        run: next.clone(),
        add_tasks: vec![],
        result: Some(json!({"winner": true})),
    };
    let first = store.commit(request.clone()).expect("first CAS winner");
    assert!(!first.replayed);
    let replay = store.commit(request).expect("identical CAS replay");
    assert!(replay.replayed);
    assert_eq!(replay.run.revision, first.run.revision);
    assert_eq!(replay.result, Some(json!({"winner": true})));

    let mut conflicting = next;
    conflicting.revision += 1;
    assert!(matches!(
        store.commit(CommitRequest {
            run_id: "cas-run".into(),
            expected_revision: first.run.revision,
            operation_id: "cas-op".into(),
            fingerprint: "different-input".into(),
            run: conflicting,
            add_tasks: vec![],
            result: None,
        }),
        Err(RuntimeError::DuplicateOperationConflict)
    ));
}

fn assert_racing_claims<S: ExecutionStore>(store: &S) {
    let definition = fixture();
    let clock = ManualClock::new(70_000);
    let runtime = Runtime::new(
        store.clone(),
        Arc::new(clock.clone()),
        ActivityRegistry::new("handlers-v1"),
    );
    runtime
        .start(definition, "race-run", json!({"request": "race"}), "race")
        .expect("race start");

    let first_handle = store.clone();
    let second_handle = store.clone();
    let barrier = Arc::new(Barrier::new(2));
    let barrier_a = barrier.clone();
    let barrier_b = barrier.clone();
    let thread_a = thread::spawn(move || {
        barrier_a.wait();
        first_handle.claim_task("race", "default", "worker-a", 70_000, 10)
    });
    let thread_b = thread::spawn(move || {
        barrier_b.wait();
        second_handle.claim_task("race", "default", "worker-b", 70_000, 10)
    });
    let claim_a = thread_a
        .join()
        .expect("worker-a join")
        .expect("worker-a claim");
    let claim_b = thread_b
        .join()
        .expect("worker-b join")
        .expect("worker-b claim");
    assert_eq!(
        usize::from(claim_a.is_some()) + usize::from(claim_b.is_some()),
        1
    );
}

fn assert_reclaim_and_stale_fencing<S: ExecutionStore>(store: &S) {
    let definition = fixture();
    let clock = ManualClock::new(80_000);
    let runtime = Runtime::new(
        store.clone(),
        Arc::new(clock.clone()),
        ActivityRegistry::new("handlers-v1"),
    );
    runtime
        .start(
            definition,
            "lease-run",
            json!({"request": "lease"}),
            "lease",
        )
        .expect("lease start");
    let first = store
        .claim_task("lease", "default", "worker-a", 80_000, 10)
        .expect("first claim")
        .expect("first task");
    store
        .recover_expired(80_010)
        .expect("recover expired lease");
    let reclaimed = store
        .claim_task("lease", "default", "worker-b", 80_010, 10)
        .expect("reclaim")
        .expect("reclaimed task");
    assert_ne!(
        first.lease.as_ref().expect("first lease").token,
        reclaimed.lease.as_ref().expect("reclaimed lease").token
    );
    assert_eq!(reclaimed.attempt, first.attempt + 1);

    let current = store
        .read_run(&RunKey::new("lease", "lease-run"))
        .expect("lease run read");
    let mut stale_run = current.clone();
    stale_run.revision += 1;
    let stale = store.complete_task(CompleteTaskRequest {
        task: first,
        now: 80_010,
        expected_revision: current.revision,
        run: stale_run,
        operation_id: "stale-effect".into(),
        fingerprint: "stale-effect".into(),
        add_tasks: vec![],
        result: Some(json!({"effect": "already-fired"})),
    });
    assert_eq!(stale, Err(RuntimeError::LeaseLost));
}

fn assert_auto_reclaim_on_claim<S: ExecutionStore>(store: &S) {
    let definition = fixture();
    let clock = ManualClock::new(90_000);
    let runtime = Runtime::new(
        store.clone(),
        Arc::new(clock),
        ActivityRegistry::new("handlers-v1"),
    );
    runtime
        .start(
            definition,
            "auto-reclaim-run",
            json!({"request": "auto"}),
            "auto-reclaim",
        )
        .expect("auto-reclaim start");
    let first = store
        .claim_task("auto-reclaim", "default", "worker-a", 90_000, 10)
        .expect("first auto claim")
        .expect("first auto task");
    assert_eq!(first.attempt, 1);
    assert!(store
        .claim_task("auto-reclaim", "default", "worker-b", 90_005, 10)
        .expect("leased claim")
        .is_none());
    let reclaimed = store
        .claim_task("auto-reclaim", "default", "worker-b", 90_010, 10)
        .expect("automatic reclaim")
        .expect("reclaimed task without manual sweep");
    assert_eq!(reclaimed.attempt, first.attempt + 1);
}

fn assert_stranded_boundary_recovers<S: ExecutionStore>(store: &S) {
    let definition = fixture();
    let clock = ManualClock::new(95_000);
    let runtime = Runtime::new(
        store.clone(),
        Arc::new(clock),
        ActivityRegistry::new("handlers-v1"),
    );
    runtime
        .start(
            definition,
            "stranded-run",
            json!({"request": "x"}),
            "recover",
        )
        .expect("stranded start");
    let pending = store
        .read_run(&RunKey::new("recover", "stranded-run"))
        .expect("read pending run");
    let task = store
        .claim_task("recover", "default", "worker-a", 95_000, 1000)
        .expect("claim prepare")
        .expect("prepare task");
    let mut completed = pending.clone();
    let activity = completed
        .activities
        .get_mut("prepare:prepare:0")
        .expect("pending activity");
    activity.result = Some(json!({"prepared": {"request": "x"}}));
    activity.attempt = 1;
    completed.operation_index = 1;
    completed.revision += 1;
    store
        .complete_task(CompleteTaskRequest {
            task,
            now: 95_000,
            expected_revision: pending.revision,
            run: completed,
            operation_id: "simulated-complete-before-pump".into(),
            fingerprint: "simulated-complete-before-pump".into(),
            add_tasks: vec![],
            result: Some(json!({"simulated": true})),
        })
        .expect("simulate committed completion before crash");
    assert!(store
        .due_work("recover", 95_000)
        .expect("due work before recovery")
        .is_empty());
    let fresh = Runtime::new(
        store.clone(),
        Arc::new(ManualClock::new(95_000)),
        ActivityRegistry::new("handlers-v1"),
    );
    assert_eq!(fresh.recover_in("recover").expect("recover stranded"), 1);
    let resumed = store
        .read_run(&RunKey::new("recover", "stranded-run"))
        .expect("read recovered run");
    assert_eq!(resumed.status, Status::Waiting);
    assert!(resumed.wait.is_some());
}

fn assert_signal_buffered_before_prepare_completion<S, F>(factory: &F, clock: &ManualClock)
where
    S: ExecutionStore,
    F: Fn() -> S,
{
    let entered = Arc::new(Barrier::new(2));
    let release = Arc::new(Barrier::new(2));
    let mut registry = ActivityRegistry::new("handlers-v1");
    let entered_for_handler = entered.clone();
    let release_for_handler = release.clone();
    registry.register("prepare.v1", move |call| {
        entered_for_handler.wait();
        release_for_handler.wait();
        Ok(json!({"prepared": call.input}))
    });
    registry.register("publish.v1", |_| Ok(json!({"published": true})));

    let starter = Runtime::new(factory(), Arc::new(clock.clone()), registry.clone());
    starter
        .start(fixture(), "early-run", json!({"request": "early"}), "early")
        .expect("early-signal start");

    let worker_runtime = Runtime::new(factory(), Arc::new(clock.clone()), registry);
    let worker =
        thread::spawn(move || worker_runtime.poll_and_execute_in("early", "default", "worker"));
    entered.wait();

    let signal_runtime = Runtime::new(
        factory(),
        Arc::new(clock.clone()),
        ActivityRegistry::new("handlers-v1"),
    );
    let signal = signal_runtime
        .signal(
            "early",
            "early-run",
            "early-event",
            "prepare:approval",
            "approval.received",
            "early-run",
            json!({"approved": true}),
        )
        .expect("early signal while prepare is in flight");
    assert_eq!(signal.status, Status::Running);
    assert!(signal.wait.is_none());

    release.wait();
    worker
        .join()
        .expect("early worker join")
        .expect("early prepare completion");
    let waiting = factory()
        .read_run(&RunKey::new("early", "early-run"))
        .expect("early run after prepare completion");
    assert_eq!(waiting.status, Status::Waiting);
    assert!(waiting.timer.is_some());
    assert_eq!(
        waiting
            .history
            .iter()
            .filter(|entry| entry.kind == "event.received")
            .count(),
        1
    );
}

fn assert_exact_deadline_race<S, F>(factory: &F, clock: &ManualClock)
where
    S: ExecutionStore,
    F: Fn() -> S,
{
    let mut registry = ActivityRegistry::new("handlers-v1");
    registry.register("prepare.v1", |_| Ok(json!({"prepared": true})));
    registry.register("publish.v1", |_| Ok(json!({"published": true})));
    let starter = Runtime::new(factory(), Arc::new(clock.clone()), registry.clone());
    starter
        .start(
            fixture(),
            "deadline-run",
            json!({"request": "deadline"}),
            "deadline",
        )
        .expect("deadline start");
    let worker = Runtime::new(factory(), Arc::new(clock.clone()), registry);
    worker
        .poll_and_execute_in("deadline", "default", "prepare-worker")
        .expect("deadline prepare");
    let waiting = factory()
        .read_run(&RunKey::new("deadline", "deadline-run"))
        .expect("deadline waiting read");
    let deadline = waiting.wait.as_ref().expect("deadline wait").deadline;
    assert!(deadline > clock.now_ms());
    clock.advance(deadline - clock.now_ms());

    let tick_runtime = Runtime::new(
        factory(),
        Arc::new(clock.clone()),
        ActivityRegistry::new("handlers-v1"),
    );
    let signal_runtime = Runtime::new(
        factory(),
        Arc::new(clock.clone()),
        ActivityRegistry::new("handlers-v1"),
    );
    let barrier = Arc::new(Barrier::new(2));
    let tick_barrier = barrier.clone();
    let signal_barrier = barrier.clone();
    let tick_thread = thread::spawn(move || {
        tick_barrier.wait();
        tick_runtime.tick("deadline", "deadline-run")
    });
    let signal_thread = thread::spawn(move || {
        signal_barrier.wait();
        signal_runtime.signal(
            "deadline",
            "deadline-run",
            "deadline-event",
            "prepare:approval",
            "approval.received",
            "deadline-run",
            json!({"approved": true}),
        )
    });
    let tick_result = tick_thread.join().expect("deadline tick join");
    let signal_result = signal_thread.join().expect("deadline signal join");
    assert!(matches!(
        tick_result,
        Ok(_) | Err(RuntimeError::Conflict { .. }) | Err(RuntimeError::Contention)
    ));
    assert!(matches!(
        signal_result,
        Ok(_) | Err(RuntimeError::Conflict { .. }) | Err(RuntimeError::Contention)
    ));

    let final_run = factory()
        .read_run(&RunKey::new("deadline", "deadline-run"))
        .expect("deadline final read");
    assert_eq!(final_run.status, Status::Completed);
    assert_eq!(final_run.stage, "expired");
    assert_eq!(
        final_run
            .history
            .iter()
            .filter(|entry| entry.kind == "WAIT_EXPIRED")
            .count(),
        1
    );
    assert_eq!(
        final_run
            .history
            .iter()
            .filter(|entry| entry.kind == "event.received")
            .count(),
        0
    );
    assert!(factory()
        .claim_task(
            "deadline",
            "default",
            "publication-check",
            clock.now_ms(),
            10
        )
        .expect("deadline publication check")
        .is_none());
}

fn assert_simultaneous_commit_replay<S, F>(factory: &F, clock: &ManualClock)
where
    S: ExecutionStore,
    F: Fn() -> S,
{
    let runtime = Runtime::new(
        factory(),
        Arc::new(clock.clone()),
        ActivityRegistry::new("handlers-v1"),
    );
    let initial = runtime
        .start(
            fixture(),
            "commit-race-run",
            json!({"request": "commit-race"}),
            "commit-race",
        )
        .expect("commit race start");
    let mut next = initial.clone();
    next.revision += 1;
    let request = CommitRequest {
        run_id: "commit-race-run".into(),
        expected_revision: initial.revision,
        operation_id: "same-operation".into(),
        fingerprint: "same-fingerprint".into(),
        run: next.clone(),
        add_tasks: vec![],
        result: Some(json!({"committed": true})),
    };
    let left_store = factory();
    let right_store = factory();
    let barrier = Arc::new(Barrier::new(2));
    let left_barrier = barrier.clone();
    let right_barrier = barrier.clone();
    let left_request = request.clone();
    let right_request = request.clone();
    let left = thread::spawn(move || {
        left_barrier.wait();
        left_store.commit(left_request)
    });
    let right = thread::spawn(move || {
        right_barrier.wait();
        right_store.commit(right_request)
    });
    let results = [
        left.join()
            .expect("left commit join")
            .expect("left commit")
            .replayed,
        right
            .join()
            .expect("right commit join")
            .expect("right commit")
            .replayed,
    ];
    assert_eq!(results.iter().filter(|replayed| !**replayed).count(), 1);
    assert_eq!(results.iter().filter(|replayed| **replayed).count(), 1);

    let current = factory()
        .read_run(&RunKey::new("commit-race", "commit-race-run"))
        .expect("commit race current run");
    let mut changed_run = current.clone();
    changed_run.revision += 1;
    assert_eq!(
        factory().commit(CommitRequest {
            run_id: "commit-race-run".into(),
            expected_revision: current.revision,
            operation_id: "same-operation".into(),
            fingerprint: "changed-fingerprint".into(),
            run: changed_run,
            add_tasks: vec![],
            result: None,
        }),
        Err(RuntimeError::DuplicateOperationConflict)
    );
}

fn assert_crash_after_effect_reclaims_with_dedup_sink<S, F>(factory: &F)
where
    S: ExecutionStore,
    F: Fn() -> S,
{
    let clock = ManualClock::new(90_000);
    let starter = Runtime::new(
        factory(),
        Arc::new(clock.clone()),
        ActivityRegistry::new("handlers-v1"),
    );
    starter
        .start(fixture(), "crash-run", json!({"request": "crash"}), "crash")
        .expect("crash start");

    let external_effects = Arc::new(Mutex::new(Vec::<String>::new()));
    let first_task = {
        let crashed_handle = factory();
        let claimed = crashed_handle
            .claim_task("crash", "default", "crashed-worker", 90_000, 10)
            .expect("crash claim")
            .expect("crash task");
        external_effects
            .lock()
            .expect("external effect sink")
            .push(claimed.external_activity_id.clone());
        claimed
    };

    let recovered_handle = factory();
    recovered_handle
        .recover_expired(90_010)
        .expect("recover crashed lease");
    let recovered = recovered_handle
        .claim_task("crash", "default", "recovery-worker", 90_010, 10)
        .expect("recovery claim")
        .expect("recovered task");
    assert_eq!(
        recovered.external_activity_id,
        first_task.external_activity_id
    );
    let mut sink = external_effects.lock().expect("dedup sink");
    if !sink.contains(&recovered.external_activity_id) {
        sink.push(recovered.external_activity_id.clone());
    }
    assert_eq!(sink.len(), 1);
}

pub fn run<S, F>(factory: F)
where
    S: ExecutionStore,
    F: Fn() -> S,
{
    let writer = factory();
    let reader = factory();
    let clock = ManualClock::new(1_000);
    let prepare_calls = Arc::new(Mutex::new(Vec::new()));
    let publish_calls = Arc::new(Mutex::new(Vec::new()));
    let runtime = runtime(
        writer.clone(),
        &clock,
        prepare_calls.clone(),
        publish_calls.clone(),
        true,
    );

    let started = runtime
        .start(
            fixture(),
            "portable-run",
            json!({"request": "purchase-42"}),
            "portable",
        )
        .expect("start portable approval fixture");
    assert_eq!(started.status, Status::Running);

    runtime
        .poll_and_execute_in("portable", "default", "worker-a")
        .expect("first prepare attempt");
    let retrying = reader
        .read_run(&RunKey::new("portable", "portable-run"))
        .expect("read retrying run");
    assert_eq!(retrying.status, Status::Running);
    assert_eq!(retrying.activities["prepare:prepare:0"].attempt, 1);
    assert_eq!(prepare_calls.lock().expect("prepare effects").len(), 1);

    clock.advance(100);
    runtime
        .poll_and_execute_in("portable", "default", "worker-b")
        .expect("successful prepare retry");
    let waiting = reader
        .read_run(&RunKey::new("portable", "portable-run"))
        .expect("read waiting run");
    assert_eq!(waiting.status, Status::Waiting);
    assert!(waiting.wait.is_some());
    assert_eq!(prepare_calls.lock().expect("prepare effects").len(), 2);
    let prepare_effects = prepare_calls
        .lock()
        .expect("prepare effect identity")
        .clone();
    assert_eq!(prepare_effects[0], prepare_effects[1]);

    let early_id = "early-approval";
    let early = runtime
        .signal(
            "portable",
            "portable-run",
            early_id,
            "prepare:approval",
            "approval.received",
            "portable-run",
            json!({"approved": true}),
        )
        .expect("approval signal");
    assert_eq!(early.status, Status::Running);
    assert_eq!(
        reader
            .read_run(&RunKey::new("portable", "portable-run"))
            .expect("read post-signal wait")
            .status,
        Status::Waiting
    );
    let duplicate = runtime
        .signal(
            "portable",
            "portable-run",
            early_id,
            "prepare:approval",
            "approval.received",
            "portable-run",
            json!({"approved": true}),
        )
        .expect("duplicate approval signal");
    assert_eq!(duplicate, early);

    clock.advance(1_000);
    let after_timer = runtime
        .tick("portable", "portable-run")
        .expect("timer resolution");
    assert_eq!(after_timer.status, Status::Running);
    assert!(after_timer.timer.is_none());
    runtime
        .poll_and_execute_in("portable", "default", "worker-c")
        .expect("publish activity");
    let completed = reader
        .read_run(&RunKey::new("portable", "portable-run"))
        .expect("reopened completed run");
    assert_eq!(completed.status, Status::Completed);
    assert_eq!(publish_calls.lock().expect("publish effects").len(), 1);
    assert_eq!(
        completed
            .history
            .iter()
            .filter(|entry| entry.kind == "event.received")
            .count(),
        1
    );

    let fresh = factory();
    assert_eq!(
        fresh
            .read_run(&RunKey::new("portable", "portable-run"))
            .expect("fresh factory reopen")
            .status,
        Status::Completed
    );

    assert_signal_buffered_before_prepare_completion::<S, _>(&factory, &clock);
    assert_exact_deadline_race::<S, _>(&factory, &clock);
    assert_simultaneous_commit_replay::<S, _>(&factory, &clock);
    assert_crash_after_effect_reclaims_with_dedup_sink::<S, _>(&factory);
    assert_namespace_isolation(&fresh);
    assert_cas_and_replay(&fresh);
    assert_racing_claims(&fresh);
    assert_reclaim_and_stale_fencing(&fresh);
    assert_auto_reclaim_on_claim(&fresh);
    assert_stranded_boundary_recovers(&fresh);
}
