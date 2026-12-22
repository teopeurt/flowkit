//! PostgreSQL `ExecutionStore` adapter for `flowkit-runtime`.
//!
//! Connect with [`PostgresStore::connect`] using a dedicated schema name; the
//! adapter creates the schema and tables if absent. See
//! `docs/durable-execution-rust.md` for usage.

use flowkit_runtime::{
    CommitRequest, CommitResult, CompleteTaskRequest, DueWork, ExecutionStore, Lease, RunKey,
    RunSnapshot, RuntimeError, Status, Task,
};
use postgres::{Client, NoTls, Row, Transaction};
use serde_json::Value;
use std::sync::Arc;
use std::thread;
use std::time::Duration;

const MAX_CONTENTION_RETRIES: usize = 3;
const TERMINAL_RETENTION_MS: u64 = 30 * 86_400_000;

#[derive(Clone)]
pub struct PostgresStore {
    url: Arc<String>,
    schema: Arc<String>,
}

impl PostgresStore {
    pub fn connect(
        url: impl Into<String>,
        schema: impl Into<String>,
    ) -> Result<Self, RuntimeError> {
        let schema = schema.into();
        validate_identifier(&schema)?;
        let store = Self {
            url: Arc::new(url.into()),
            schema: Arc::new(schema),
        };
        store.migrate()?;
        Ok(store)
    }

    pub fn migrate(&self) -> Result<(), RuntimeError> {
        let mut client = self.client()?;
        let schema = qi(&self.schema);
        let migration = include_str!("../migrations/001_initial.sql").replace("{schema}", &schema);
        client.batch_execute(&migration).map_err(storage)?;
        Ok(())
    }

    #[doc(hidden)]
    pub fn drop_schema(&self) -> Result<(), RuntimeError> {
        let mut client = self.client()?;
        client
            .batch_execute(&format!(
                "DROP SCHEMA IF EXISTS {} CASCADE",
                qi(&self.schema)
            ))
            .map_err(storage)
    }

    fn client(&self) -> Result<Client, RuntimeError> {
        Client::connect(&self.url, NoTls).map_err(storage)
    }

    fn with_retry<T>(
        &self,
        mut f: impl FnMut(&mut Client) -> Result<T, RuntimeError>,
    ) -> Result<T, RuntimeError> {
        for attempt in 0..MAX_CONTENTION_RETRIES {
            let mut client = self.client()?;
            match f(&mut client) {
                Err(RuntimeError::Contention) if attempt + 1 < MAX_CONTENTION_RETRIES => {
                    let delay = u64::try_from(attempt)
                        .unwrap_or(u64::MAX)
                        .saturating_add(1)
                        .saturating_mul(5);
                    thread::sleep(Duration::from_millis(delay));
                }
                result => return result,
            }
        }
        Err(RuntimeError::Contention)
    }

    fn table(&self, name: &str) -> String {
        format!("{}.{}", qi(&self.schema), qi(name))
    }
}

impl ExecutionStore for PostgresStore {
    fn create_run(
        &self,
        run: RunSnapshot,
        operation_id: &str,
        fingerprint: &str,
    ) -> Result<(), RuntimeError> {
        let runs = self.table("runs");
        let operations = self.table("operations");
        self.with_retry(|client| {
            let mut tx = client.transaction().map_err(storage)?;
            set_transaction_limits(&mut tx)?;
            let inserted = tx.execute(
                &format!("INSERT INTO {runs} (namespace,run_id,revision,status,snapshot,created_at,updated_at) VALUES ($1,$2,$3,$4,$5::jsonb,$6,$7) ON CONFLICT DO NOTHING"),
                &[&run.pin.namespace, &run.pin.run_id, &i64_from_u64(run.revision)?, &status(&run.status), &json_param(&run)?, &i64_from_u64(run.created_at)?, &i64_from_u64(run.updated_at)?],
            ).map_err(map_db)?;
            if inserted == 0 {
                let row = tx.query_opt(&format!("SELECT fingerprint FROM {operations} WHERE namespace=$1 AND run_id=$2 AND operation_id=$3"), &[&run.pin.namespace, &run.pin.run_id, &operation_id]).map_err(map_db)?;
                if row.as_ref().and_then(|r| r.try_get::<_, String>(0).ok()).as_deref() != Some(fingerprint) {
                    return Err(RuntimeError::DuplicateOperationConflict);
                }
            } else {
                tx.execute(&format!("INSERT INTO {operations} (namespace,run_id,operation_id,fingerprint,result,snapshot,created_at) VALUES ($1,$2,$3,$4,'null'::jsonb,$5::jsonb,$6)"), &[&run.pin.namespace, &run.pin.run_id, &operation_id, &fingerprint, &json_param(&run)?, &i64_from_u64(run.updated_at)?]).map_err(map_db)?;
            }
            tx.commit().map_err(storage)
        })
    }

    fn read_run(&self, key: &RunKey) -> Result<RunSnapshot, RuntimeError> {
        let runs = self.table("runs");
        let mut client = self.client()?;
        let row = client
            .query_opt(
                &format!("SELECT snapshot FROM {runs} WHERE namespace=$1 AND run_id=$2"),
                &[&key.namespace, &key.run_id],
            )
            .map_err(map_db)?
            .ok_or(RuntimeError::NotFound)?;
        snapshot(&row)
    }

    fn commit(&self, request: CommitRequest) -> Result<CommitResult, RuntimeError> {
        self.commit_inner(request, None, None)
    }

    fn claim_task(
        &self,
        namespace: &str,
        queue: &str,
        owner: &str,
        now: u64,
        lease_ms: u64,
    ) -> Result<Option<Task>, RuntimeError> {
        let tasks = self.table("tasks");
        self.recover_expired(now)?;
        let mut client = self.client()?;
        let mut tx = client.transaction().map_err(storage)?;
        set_transaction_limits(&mut tx)?;
        let row = tx.query_opt(&format!("SELECT namespace,run_id,occurrence_id,attempt,queue,external_activity_id,handler,registry_version,input,available_at,lease_owner,lease_token,lease_expires_at FROM {tasks} t WHERE namespace=$1 AND queue=$2 AND available_at <= $3 AND lease_expires_at IS NULL AND EXISTS (SELECT 1 FROM {} r WHERE r.namespace=t.namespace AND r.run_id=t.run_id AND r.status='Running') ORDER BY available_at, run_id, occurrence_id, attempt FOR UPDATE OF t SKIP LOCKED LIMIT 1", self.table("runs")), &[&namespace, &queue, &i64_from_u64(now)?]).map_err(map_db)?;
        let Some(row) = row else {
            tx.commit().map_err(storage)?;
            return Ok(None);
        };
        let token = format!("{owner}:{}", unique_token());
        let expires = now
            .checked_add(lease_ms)
            .ok_or_else(|| RuntimeError::Storage("lease timestamp overflow".into()))?;
        tx.execute(&format!("UPDATE {tasks} SET lease_owner=$1,lease_token=$2,lease_expires_at=$3 WHERE namespace=$4 AND run_id=$5 AND occurrence_id=$6 AND attempt=$7"), &[&owner, &token, &i64_from_u64(expires)?, &row.get::<_, String>(0), &row.get::<_, String>(1), &row.get::<_, String>(2), &row.get::<_, i32>(3)]).map_err(map_db)?;
        let mut task = task_from_row(&row)?;
        task.lease = Some(Lease {
            owner: owner.into(),
            token,
            expires_at: expires,
        });
        tx.commit().map_err(storage)?;
        Ok(Some(task))
    }

    fn complete_task(&self, request: CompleteTaskRequest) -> Result<CommitResult, RuntimeError> {
        self.commit_inner(
            CommitRequest {
                run_id: request.run.pin.run_id.clone(),
                expected_revision: request.expected_revision,
                operation_id: request.operation_id,
                fingerprint: request.fingerprint,
                run: request.run,
                add_tasks: request.add_tasks,
                result: request.result,
            },
            Some(request.task),
            Some(request.now),
        )
    }

    fn recover_expired(&self, now: u64) -> Result<usize, RuntimeError> {
        let tasks = self.table("tasks");
        let mut client = self.client()?;
        client.execute(&format!("UPDATE {tasks} SET lease_owner=NULL,lease_token=NULL,lease_expires_at=NULL,attempt=attempt+1 WHERE lease_expires_at IS NOT NULL AND lease_expires_at <= $1 AND attempt < $2"), &[&i64_from_u64(now)?, &i32::MAX]).map_err(map_db).and_then(|n| usize::try_from(n).map_err(|_| RuntimeError::Storage("row count overflow".into())))
    }

    fn cleanup(&self, now: u64) -> Result<usize, RuntimeError> {
        let runs = self.table("runs");
        let mut client = self.client()?;
        client.execute(&format!("DELETE FROM {runs} WHERE status IN ('Completed','Failed','Cancelled','Terminated') AND $1 - updated_at >= $2"), &[&i64_from_u64(now)?, &i64_from_u64(TERMINAL_RETENTION_MS)?]).map_err(map_db).and_then(|n| usize::try_from(n).map_err(|_| RuntimeError::Storage("row count overflow".into())))
    }

    fn due_work(&self, namespace: &str, now: u64) -> Result<Vec<DueWork>, RuntimeError> {
        let tasks = self.table("tasks");
        let runs = self.table("runs");
        let mut client = self.client()?;
        let mut out = Vec::new();
        for row in client.query(&format!("SELECT namespace,run_id,occurrence_id,available_at FROM {tasks} t WHERE namespace=$1 AND available_at <= $2 AND lease_expires_at IS NULL AND EXISTS (SELECT 1 FROM {} r WHERE r.namespace=t.namespace AND r.run_id=t.run_id AND r.status='Running') ORDER BY available_at", self.table("runs")), &[&namespace, &i64_from_u64(now)?]).map_err(map_db)? {
            out.push(DueWork { key: RunKey::new(row.get::<_, String>(0), row.get::<_, String>(1)), occurrence_id: row.get(2), due_at: u64_from_i64(row.get(3))?, kind: "activity".into() });
        }
        for row in client
            .query(
                &format!("SELECT snapshot FROM {runs} WHERE namespace=$1"),
                &[&namespace],
            )
            .map_err(map_db)?
        {
            let run = snapshot(&row)?;
            if matches!(run.status, Status::Running | Status::Waiting) {
                if let Some(wait) = run.wait.as_ref().filter(|w| w.deadline <= now) {
                    out.push(DueWork {
                        key: RunKey::from(&run),
                        occurrence_id: wait.occurrence_id.clone(),
                        due_at: wait.deadline,
                        kind: "wait".into(),
                    });
                }
                if let Some(timer) = run.timer.as_ref().filter(|t| t.deadline <= now) {
                    out.push(DueWork {
                        key: RunKey::from(&run),
                        occurrence_id: timer.occurrence_id.clone(),
                        due_at: timer.deadline,
                        kind: "timer".into(),
                    });
                }
            }
        }
        out.sort_by_key(|w| w.due_at);
        Ok(out)
    }

    fn list_running(&self, namespace: &str) -> Result<Vec<RunKey>, RuntimeError> {
        let runs = self.table("runs");
        let mut client = self.client()?;
        let rows = client
            .query(
                &format!(
                    "SELECT namespace, run_id FROM {runs} WHERE namespace=$1 AND status='Running'"
                ),
                &[&namespace],
            )
            .map_err(map_db)?;
        let mut keys = Vec::with_capacity(rows.len());
        for row in rows {
            keys.push(RunKey::new(
                row.try_get::<_, String>(0).map_err(map_db)?,
                row.try_get::<_, String>(1).map_err(map_db)?,
            ));
        }
        Ok(keys)
    }

    fn replay_operation(
        &self,
        key: &RunKey,
        operation_id: &str,
        fingerprint: &str,
    ) -> Result<Option<CommitResult>, RuntimeError> {
        let operations = self.table("operations");
        let mut client = self.client()?;
        let row = client.query_opt(&format!("SELECT fingerprint,result,snapshot FROM {operations} WHERE namespace=$1 AND run_id=$2 AND operation_id=$3"), &[&key.namespace, &key.run_id, &operation_id]).map_err(map_db)?;
        let Some(row) = row else {
            return Ok(None);
        };
        if row.get::<_, String>(0) != fingerprint {
            return Err(RuntimeError::DuplicateOperationConflict);
        }
        Ok(Some(CommitResult {
            run: snapshot_at(&row, 2)?,
            replayed: true,
            result: Some(json_value(&row, 1)?),
        }))
    }
}

impl PostgresStore {
    fn commit_inner(
        &self,
        request: CommitRequest,
        completing: Option<Task>,
        now: Option<u64>,
    ) -> Result<CommitResult, RuntimeError> {
        let runs = self.table("runs");
        let operations = self.table("operations");
        let tasks = self.table("tasks");
        if request.run_id != request.run.pin.run_id
            || request.add_tasks.iter().any(|t| {
                t.namespace != request.run.pin.namespace || t.run_id != request.run.pin.run_id
            })
            || completing.as_ref().is_some_and(|t| {
                t.namespace != request.run.pin.namespace || t.run_id != request.run.pin.run_id
            })
        {
            return Err(RuntimeError::CrossRunEnqueue);
        }
        self.with_retry(|client| {
            let mut tx = client.transaction().map_err(storage)?;
            set_transaction_limits(&mut tx)?;
            let current = tx
                .query_opt(
                    &format!("SELECT revision,snapshot,status FROM {runs} WHERE namespace=$1 AND run_id=$2 FOR UPDATE"),
                    &[&request.run.pin.namespace, &request.run.pin.run_id],
                )
                .map_err(map_db)?
                .ok_or(RuntimeError::NotFound)?;
            let actual = u64_from_i64(current.get(0))?;
            let old = snapshot_at(&current, 1)?;
            if let Some(task) = &completing {
                if task.namespace != old.pin.namespace || task.run_id != old.pin.run_id {
                    let _ = tx.rollback();
                    return Err(RuntimeError::CrossRunEnqueue);
                }
            }
            if let Some(row) = tx.query_opt(&format!("SELECT fingerprint,result,snapshot FROM {operations} WHERE namespace=$1 AND run_id=$2 AND operation_id=$3"), &[&request.run.pin.namespace, &request.run.pin.run_id, &request.operation_id]).map_err(map_db)? {
                if row.get::<_, String>(0) != request.fingerprint { let _ = tx.rollback(); return Err(RuntimeError::DuplicateOperationConflict); }
                tx.commit().map_err(storage)?;
                return Ok(CommitResult { run: snapshot_at(&row, 2)?, replayed: true, result: Some(json_value(&row, 1)?) });
            }
            if let Some(task) = &completing {
                let row = tx.query_opt(&format!("SELECT lease_owner,lease_token,lease_expires_at FROM {tasks} WHERE namespace=$1 AND run_id=$2 AND occurrence_id=$3 AND attempt=$4 FOR UPDATE"), &[&task.namespace, &task.run_id, &task.occurrence_id, &i32_from_u32(task.attempt)?]).map_err(map_db)?.ok_or(RuntimeError::LeaseLost)?;
                let lease = task.lease.as_ref().ok_or(RuntimeError::LeaseLost)?;
                if row.get::<_, Option<String>>(0).as_deref() != Some(&lease.owner) || row.get::<_, Option<String>>(1).as_deref() != Some(&lease.token) || u64_from_i64(row.get::<_, Option<i64>>(2).unwrap_or(0))? <= now.unwrap_or(request.run.updated_at) { let _ = tx.rollback(); return Err(RuntimeError::LeaseLost); }
            }
            if actual != request.expected_revision { let _ = tx.rollback(); return Err(RuntimeError::Conflict { expected: request.expected_revision, actual }); }
            let next_revision = actual.checked_add(1).ok_or_else(|| RuntimeError::Storage("revision overflow".into()))?;
            if request.run.revision != next_revision { let _ = tx.rollback(); return Err(RuntimeError::Conflict { expected: next_revision, actual }); }
            if old.pin != request.run.pin || request.run.history.len() < old.history.len() || request.run.history[..old.history.len()] != old.history[..] { let _ = tx.rollback(); return Err(RuntimeError::PinMismatch); }
            if matches!(old.status, Status::Completed | Status::Failed | Status::Cancelled | Status::Terminated) { let _ = tx.rollback(); return Err(RuntimeError::Unsupported("terminal run is fenced".into())); }
            tx.execute(&format!("UPDATE {runs} SET revision=$1,status=$2,snapshot=$3::jsonb,updated_at=$4 WHERE namespace=$5 AND run_id=$6"), &[&i64_from_u64(request.run.revision)?, &status(&request.run.status), &json_param(&request.run)?, &i64_from_u64(request.run.updated_at)?, &request.run.pin.namespace, &request.run.pin.run_id]).map_err(map_db)?;
            if let Some(task) = &completing { tx.execute(&format!("DELETE FROM {tasks} WHERE namespace=$1 AND run_id=$2 AND occurrence_id=$3 AND attempt=$4"), &[&task.namespace, &task.run_id, &task.occurrence_id, &i32_from_u32(task.attempt)?]).map_err(map_db)?; }
            for task in &request.add_tasks { insert_task(&mut tx, &tasks, task)?; }
            let inserted = tx.execute(&format!("INSERT INTO {operations} (namespace,run_id,operation_id,fingerprint,result,snapshot,created_at) VALUES ($1,$2,$3,$4,$5::jsonb,$6::jsonb,$7)"), &[&request.run.pin.namespace, &request.run.pin.run_id, &request.operation_id, &request.fingerprint, &json_param(&request.result.clone().unwrap_or(Value::Null))?, &json_param(&request.run)?, &i64_from_u64(request.run.updated_at)?]).map_err(map_db);
            if let Err(error) = inserted { let _ = tx.rollback(); return Err(error); }
            tx.commit().map_err(storage)?;
            Ok(CommitResult { run: request.run.clone(), replayed: false, result: request.result.clone() })
        })
    }
}

fn insert_task(tx: &mut Transaction<'_>, table: &str, task: &Task) -> Result<(), RuntimeError> {
    tx.execute(&format!("INSERT INTO {table} (namespace,run_id,occurrence_id,attempt,queue,external_activity_id,handler,registry_version,input,available_at,lease_owner,lease_token,lease_expires_at) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9::jsonb,$10,NULL,NULL,NULL) ON CONFLICT DO NOTHING"), &[&task.namespace, &task.run_id, &task.occurrence_id, &i32_from_u32(task.attempt)?, &task.queue, &task.external_activity_id, &task.handler, &task.registry_version, &json_param(&task.input)?, &i64_from_u64(task.available_at)?]).map_err(map_db)?;
    Ok(())
}

fn task_from_row(row: &Row) -> Result<Task, RuntimeError> {
    Ok(Task {
        namespace: row.get(0),
        run_id: row.get(1),
        occurrence_id: row.get(2),
        attempt: u32_from_i32(row.get(3))?,
        queue: row.get(4),
        external_activity_id: row.get(5),
        handler: row.get(6),
        registry_version: row.get(7),
        input: json_value(row, 8)?,
        available_at: u64_from_i64(row.get(9))?,
        lease: None,
    })
}
fn snapshot(row: &Row) -> Result<RunSnapshot, RuntimeError> {
    snapshot_at(row, 0)
}
fn snapshot_at(row: &Row, index: usize) -> Result<RunSnapshot, RuntimeError> {
    serde_json::from_value(row.get::<_, Value>(index))
        .map_err(|e| RuntimeError::Storage(e.to_string()))
}
fn json_value(row: &Row, index: usize) -> Result<Value, RuntimeError> {
    Ok(row.get::<_, Value>(index))
}
fn json_param<T: serde::Serialize>(value: &T) -> Result<Value, RuntimeError> {
    serde_json::to_value(value).map_err(|e| RuntimeError::Storage(e.to_string()))
}
fn status(status: &Status) -> &'static str {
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
fn storage(error: impl std::fmt::Display) -> RuntimeError {
    RuntimeError::Storage(error.to_string())
}
fn i64_from_u64(value: u64) -> Result<i64, RuntimeError> {
    i64::try_from(value)
        .map_err(|_| RuntimeError::Storage("timestamp or counter exceeds PostgreSQL BIGINT".into()))
}
fn u64_from_i64(value: i64) -> Result<u64, RuntimeError> {
    u64::try_from(value).map_err(|_| RuntimeError::Storage("negative PostgreSQL BIGINT".into()))
}
fn i32_from_u32(value: u32) -> Result<i32, RuntimeError> {
    i32::try_from(value)
        .map_err(|_| RuntimeError::Storage("attempt exceeds PostgreSQL INTEGER".into()))
}
fn u32_from_i32(value: i32) -> Result<u32, RuntimeError> {
    u32::try_from(value).map_err(|_| RuntimeError::Storage("negative PostgreSQL INTEGER".into()))
}
fn set_transaction_limits(tx: &mut Transaction<'_>) -> Result<(), RuntimeError> {
    tx.batch_execute("SET LOCAL lock_timeout = '250ms'; SET LOCAL statement_timeout = '5s';")
        .map_err(map_db)
}
fn map_db(error: postgres::Error) -> RuntimeError {
    if error.is_closed()
        || error
            .code()
            .is_some_and(|code| matches!(code.code(), "55P03" | "57014" | "40P01"))
    {
        RuntimeError::Contention
    } else {
        storage(error)
    }
}
fn validate_identifier(value: &str) -> Result<(), RuntimeError> {
    if value.is_empty()
        || !value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_')
    {
        return Err(RuntimeError::Storage("invalid schema identifier".into()));
    }
    Ok(())
}
fn qi(value: &str) -> String {
    format!("\"{}\"", value.replace('"', "\"\""))
}
fn unique_token() -> u128 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    #[test]
    fn schema_identifier_rejects_injection() {
        assert!(super::validate_identifier("bad-name").is_err());
        assert!(super::validate_identifier("flowkit_test").is_ok());
    }
}
