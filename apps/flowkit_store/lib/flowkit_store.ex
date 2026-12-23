defmodule FlowkitStore do
  @moduledoc """
  PostgreSQL `ExecutionStore` for the Elixir executor, wire-compatible with the
  Rust PostgreSQL schema (`crates/flowkit-postgres`). Each store instance owns
  one schema (created on `connect/3`); all SQL is schema-qualified, so many
  isolated stores share one connection pool.

  Persistence gate (`:legacy_v1` | `:native_v2`) mirrors
  `flowkit_runtime::PersistenceGate`: `:legacy_v1` (default) reads and writes
  only the baseline legacy wire shape; `:native_v2` additionally enables
  native-v2 snapshots, tasks and claims over
  `flowkit.native.protocol/v2:<queue>` physical queues.
  """

  alias FlowkitStore.{Error, Migrations.Initial}

  @legacy_task_protocol "flowkit.native.protocol/v1"
  @native_task_protocol "flowkit.native.protocol/v2"
  @legacy_input_template_version 1
  @native_input_template_version 2
  @gates [:legacy_v1, :native_v2]

  defstruct schema: nil, gate: :legacy_v1

  def legacy_task_protocol, do: @legacy_task_protocol

  def native_task_protocol, do: @native_task_protocol

  def legacy_input_template_version, do: @legacy_input_template_version

  def native_input_template_version, do: @native_input_template_version

  @doc """
  Creates the schema and applies both migrations (idempotent). `opts[:gate]`
  selects the persistence gate (default `:legacy_v1`).
  """
  def connect(url, schema, opts \\ []) when is_binary(url) and is_binary(schema) do
    with :ok <- validate_identifier(schema),
         {:ok, gate} <- validate_gate(opts) do
      case apply_migrations(schema) do
        :ok -> {:ok, %__MODULE__{schema: schema, gate: gate}}
        {:error, %Error{} = error} -> {:error, error}
      end
    end
  end

  @doc "Drops the store schema and all of its data."
  def drop_schema(schema) when is_binary(schema) do
    with :ok <- validate_identifier(schema) do
      Ecto.Adapters.SQL.query!(
        FlowkitStore.Repo,
        "DROP SCHEMA IF EXISTS #{qi(schema)} CASCADE",
        []
      )

      :ok
    end
  end

  def validate_identifier(schema) do
    if schema == "" or not Regex.match?(~r/\A[A-Za-z0-9_]+\z/, schema) do
      {:error, Error.storage("invalid schema identifier")}
    else
      :ok
    end
  end

  defp validate_gate(opts) do
    gate = Keyword.get(opts, :gate, :legacy_v1)

    if gate in @gates do
      {:ok, gate}
    else
      {:error, Error.storage("invalid persistence gate")}
    end
  end

  defp apply_migrations(schema) do
    try do
      Initial.apply(FlowkitStore.Repo, schema)
    rescue
      e in [Postgrex.Error, DBConnection.ConnectionError] ->
        {:error, Error.storage(Exception.message(e))}
    end
  end

  ## Protocol partition helpers (mirror flowkit_runtime)

  @doc "Physical queue column value: bare queue for legacy, `<protocol>:<queue>` otherwise."
  def protocol_queue_name(@legacy_task_protocol, queue), do: queue
  def protocol_queue_name(protocol, queue), do: protocol <> ":" <> queue

  @doc """
  Logical queue for a stored physical queue value. Legacy rows keep the bare
  queue; v2 rows must carry the `<protocol>:` prefix.
  """
  def logical_queue_name(@legacy_task_protocol, stored_queue), do: {:ok, stored_queue}

  def logical_queue_name(@native_task_protocol, stored_queue) do
    prefix = @native_task_protocol <> ":"
    prefix_size = byte_size(prefix)

    if String.starts_with?(stored_queue, prefix) do
      {:ok, binary_part(stored_queue, prefix_size, byte_size(stored_queue) - prefix_size)}
    else
      {:error, Error.storage("native v2 task queue is missing its protocol partition prefix")}
    end
  end

  def logical_queue_name(protocol, _stored_queue) do
    {:error,
     Error.capability(
       "persistence-version",
       "task.protocol",
       "Task protocol #{protocol} is not supported by this native runtime."
     )}
  end

  ## ExecutionStore delegation (mirrors the Rust trait methods taking `&self`)

  defdelegate create_run(store, run, operation_id, fingerprint), to: FlowkitStore.Postgres

  defdelegate read_run(store, key), to: FlowkitStore.Postgres

  defdelegate commit(store, request), to: FlowkitStore.Postgres

  defdelegate complete_task(store, request), to: FlowkitStore.Postgres

  defdelegate claim_task(store, namespace, queue, owner, now, lease_ms), to: FlowkitStore.Postgres

  defdelegate claim_task_protocol(store, namespace, queue, protocol, owner, now, lease_ms),
    to: FlowkitStore.Postgres

  defdelegate renew_task(store, task, now, lease_ms), to: FlowkitStore.Postgres

  defdelegate recover_expired(store, now), to: FlowkitStore.Postgres

  defdelegate cleanup(store, now), to: FlowkitStore.Postgres

  defdelegate due_work(store, namespace, now), to: FlowkitStore.Postgres

  defdelegate list_running(store, namespace), to: FlowkitStore.Postgres

  defdelegate replay_operation(store, key, operation_id, fingerprint), to: FlowkitStore.Postgres

  defdelegate rollback_to_legacy(store), to: FlowkitStore.Postgres

  defdelegate persist_branch_plan(store, plan), to: FlowkitStore.Postgres

  defdelegate read_branch_plan(store, scope, revision), to: FlowkitStore.Postgres

  defdelegate record_branch_join(store, join), to: FlowkitStore.Postgres

  defdelegate read_branch_join(store, scope, join_key), to: FlowkitStore.Postgres

  defdelegate claim_branch(store, scope, plan_revision, owner, now, lease_ms, limit),
    to: FlowkitStore.Postgres

  defp qi(value), do: "\"" <> String.replace(value, "\"", "\"\"") <> "\""
end
