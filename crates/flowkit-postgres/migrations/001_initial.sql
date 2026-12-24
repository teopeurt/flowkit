CREATE SCHEMA IF NOT EXISTS {schema};
CREATE TABLE IF NOT EXISTS {schema}.runs (
    namespace TEXT NOT NULL, run_id TEXT NOT NULL, revision BIGINT NOT NULL,
    status TEXT NOT NULL, snapshot JSONB NOT NULL, created_at BIGINT NOT NULL,
    updated_at BIGINT NOT NULL, PRIMARY KEY (namespace, run_id)
);
CREATE TABLE IF NOT EXISTS {schema}.operations (
    namespace TEXT NOT NULL, run_id TEXT NOT NULL, operation_id TEXT NOT NULL,
    fingerprint TEXT NOT NULL, result JSONB NOT NULL, snapshot JSONB NOT NULL,
    created_at BIGINT NOT NULL, PRIMARY KEY (namespace, run_id, operation_id),
    FOREIGN KEY (namespace, run_id) REFERENCES {schema}.runs(namespace, run_id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS {schema}.tasks (
    namespace TEXT NOT NULL, run_id TEXT NOT NULL, occurrence_id TEXT NOT NULL,
    attempt INTEGER NOT NULL, queue TEXT NOT NULL, external_activity_id TEXT NOT NULL,
    handler TEXT NOT NULL, registry_version TEXT NOT NULL, input JSONB NOT NULL,
    available_at BIGINT NOT NULL, lease_owner TEXT, lease_token TEXT, lease_expires_at BIGINT,
    PRIMARY KEY (namespace, run_id, occurrence_id, attempt),
    FOREIGN KEY (namespace, run_id) REFERENCES {schema}.runs(namespace, run_id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS tasks_due_idx ON {schema}.tasks(namespace, queue, available_at, lease_expires_at);
CREATE INDEX IF NOT EXISTS runs_updated_idx ON {schema}.runs(namespace, updated_at);
CREATE INDEX IF NOT EXISTS operations_created_idx ON {schema}.operations(namespace, created_at);
