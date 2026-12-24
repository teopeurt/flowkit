defmodule FlowkitStore.Migrations.Initial do
  @moduledoc """
  Initial store DDL, mirroring the Rust adapter verbatim:
  `crates/flowkit-postgres/migrations/001_initial.sql` plus the
  protocol-partition migration (`MIGRATION_002` inside
  `crates/flowkit-postgres/src/lib.rs`).

  `{schema}` is replaced with a quoted schema identifier. Every statement is
  idempotent so re-applying is a no-op, like the Rust `batch_execute`.
  """

  @migration_001 """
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
  """

  @migration_002 """
  CREATE TABLE IF NOT EXISTS {schema}.schema_migrations (
      version INTEGER PRIMARY KEY
  );
  INSERT INTO {schema}.schema_migrations(version) VALUES (1) ON CONFLICT DO NOTHING;
  ALTER TABLE {schema}.runs ADD COLUMN IF NOT EXISTS persistence_version INTEGER NOT NULL DEFAULT 1;
  ALTER TABLE {schema}.tasks ADD COLUMN IF NOT EXISTS protocol TEXT NOT NULL DEFAULT 'flowkit.native.protocol/v1';
  ALTER TABLE {schema}.tasks ADD COLUMN IF NOT EXISTS input_version INTEGER NOT NULL DEFAULT 1;
  ALTER TABLE {schema}.tasks ADD COLUMN IF NOT EXISTS input_template JSONB;
  CREATE TABLE IF NOT EXISTS {schema}.branch_plans (
      namespace TEXT NOT NULL, run_id TEXT NOT NULL, entry_epoch BIGINT NOT NULL CHECK(entry_epoch >= 0),
      step TEXT NOT NULL, phase TEXT NOT NULL, revision BIGINT NOT NULL CHECK(revision >= 1),
      join_key TEXT NOT NULL, plan JSONB NOT NULL, created_at BIGINT NOT NULL,
      PRIMARY KEY(namespace, run_id, entry_epoch, step, phase, revision),
      UNIQUE(namespace, run_id, entry_epoch, step, phase, join_key),
      UNIQUE(namespace, run_id, entry_epoch, step, phase, revision, join_key),
      FOREIGN KEY(namespace, run_id) REFERENCES {schema}.runs(namespace, run_id) ON DELETE CASCADE
  );
  CREATE TABLE IF NOT EXISTS {schema}.branch_tasks (
      namespace TEXT NOT NULL, run_id TEXT NOT NULL, entry_epoch BIGINT NOT NULL CHECK(entry_epoch >= 0),
      step TEXT NOT NULL, phase TEXT NOT NULL, revision BIGINT NOT NULL CHECK(revision >= 1),
      branch_id TEXT NOT NULL, task_id TEXT NOT NULL, position INTEGER NOT NULL CHECK(position >= 0),
      external_effect_key TEXT NOT NULL, queue TEXT,
      PRIMARY KEY(namespace, run_id, entry_epoch, step, phase, revision, branch_id),
      UNIQUE(namespace, run_id, entry_epoch, step, phase, revision, task_id),
      UNIQUE(namespace, run_id, entry_epoch, step, phase, revision, position),
      UNIQUE(namespace, run_id, entry_epoch, step, phase, revision, external_effect_key),
      FOREIGN KEY(namespace, run_id, entry_epoch, step, phase, revision)
          REFERENCES {schema}.branch_plans(namespace, run_id, entry_epoch, step, phase, revision)
          ON DELETE CASCADE
  );
  CREATE TABLE IF NOT EXISTS {schema}.branch_joins (
      namespace TEXT NOT NULL, run_id TEXT NOT NULL, entry_epoch BIGINT NOT NULL CHECK(entry_epoch >= 0),
      step TEXT NOT NULL, phase TEXT NOT NULL, join_key TEXT NOT NULL,
      plan_revision BIGINT NOT NULL CHECK(plan_revision >= 1),
      revision BIGINT NOT NULL CHECK(revision >= plan_revision),
      outcome JSONB NOT NULL, created_at BIGINT NOT NULL,
      PRIMARY KEY(namespace, run_id, entry_epoch, step, phase, join_key),
      UNIQUE(namespace, run_id, entry_epoch, step, phase, join_key, revision),
      FOREIGN KEY(namespace, run_id, entry_epoch, step, phase, plan_revision, join_key)
          REFERENCES {schema}.branch_plans(namespace, run_id, entry_epoch, step, phase, revision, join_key)
          ON DELETE CASCADE
  );
  CREATE INDEX IF NOT EXISTS tasks_protocol_due_idx ON {schema}.tasks(namespace, protocol, queue, available_at, lease_expires_at);
  INSERT INTO {schema}.schema_migrations(version) VALUES (2) ON CONFLICT DO NOTHING;
  """

  def apply(repo, schema) when is_binary(schema) do
    script(repo, migration_001(schema) <> migration_002(schema))
  end

  def migration_001(schema), do: substitute(@migration_001, schema)
  def migration_002(schema), do: substitute(@migration_002, schema)

  defp substitute(sql, schema),
    do: String.replace(sql, "{schema}", quote_identifier(schema))

  defp script(repo, sql) do
    sql
    |> String.split(";")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.each(&Ecto.Adapters.SQL.query!(repo, &1, []))

    :ok
  end

  defp quote_identifier(value), do: "\"" <> String.replace(value, "\"", "\"\"") <> "\""
end
