//! Native durable execution runtime for `flowkit.durable/v1` definitions.
//!
//! Provides the deterministic durable interpreter, activity registry, leases,
//! CAS commits, signals, waits, timers, history and recovery helpers, plus the
//! `ExecutionStore` boundary implemented by the SQL adapters. See
//! `docs/durable-execution-rust.md` for a walkthrough and examples.

use flowkit_core::{
    build_initial_state, canonicalize_json, snapshot_hash, transition, Actor, EvaluationContext,
    FlowCommand, FlowDefinition,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::fmt;
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

pub type JsonObject = Map<String, Value>;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(tag = "kind")]
#[serde(deny_unknown_fields)]
pub enum Operation {
    #[serde(rename = "activity")]
    Activity {
        id: String,
        handler: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        input: Option<JsonObject>,
        retry: RetryPolicy,
        #[serde(rename = "timeoutMs")]
        timeout_ms: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        next: Option<String>,
    },
    #[serde(rename = "waitForEvent")]
    WaitForEvent {
        id: String,
        #[serde(rename = "eventType")]
        event_type: String,
        correlation: Binding,
        #[serde(rename = "deadlineMs")]
        deadline_ms: u64,
        #[serde(rename = "onSuccess")]
        on_success: String,
        #[serde(rename = "onExpiry")]
        on_expiry: String,
    },
    #[serde(rename = "sleep")]
    Sleep {
        id: String,
        #[serde(rename = "durationMs")]
        duration_ms: u64,
        #[serde(default)]
        next: Option<String>,
    },
    #[serde(rename = "sleepUntil")]
    SleepUntil {
        id: String,
        until: Binding,
        #[serde(default)]
        next: Option<String>,
    },
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct RetryPolicy {
    #[serde(rename = "maxAttempts")]
    pub max_attempts: u32,
    #[serde(rename = "backoffMs")]
    pub backoff_ms: u64,
    #[serde(rename = "maxBackoffMs")]
    pub max_backoff_ms: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub multiplier: Option<f64>,
}
impl RetryPolicy {
    pub fn multiplier(&self) -> f64 {
        self.multiplier.unwrap_or(2.0)
    }
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Binding {
    pub r#ref: String,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
#[serde(deny_unknown_fields)]
pub struct Stage {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub operations: Option<Vec<Operation>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terminal: Option<bool>,
}
impl Stage {
    pub fn operations(&self) -> &[Operation] {
        self.operations.as_deref().unwrap_or(&[])
    }
    pub fn is_terminal(&self) -> bool {
        self.terminal.unwrap_or(false)
    }
    pub fn operations_mut(&mut self) -> &mut Vec<Operation> {
        self.operations.get_or_insert_with(Vec::new)
    }
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct DurableDefinition {
    pub format: String,
    #[serde(rename = "workflowId")]
    pub workflow_id: String,
    #[serde(rename = "definitionId")]
    pub definition_id: String,
    pub version: u64,
    #[serde(rename = "initialStage")]
    pub initial_stage: String,
    pub stages: HashMap<String, Stage>,
    pub capabilities: Vec<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct RuntimeLimits {
    pub max_input_bytes: usize,
    pub max_event_bytes: usize,
    pub max_result_bytes: usize,
    pub dedupe_retention_ms: u64,
    pub terminal_retention_ms: u64,
}
impl Default for RuntimeLimits {
    fn default() -> Self {
        Self {
            max_input_bytes: 1024 * 1024,
            max_event_bytes: 1024 * 1024,
            max_result_bytes: 1024 * 1024,
            dedupe_retention_ms: 7 * 86_400_000,
            terminal_retention_ms: 30 * 86_400_000,
        }
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Status {
    Running,
    Waiting,
    Completed,
    Failed,
    Cancelling,
    Cancelled,
    Terminated,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct RunPin {
    pub namespace: String,
    #[serde(rename = "workflowId")]
    pub workflow_id: String,
    #[serde(rename = "runId")]
    pub run_id: String,
    #[serde(rename = "definitionId")]
    pub definition_id: String,
    pub version: u64,
    pub definition_hash: String,
    pub handler_registry_version: String,
    pub snapshot: DurableDefinition,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct HistoryEntry {
    pub sequence: u64,
    pub at: u64,
    pub kind: String,
    pub data: Value,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WaitState {
    pub occurrence_id: String,
    pub event_type: String,
    pub correlation: String,
    pub deadline: u64,
    pub on_success: String,
    pub on_expiry: String,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TimerState {
    pub occurrence_id: String,
    pub deadline: u64,
    pub next_stage: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ActivityState {
    pub occurrence_id: String,
    pub handler: String,
    pub attempt: u32,
    pub result: Option<Value>,
    pub last_error: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct RunSnapshot {
    pub pin: RunPin,
    pub input: Value,
    pub status: Status,
    pub stage: String,
    pub operation_index: usize,
    pub revision: u64,
    pub activities: HashMap<String, ActivityState>,
    pub wait: Option<WaitState>,
    pub timer: Option<TimerState>,
    pub history: Vec<HistoryEntry>,
    pub projections: HashMap<String, Value>,
    pub terminal_output: Option<Value>,
    pub reconciliation_required: bool,
    pub created_at: u64,
    pub updated_at: u64,
    #[serde(default)]
    pub kernel_definition: Option<FlowDefinition>,
    #[serde(default)]
    pub signal_inbox: Vec<SignalReceipt>,
    #[serde(default)]
    pub occurrence_counters: HashMap<String, u64>,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Task {
    pub namespace: String,
    pub run_id: String,
    pub queue: String,
    pub occurrence_id: String,
    pub external_activity_id: String,
    pub handler: String,
    pub registry_version: String,
    pub input: Value,
    pub attempt: u32,
    pub available_at: u64,
    pub lease: Option<Lease>,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Lease {
    pub owner: String,
    pub token: String,
    pub expires_at: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RunKey {
    pub namespace: String,
    pub run_id: String,
}
impl RunKey {
    pub fn new(namespace: impl Into<String>, run_id: impl Into<String>) -> Self {
        Self {
            namespace: namespace.into(),
            run_id: run_id.into(),
        }
    }
}
impl From<&RunSnapshot> for RunKey {
    fn from(run: &RunSnapshot) -> Self {
        Self::new(&run.pin.namespace, &run.pin.run_id)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SignalReceipt {
    pub event_id: String,
    pub key: RunKey,
    pub occurrence_id: String,
    pub event_type: String,
    pub correlation: String,
    pub payload: Value,
    pub received_at: u64,
    pub applied: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct DueWork {
    pub key: RunKey,
    pub occurrence_id: String,
    pub due_at: u64,
    pub kind: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RuntimeError {
    Storage(String),
    Contention,
    InvalidDefinition(String),
    InvalidBinding(String),
    LimitExceeded(String),
    PinMismatch,
    HandlerRegistryMismatch,
    NotFound,
    Conflict { expected: u64, actual: u64 },
    DuplicateOperationConflict,
    LeaseLost,
    WrongEvent,
    DeadlineExpired,
    Unsupported(String),
    ActivityFailed(String),
    RetryExhausted(String),
    CrossRunEnqueue,
    UnauthorizedUpdate,
    DuplicateEventConflict,
}
impl fmt::Display for RuntimeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{self:?}")
    }
}
impl std::error::Error for RuntimeError {}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CommitRequest {
    pub run_id: String,
    pub expected_revision: u64,
    pub operation_id: String,
    pub fingerprint: String,
    pub run: RunSnapshot,
    #[serde(default)]
    pub add_tasks: Vec<Task>,
    #[serde(default)]
    pub result: Option<Value>,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CommitResult {
    pub run: RunSnapshot,
    pub replayed: bool,
    pub result: Option<Value>,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CompleteTaskRequest {
    pub task: Task,
    pub now: u64,
    pub expected_revision: u64,
    pub run: RunSnapshot,
    pub operation_id: String,
    pub fingerprint: String,
    #[serde(default)]
    pub add_tasks: Vec<Task>,
    pub result: Option<Value>,
}

pub struct KernelUpdateRequest {
    pub key: RunKey,
    pub operation_id: String,
    pub expected_revision: u64,
    pub definition: Option<FlowDefinition>,
    pub command: FlowCommand,
    pub subject: JsonObject,
    pub trusted_facts: JsonObject,
    pub trusted_actor: Option<Actor>,
    pub guards: flowkit_core::GuardRegistry,
    pub policies: flowkit_core::AuthorizationPolicyRegistry,
}

pub trait ExecutionStore: Send + Sync + Clone + 'static {
    fn create_run(
        &self,
        run: RunSnapshot,
        operation_id: &str,
        fingerprint: &str,
    ) -> Result<(), RuntimeError>;
    fn read_run(&self, key: &RunKey) -> Result<RunSnapshot, RuntimeError>;
    fn commit(&self, request: CommitRequest) -> Result<CommitResult, RuntimeError>;
    fn claim_task(
        &self,
        namespace: &str,
        queue: &str,
        owner: &str,
        now: u64,
        lease_ms: u64,
    ) -> Result<Option<Task>, RuntimeError>;
    fn complete_task(&self, request: CompleteTaskRequest) -> Result<CommitResult, RuntimeError>;
    fn recover_expired(&self, now: u64) -> Result<usize, RuntimeError>;
    fn cleanup(&self, now: u64) -> Result<usize, RuntimeError>;
    fn due_work(&self, namespace: &str, now: u64) -> Result<Vec<DueWork>, RuntimeError>;
    fn list_running(&self, namespace: &str) -> Result<Vec<RunKey>, RuntimeError>;
    fn replay_operation(
        &self,
        key: &RunKey,
        operation_id: &str,
        fingerprint: &str,
    ) -> Result<Option<CommitResult>, RuntimeError>;
}
#[derive(Default, Clone)]
pub struct MemoryStore {
    inner: Arc<Mutex<MemoryInner>>,
}
#[derive(Default)]
struct MemoryInner {
    runs: HashMap<RunKey, RunSnapshot>,
    operations: HashMap<(RunKey, String), OperationRecord>,
    tasks: VecDeque<Task>,
    next_token: u64,
}
#[derive(Clone)]
struct OperationRecord {
    fingerprint: String,
    result: Value,
    run: RunSnapshot,
}
impl ExecutionStore for MemoryStore {
    fn create_run(
        &self,
        run: RunSnapshot,
        operation_id: &str,
        fingerprint: &str,
    ) -> Result<(), RuntimeError> {
        let mut s = self.inner.lock().unwrap();
        let storage_key = run_storage_key(&run.pin.namespace, &run.pin.run_id);
        if s.runs.contains_key(&storage_key) {
            if let Some(old) = s
                .operations
                .get(&(storage_key.clone(), operation_id.to_owned()))
            {
                if old.fingerprint == fingerprint {
                    return Ok(());
                }
                return Err(RuntimeError::DuplicateOperationConflict);
            }
            return Err(RuntimeError::DuplicateOperationConflict);
        }
        s.operations.insert(
            (storage_key.clone(), operation_id.into()),
            OperationRecord {
                fingerprint: fingerprint.into(),
                result: Value::Null,
                run: run.clone(),
            },
        );
        s.runs.insert(storage_key, run);
        Ok(())
    }
    fn read_run(&self, key: &RunKey) -> Result<RunSnapshot, RuntimeError> {
        self.inner
            .lock()
            .unwrap()
            .runs
            .get(key)
            .cloned()
            .ok_or(RuntimeError::NotFound)
    }
    fn commit(&self, request: CommitRequest) -> Result<CommitResult, RuntimeError> {
        let mut s = self.inner.lock().unwrap();
        if request.run_id != request.run.pin.run_id
            || request.add_tasks.iter().any(|task| {
                task.namespace != request.run.pin.namespace || task.run_id != request.run.pin.run_id
            })
        {
            return Err(RuntimeError::CrossRunEnqueue);
        }
        let storage_key = run_storage_key(&request.run.pin.namespace, &request.run_id);
        let key = (storage_key.clone(), request.operation_id.clone());
        if let Some(record) = s.operations.get(&key) {
            if record.fingerprint != request.fingerprint {
                return Err(RuntimeError::DuplicateOperationConflict);
            }
            return Ok(CommitResult {
                run: record.run.clone(),
                replayed: true,
                result: Some(record.result.clone()),
            });
        }
        let current = s.runs.get(&storage_key).ok_or(RuntimeError::NotFound)?;
        if current.revision != request.expected_revision {
            return Err(RuntimeError::Conflict {
                expected: request.expected_revision,
                actual: current.revision,
            });
        }
        if request.run.revision != current.revision + 1 {
            return Err(RuntimeError::Conflict {
                expected: current.revision + 1,
                actual: request.run.revision,
            });
        }
        if current.pin != request.run.pin
            || request.run.history.len() < current.history.len()
            || request.run.history[..current.history.len()] != current.history[..]
        {
            return Err(RuntimeError::PinMismatch);
        }
        if matches!(
            current.status,
            Status::Completed | Status::Failed | Status::Cancelled | Status::Terminated
        ) {
            return Err(RuntimeError::Unsupported("terminal run is fenced".into()));
        }
        s.runs.insert(storage_key.clone(), request.run.clone());
        for task in request.add_tasks {
            s.tasks.push_back(task);
        }
        s.operations.insert(
            key,
            OperationRecord {
                fingerprint: request.fingerprint,
                result: request.result.clone().unwrap_or(Value::Null),
                run: request.run.clone(),
            },
        );
        Ok(CommitResult {
            run: request.run,
            replayed: false,
            result: request.result,
        })
    }
    fn claim_task(
        &self,
        namespace: &str,
        queue: &str,
        owner: &str,
        now: u64,
        lease_ms: u64,
    ) -> Result<Option<Task>, RuntimeError> {
        self.recover_expired(now)?;
        let mut s = self.inner.lock().unwrap();
        for index in 0..s.tasks.len() {
            let task = &s.tasks[index];
            let running = s.runs.values().any(|run| {
                run.pin.namespace == task.namespace
                    && run.pin.run_id == task.run_id
                    && matches!(run.status, Status::Running)
            });
            if !running {
                continue;
            }
            if task.namespace == namespace
                && task.queue == queue
                && task.available_at <= now
                && task.lease.is_none()
            {
                s.next_token += 1;
                let token = format!("{}:{}", owner, s.next_token);
                let task = &mut s.tasks[index];
                task.lease = Some(Lease {
                    owner: owner.into(),
                    token,
                    expires_at: now + lease_ms,
                });
                return Ok(Some(task.clone()));
            }
        }
        Ok(None)
    }
    fn complete_task(&self, request: CompleteTaskRequest) -> Result<CommitResult, RuntimeError> {
        let mut s = self.inner.lock().unwrap();
        let task = &request.task;
        if task.namespace != request.run.pin.namespace
            || task.run_id != request.run.pin.run_id
            || request.add_tasks.iter().any(|candidate| {
                candidate.namespace != task.namespace || candidate.run_id != task.run_id
            })
        {
            return Err(RuntimeError::CrossRunEnqueue);
        }
        let storage_key = run_storage_key(&request.run.pin.namespace, &request.run.pin.run_id);
        let key = (storage_key.clone(), request.operation_id.clone());
        if let Some(record) = s.operations.get(&key) {
            if record.fingerprint != request.fingerprint {
                return Err(RuntimeError::DuplicateOperationConflict);
            }
            return Ok(CommitResult {
                run: record.run.clone(),
                replayed: true,
                result: Some(record.result.clone()),
            });
        }
        let found = s
            .tasks
            .iter()
            .find(|candidate| {
                candidate.namespace == task.namespace
                    && candidate.run_id == task.run_id
                    && candidate.occurrence_id == task.occurrence_id
                    && candidate.attempt == task.attempt
            })
            .ok_or(RuntimeError::LeaseLost)?;
        if found.lease != task.lease
            || task
                .lease
                .as_ref()
                .is_none_or(|lease| lease.expires_at <= request.now)
        {
            return Err(RuntimeError::LeaseLost);
        }
        let current = s.runs.get(&storage_key).ok_or(RuntimeError::NotFound)?;
        if current.revision != request.expected_revision
            || request.run.revision != current.revision + 1
        {
            return Err(RuntimeError::Conflict {
                expected: current.revision + 1,
                actual: request.run.revision,
            });
        }
        if current.pin != request.run.pin || !matches!(current.status, Status::Running) {
            return Err(RuntimeError::PinMismatch);
        }
        if request.run.history.len() < current.history.len()
            || request.run.history[..current.history.len()] != current.history[..]
        {
            return Err(RuntimeError::PinMismatch);
        }
        s.tasks.retain(|candidate| {
            !(candidate.namespace == task.namespace
                && candidate.run_id == task.run_id
                && candidate.occurrence_id == task.occurrence_id
                && candidate.attempt == task.attempt)
        });
        s.runs.insert(storage_key.clone(), request.run.clone());
        for task in request.add_tasks {
            s.tasks.push_back(task);
        }
        s.operations.insert(
            key,
            OperationRecord {
                fingerprint: request.fingerprint,
                result: request.result.clone().unwrap_or(Value::Null),
                run: request.run.clone(),
            },
        );
        Ok(CommitResult {
            run: request.run,
            replayed: false,
            result: request.result,
        })
    }
    fn recover_expired(&self, now: u64) -> Result<usize, RuntimeError> {
        let mut s = self.inner.lock().unwrap();
        let mut count = 0;
        for task in &mut s.tasks {
            if task
                .lease
                .as_ref()
                .is_some_and(|lease| lease.expires_at <= now)
            {
                task.lease = None;
                task.attempt += 1;
                count += 1;
            }
        }
        Ok(count)
    }
    fn cleanup(&self, now: u64) -> Result<usize, RuntimeError> {
        let mut s = self.inner.lock().unwrap();
        let before = s.runs.len();
        let mut removed = HashSet::new();
        s.runs.retain(|key, run| {
            let keep = !matches!(
                run.status,
                Status::Completed | Status::Failed | Status::Cancelled | Status::Terminated
            ) || now.saturating_sub(run.updated_at) < 30 * 86_400_000;
            if !keep {
                removed.insert(key.clone());
            }
            keep
        });
        s.operations.retain(|(key, _), _| !removed.contains(key));
        s.tasks
            .retain(|task| !removed.contains(&RunKey::new(&task.namespace, &task.run_id)));
        Ok(before - s.runs.len())
    }
    fn due_work(&self, namespace: &str, now: u64) -> Result<Vec<DueWork>, RuntimeError> {
        let s = self.inner.lock().unwrap();
        let mut due = s
            .tasks
            .iter()
            .filter(|task| {
                task.namespace == namespace
                    && task.available_at <= now
                    && task.lease.is_none()
                    && s.runs
                        .get(&run_storage_key(&task.namespace, &task.run_id))
                        .is_some_and(|run| matches!(run.status, Status::Running))
            })
            .map(|task| DueWork {
                key: RunKey::new(&task.namespace, &task.run_id),
                occurrence_id: task.occurrence_id.clone(),
                due_at: task.available_at,
                kind: "activity".into(),
            })
            .collect::<Vec<_>>();
        for run in s.runs.values().filter(|run| run.pin.namespace == namespace) {
            if !matches!(run.status, Status::Running | Status::Waiting) {
                continue;
            }
            if let Some(wait) = &run.wait {
                if wait.deadline <= now {
                    due.push(DueWork {
                        key: RunKey::from(run),
                        occurrence_id: wait.occurrence_id.clone(),
                        due_at: wait.deadline,
                        kind: "wait".into(),
                    });
                }
            }
            if let Some(timer) = &run.timer {
                if timer.deadline <= now {
                    due.push(DueWork {
                        key: RunKey::from(run),
                        occurrence_id: timer.occurrence_id.clone(),
                        due_at: timer.deadline,
                        kind: "timer".into(),
                    });
                }
            }
        }
        due.sort_by_key(|work| work.due_at);
        Ok(due)
    }
    fn list_running(&self, namespace: &str) -> Result<Vec<RunKey>, RuntimeError> {
        let s = self.inner.lock().unwrap();
        Ok(s.runs
            .values()
            .filter(|run| run.pin.namespace == namespace && matches!(run.status, Status::Running))
            .map(|run| RunKey::new(&run.pin.namespace, &run.pin.run_id))
            .collect())
    }
    fn replay_operation(
        &self,
        key: &RunKey,
        operation_id: &str,
        fingerprint: &str,
    ) -> Result<Option<CommitResult>, RuntimeError> {
        let s = self.inner.lock().unwrap();
        match s.operations.get(&(key.clone(), operation_id.to_owned())) {
            None => Ok(None),
            Some(record) if record.fingerprint == fingerprint => Ok(Some(CommitResult {
                run: record.run.clone(),
                replayed: true,
                result: Some(record.result.clone()),
            })),
            Some(_) => Err(RuntimeError::DuplicateOperationConflict),
        }
    }
}

fn verify_pinned_run(run: &RunSnapshot, registry_version: &str) -> Result<(), RuntimeError> {
    let actual_hash = snapshot_hash(&canonical_definition_value(&run.pin.snapshot)?)
        .map_err(|error| RuntimeError::InvalidDefinition(error.to_string()))?;
    if actual_hash != run.pin.definition_hash {
        return Err(RuntimeError::PinMismatch);
    }
    if run.pin.handler_registry_version != registry_version {
        return Err(RuntimeError::HandlerRegistryMismatch);
    }
    Ok(())
}

fn run_storage_key(namespace: &str, run_id: &str) -> RunKey {
    RunKey::new(namespace, run_id)
}

fn canonical_definition_value(definition: &DurableDefinition) -> Result<Value, RuntimeError> {
    serde_json::to_value(definition)
        .map_err(|error| RuntimeError::InvalidDefinition(error.to_string()))
}

pub mod store_contract {
    use super::*;

    pub fn run<S, F>(
        factory: F,
        initial: RunSnapshot,
        task: Task,
        now: u64,
    ) -> Result<(), RuntimeError>
    where
        S: ExecutionStore,
        F: Fn() -> S,
    {
        let writer = factory();
        let reader = factory();
        writer.create_run(initial.clone(), "start", "definition-and-input")?;
        let mut queued = initial.clone();
        queued.revision += 1;
        writer.commit(CommitRequest {
            run_id: initial.pin.run_id.clone(),
            expected_revision: initial.revision,
            operation_id: "queue".into(),
            fingerprint: "queue".into(),
            run: queued,
            add_tasks: vec![task.clone()],
            result: Some(json!({"queued": true})),
        })?;
        assert_eq!(
            reader
                .read_run(&RunKey::new(&initial.pin.namespace, &initial.pin.run_id))?
                .revision,
            initial.revision + 1
        );
        assert!(writer
            .claim_task(&initial.pin.namespace, "other", "worker-a", now, 10)?
            .is_none());
        let first = writer
            .claim_task(&initial.pin.namespace, "default", "worker-a", now, 10)?
            .ok_or(RuntimeError::NotFound)?;
        writer.recover_expired(now + 10)?;
        let reclaimed = writer
            .claim_task(&initial.pin.namespace, "default", "worker-b", now + 10, 10)?
            .ok_or(RuntimeError::NotFound)?;
        assert_ne!(
            first.lease.as_ref().unwrap().token,
            reclaimed.lease.as_ref().unwrap().token
        );
        assert_eq!(reclaimed.attempt, first.attempt + 1);
        let stale_run =
            reader.read_run(&RunKey::new(&initial.pin.namespace, &initial.pin.run_id))?;
        let mut stale_next = stale_run.clone();
        stale_next.revision += 1;
        assert!(writer
            .complete_task(CompleteTaskRequest {
                task: first,
                now: now + 10,
                expected_revision: stale_run.revision,
                run: stale_next,
                operation_id: "stale".into(),
                fingerprint: "stale".into(),
                add_tasks: vec![],
                result: None
            })
            .is_err());
        writer.recover_expired(now + 20)?;
        let reclaimed = writer
            .claim_task(&initial.pin.namespace, "default", "worker-b", now + 20, 10)?
            .ok_or(RuntimeError::NotFound)?;
        let mut completed =
            reader.read_run(&RunKey::new(&initial.pin.namespace, &initial.pin.run_id))?;
        let expected = completed.revision;
        completed.revision += 1;
        let request = CompleteTaskRequest {
            task: reclaimed,
            now: now + 20,
            expected_revision: expected,
            run: completed,
            operation_id: "complete".into(),
            fingerprint: "complete".into(),
            add_tasks: vec![],
            result: Some(json!({"ok": true})),
        };
        let committed = writer.complete_task(request.clone())?;
        assert!(!committed.replayed);
        let replayed = reader_complete(&reader, request)?;
        assert!(replayed.replayed);
        assert_eq!(replayed.run.revision, committed.run.revision);
        Ok(())
    }

    fn reader_complete<S: ExecutionStore>(
        store: &S,
        request: CompleteTaskRequest,
    ) -> Result<CommitResult, RuntimeError> {
        store.complete_task(request)
    }
}

pub trait Clock: Send + Sync {
    fn now_ms(&self) -> u64;
}
#[derive(Clone)]
pub struct ManualClock {
    now: Arc<Mutex<u64>>,
}
impl ManualClock {
    pub fn new(now: u64) -> Self {
        Self {
            now: Arc::new(Mutex::new(now)),
        }
    }
    pub fn advance(&self, ms: u64) {
        *self.now.lock().unwrap() += ms;
    }
}
impl Clock for ManualClock {
    fn now_ms(&self) -> u64 {
        *self.now.lock().unwrap()
    }
}

/// Wall-clock implementation of [`Clock`] using Unix epoch milliseconds.
#[derive(Clone, Copy, Default)]
pub struct SystemClock;
impl SystemClock {
    pub fn new() -> Self {
        Self
    }
}
impl Clock for SystemClock {
    fn now_ms(&self) -> u64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|elapsed| u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX))
            .unwrap_or(0)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ActivityCall {
    pub external_activity_id: String,
    pub input: Value,
}
pub type ActivityHandler = Arc<dyn Fn(ActivityCall) -> Result<Value, ActivityError> + Send + Sync>;
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ActivityError {
    Timeout(String),
    Failed { message: String, retryable: bool },
    ReconciliationRequired(String),
}
#[derive(Clone, Default)]
pub struct ActivityRegistry {
    pub version: String,
    handlers: HashMap<String, ActivityHandler>,
}
impl ActivityRegistry {
    pub fn new(version: impl Into<String>) -> Self {
        Self {
            version: version.into(),
            handlers: HashMap::new(),
        }
    }
    pub fn register<F>(&mut self, name: impl Into<String>, handler: F)
    where
        F: Fn(ActivityCall) -> Result<Value, ActivityError> + Send + Sync + 'static,
    {
        self.handlers.insert(name.into(), Arc::new(handler));
    }
}

#[derive(Clone)]
pub struct Runtime<S: ExecutionStore> {
    pub store: S,
    pub clock: Arc<dyn Clock>,
    pub registry: ActivityRegistry,
    pub limits: RuntimeLimits,
    pub lease_ms: u64,
}
impl<S: ExecutionStore> Runtime<S> {
    pub fn new(store: S, clock: Arc<dyn Clock>, registry: ActivityRegistry) -> Self {
        Self {
            store,
            clock,
            registry,
            limits: RuntimeLimits::default(),
            lease_ms: 30_000,
        }
    }
    pub fn start(
        &self,
        definition: DurableDefinition,
        run_id: impl Into<String>,
        input: Value,
        namespace: impl Into<String>,
    ) -> Result<RunSnapshot, RuntimeError> {
        validate_definition(&definition, &input, &self.limits)?;
        let run_id = run_id.into();
        let snapshot = canonical_definition_value(&definition)?;
        let pin = RunPin {
            namespace: namespace.into(),
            workflow_id: definition.workflow_id.clone(),
            run_id: run_id.clone(),
            definition_id: definition.definition_id.clone(),
            version: definition.version,
            definition_hash: snapshot_hash(&snapshot)
                .map_err(|e| RuntimeError::InvalidDefinition(e.to_string()))?,
            handler_registry_version: self.registry.version.clone(),
            snapshot: definition.clone(),
        };
        let now = self.clock.now_ms();
        let run = RunSnapshot {
            pin,
            input,
            status: Status::Running,
            stage: definition.initial_stage,
            operation_index: 0,
            revision: 0,
            activities: HashMap::new(),
            wait: None,
            timer: None,
            history: vec![],
            projections: HashMap::new(),
            terminal_output: None,
            reconciliation_required: false,
            created_at: now,
            updated_at: now,
            kernel_definition: None,
            signal_inbox: vec![],
            occurrence_counters: HashMap::new(),
        };
        self.store.create_run(
            run.clone(),
            "start",
            &format!(
                "{}:{}",
                run.pin.definition_hash,
                canonicalize_json(&run.input)
                    .map_err(|e| RuntimeError::InvalidDefinition(e.to_string()))?
            ),
        )?;
        self.pump_in(&run.pin.namespace, run_id)
    }
    pub fn start_with_kernel(
        &self,
        definition: DurableDefinition,
        run_id: impl Into<String>,
        input: Value,
        namespace: impl Into<String>,
        kernel_definition: FlowDefinition,
    ) -> Result<RunSnapshot, RuntimeError> {
        let run = self.start(definition, run_id, input, namespace)?;
        let mut pinned = run.clone();
        pinned.kernel_definition = Some(kernel_definition);
        self.commit_run(pinned, "pin-kernel", Value::Null, vec![])
    }
    pub fn query_in(&self, namespace: &str, run_id: &str) -> Result<RunSnapshot, RuntimeError> {
        self.store.read_run(&RunKey::new(namespace, run_id))
    }
    #[allow(clippy::never_loop)]
    pub fn pump_in(
        &self,
        namespace: &str,
        run_id: impl Into<String>,
    ) -> Result<RunSnapshot, RuntimeError> {
        let run_id = run_id.into();
        let mut run = self.store.read_run(&RunKey::new(namespace, &run_id))?;
        let actual_hash = snapshot_hash(&canonical_definition_value(&run.pin.snapshot)?)
            .map_err(|error| RuntimeError::InvalidDefinition(error.to_string()))?;
        if actual_hash != run.pin.definition_hash {
            return Err(RuntimeError::PinMismatch);
        }
        if run.pin.handler_registry_version != self.registry.version {
            return Err(RuntimeError::HandlerRegistryMismatch);
        }
        loop {
            if !matches!(run.status, Status::Running) {
                return Ok(run);
            }
            let stage = run
                .pin
                .snapshot
                .stages
                .get(&run.stage)
                .ok_or_else(|| RuntimeError::InvalidDefinition("unknown stage".into()))?;
            if run.operation_index >= stage.operations().len() {
                if stage.is_terminal() {
                    run.status = Status::Completed;
                    run.terminal_output = run
                        .activities
                        .iter()
                        .filter_map(|(id, activity)| {
                            activity.result.clone().map(|value| (id, value))
                        })
                        .max_by(|(left, _), (right, _)| left.cmp(right))
                        .map(|(_, value)| value);
                    return self.commit_run(run, "terminal", json!({"status":"completed"}), vec![]);
                }
                run.operation_index = 0;
                return Err(RuntimeError::InvalidDefinition(
                    "non-terminal stage has no next operation".into(),
                ));
            }
            let op = stage.operations()[run.operation_index].clone();
            match op {
                Operation::Activity {
                    id, handler, input, ..
                } => {
                    let counter_key = format!("{}:{}", run.stage, id);
                    let mut occurrence_number =
                        *run.occurrence_counters.get(&counter_key).unwrap_or(&0);
                    let mut occurrence_id = format!("{}:{}:{}", run.stage, id, occurrence_number);
                    if run
                        .activities
                        .get(&occurrence_id)
                        .is_some_and(|activity| activity.result.is_some())
                    {
                        occurrence_number += 1;
                        run.occurrence_counters
                            .insert(counter_key.clone(), occurrence_number);
                        occurrence_id = format!("{}:{}:{}", run.stage, id, occurrence_number);
                    }
                    let resolved =
                        resolve_bindings(&Value::Object(input.unwrap_or_default()), &run)?;
                    if !run.activities.contains_key(&occurrence_id) {
                        run.occurrence_counters
                            .insert(counter_key, occurrence_number);
                        run.activities.insert(
                            occurrence_id.clone(),
                            ActivityState {
                                occurrence_id: occurrence_id.clone(),
                                handler: handler.clone(),
                                attempt: 0,
                                result: None,
                                last_error: None,
                            },
                        );
                        let task = Task {
                            namespace: run.pin.namespace.clone(),
                            run_id: run_id.clone(),
                            queue: "default".into(),
                            occurrence_id: occurrence_id.clone(),
                            external_activity_id: format!(
                                "{}:{}:{}",
                                run.pin.namespace, run_id, occurrence_id
                            ),
                            handler,
                            registry_version: run.pin.handler_registry_version.clone(),
                            input: resolved,
                            attempt: 1,
                            available_at: self.clock.now_ms(),
                            lease: None,
                        };
                        return self.commit_run(run, "queue-activity", Value::Null, vec![task]);
                    }
                    return Ok(run);
                }
                Operation::WaitForEvent {
                    id,
                    event_type,
                    correlation,
                    deadline_ms,
                    on_success,
                    on_expiry,
                } => {
                    let correlation = resolve_bindings(
                        &Value::Object(
                            [(String::from("ref"), Value::String(correlation.r#ref))]
                                .into_iter()
                                .collect(),
                        ),
                        &run,
                    )?;
                    let wait_key = format!("{}:{}", run.stage, id);
                    let wait_number = *run.occurrence_counters.get(&wait_key).unwrap_or(&0);
                    let wait_occurrence = if wait_number == 0 {
                        wait_key.clone()
                    } else {
                        format!("{wait_key}:{wait_number}")
                    };
                    run.occurrence_counters.insert(wait_key, wait_number + 1);
                    run.wait = Some(WaitState {
                        occurrence_id: wait_occurrence,
                        event_type,
                        correlation: correlation.as_str().unwrap_or_default().into(),
                        deadline: self.clock.now_ms().saturating_add(deadline_ms),
                        on_success,
                        on_expiry,
                    });
                    if let Some(index) = run.signal_inbox.iter().position(|receipt| {
                        !receipt.applied
                            && receipt.occurrence_id == run.wait.as_ref().unwrap().occurrence_id
                            && receipt.event_type == run.wait.as_ref().unwrap().event_type
                            && receipt.correlation == run.wait.as_ref().unwrap().correlation
                            && receipt.received_at < run.wait.as_ref().unwrap().deadline
                    }) {
                        let receipt = run.signal_inbox[index].clone();
                        run.signal_inbox[index].applied = true;
                        run.history.push(HistoryEntry {
                            sequence: run.history.len() as u64,
                            at: self.clock.now_ms(),
                            kind: "event.received".into(),
                            data: receipt.payload,
                        });
                        run.stage = run.wait.as_ref().unwrap().on_success.clone();
                        run.operation_index = 0;
                        run.wait = None;
                        run.status = Status::Running;
                        self.commit_run(run, "early-signal", Value::Null, vec![])?;
                        return self.pump_in(namespace, &run_id);
                    }
                    run.status = Status::Waiting;
                    return self.commit_run(run, "wait", Value::Null, vec![]);
                }
                Operation::Sleep {
                    id,
                    duration_ms,
                    next,
                } => {
                    run.timer = Some(TimerState {
                        occurrence_id: format!("{}:{}", run.stage, id),
                        deadline: self.clock.now_ms().saturating_add(duration_ms),
                        next_stage: next,
                    });
                    run.status = Status::Waiting;
                    return self.commit_run(run, "sleep", Value::Null, vec![]);
                }
                Operation::SleepUntil { id, until, next } => {
                    let deadline = resolve_bindings(
                        &Value::Object(
                            [(String::from("ref"), Value::String(until.r#ref))]
                                .into_iter()
                                .collect(),
                        ),
                        &run,
                    )?
                    .as_u64()
                    .ok_or_else(|| {
                        RuntimeError::InvalidBinding(
                            "sleepUntil is not a millisecond timestamp".into(),
                        )
                    })?;
                    run.timer = Some(TimerState {
                        occurrence_id: format!("{}:{}", run.stage, id),
                        deadline,
                        next_stage: next,
                    });
                    run.status = Status::Waiting;
                    return self.commit_run(run, "sleep-until", Value::Null, vec![]);
                }
            }
        }
    }
    pub fn poll_and_execute(&self, worker: &str) -> Result<Option<RunSnapshot>, RuntimeError> {
        self.poll_and_execute_on("default", worker)
    }
    /// Resumes every Running run in the namespace that a crash may have left at
    /// an operation boundary without queued work, by pumping its committed state.
    pub fn recover_in(&self, namespace: &str) -> Result<usize, RuntimeError> {
        let mut inspected = 0;
        for key in self.store.list_running(namespace)? {
            if key.namespace != namespace {
                continue;
            }
            let run = self.store.read_run(&key)?;
            if !matches!(run.status, Status::Running) {
                continue;
            }
            inspected += 1;
            self.pump_in(namespace, &key.run_id)?;
        }
        Ok(inspected)
    }
    pub fn poll_and_execute_on(
        &self,
        queue: &str,
        worker: &str,
    ) -> Result<Option<RunSnapshot>, RuntimeError> {
        self.poll_and_execute_in("test", queue, worker)
    }
    pub fn poll_and_execute_in(
        &self,
        namespace: &str,
        queue: &str,
        worker: &str,
    ) -> Result<Option<RunSnapshot>, RuntimeError> {
        let task = match self.store.claim_task(
            namespace,
            queue,
            worker,
            self.clock.now_ms(),
            self.lease_ms,
        )? {
            Some(task) => task,
            None => return Ok(None),
        };
        if task.registry_version != self.registry.version {
            return Err(RuntimeError::HandlerRegistryMismatch);
        }
        let claimed_run = self
            .store
            .read_run(&RunKey::new(&task.namespace, &task.run_id))?;
        verify_pinned_run(&claimed_run, &self.registry.version)?;
        let active_operation = claimed_run
            .pin
            .snapshot
            .stages
            .get(&claimed_run.stage)
            .and_then(|stage| stage.operations().get(claimed_run.operation_index));
        let claim_active = matches!(claimed_run.status, Status::Running)
            && matches!(active_operation, Some(Operation::Activity { id, .. })
                if task
                    .occurrence_id
                    .starts_with(&format!("{}:{}:", claimed_run.stage, id)))
            && claimed_run
                .activities
                .get(&task.occurrence_id)
                .is_some_and(|activity| activity.result.is_none());
        if !claim_active {
            return Ok(Some(claimed_run));
        }
        let timeout_ms = current_timeout(&claimed_run)?;
        let handler = self
            .registry
            .handlers
            .get(&task.handler)
            .ok_or(RuntimeError::HandlerRegistryMismatch)?
            .clone();
        let attempt_started = self.clock.now_ms();
        let handler_result = handler(ActivityCall {
            external_activity_id: task.external_activity_id.clone(),
            input: task.input.clone(),
        });
        let outcome = if self.clock.now_ms() >= attempt_started.saturating_add(timeout_ms) {
            Err(ActivityError::Timeout(format!(
                "attempt exceeded timeout_ms={timeout_ms}"
            )))
        } else {
            handler_result
        };

        // The handler runs without holding the store lock, so signals or other
        // commits may have advanced the run while it was in flight. Rebuild the
        // completion from the current revision and, on a CAS conflict, retry
        // only the write (never the handler) with a bounded budget.
        let mut conflicts = 0_u32;
        loop {
            let current = self
                .store
                .read_run(&RunKey::new(&task.namespace, &task.run_id))?;
            verify_pinned_run(&current, &self.registry.version)?;
            if current.pin != claimed_run.pin {
                return Err(RuntimeError::PinMismatch);
            }
            let still_active = matches!(current.status, Status::Running)
                && current.stage == claimed_run.stage
                && current.operation_index == claimed_run.operation_index
                && current
                    .activities
                    .get(&task.occurrence_id)
                    .is_some_and(|activity| activity.result.is_none());
            if !still_active {
                return Ok(Some(current));
            }
            let mut activity = current
                .activities
                .get(&task.occurrence_id)
                .cloned()
                .ok_or(RuntimeError::NotFound)?;
            let next_stage = current_next(&current)?;
            let (mut updated, add_tasks, result_value, operation, pump) = match &outcome {
                Ok(value) => {
                    let record = json!({"activityId": &task.external_activity_id, "attempt": task.attempt, "result": value});
                    if canonicalize_json(&record)
                        .map_err(|e| RuntimeError::ActivityFailed(e.to_string()))?
                        .len()
                        > self.limits.max_result_bytes
                    {
                        return Err(RuntimeError::LimitExceeded("maxResultBytes".into()));
                    }
                    activity.result = Some(value.clone());
                    activity.attempt = task.attempt;
                    let mut updated = current.clone();
                    updated
                        .activities
                        .insert(task.occurrence_id.clone(), activity);
                    if let Some(next_stage) = next_stage {
                        updated.stage = next_stage;
                        updated.operation_index = 0;
                    } else {
                        updated.operation_index += 1;
                    }
                    updated.status = Status::Running;
                    updated.wait = None;
                    (
                        updated,
                        vec![],
                        json!({"status": "succeeded"}),
                        "activity-complete",
                        true,
                    )
                }
                Err(error) => {
                    let retryable = matches!(
                        error,
                        ActivityError::Timeout(_)
                            | ActivityError::Failed {
                                retryable: true,
                                ..
                            }
                    );
                    let error_kind = if matches!(error, ActivityError::Timeout(_)) {
                        "ACTIVITY_TIMEOUT"
                    } else {
                        "ACTIVITY_FAILED"
                    };
                    let error_cause = format!("{error:?}");
                    let policy = current_retry(&current)?;
                    if retryable && task.attempt < policy.max_attempts {
                        let delay = ((policy.backoff_ms as f64)
                            * policy
                                .multiplier()
                                .powi((task.attempt.saturating_sub(1)) as i32))
                        .min(policy.max_backoff_ms as f64)
                            as u64;
                        activity.attempt = task.attempt;
                        activity.last_error = Some(format!("{error:?}"));
                        let mut updated = current.clone();
                        updated
                            .activities
                            .insert(task.occurrence_id.clone(), activity);
                        updated.history.push(HistoryEntry {
                            sequence: updated.history.len() as u64,
                            at: self.clock.now_ms(),
                            kind: error_kind.into(),
                            data: json!({"cause": error_cause}),
                        });
                        (
                            updated,
                            vec![Task {
                                available_at: self.clock.now_ms().saturating_add(delay),
                                attempt: task.attempt + 1,
                                lease: None,
                                ..task.clone()
                            }],
                            Value::Null,
                            "activity-retry",
                            false,
                        )
                    } else {
                        let mut updated = current.clone();
                        updated.status = {
                            if matches!(error, ActivityError::ReconciliationRequired(_)) {
                                updated.reconciliation_required = true;
                            }
                            Status::Failed
                        };
                        updated.history.push(HistoryEntry {
                            sequence: updated.history.len() as u64,
                            at: self.clock.now_ms(),
                            kind: if retryable {
                                "RETRY_EXHAUSTED"
                            } else {
                                error_kind
                            }
                            .into(),
                            data: json!({"kind": error_kind, "cause": error_cause}),
                        });
                        (updated, vec![], Value::Null, "activity-failed", false)
                    }
                }
            };
            let expected_revision = updated.revision;
            let completion_id = format!("{operation}:{}:{}", task.occurrence_id, task.attempt);
            let fingerprint = request_fingerprint(&completion_id, &updated, &result_value)?;
            updated.revision += 1;
            updated.updated_at = self.clock.now_ms();
            let committed = self.store.complete_task(CompleteTaskRequest {
                task: task.clone(),
                now: self.clock.now_ms(),
                expected_revision,
                run: updated,
                operation_id: completion_id,
                fingerprint,
                add_tasks,
                result: Some(result_value),
            });
            match committed {
                Ok(commit) => {
                    if pump {
                        return Ok(Some(self.pump_in(&task.namespace, &task.run_id)?));
                    }
                    return Ok(Some(commit.run));
                }
                Err(RuntimeError::Conflict { .. }) if conflicts < 16 => {
                    conflicts += 1;
                    continue;
                }
                Err(error) => return Err(error),
            }
        }
    }
    pub fn update(&self, request: KernelUpdateRequest) -> Result<RunSnapshot, RuntimeError> {
        let run = self.store.read_run(&request.key)?;
        let fingerprint = snapshot_hash(&json!({
            "expectedRevision": request.expected_revision,
            "command": request.command.clone(),
            "actor": request.trusted_actor.clone(),
            "facts": request.trusted_facts.clone(),
        }))
        .map_err(|error| RuntimeError::InvalidBinding(error.to_string()))?;
        if let Some(replayed) =
            self.store
                .replay_operation(&request.key, &request.operation_id, &fingerprint)?
        {
            return Ok(replayed.run);
        }
        let definition = run.kernel_definition.clone().ok_or_else(|| {
            RuntimeError::Unsupported("run has no pinned kernel definition".into())
        })?;
        let state = match run.projections.get("kernelState") {
            Some(value) => serde_json::from_value(value.clone())
                .map_err(|error| RuntimeError::InvalidBinding(error.to_string()))?,
            None => {
                build_initial_state(&definition).map_err(|_| RuntimeError::UnauthorizedUpdate)?
            }
        };
        let context = EvaluationContext {
            subject: request.subject,
            facts: request.trusted_facts,
            actor: request.trusted_actor,
            guards: request.guards,
            policies: request.policies,
        };
        let outcome = transition(&definition, &state, &request.command, &context)
            .map_err(|_| RuntimeError::UnauthorizedUpdate)?;
        if run.revision != request.expected_revision {
            return Err(RuntimeError::Conflict {
                expected: request.expected_revision,
                actual: run.revision,
            });
        }
        let mut updated = run.clone();
        updated.revision += 1;
        updated.updated_at = self.clock.now_ms();
        updated.projections.insert(
            "kernelState".into(),
            serde_json::to_value(outcome.state).unwrap(),
        );
        updated.history.push(HistoryEntry {
            sequence: updated.history.len() as u64,
            at: updated.updated_at,
            kind: "update.applied".into(),
            data: serde_json::to_value(outcome.transition).unwrap(),
        });
        self.store
            .commit(CommitRequest {
                run_id: request.key.run_id,
                expected_revision: request.expected_revision,
                operation_id: request.operation_id,
                fingerprint,
                run: updated,
                add_tasks: vec![],
                result: Some(json!({"status":"applied"})),
            })
            .map(|result| result.run)
    }
    #[allow(clippy::too_many_arguments)]
    pub fn signal(
        &self,
        namespace: &str,
        run_id: &str,
        event_id: &str,
        occurrence_id: &str,
        event_type: &str,
        correlation: &str,
        payload: Value,
    ) -> Result<RunSnapshot, RuntimeError> {
        let content = json!({"eventId": event_id, "occurrenceId": occurrence_id, "eventType": event_type, "correlation": correlation, "payload": payload});
        if canonicalize_json(&content)
            .map_err(|e| RuntimeError::InvalidBinding(e.to_string()))?
            .len()
            > self.limits.max_event_bytes
        {
            return Err(RuntimeError::LimitExceeded("maxEventBytes".into()));
        }
        let mut run = self.store.read_run(&RunKey::new(namespace, run_id))?;
        let wait = run.wait.clone();
        let fingerprint =
            snapshot_hash(&content).map_err(|e| RuntimeError::InvalidBinding(e.to_string()))?;
        let operation_id = format!("signal:{event_id}");
        if let Some(replayed) = self.store.replay_operation(
            &RunKey::new(namespace, run_id),
            &operation_id,
            &fingerprint,
        )? {
            let current = self.store.read_run(&RunKey::new(namespace, run_id))?;
            if matches!(current.status, Status::Running)
                && current.pin.handler_registry_version == self.registry.version
            {
                self.pump_in(namespace, run_id)?;
            }
            return Ok(replayed.run);
        }
        let valid = wait.as_ref().is_some_and(|current| {
            current.occurrence_id == occurrence_id
                && current.event_type == event_type
                && current.correlation == correlation
        });
        let before_deadline = wait
            .as_ref()
            .is_some_and(|current| self.clock.now_ms() < current.deadline);
        if !before_deadline {
            if let Some(expired_wait) = wait.clone() {
                run.wait = None;
                run.stage = expired_wait.on_expiry;
                run.operation_index = 0;
                run.status = Status::Running;
                run.history.push(HistoryEntry {
                    sequence: run.history.len() as u64,
                    at: self.clock.now_ms(),
                    kind: "WAIT_EXPIRED".into(),
                    data: Value::Null,
                });
            }
        }
        if !valid || !before_deadline {
            run.signal_inbox.push(SignalReceipt {
                event_id: event_id.into(),
                key: RunKey::new(namespace, run_id),
                occurrence_id: occurrence_id.into(),
                event_type: event_type.into(),
                correlation: correlation.into(),
                payload,
                received_at: self.clock.now_ms(),
                applied: false,
            });
            let committed = self.commit_run_with_id(
                run,
                &operation_id,
                &fingerprint,
                json!({"status":"late"}),
                vec![],
            )?;
            if before_deadline {
                return Ok(committed);
            }
            self.pump_in(namespace, run_id)?;
            return Ok(committed);
        }
        let wait = wait.expect("validated wait");
        run.signal_inbox.push(SignalReceipt {
            event_id: event_id.into(),
            key: RunKey::new(namespace, run_id),
            occurrence_id: occurrence_id.into(),
            event_type: event_type.into(),
            correlation: correlation.into(),
            payload: payload.clone(),
            received_at: self.clock.now_ms(),
            applied: true,
        });
        run.history.push(HistoryEntry {
            sequence: run.history.len() as u64,
            at: self.clock.now_ms(),
            kind: "event.received".into(),
            data: payload,
        });
        run.stage = wait.on_success;
        run.operation_index = 0;
        run.wait = None;
        run.status = Status::Running;
        let committed = self.commit_run_with_id(
            run,
            &operation_id,
            &fingerprint,
            json!({"status":"accepted"}),
            vec![],
        )?;
        self.pump_in(namespace, run_id)?;
        Ok(committed)
    }
    pub fn tick(&self, namespace: &str, run_id: &str) -> Result<RunSnapshot, RuntimeError> {
        let run = self.store.read_run(&RunKey::new(namespace, run_id))?;
        if let Some(wait) = &run.wait {
            if self.clock.now_ms() >= wait.deadline {
                self.expire(run)?;
                return self.pump_in(namespace, run_id);
            }
        }
        if let Some(timer) = run.timer.clone() {
            if self.clock.now_ms() >= timer.deadline {
                let mut updated = run;
                updated.timer = None;
                updated.stage = timer.next_stage.ok_or_else(|| {
                    RuntimeError::InvalidDefinition("timer missing next stage".into())
                })?;
                updated.operation_index = 0;
                updated.status = Status::Running;
                self.commit_run(updated, "timer", Value::Null, vec![])?;
                return self.pump_in(namespace, run_id);
            }
        }
        Ok(run)
    }
    pub fn cancel(&self, namespace: &str, run_id: &str) -> Result<RunSnapshot, RuntimeError> {
        let mut run = self.store.read_run(&RunKey::new(namespace, run_id))?;
        if matches!(
            run.status,
            Status::Completed | Status::Failed | Status::Cancelled | Status::Terminated
        ) {
            return Ok(run);
        }
        run.status = Status::Cancelled;
        run.wait = None;
        run.timer = None;
        run.history.push(HistoryEntry {
            sequence: run.history.len() as u64,
            at: self.clock.now_ms(),
            kind: "WORKFLOW_CANCELLED".into(),
            data: Value::Null,
        });
        self.commit_run(run, "cancel", json!({"status":"cancelled"}), vec![])
    }
    pub fn terminate(&self, namespace: &str, run_id: &str) -> Result<RunSnapshot, RuntimeError> {
        let mut run = self.store.read_run(&RunKey::new(namespace, run_id))?;
        run.status = Status::Terminated;
        run.reconciliation_required = !run.activities.values().all(|a| a.result.is_some());
        run.wait = None;
        run.timer = None;
        run.history.push(HistoryEntry {
            sequence: run.history.len() as u64,
            at: self.clock.now_ms(),
            kind: "WORKFLOW_TERMINATED".into(),
            data: Value::Null,
        });
        self.commit_run(run, "terminate", json!({"status":"terminated"}), vec![])
    }
    fn expire(&self, mut run: RunSnapshot) -> Result<RunSnapshot, RuntimeError> {
        let wait = run.wait.take().ok_or(RuntimeError::DeadlineExpired)?;
        run.stage = wait.on_expiry;
        run.operation_index = 0;
        run.status = Status::Running;
        run.history.push(HistoryEntry {
            sequence: run.history.len() as u64,
            at: self.clock.now_ms(),
            kind: "WAIT_EXPIRED".into(),
            data: Value::Null,
        });
        self.commit_run(run, "wait-expiry", json!({"status":"expired"}), vec![])
    }
    fn commit_run(
        &self,
        mut run: RunSnapshot,
        operation_id: &str,
        result: Value,
        tasks: Vec<Task>,
    ) -> Result<RunSnapshot, RuntimeError> {
        run.updated_at = self.clock.now_ms();
        let commit_id = format!("{}:{}:{}", run.pin.namespace, operation_id, run.revision);
        let fingerprint = request_fingerprint(operation_id, &run, &result)?;
        self.commit_run_with_id(run, &commit_id, &fingerprint, result, tasks)
    }
    fn commit_run_with_id(
        &self,
        mut run: RunSnapshot,
        operation_id: &str,
        fingerprint: &str,
        result: Value,
        tasks: Vec<Task>,
    ) -> Result<RunSnapshot, RuntimeError> {
        let old = run.revision;
        run.revision += 1;
        run.updated_at = self.clock.now_ms();
        self.store
            .commit(CommitRequest {
                run_id: run.pin.run_id.clone(),
                expected_revision: old,
                operation_id: operation_id.into(),
                fingerprint: fingerprint.into(),
                run: run.clone(),
                add_tasks: tasks,
                result: Some(result),
            })
            .map(|r| r.run)
    }
}
fn request_fingerprint(
    operation_id: &str,
    run: &RunSnapshot,
    result: &Value,
) -> Result<String, RuntimeError> {
    let value = json!({
        "operationId": operation_id,
        "revision": run.revision,
        "run": run,
        "result": result,
    });
    snapshot_hash(&value).map_err(|error| RuntimeError::InvalidBinding(error.to_string()))
}
fn operation_id(op: &Operation) -> &str {
    match op {
        Operation::Activity { id, .. }
        | Operation::WaitForEvent { id, .. }
        | Operation::Sleep { id, .. }
        | Operation::SleepUntil { id, .. } => id,
    }
}
fn current_retry(run: &RunSnapshot) -> Result<RetryPolicy, RuntimeError> {
    let stage = run
        .pin
        .snapshot
        .stages
        .get(&run.stage)
        .ok_or_else(|| RuntimeError::InvalidDefinition("unknown stage".into()))?;
    match &stage.operations()[run.operation_index] {
        Operation::Activity { retry, .. } => Ok(retry.clone()),
        _ => Err(RuntimeError::InvalidDefinition("not an activity".into())),
    }
}
fn current_timeout(run: &RunSnapshot) -> Result<u64, RuntimeError> {
    let stage = run
        .pin
        .snapshot
        .stages
        .get(&run.stage)
        .ok_or_else(|| RuntimeError::InvalidDefinition("unknown stage".into()))?;
    match &stage.operations()[run.operation_index] {
        Operation::Activity { timeout_ms, .. } => Ok(*timeout_ms),
        _ => Err(RuntimeError::InvalidDefinition("not an activity".into())),
    }
}
fn current_next(run: &RunSnapshot) -> Result<Option<String>, RuntimeError> {
    let stage = run
        .pin
        .snapshot
        .stages
        .get(&run.stage)
        .ok_or_else(|| RuntimeError::InvalidDefinition("unknown stage".into()))?;
    match &stage.operations()[run.operation_index] {
        Operation::Activity { next, .. } | Operation::Sleep { next, .. } => Ok(next.clone()),
        Operation::SleepUntil { next, .. } => Ok(next.clone()),
        Operation::WaitForEvent { on_success, .. } => Ok(Some(on_success.clone())),
    }
}
fn resolve_bindings(value: &Value, run: &RunSnapshot) -> Result<Value, RuntimeError> {
    match value {
        Value::Object(object) if object.len() == 1 && object.contains_key("ref") => {
            let reference = object["ref"]
                .as_str()
                .ok_or_else(|| RuntimeError::InvalidBinding("ref must be a string".into()))?;
            let parts: Vec<_> = reference
                .strip_prefix("$.")
                .ok_or_else(|| RuntimeError::InvalidBinding(reference.into()))?
                .split('.')
                .collect();
            if parts.len() < 2 {
                return Err(RuntimeError::InvalidBinding(reference.into()));
            }
            let value = match parts[0] {
                "input" => lookup(&run.input, &parts[1..]),
                "run" => match parts[1] {
                    "runId" => Some(Value::String(run.pin.run_id.clone())),
                    "workflowId" => Some(Value::String(run.pin.workflow_id.clone())),
                    "definitionId" => Some(Value::String(run.pin.definition_id.clone())),
                    "definitionVersion" => Some(Value::from(run.pin.version)),
                    "namespace" => Some(Value::String(run.pin.namespace.clone())),
                    _ => None,
                },
                "activities" => {
                    if parts.len() == 3 && parts[2] == "result" {
                        latest_activity_result(run, parts[1])
                    } else {
                        None
                    }
                }
                _ => None,
            };
            value.ok_or_else(|| RuntimeError::InvalidBinding(reference.into()))
        }
        Value::Array(values) => Ok(Value::Array(
            values
                .iter()
                .map(|v| resolve_bindings(v, run))
                .collect::<Result<_, _>>()?,
        )),
        Value::Object(object) => Ok(Value::Object(
            object
                .iter()
                .map(|(k, v)| Ok((k.clone(), resolve_bindings(v, run)?)))
                .collect::<Result<_, RuntimeError>>()?,
        )),
        _ => Ok(value.clone()),
    }
}
fn lookup(value: &Value, parts: &[&str]) -> Option<Value> {
    if parts.is_empty() {
        return Some(value.clone());
    }
    match value {
        Value::Object(o) => o.get(parts[0]).and_then(|v| lookup(v, &parts[1..])),
        _ => None,
    }
}
fn latest_activity_result(run: &RunSnapshot, activity_id: &str) -> Option<Value> {
    let mut best: Option<(u64, &Value)> = None;
    for stage in run.pin.snapshot.stages.keys() {
        let prefix = format!("{stage}:{activity_id}:");
        for activity in run.activities.values() {
            let Some(suffix) = activity.occurrence_id.strip_prefix(&prefix) else {
                continue;
            };
            let (Ok(number), Some(result)) = (suffix.parse::<u64>(), activity.result.as_ref())
            else {
                continue;
            };
            if best
                .as_ref()
                .is_none_or(|(best_number, _)| number >= *best_number)
            {
                best = Some((number, result));
            }
        }
    }
    best.map(|(_, result)| result.clone())
}
const KNOWN_CAPABILITIES: &[&str] = &[
    "durable-activities",
    "retries",
    "events",
    "waits",
    "timers",
    "status",
    "terminal-output",
    "output-reuse",
    "signals",
    "updates",
    "queries",
    "task-queues",
    "lease-fencing",
    "lifecycle-controls",
    "cancellation",
    "strict-deadline-ordering",
    "history",
    "synchronous-updates",
];
const MAX_DURATION_MS: u64 = 2_147_483_647;
fn valid_id_chars(value: &str, max_len: usize, allow_slash: bool) -> bool {
    let bytes = value.as_bytes();
    !bytes.is_empty()
        && bytes.len() <= max_len
        && bytes[0].is_ascii_alphanumeric()
        && bytes[1..].iter().all(|byte| {
            byte.is_ascii_alphanumeric()
                || matches!(byte, b'.' | b'_' | b':' | b'-')
                || (allow_slash && *byte == b'/')
        })
}
fn valid_stable_id(value: &str) -> bool {
    valid_id_chars(value, 128, false)
}
fn valid_handler_name(value: &str) -> bool {
    valid_id_chars(value, 192, true)
}
fn valid_ref_segment(segment: &str) -> bool {
    let bytes = segment.as_bytes();
    !bytes.is_empty()
        && (bytes[0].is_ascii_alphabetic() || bytes[0] == b'_')
        && bytes[1..]
            .iter()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-'))
}
fn check_binding_ref(reference: &str, activity_ids: &HashSet<String>) -> Result<(), RuntimeError> {
    let Some(body) = reference.strip_prefix("$.") else {
        return Err(RuntimeError::InvalidBinding(reference.into()));
    };
    let segments: Vec<&str> = body.split('.').collect();
    if segments.len() < 2 || segments.iter().any(|part| !valid_ref_segment(part)) {
        return Err(RuntimeError::InvalidBinding(reference.into()));
    }
    match segments[0] {
        "input" => Ok(()),
        "run" => match segments[1] {
            "runId" | "workflowId" | "definitionId" | "definitionVersion" | "namespace" => Ok(()),
            _ => Err(RuntimeError::InvalidBinding(reference.into())),
        },
        "activities" => {
            if segments.len() != 3 || segments[2] != "result" {
                return Err(RuntimeError::InvalidBinding(reference.into()));
            }
            if !activity_ids.contains(segments[1]) {
                return Err(RuntimeError::InvalidBinding(reference.into()));
            }
            Ok(())
        }
        _ => Err(RuntimeError::InvalidBinding(reference.into())),
    }
}
fn validate_binding_value(
    value: &Value,
    activity_ids: &HashSet<String>,
) -> Result<(), RuntimeError> {
    match value {
        Value::Array(items) => {
            for item in items {
                validate_binding_value(item, activity_ids)?;
            }
            Ok(())
        }
        Value::Object(map) => {
            if map.contains_key("ref") {
                if map.len() != 1 {
                    return Err(RuntimeError::InvalidBinding(
                        "binding object must contain only ref".into(),
                    ));
                }
                let reference = map
                    .get("ref")
                    .and_then(Value::as_str)
                    .ok_or_else(|| RuntimeError::InvalidBinding("ref must be a string".into()))?;
                return check_binding_ref(reference, activity_ids);
            }
            for child in map.values() {
                validate_binding_value(child, activity_ids)?;
            }
            Ok(())
        }
        _ => Ok(()),
    }
}
fn validate_target(
    definition: &DurableDefinition,
    target: Option<&str>,
) -> Result<(), RuntimeError> {
    if let Some(target) = target {
        if !valid_stable_id(target) || !definition.stages.contains_key(target) {
            return Err(RuntimeError::InvalidDefinition(
                "unknown stage target".into(),
            ));
        }
    }
    Ok(())
}
fn validate_definition(
    definition: &DurableDefinition,
    input: &Value,
    limits: &RuntimeLimits,
) -> Result<(), RuntimeError> {
    if definition.format != "flowkit.durable/v1"
        || definition.stages.is_empty()
        || !definition.stages.contains_key(&definition.initial_stage)
        || !valid_stable_id(&definition.workflow_id)
        || !valid_stable_id(&definition.definition_id)
        || !valid_stable_id(&definition.initial_stage)
    {
        return Err(RuntimeError::InvalidDefinition(
            "invalid durable/v1 definition".into(),
        ));
    }
    let input_bytes = canonicalize_json(input)
        .map_err(|e| RuntimeError::InvalidDefinition(e.to_string()))?
        .len();
    if input_bytes > limits.max_input_bytes {
        return Err(RuntimeError::LimitExceeded("maxInputBytes".into()));
    }
    let mut declared_capabilities = HashSet::new();
    for capability in &definition.capabilities {
        if !declared_capabilities.insert(capability.as_str()) {
            return Err(RuntimeError::InvalidDefinition(format!(
                "duplicate capability {capability}"
            )));
        }
        if !KNOWN_CAPABILITIES.contains(&capability.as_str()) {
            return Err(RuntimeError::InvalidDefinition(format!(
                "unsupported capability {capability}"
            )));
        }
    }
    let mut operation_ids = HashSet::new();
    let mut activity_ids = HashSet::new();
    let mut required_capabilities = HashSet::new();
    for (stage_name, stage) in &definition.stages {
        if !valid_stable_id(stage_name) {
            return Err(RuntimeError::InvalidDefinition(
                "invalid stage identifier".into(),
            ));
        }
        for op in stage.operations() {
            let id = operation_id(op);
            if !valid_stable_id(id) {
                return Err(RuntimeError::InvalidDefinition(
                    "invalid operation identifier".into(),
                ));
            }
            if !operation_ids.insert(id) {
                return Err(RuntimeError::InvalidDefinition(
                    "duplicate operation id".into(),
                ));
            }
            match op {
                Operation::Activity {
                    handler,
                    retry,
                    timeout_ms,
                    ..
                } => {
                    if !valid_handler_name(handler) {
                        return Err(RuntimeError::InvalidDefinition(
                            "invalid handler name".into(),
                        ));
                    }
                    if retry.max_attempts == 0 || retry.max_attempts > 1000 {
                        return Err(RuntimeError::InvalidDefinition(
                            "invalid retry maxAttempts".into(),
                        ));
                    }
                    if retry.backoff_ms > MAX_DURATION_MS
                        || retry.max_backoff_ms > MAX_DURATION_MS
                        || retry.max_backoff_ms < retry.backoff_ms
                    {
                        return Err(RuntimeError::InvalidDefinition(
                            "invalid retry backoff bounds".into(),
                        ));
                    }
                    if let Some(multiplier) = retry.multiplier {
                        if !multiplier.is_finite() || !(1.0..=100.0).contains(&multiplier) {
                            return Err(RuntimeError::InvalidDefinition(
                                "invalid retry multiplier".into(),
                            ));
                        }
                    }
                    if *timeout_ms == 0 || *timeout_ms > MAX_DURATION_MS {
                        return Err(RuntimeError::InvalidDefinition(
                            "invalid activity timeoutMs".into(),
                        ));
                    }
                    activity_ids.insert(id.to_string());
                    required_capabilities.insert("durable-activities");
                    required_capabilities.insert("retries");
                }
                Operation::WaitForEvent {
                    event_type,
                    deadline_ms,
                    ..
                } => {
                    if !valid_stable_id(event_type)
                        || *deadline_ms == 0
                        || *deadline_ms > MAX_DURATION_MS
                    {
                        return Err(RuntimeError::InvalidDefinition(
                            "invalid waitForEvent configuration".into(),
                        ));
                    }
                    required_capabilities.insert("events");
                    required_capabilities.insert("waits");
                }
                Operation::Sleep { duration_ms, .. } => {
                    if *duration_ms == 0 || *duration_ms > MAX_DURATION_MS {
                        return Err(RuntimeError::InvalidDefinition(
                            "invalid sleep durationMs".into(),
                        ));
                    }
                    required_capabilities.insert("timers");
                }
                Operation::SleepUntil { .. } => {
                    required_capabilities.insert("timers");
                }
            }
        }
    }
    for required in &required_capabilities {
        if !declared_capabilities.contains(required) {
            return Err(RuntimeError::InvalidDefinition(format!(
                "missing required capability {required}"
            )));
        }
    }
    for stage in definition.stages.values() {
        for op in stage.operations() {
            match op {
                Operation::Activity { input, next, .. } => {
                    if let Some(object) = input {
                        for value in object.values() {
                            validate_binding_value(value, &activity_ids)?;
                        }
                    }
                    validate_target(definition, next.as_deref())?;
                }
                Operation::WaitForEvent {
                    correlation,
                    on_success,
                    on_expiry,
                    ..
                } => {
                    check_binding_ref(&correlation.r#ref, &activity_ids)?;
                    validate_target(definition, Some(on_success))?;
                    validate_target(definition, Some(on_expiry))?;
                }
                Operation::Sleep { next, .. } => {
                    validate_target(definition, next.as_deref())?;
                }
                Operation::SleepUntil { until, next, .. } => {
                    check_binding_ref(&until.r#ref, &activity_ids)?;
                    validate_target(definition, next.as_deref())?;
                }
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fixture() -> DurableDefinition {
        serde_json::from_str(include_str!(
            "../../../test/conformance/fixtures/portable-approval.json"
        ))
        .unwrap()
    }
    fn runtime() -> (Runtime<MemoryStore>, ManualClock) {
        let clock = ManualClock::new(1_000);
        let mut registry = ActivityRegistry::new("handlers-v1");
        registry.register("prepare.v1", |input| Ok(json!({"prepared": input})));
        registry.register("publish.v1", |_| Ok(json!({"published": true})));
        let clock_clone = clock.clone();
        (
            Runtime::new(MemoryStore::default(), Arc::new(clock_clone), registry),
            clock,
        )
    }
    fn kernel_definition() -> FlowDefinition {
        FlowDefinition {
            id: "kernel-v1".into(),
            version: 1,
            roles: vec![],
            tracks: HashMap::new(),
            initial_stage: "pending".into(),
            initial_status: Some("pending".into()),
            actions: HashMap::from([(
                "approve".into(),
                flowkit_core::ActionDef {
                    to: "done".into(),
                    kind: None,
                    status: Some("approved".into()),
                    pending_role: None,
                    tracks: HashMap::new(),
                    guards: vec![],
                    policy: None,
                },
            )]),
            stages: HashMap::from([
                ("pending".into(), flowkit_core::StageDef::default()),
                (
                    "done".into(),
                    flowkit_core::StageDef {
                        final_stage: true,
                        ..Default::default()
                    },
                ),
            ]),
        }
    }
    fn update_request(run: &RunSnapshot, operation_id: &str, action: &str) -> KernelUpdateRequest {
        KernelUpdateRequest {
            key: RunKey::from(run),
            operation_id: operation_id.into(),
            expected_revision: run.revision,
            definition: None,
            command: FlowCommand {
                action: action.into(),
                actor_id: Some("actor-1".into()),
                comment: None,
                payload: None,
            },
            subject: JsonObject::new(),
            trusted_facts: JsonObject::new(),
            trusted_actor: Some(Actor {
                id: "actor-1".into(),
                roles: vec![],
                organization_id: None,
            }),
            guards: HashMap::new(),
            policies: HashMap::new(),
        }
    }
    #[test]
    fn portable_approval_is_generic_and_absent_approval_expires() {
        let (runtime, clock) = runtime();
        let run = runtime
            .start(fixture(), "run-1", json!({"request":"x"}), "test")
            .unwrap();
        assert_eq!(run.status, Status::Running);
        runtime.poll_and_execute("worker").unwrap();
        let waiting = runtime.query_in("test", "run-1").unwrap();
        assert_eq!(waiting.status, Status::Waiting);
        clock.advance(60_000);
        let expired = runtime.tick("test", "run-1").unwrap();
        assert_eq!(expired.stage, "expired");
        assert_eq!(expired.history.last().unwrap().kind, "WAIT_EXPIRED");
    }
    #[test]
    fn retry_keeps_stable_occurrence_and_approval_publishes() {
        let (runtime, clock) = runtime();
        let first = Arc::new(Mutex::new(true));
        let first_clone = first.clone();
        let mut registry = ActivityRegistry::new("handlers-v1");
        registry.register("prepare.v1", move |_| {
            if *first_clone.lock().unwrap() {
                *first_clone.lock().unwrap() = false;
                Err(ActivityError::Failed {
                    message: "transient".into(),
                    retryable: true,
                })
            } else {
                Ok(json!({"prepared": true}))
            }
        });
        registry.register("publish.v1", |_| Ok(json!({"published": true})));
        let runtime = Runtime::new(runtime.store.clone(), runtime.clock.clone(), registry);
        runtime
            .start(fixture(), "run-2", json!({"request":"x"}), "test")
            .unwrap();
        runtime.poll_and_execute("worker").unwrap();
        clock.advance(100);
        runtime.poll_and_execute("worker").unwrap();
        let waiting = runtime.query_in("test", "run-2").unwrap();
        assert_eq!(waiting.activities.values().next().unwrap().attempt, 2);
        runtime
            .signal(
                "test",
                "run-2",
                "event-run-2-1",
                "prepare:approval",
                "approval.received",
                "run-2",
                json!({"approved": true}),
            )
            .unwrap();
        clock.advance(1000);
        runtime.tick("test", "run-2").unwrap();
        runtime.poll_and_execute("worker").unwrap();
        assert_eq!(
            runtime.query_in("test", "run-2").unwrap().status,
            Status::Completed
        );
    }
    #[test]
    fn read_only_query_and_lifecycle_are_fenced() {
        let (runtime, _clock) = runtime();
        runtime
            .start(fixture(), "run-3", json!({"request":"x"}), "test")
            .unwrap();
        let before = runtime.query_in("test", "run-3").unwrap().revision;
        runtime.query_in("test", "run-3").unwrap();
        assert_eq!(runtime.query_in("test", "run-3").unwrap().revision, before);
        let terminated = runtime.terminate("test", "run-3").unwrap();
        assert_eq!(terminated.status, Status::Terminated);
        assert!(terminated.reconciliation_required);
    }
    #[test]
    fn publication_timeout_is_not_wait_expiry() {
        let clock = ManualClock::new(1_000);
        let mut registry = ActivityRegistry::new("handlers-v1");
        registry.register("prepare.v1", |_| Ok(json!({"prepared": true})));
        registry.register("publish.v1", |_| {
            Err(ActivityError::Timeout("publisher deadline".into()))
        });
        let runtime = Runtime::new(MemoryStore::default(), Arc::new(clock.clone()), registry);
        runtime
            .start(fixture(), "run-timeout", json!({"request":"x"}), "test")
            .unwrap();
        runtime.poll_and_execute("worker").unwrap();
        runtime
            .signal(
                "test",
                "run-timeout",
                "event-run-timeout-1",
                "prepare:approval",
                "approval.received",
                "run-timeout",
                json!({"approved": true}),
            )
            .unwrap();
        clock.advance(1_000);
        runtime.tick("test", "run-timeout").unwrap();
        let failed = runtime.poll_and_execute("worker").unwrap().unwrap();
        assert_eq!(failed.status, Status::Failed);
        assert_ne!(failed.history.last().unwrap().kind, "WAIT_EXPIRED");
    }
    #[test]
    fn red_stale_completion_after_lease_expiry_is_rejected() {
        let (runtime, clock) = runtime();
        runtime
            .start(fixture(), "run-stale", json!({"request":"x"}), "test")
            .unwrap();
        let task = runtime
            .store
            .claim_task("test", "default", "worker", clock.now_ms(), 10)
            .unwrap()
            .unwrap();
        clock.advance(10);
        let mut updated = runtime.query_in("test", "run-stale").unwrap();
        let expected_revision = updated.revision;
        updated.revision += 1;
        assert!(runtime
            .store
            .complete_task(CompleteTaskRequest {
                task,
                now: clock.now_ms(),
                expected_revision,
                run: updated,
                operation_id: "stale-completion".into(),
                fingerprint: "stale-completion".into(),
                add_tasks: vec![],
                result: Some(Value::Null),
            })
            .is_err());
    }
    #[test]
    fn red_registry_version_is_checked_before_handler_io() {
        let (runtime, clock) = runtime();
        runtime
            .start(fixture(), "run-registry", json!({"request":"x"}), "test")
            .unwrap();
        let calls = Arc::new(Mutex::new(0_u32));
        let calls_clone = calls.clone();
        let mut registry = ActivityRegistry::new("handlers-v2");
        registry.register("prepare.v1", move |_| {
            *calls_clone.lock().unwrap() += 1;
            Ok(json!({"prepared": true}))
        });
        let changed = Runtime::new(runtime.store.clone(), Arc::new(clock), registry);
        assert!(matches!(
            changed.poll_and_execute("worker"),
            Err(RuntimeError::HandlerRegistryMismatch)
        ));
        assert_eq!(*calls.lock().unwrap(), 0);
    }
    #[test]
    fn independent_store_contract_has_atomic_conflict_and_reclaim() {
        let (runtime, clock) = runtime();
        let run = runtime
            .start(fixture(), "run-4", json!({"request":"x"}), "test")
            .unwrap();
        let task = Task {
            namespace: "test".into(),
            run_id: "run-4".into(),
            queue: "default".into(),
            occurrence_id: "prepare:prepare:0".into(),
            external_activity_id: "test:run-4:prepare:prepare:0".into(),
            handler: "prepare.v1".into(),
            registry_version: "handlers-v1".into(),
            input: json!({"request":"x"}),
            attempt: 1,
            available_at: clock.now_ms(),
            lease: None,
        };
        let shared = MemoryStore::default();
        let mut initial = run;
        initial.revision = 0;
        store_contract::run(|| shared.clone(), initial, task, clock.now_ms()).unwrap();
    }

    #[test]
    fn red_same_run_id_in_different_namespaces_is_independently_addressable() {
        let (runtime, _clock) = runtime();
        runtime
            .start(fixture(), "same-run", json!({"request":"a"}), "namespace-a")
            .unwrap();
        runtime
            .start(fixture(), "same-run", json!({"request":"b"}), "namespace-b")
            .unwrap();
        assert_eq!(
            runtime.query_in("namespace-a", "same-run").unwrap().input["request"],
            "a"
        );
        assert_eq!(
            runtime.query_in("namespace-b", "same-run").unwrap().input["request"],
            "b"
        );
    }

    #[test]
    fn concurrent_claims_have_one_winner_and_replay_is_stable() {
        let (runtime, clock) = runtime();
        runtime
            .start(fixture(), "concurrent", json!({"request":"x"}), "test")
            .unwrap();
        let store = runtime.store.clone();
        let barrier = Arc::new(std::sync::Barrier::new(2));
        let mut handles = Vec::new();
        for owner in ["worker-a", "worker-b"] {
            let store = store.clone();
            let barrier = barrier.clone();
            handles.push(std::thread::spawn(move || {
                barrier.wait();
                store.claim_task("test", "default", owner, 1_000, 10)
            }));
        }
        let claims = handles
            .into_iter()
            .map(|handle| handle.join().unwrap().unwrap())
            .filter(|claim| claim.is_some())
            .count();
        assert_eq!(claims, 1);
        let task = store
            .claim_task("test", "default", "worker-c", clock.now_ms() + 10, 10)
            .unwrap()
            .unwrap();
        assert_ne!(task.lease.as_ref().unwrap().owner, "worker-a");
    }

    #[test]
    fn update_replays_after_transition_and_changed_request_conflicts() {
        let (runtime, _clock) = runtime();
        let run = runtime
            .start_with_kernel(
                fixture(),
                "update",
                json!({"request":"x"}),
                "test",
                kernel_definition(),
            )
            .unwrap();
        let applied = runtime
            .update(update_request(&run, "update-1", "approve"))
            .unwrap();
        let replayed = runtime
            .update(update_request(&run, "update-1", "approve"))
            .unwrap();
        assert_eq!(replayed.revision, applied.revision);
        assert_eq!(replayed.history, applied.history);
        assert!(matches!(
            runtime.update(update_request(&run, "update-1", "reject")),
            Err(RuntimeError::DuplicateOperationConflict)
        ));
    }

    #[test]
    fn event_retry_after_clock_advance_replays_exact_run() {
        let (runtime, clock) = runtime();
        runtime
            .start(fixture(), "event-retry", json!({"request":"x"}), "test")
            .unwrap();
        runtime.poll_and_execute("worker").unwrap();
        let first = runtime
            .signal(
                "test",
                "event-retry",
                "event-1",
                "prepare:approval",
                "approval.received",
                "event-retry",
                json!({"approved":true}),
            )
            .unwrap();
        clock.advance(10_000);
        let second = runtime
            .signal(
                "test",
                "event-retry",
                "event-1",
                "prepare:approval",
                "approval.received",
                "event-retry",
                json!({"approved":true}),
            )
            .unwrap();
        assert_eq!(first, second);
    }

    #[test]
    fn early_signal_is_buffered_and_applied_after_prepare_recovers() {
        let (runtime, _clock) = runtime();
        runtime
            .start(fixture(), "early", json!({"request":"x"}), "test")
            .unwrap();
        runtime
            .signal(
                "test",
                "early",
                "event-early",
                "prepare:approval",
                "approval.received",
                "early",
                json!({"approved":true}),
            )
            .unwrap();
        runtime.poll_and_execute("worker").unwrap();
        let run = runtime.query_in("test", "early").unwrap();
        assert!(run
            .signal_inbox
            .iter()
            .any(|receipt| receipt.event_id == "event-early" && receipt.applied));
        assert_eq!(run.stage, "sleep");
    }

    #[test]
    fn event_at_deadline_expires_and_is_not_applied() {
        let (runtime, clock) = runtime();
        runtime
            .start(fixture(), "deadline", json!({"request":"x"}), "test")
            .unwrap();
        runtime.poll_and_execute("worker").unwrap();
        clock.advance(60_000);
        let run = runtime
            .signal(
                "test",
                "deadline",
                "event-deadline",
                "prepare:approval",
                "approval.received",
                "deadline",
                json!({"approved":true}),
            )
            .unwrap();
        assert_eq!(run.stage, "expired");
        assert!(run
            .signal_inbox
            .iter()
            .any(|receipt| receipt.event_id == "event-deadline" && !receipt.applied));
    }

    #[test]
    fn repeated_pump_does_not_duplicate_pending_occurrence() {
        let (runtime, _clock) = runtime();
        runtime
            .start(fixture(), "pump", json!({"request":"x"}), "test")
            .unwrap();
        let first = runtime.query_in("test", "pump").unwrap();
        let second = runtime.pump_in("test", "pump").unwrap();
        assert_eq!(
            first.activities.keys().collect::<Vec<_>>(),
            second.activities.keys().collect::<Vec<_>>()
        );
        assert_eq!(first.revision, second.revision);
    }

    #[test]
    fn portable_snapshot_pin_matches_typescript_hash_and_rejects_unknown_fields() {
        let definition = fixture();
        let runtime = runtime().0;
        let run = runtime
            .start(definition.clone(), "hash", json!({"request":"x"}), "test")
            .unwrap();
        assert_eq!(
            run.pin.definition_hash,
            "sha256:5927d5656bcaf75b783a92c0d9dedac0d9aba005c4aa65b4dfd27d29fed34076"
        );
        let mut unknown = serde_json::to_value(definition).unwrap();
        unknown["unexpected"] = json!(true);
        assert!(serde_json::from_value::<DurableDefinition>(unknown).is_err());
    }

    #[test]
    fn activity_timeout_uses_manual_clock_and_preserves_cause() {
        let clock = ManualClock::new(1_000);
        let mut definition = fixture();
        if let Operation::Activity { timeout_ms, .. } = &mut definition
            .stages
            .get_mut("prepare")
            .unwrap()
            .operations_mut()[0]
        {
            *timeout_ms = 10;
        }
        let clock_for_handler = clock.clone();
        let mut registry = ActivityRegistry::new("handlers-v1");
        registry.register("prepare.v1", move |_| {
            clock_for_handler.advance(11);
            Ok(json!({"prepared": true}))
        });
        registry.register("publish.v1", |_| Ok(json!({"published": true})));
        let runtime = Runtime::new(MemoryStore::default(), Arc::new(clock.clone()), registry);
        runtime
            .start(definition, "timeout", json!({"request":"x"}), "test")
            .unwrap();
        runtime.poll_and_execute("worker").unwrap();
        let run = runtime.query_in("test", "timeout").unwrap();
        assert_eq!(run.history[0].kind, "ACTIVITY_TIMEOUT");
        assert!(run.history[0].data["cause"]
            .as_str()
            .unwrap()
            .contains("timeout_ms=10"));
        assert_eq!(run.activities.values().next().unwrap().attempt, 1);
    }

    #[test]
    fn activity_next_transitions_and_repeated_waits_get_distinct_occurrences() {
        let clock = ManualClock::new(1_000);
        let mut definition = fixture();
        if let Operation::Activity { next, .. } = &mut definition
            .stages
            .get_mut("prepare")
            .unwrap()
            .operations_mut()[0]
        {
            *next = Some("sleep".into());
        }
        let mut registry = ActivityRegistry::new("handlers-v1");
        registry.register("prepare.v1", |_| Ok(json!({"prepared": true})));
        registry.register("publish.v1", |_| Ok(json!({"published": true})));
        let runtime = Runtime::new(MemoryStore::default(), Arc::new(clock), registry);
        runtime
            .start(definition, "loop", json!({"request":"x"}), "test")
            .unwrap();
        runtime.poll_and_execute("worker").unwrap();
        let waiting = runtime.query_in("test", "loop").unwrap();
        assert_eq!(waiting.stage, "sleep");
        assert!(waiting.timer.is_some());
    }

    #[test]
    fn loop_revisit_binds_the_second_wait_to_a_new_occurrence() {
        let clock = ManualClock::new(1_000);
        let mut definition = fixture();
        if let Operation::WaitForEvent { on_success, .. } = &mut definition
            .stages
            .get_mut("prepare")
            .unwrap()
            .operations_mut()[1]
        {
            *on_success = "prepare".into();
        }
        let mut registry = ActivityRegistry::new("handlers-v1");
        registry.register("prepare.v1", |_| Ok(json!({"prepared": true})));
        registry.register("publish.v1", |_| Ok(json!({"published": true})));
        let runtime = Runtime::new(MemoryStore::default(), Arc::new(clock), registry);
        runtime
            .start(definition, "loop-wait", json!({"request":"x"}), "test")
            .unwrap();
        runtime.poll_and_execute("worker").unwrap();
        runtime
            .signal(
                "test",
                "loop-wait",
                "event-1",
                "prepare:approval",
                "approval.received",
                "loop-wait",
                json!({"approved":true}),
            )
            .unwrap();
        runtime.poll_and_execute("worker").unwrap();
        let run = runtime.query_in("test", "loop-wait").unwrap();
        assert_eq!(run.wait.unwrap().occurrence_id, "prepare:approval:1");
    }

    #[test]
    fn system_clock_reads_wall_time_in_milliseconds() {
        let clock = SystemClock::new();
        let before = clock.now_ms();
        assert!(before > 1_600_000_000_000);
        assert!(clock.now_ms() >= before);
    }

    #[test]
    fn definition_hashes_match_typescript_for_optional_field_variants() {
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../test/conformance/fixtures/portable-approval.json"
        ))
        .unwrap();
        let hash = |value: Value| -> String {
            let definition: DurableDefinition = serde_json::from_value(value).unwrap();
            let snapshot = canonical_definition_value(&definition).unwrap();
            snapshot_hash(&snapshot).unwrap()
        };
        let current = fixture.clone();
        assert_eq!(
            hash(current),
            "sha256:5927d5656bcaf75b783a92c0d9dedac0d9aba005c4aa65b4dfd27d29fed34076"
        );
        let mut omitted_input = fixture.clone();
        omitted_input["stages"]["prepare"]["operations"][0]
            .as_object_mut()
            .unwrap()
            .remove("input");
        assert_eq!(
            hash(omitted_input),
            "sha256:f474372f582af003540452586b0b89bf06da8a4603b6dc950ddea5bff93d0342"
        );
        let mut empty_input = fixture.clone();
        empty_input["stages"]["prepare"]["operations"][0]["input"] = json!({});
        assert_eq!(
            hash(empty_input),
            "sha256:bc87e766f2a2d864a29f676c5aa044c95e9fddd43538dcd9ede1d0c52dd3239a"
        );
        let mut explicit_multiplier = fixture.clone();
        explicit_multiplier["stages"]["prepare"]["operations"][0]["retry"]["multiplier"] = json!(2);
        assert_eq!(
            hash(explicit_multiplier),
            "sha256:a2e1402a5325aac0b26a867d4e5e108a50a6df97c9234fd2abc07ad16c1055ba"
        );
        let mut explicit_terminal = fixture.clone();
        explicit_terminal["stages"]["sleep"]["terminal"] = json!(false);
        assert_eq!(
            hash(explicit_terminal),
            "sha256:ea8e4ff5e28923cf10197658a8a592e5de77bd6100641451d01361c5b595ebb1"
        );
        let mut literal_keys = fixture;
        literal_keys["stages"]["prepare"]["operations"][0]["input"] = json!({
            "terminal": false,
            "multiplier": 2,
            "operations": [],
            "next": null,
            "request": { "ref": "$.input.request" }
        });
        assert_eq!(
            hash(literal_keys),
            "sha256:7c414bf0384dbc7890e8d0180f2b8b485ab66d3ce1ca22104b7b6618e832c1a8"
        );
    }

    #[test]
    fn rejects_missing_binding_ref_before_run_creation() {
        let (runtime, _clock) = runtime();
        let definition: DurableDefinition = serde_json::from_str(include_str!(
            "../../../test/conformance/fixtures/negative/missing-ref.json"
        ))
        .unwrap();
        let outcome = runtime.start(definition, "neg-run", json!({"request": "x"}), "test");
        assert!(matches!(outcome, Err(RuntimeError::InvalidBinding(_))));
        assert!(matches!(
            runtime.query_in("test", "neg-run"),
            Err(RuntimeError::NotFound)
        ));
        assert!(runtime.store.due_work("test", 1_000).unwrap().is_empty());
    }

    #[test]
    fn tampered_pinned_snapshot_is_rejected_before_handler_io() {
        let clock = ManualClock::new(1_000);
        let calls = Arc::new(Mutex::new(0_u32));
        let calls_for_handler = calls.clone();
        let mut registry = ActivityRegistry::new("handlers-v1");
        registry.register("prepare.v1", move |_| {
            *calls_for_handler.lock().unwrap() += 1;
            Ok(json!({"prepared": true}))
        });
        registry.register("publish.v1", |_| Ok(json!({"published": true})));
        let runtime = Runtime::new(MemoryStore::default(), Arc::new(clock), registry);
        runtime
            .start(fixture(), "tamper-run", json!({"request": "x"}), "test")
            .unwrap();
        {
            let mut inner = runtime.store.inner.lock().unwrap();
            let run = inner
                .runs
                .get_mut(&RunKey::new("test", "tamper-run"))
                .expect("stored run");
            run.pin.snapshot.definition_id = "tampered-v1".into();
        }
        let outcome = runtime.poll_and_execute("worker");
        assert!(matches!(outcome, Err(RuntimeError::PinMismatch)));
        assert_eq!(*calls.lock().unwrap(), 0);
    }

    #[test]
    fn approval_during_activity_is_preserved_without_rerunning_handler() {
        use std::sync::Barrier;
        use std::thread;
        let clock = ManualClock::new(1_000);
        let entered = Arc::new(Barrier::new(2));
        let release = Arc::new(Barrier::new(2));
        let calls = Arc::new(Mutex::new(0_u32));
        let mut registry = ActivityRegistry::new("handlers-v1");
        let entered_handler = entered.clone();
        let release_handler = release.clone();
        let calls_handler = calls.clone();
        registry.register("prepare.v1", move |call| {
            *calls_handler.lock().unwrap() += 1;
            entered_handler.wait();
            release_handler.wait();
            Ok(json!({"prepared": call.input}))
        });
        registry.register("publish.v1", |_| Ok(json!({"published": true})));
        let store = MemoryStore::default();
        let runtime = Runtime::new(store.clone(), Arc::new(clock.clone()), registry.clone());
        runtime
            .start(fixture(), "inflight", json!({"request": "x"}), "test")
            .unwrap();
        let worker_store = store.clone();
        let worker_clock = clock.clone();
        let worker = thread::spawn(move || {
            let worker_runtime = Runtime::new(worker_store, Arc::new(worker_clock), registry);
            worker_runtime.poll_and_execute_in("test", "default", "worker")
        });
        entered.wait();
        let signaling = runtime
            .signal(
                "test",
                "inflight",
                "early-event",
                "prepare:approval",
                "approval.received",
                "inflight",
                json!({"approved": true}),
            )
            .unwrap();
        assert_eq!(signaling.status, Status::Running);
        assert!(signaling.wait.is_none());
        release.wait();
        let completed = worker
            .join()
            .expect("worker join")
            .expect("worker result")
            .expect("task completed");
        assert_eq!(completed.status, Status::Waiting);
        assert!(completed.timer.is_some());
        assert_eq!(*calls.lock().unwrap(), 1);
        assert_eq!(
            completed
                .history
                .iter()
                .filter(|entry| entry.kind == "event.received")
                .count(),
            1
        );
    }
}
