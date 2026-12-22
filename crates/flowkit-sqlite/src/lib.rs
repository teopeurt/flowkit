//! File-backed SQLite `ExecutionStore` adapter for `flowkit-runtime`.
//!
//! Open a database with [`SqliteStore::open`]; migrations, lease recovery,
//! retention cleanup and transaction handling are self-contained. See
//! `docs/durable-execution-rust.md` for usage.

use flowkit_runtime::{
    CommitRequest, CommitResult, CompleteTaskRequest, DueWork, ExecutionStore, Lease, RunKey,
    RunSnapshot, RuntimeError, Status, Task,
};
use rusqlite::{params, Connection, Error as SqlError, ErrorCode, OptionalExtension, Transaction};
use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

const BUSY_TIMEOUT_MS: u64 = 250;
const CONTENTION_RETRIES: usize = 3;
const TERMINAL_RETENTION_MS: u64 = 30 * 86_400_000;

#[derive(Clone, Debug)]
pub struct SqliteStore {
    path: Arc<PathBuf>,
}

impl SqliteStore {
    pub fn open(path: impl AsRef<Path>) -> Result<Self, RuntimeError> {
        let path = path.as_ref().to_path_buf();
        let mut connection = Connection::open(&path).map_err(map_sql_error)?;
        configure(&connection)?;
        migrate(&mut connection)?;
        Ok(Self {
            path: Arc::new(path),
        })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn open_connection(&self) -> Result<Connection, RuntimeError> {
        let connection = Connection::open(&*self.path).map_err(map_sql_error)?;
        configure(&connection)?;
        Ok(connection)
    }

    fn with_transaction<T, F>(&self, mut operation: F) -> Result<T, RuntimeError>
    where
        F: FnMut(&Transaction<'_>) -> Result<T, RuntimeError>,
    {
        for attempt in 0..=CONTENTION_RETRIES {
            let mut connection = self.open_connection()?;
            match connection.transaction().map_err(map_sql_error) {
                Ok(transaction) => match operation(&transaction) {
                    Ok(value) => return transaction.commit().map(|_| value).map_err(map_sql_error),
                    Err(RuntimeError::Contention) if attempt < CONTENTION_RETRIES => {
                        thread::sleep(Duration::from_millis(5 * (attempt as u64 + 1)));
                    }
                    Err(error) => return Err(error),
                },
                Err(RuntimeError::Contention) if attempt < CONTENTION_RETRIES => {
                    thread::sleep(Duration::from_millis(5 * (attempt as u64 + 1)));
                }
                Err(error) => return Err(error),
            };
        }
        Err(RuntimeError::Contention)
    }

    fn read_connection<T, F>(&self, operation: F) -> Result<T, RuntimeError>
    where
        F: FnOnce(&Connection) -> Result<T, RuntimeError>,
    {
        operation(&self.open_connection()?)
    }
}

impl ExecutionStore for SqliteStore {
    fn create_run(
        &self,
        run: RunSnapshot,
        operation_id: &str,
        fingerprint: &str,
    ) -> Result<(), RuntimeError> {
        ensure_run_storage_values(&run, &[])?;
        let snapshot = encode(&run)?;
        self.with_transaction(|tx| {
            let existing: Option<(String, String)> = tx
                .query_row(
                    "SELECT fingerprint, result FROM operations WHERE namespace=?1 AND run_id=?2 AND operation_id=?3",
                    params![run.pin.namespace, run.pin.run_id, operation_id],
                    |row| Ok((row.get(0)?, row.get(1)?)),
                )
                .optional()
                .map_err(map_sql_error)?;
            if let Some((old, _)) = existing {
                return if old == fingerprint { Ok(()) } else { Err(RuntimeError::DuplicateOperationConflict) };
            }
            let run_exists: bool = tx
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM runs WHERE namespace=?1 AND run_id=?2)",
                    params![run.pin.namespace, run.pin.run_id],
                    |row| row.get(0),
                )
                .map_err(map_sql_error)?;
            if run_exists { return Err(RuntimeError::DuplicateOperationConflict); }
            tx.execute(
                "INSERT INTO runs(namespace,run_id,snapshot,revision,updated_at,terminal) VALUES(?1,?2,?3,?4,?5,?6)",
                params![run.pin.namespace, run.pin.run_id, snapshot, sql_u64(run.revision), sql_u64(run.updated_at), is_terminal(run.status)],
            ).map_err(map_sql_error)?;
            insert_snapshot(tx, &run)?;
            tx.execute(
                "INSERT INTO operations(namespace,run_id,operation_id,fingerprint,result,run_snapshot) VALUES(?1,?2,?3,?4,?5,?6)",
                params![run.pin.namespace, run.pin.run_id, operation_id, fingerprint, encode(&Value::Null)?, snapshot],
            ).map_err(map_sql_error)?;
            Ok(())
        })
    }

    fn read_run(&self, key: &RunKey) -> Result<RunSnapshot, RuntimeError> {
        self.read_connection(|connection| {
            let bytes: Vec<u8> = connection
                .query_row(
                    "SELECT snapshot FROM runs WHERE namespace=?1 AND run_id=?2",
                    params![key.namespace, key.run_id],
                    |row| row.get(0),
                )
                .optional()
                .map_err(map_sql_error)?
                .ok_or(RuntimeError::NotFound)?;
            decode(&bytes)
        })
    }

    fn commit(&self, request: CommitRequest) -> Result<CommitResult, RuntimeError> {
        validate_run_and_tasks(&request.run_id, &request.run, &request.add_tasks)?;
        ensure_run_storage_values(&request.run, &request.add_tasks)?;
        self.with_transaction(|tx| commit_tx(tx, &request))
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
        let expires_at = now
            .checked_add(lease_ms)
            .ok_or_else(|| RuntimeError::LimitExceeded("sqlite integer range".into()))?;
        ensure_i64(now)?;
        ensure_i64(expires_at)?;
        self.with_transaction(|tx| {
            let row = tx.query_row(
                "SELECT namespace, run_id, occurrence_id, task_json
                 FROM tasks
                 WHERE namespace=?1 AND queue=?2 AND available_at<=?3
                   AND lease_expires_at IS NULL
                   AND EXISTS (
                       SELECT 1 FROM runs r
                       WHERE r.namespace=tasks.namespace
                         AND r.run_id=tasks.run_id
                         AND r.terminal=0
                   )
                 ORDER BY available_at, run_id, occurrence_id, attempt
                 LIMIT 1",
                params![namespace, queue, sql_u64(now)],
                |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?, row.get::<_, String>(2)?, row.get::<_, Vec<u8>>(3)?)),
            ).optional().map_err(map_sql_error)?;
            let Some((task_namespace, run_id, occurrence_id, bytes)) = row else { return Ok(None); };
            let mut task: Task = decode(&bytes)?;
            let token = format!("{}:{}:{}:{}", owner, run_id, occurrence_id, now);
            task.lease = Some(Lease { owner: owner.to_owned(), token: token.clone(), expires_at });
            let json = encode(&task)?;
            let changed = tx.execute(
                "UPDATE tasks SET task_json=?1,lease_owner=?2,lease_token=?3,lease_expires_at=?4 WHERE namespace=?5 AND run_id=?6 AND occurrence_id=?7 AND attempt=?8 AND (lease_expires_at IS NULL OR lease_expires_at<=?9)",
                params![json, owner, token, sql_u64(expires_at), task_namespace, run_id, occurrence_id, task.attempt, sql_u64(now)],
            ).map_err(map_sql_error)?;
            if changed != 1 { return Err(RuntimeError::Contention); }
            Ok(Some(task))
        })
    }

    fn complete_task(&self, request: CompleteTaskRequest) -> Result<CommitResult, RuntimeError> {
        validate_task_identity(&request.task, &request.run)?;
        validate_run_and_tasks(&request.task.run_id, &request.run, &request.add_tasks)?;
        ensure_run_storage_values(&request.run, &request.add_tasks)?;
        ensure_i64(request.now)?;
        self.with_transaction(|tx| {
            if let Some(result) = replay_tx(tx, &request.run.pin.namespace, &request.run.pin.run_id, &request.operation_id, &request.fingerprint)? { return Ok(result); }
            let current_bytes: Vec<u8> = tx
                .query_row(
                    "SELECT snapshot FROM runs WHERE namespace=?1 AND run_id=?2",
                    params![request.run.pin.namespace, request.run.pin.run_id],
                    |row| row.get(0),
                )
                .optional()
                .map_err(map_sql_error)?
                .ok_or(RuntimeError::NotFound)?;
            let run_current: RunSnapshot = decode(&current_bytes)?;
            if !matches!(run_current.status, Status::Running) {
                return Err(RuntimeError::Unsupported("non-running work is fenced".into()));
            }
            let lease = request.task.lease.as_ref().ok_or(RuntimeError::LeaseLost)?;
            let current: Option<(String, String, i64)> = tx.query_row(
                "SELECT lease_owner,lease_token,lease_expires_at FROM tasks WHERE namespace=?1 AND run_id=?2 AND occurrence_id=?3 AND attempt=?4 AND lease_token IS NOT NULL",
                params![request.task.namespace, request.task.run_id, request.task.occurrence_id, request.task.attempt],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            ).optional().map_err(map_sql_error)?;
            let Some((owner, token, expires)) = current else { return Err(RuntimeError::LeaseLost); };
            if owner != lease.owner || token != lease.token || expires <= sql_u64(request.now) { return Err(RuntimeError::LeaseLost); }
            let result = commit_tx(tx, &CommitRequest {
                run_id: request.run.pin.run_id.clone(), expected_revision: request.expected_revision,
                operation_id: request.operation_id.clone(), fingerprint: request.fingerprint.clone(),
                run: request.run.clone(), add_tasks: request.add_tasks.clone(), result: request.result.clone(),
            })?;
            tx.execute("DELETE FROM tasks WHERE namespace=?1 AND run_id=?2 AND occurrence_id=?3 AND attempt=?4", params![request.task.namespace, request.task.run_id, request.task.occurrence_id, request.task.attempt]).map_err(map_sql_error)?;
            Ok(result)
        })
    }

    fn recover_expired(&self, now: u64) -> Result<usize, RuntimeError> {
        ensure_i64(now)?;
        self.with_transaction(|tx| {
            let mut statement = tx.prepare("SELECT task_json FROM tasks WHERE lease_expires_at IS NOT NULL AND lease_expires_at<=?1") .map_err(map_sql_error)?;
            let rows = statement.query_map(params![sql_u64(now)], |row| row.get::<_, Vec<u8>>(0)).map_err(map_sql_error)?;
            let mut tasks = Vec::new();
            for row in rows { let mut task: Task = decode(&row.map_err(map_sql_error)?)?; task.lease = None; task.attempt = task.attempt.checked_add(1).ok_or_else(|| RuntimeError::LimitExceeded("attempt overflow".into()))?; tasks.push(task); }
            drop(statement);
            for task in &tasks {
                tx.execute("UPDATE tasks SET task_json=?1,attempt=?2,lease_owner=NULL,lease_token=NULL,lease_expires_at=NULL WHERE namespace=?3 AND run_id=?4 AND occurrence_id=?5 AND attempt=?6", params![encode(task)?, task.attempt, task.namespace, task.run_id, task.occurrence_id, task.attempt - 1]).map_err(map_sql_error)?;
            }
            Ok(tasks.len())
        })
    }

    fn cleanup(&self, now: u64) -> Result<usize, RuntimeError> {
        ensure_i64(now)?;
        self.with_transaction(|tx| {
            let count = if now < TERMINAL_RETENTION_MS {
                0
            } else {
                let cutoff = now - TERMINAL_RETENTION_MS;
                let count: i64 = tx
                    .query_row(
                        "SELECT COUNT(*)
                         FROM runs
                         WHERE terminal=1 AND updated_at<=?1",
                        params![sql_u64(cutoff)],
                        |row| row.get(0),
                    )
                    .map_err(map_sql_error)?;
                tx.execute(
                    "DELETE FROM runs
                     WHERE terminal=1 AND updated_at<=?1",
                    params![sql_u64(cutoff)],
                )
                .map_err(map_sql_error)?;
                count
            };
            tx.execute(
                "DELETE FROM operations
                 WHERE NOT EXISTS (
                     SELECT 1 FROM runs r
                     WHERE r.namespace=operations.namespace
                       AND r.run_id=operations.run_id
                 )",
                [],
            )
            .map_err(map_sql_error)?;
            tx.execute(
                "DELETE FROM tasks
                 WHERE NOT EXISTS (
                     SELECT 1 FROM runs r
                     WHERE r.namespace=tasks.namespace
                       AND r.run_id=tasks.run_id
                 )",
                [],
            )
            .map_err(map_sql_error)?;
            tx.execute(
                "DELETE FROM snapshots
                 WHERE NOT EXISTS (
                     SELECT 1 FROM runs r
                     WHERE r.namespace=snapshots.namespace
                       AND r.run_id=snapshots.run_id
                 )",
                [],
            )
            .map_err(map_sql_error)?;
            Ok(count as usize)
        })
    }

    fn due_work(&self, namespace: &str, now: u64) -> Result<Vec<DueWork>, RuntimeError> {
        ensure_i64(now)?;
        self.read_connection(|connection| {
            let mut due = Vec::new();
            let mut tasks = connection
                .prepare(
                    "SELECT t.run_id, t.occurrence_id, t.available_at
                 FROM tasks t
                 JOIN runs r ON r.namespace=t.namespace AND r.run_id=t.run_id
                 WHERE t.namespace=?1
                   AND t.available_at<=?2
                   AND t.lease_expires_at IS NULL
                   AND r.terminal=0
                 ORDER BY t.available_at",
                )
                .map_err(map_sql_error)?;
            let rows = tasks
                .query_map(params![namespace, sql_u64(now)], |row| {
                    Ok(DueWork {
                        key: RunKey::new(namespace, row.get::<_, String>(0)?),
                        occurrence_id: row.get(1)?,
                        due_at: row.get::<_, i64>(2)? as u64,
                        kind: "activity".into(),
                    })
                })
                .map_err(map_sql_error)?;
            for row in rows {
                due.push(row.map_err(map_sql_error)?);
            }
            let mut runs = connection
                .prepare("SELECT run_id,snapshot FROM runs WHERE namespace=?1 AND terminal=0")
                .map_err(map_sql_error)?;
            let rows = runs
                .query_map(params![namespace], |row| {
                    Ok((row.get::<_, String>(0)?, row.get::<_, Vec<u8>>(1)?))
                })
                .map_err(map_sql_error)?;
            for row in rows {
                let (run_id, bytes) = row.map_err(map_sql_error)?;
                let run: RunSnapshot = decode(&bytes)?;
                if let Some(wait) = run.wait {
                    if wait.deadline <= now {
                        due.push(DueWork {
                            key: RunKey::new(namespace, &run_id),
                            occurrence_id: wait.occurrence_id,
                            due_at: wait.deadline,
                            kind: "wait".into(),
                        });
                    }
                }
                if let Some(timer) = run.timer {
                    if timer.deadline <= now {
                        due.push(DueWork {
                            key: RunKey::new(namespace, &run_id),
                            occurrence_id: timer.occurrence_id,
                            due_at: timer.deadline,
                            kind: "timer".into(),
                        });
                    }
                }
            }
            due.sort_by_key(|item| item.due_at);
            Ok(due)
        })
    }

    fn list_running(&self, namespace: &str) -> Result<Vec<RunKey>, RuntimeError> {
        self.with_transaction(|tx| {
            let mut statement = tx
                .prepare("SELECT snapshot FROM runs WHERE namespace=?1 AND terminal=0")
                .map_err(map_sql_error)?;
            let rows = statement
                .query_map(params![namespace], |row| row.get::<_, Vec<u8>>(0))
                .map_err(map_sql_error)?;
            let mut keys = Vec::new();
            for row in rows {
                let snapshot: RunSnapshot = decode(&row.map_err(map_sql_error)?)?;
                if matches!(snapshot.status, Status::Running) {
                    keys.push(RunKey::new(&snapshot.pin.namespace, &snapshot.pin.run_id));
                }
            }
            Ok(keys)
        })
    }

    fn replay_operation(
        &self,
        key: &RunKey,
        operation_id: &str,
        fingerprint: &str,
    ) -> Result<Option<CommitResult>, RuntimeError> {
        self.read_connection(|connection| {
            let row: Option<(String, Vec<u8>, Vec<u8>)> = connection.query_row("SELECT fingerprint,result,run_snapshot FROM operations WHERE namespace=?1 AND run_id=?2 AND operation_id=?3", params![key.namespace, key.run_id, operation_id], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?))).optional().map_err(map_sql_error)?;
            let Some((stored, result, run)) = row else { return Ok(None); };
            if stored != fingerprint { return Err(RuntimeError::DuplicateOperationConflict); }
            Ok(Some(CommitResult { run: decode(&run)?, replayed: true, result: Some(decode(&result)?) }))
        })
    }
}

fn commit_tx(tx: &Transaction<'_>, request: &CommitRequest) -> Result<CommitResult, RuntimeError> {
    if let Some(result) = replay_tx(
        tx,
        &request.run.pin.namespace,
        &request.run.pin.run_id,
        &request.operation_id,
        &request.fingerprint,
    )? {
        return Ok(result);
    }
    let current_bytes: Vec<u8> = tx
        .query_row(
            "SELECT snapshot FROM runs WHERE namespace=?1 AND run_id=?2",
            params![request.run.pin.namespace, request.run_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(map_sql_error)?
        .ok_or(RuntimeError::NotFound)?;
    let current: RunSnapshot = decode(&current_bytes)?;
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
    if is_terminal(current.status) {
        return Err(RuntimeError::Unsupported("terminal run is fenced".into()));
    }
    let snapshot = encode(&request.run)?;
    tx.execute("UPDATE runs SET snapshot=?1,revision=?2,updated_at=?3,terminal=?4 WHERE namespace=?5 AND run_id=?6 AND revision=?7", params![snapshot, sql_u64(request.run.revision), sql_u64(request.run.updated_at), is_terminal(request.run.status), request.run.pin.namespace, request.run.pin.run_id, sql_u64(request.expected_revision)]).map_err(map_sql_error)?;
    insert_snapshot(tx, &request.run)?;
    for task in &request.add_tasks {
        insert_task(tx, task)?;
    }
    tx.execute("INSERT INTO operations(namespace,run_id,operation_id,fingerprint,result,run_snapshot) VALUES(?1,?2,?3,?4,?5,?6)", params![request.run.pin.namespace, request.run.pin.run_id, request.operation_id, request.fingerprint, encode(&request.result.clone().unwrap_or(Value::Null))?, snapshot]).map_err(map_sql_error)?;
    Ok(CommitResult {
        run: request.run.clone(),
        replayed: false,
        result: request.result.clone(),
    })
}

fn replay_tx(
    tx: &Transaction<'_>,
    namespace: &str,
    run_id: &str,
    operation_id: &str,
    fingerprint: &str,
) -> Result<Option<CommitResult>, RuntimeError> {
    let row: Option<(String, Vec<u8>, Vec<u8>)> = tx.query_row("SELECT fingerprint,result,run_snapshot FROM operations WHERE namespace=?1 AND run_id=?2 AND operation_id=?3", params![namespace, run_id, operation_id], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?))).optional().map_err(map_sql_error)?;
    let Some((stored, result, run)) = row else {
        return Ok(None);
    };
    if stored != fingerprint {
        return Err(RuntimeError::DuplicateOperationConflict);
    }
    Ok(Some(CommitResult {
        run: decode(&run)?,
        replayed: true,
        result: Some(decode(&result)?),
    }))
}

fn validate_run_and_tasks(
    run_id: &str,
    run: &RunSnapshot,
    tasks: &[Task],
) -> Result<(), RuntimeError> {
    if run.pin.run_id != run_id
        || tasks
            .iter()
            .any(|task| task.namespace != run.pin.namespace || task.run_id != run.pin.run_id)
    {
        Err(RuntimeError::CrossRunEnqueue)
    } else {
        Ok(())
    }
}
fn validate_task_identity(task: &Task, run: &RunSnapshot) -> Result<(), RuntimeError> {
    if task.namespace != run.pin.namespace || task.run_id != run.pin.run_id {
        return Err(RuntimeError::CrossRunEnqueue);
    }
    Ok(())
}
fn ensure_i64(value: u64) -> Result<(), RuntimeError> {
    i64::try_from(value)
        .map(|_| ())
        .map_err(|_| RuntimeError::LimitExceeded("sqlite integer range".into()))
}
fn ensure_run_storage_values(run: &RunSnapshot, tasks: &[Task]) -> Result<(), RuntimeError> {
    ensure_i64(run.revision)?;
    ensure_i64(run.updated_at)?;
    for task in tasks {
        ensure_i64(task.available_at)?;
        if let Some(lease) = &task.lease {
            ensure_i64(lease.expires_at)?;
        }
    }
    Ok(())
}
fn is_terminal(status: Status) -> bool {
    matches!(
        status,
        Status::Completed | Status::Failed | Status::Cancelled | Status::Terminated
    )
}
fn sql_u64(value: u64) -> i64 {
    i64::try_from(value).expect("validated SQLite INTEGER value")
}
fn encode<T: Serialize>(value: &T) -> Result<Vec<u8>, RuntimeError> {
    serde_json::to_vec(value).map_err(|error| RuntimeError::Storage(error.to_string()))
}
fn decode<T: DeserializeOwned>(bytes: &[u8]) -> Result<T, RuntimeError> {
    serde_json::from_slice(bytes).map_err(|error| RuntimeError::Storage(error.to_string()))
}
fn map_sql_error(error: SqlError) -> RuntimeError {
    match error {
        SqlError::SqliteFailure(ref failure, _)
            if matches!(
                failure.code,
                ErrorCode::DatabaseBusy | ErrorCode::DatabaseLocked
            ) =>
        {
            RuntimeError::Contention
        }
        other => RuntimeError::Storage(other.to_string()),
    }
}
fn configure(connection: &Connection) -> Result<(), RuntimeError> {
    connection
        .busy_timeout(Duration::from_millis(BUSY_TIMEOUT_MS))
        .map_err(map_sql_error)?;
    connection
        .execute_batch(
            "PRAGMA foreign_keys=ON; PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;",
        )
        .map_err(map_sql_error)
}
fn migrate(connection: &mut Connection) -> Result<(), RuntimeError> {
    let transaction = connection.transaction().map_err(map_sql_error)?;
    transaction
        .execute_batch(
            "CREATE TABLE IF NOT EXISTS schema_migrations (
                 version INTEGER PRIMARY KEY
             );
             CREATE TABLE IF NOT EXISTS runs (
                 namespace TEXT NOT NULL,
                 run_id TEXT NOT NULL,
                 snapshot BLOB NOT NULL,
                 revision INTEGER NOT NULL,
                 updated_at INTEGER NOT NULL,
                 terminal INTEGER NOT NULL,
                 PRIMARY KEY(namespace, run_id)
             );
             CREATE TABLE IF NOT EXISTS snapshots (
                 namespace TEXT NOT NULL,
                 run_id TEXT NOT NULL,
                 revision INTEGER NOT NULL,
                 snapshot BLOB NOT NULL,
                 created_at INTEGER NOT NULL,
                 PRIMARY KEY(namespace, run_id, revision)
             );
             CREATE TABLE IF NOT EXISTS operations (
                 namespace TEXT NOT NULL,
                 run_id TEXT NOT NULL,
                 operation_id TEXT NOT NULL,
                 fingerprint TEXT NOT NULL,
                 result BLOB NOT NULL,
                 run_snapshot BLOB NOT NULL,
                 PRIMARY KEY(namespace, run_id, operation_id)
             );
             CREATE TABLE IF NOT EXISTS tasks (
                 namespace TEXT NOT NULL,
                 run_id TEXT NOT NULL,
                 occurrence_id TEXT NOT NULL,
                 attempt INTEGER NOT NULL,
                 queue TEXT NOT NULL,
                 external_activity_id TEXT NOT NULL,
                 handler TEXT NOT NULL,
                 registry_version TEXT NOT NULL,
                 input BLOB NOT NULL,
                 available_at INTEGER NOT NULL,
                 lease_owner TEXT,
                 lease_token TEXT,
                 lease_expires_at INTEGER,
                 task_json BLOB NOT NULL,
                 PRIMARY KEY(namespace, run_id, occurrence_id, attempt)
             );
             CREATE INDEX IF NOT EXISTS tasks_due_idx
                 ON tasks(namespace, queue, available_at, lease_expires_at);
             CREATE INDEX IF NOT EXISTS runs_cleanup_idx
                 ON runs(terminal, updated_at);
             INSERT OR IGNORE INTO schema_migrations(version) VALUES(1);",
        )
        .map_err(map_sql_error)?;
    transaction.commit().map_err(map_sql_error)
}
fn insert_snapshot(tx: &Transaction<'_>, run: &RunSnapshot) -> Result<(), RuntimeError> {
    tx.execute("INSERT OR REPLACE INTO snapshots(namespace,run_id,revision,snapshot,created_at) VALUES(?1,?2,?3,?4,?5)", params![run.pin.namespace, run.pin.run_id, sql_u64(run.revision), encode(run)?, sql_u64(run.updated_at)]).map_err(map_sql_error)?;
    Ok(())
}
fn insert_task(tx: &Transaction<'_>, task: &Task) -> Result<(), RuntimeError> {
    let lease = task.lease.as_ref();
    tx.execute("INSERT INTO tasks(namespace,run_id,occurrence_id,attempt,queue,external_activity_id,handler,registry_version,input,available_at,lease_owner,lease_token,lease_expires_at,task_json) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14)", params![task.namespace,task.run_id,task.occurrence_id,task.attempt,task.queue,task.external_activity_id,task.handler,task.registry_version,encode(&task.input)?,sql_u64(task.available_at),lease.map(|l| l.owner.as_str()),lease.map(|l| l.token.as_str()),lease.map(|l| sql_u64(l.expires_at)),encode(task)?]).map_err(map_sql_error)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use flowkit_runtime::{RunPin, Stage};
    use std::time::{SystemTime, UNIX_EPOCH};
    fn fixture() -> RunSnapshot {
        RunSnapshot {
            pin: RunPin {
                namespace: "n".into(),
                workflow_id: "w".into(),
                run_id: "r".into(),
                definition_id: "d".into(),
                version: 1,
                definition_hash: "h".into(),
                handler_registry_version: "v".into(),
                snapshot: flowkit_runtime::DurableDefinition {
                    format: "durable".into(),
                    workflow_id: "w".into(),
                    definition_id: "d".into(),
                    version: 1,
                    initial_stage: "s".into(),
                    stages: [("s".into(), Stage::default())].into_iter().collect(),
                    capabilities: vec![],
                },
            },
            input: Value::Null,
            status: Status::Running,
            stage: "s".into(),
            operation_index: 0,
            revision: 0,
            activities: Default::default(),
            wait: None,
            timer: None,
            history: vec![],
            projections: Default::default(),
            terminal_output: None,
            reconciliation_required: false,
            created_at: 1,
            updated_at: 1,
            kernel_definition: None,
            signal_inbox: vec![],
            occurrence_counters: Default::default(),
        }
    }
    #[test]
    fn opens_and_reopens_file() {
        let path = std::env::temp_dir().join(format!(
            "flowkit-sqlite-{}-{}.db",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let store = SqliteStore::open(&path).unwrap();
        store.create_run(fixture(), "start", "f").unwrap();
        let reopened = SqliteStore::open(&path).unwrap();
        assert_eq!(
            reopened.read_run(&RunKey::new("n", "r")).unwrap().revision,
            0
        );
        let _ = std::fs::remove_file(path);
    }
}
