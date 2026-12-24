defmodule FlowkitStore.ExecutionStore do
  @moduledoc """
  Behaviour mirroring the Rust `flowkit_runtime::ExecutionStore` trait
  (`crates/flowkit-runtime/src/lib.rs`). Every callback returns
  `{:ok, value} | {:error, FlowkitStore.Error.t()}`.

  Timestamps are millisecond integers, like the Rust `u64` clock values stored
  in PostgreSQL `BIGINT` columns.
  """

  alias FlowkitStore.{
    CommitRequest,
    CommitResult,
    CompleteTaskRequest,
    DueWork,
    Error,
    RunKey,
    Task
  }

  @type ok_t(value) :: {:ok, value} | {:error, Error.t()}

  # The store handle is the first argument of every callback, mirroring the
  # Rust trait methods that take `&self`.

  @callback create_run(
              store :: term,
              run :: map,
              operation_id :: String.t(),
              fingerprint :: String.t()
            ) ::
              ok_t(:ok)

  @callback read_run(store :: term, key :: RunKey.t()) :: ok_t(map)

  @callback commit(store :: term, request :: CommitRequest.t()) :: ok_t(CommitResult.t())

  @callback claim_task(
              store :: term,
              namespace :: String.t(),
              queue :: String.t(),
              owner :: String.t(),
              now :: non_neg_integer,
              lease_ms :: non_neg_integer
            ) ::
              ok_t(Task.t() | nil)

  @callback claim_task_protocol(
              store :: term,
              namespace :: String.t(),
              queue :: String.t(),
              protocol :: String.t(),
              owner :: String.t(),
              now :: non_neg_integer,
              lease_ms :: non_neg_integer
            ) ::
              ok_t(Task.t() | nil)

  @callback complete_task(store :: term, request :: CompleteTaskRequest.t()) ::
              ok_t(CommitResult.t())

  @callback renew_task(
              store :: term,
              task :: Task.t(),
              now :: non_neg_integer,
              lease_ms :: non_neg_integer
            ) ::
              ok_t(Task.t())

  @callback recover_expired(store :: term, now :: non_neg_integer) :: ok_t(non_neg_integer)

  @callback cleanup(store :: term, now :: non_neg_integer) :: ok_t(non_neg_integer)

  @callback due_work(store :: term, namespace :: String.t(), now :: non_neg_integer) ::
              ok_t([DueWork.t()])

  @callback list_running(store :: term, namespace :: String.t()) :: ok_t([RunKey.t()])

  @callback replay_operation(
              store :: term,
              key :: RunKey.t(),
              operation_id :: String.t(),
              fingerprint :: String.t()
            ) ::
              ok_t(CommitResult.t() | nil)

  @callback rollback_to_legacy(store :: term) :: ok_t(:ok)

  # Native-v2 branch persistence (Rust `persist_branch_plan` /
  # `read_branch_plan` / `record_branch_join` / `read_branch_join` plus the
  # admission-limited branch claim).

  @callback persist_branch_plan(store :: term, plan :: FlowkitStore.BranchPlan.t()) :: ok_t(:ok)

  @callback read_branch_plan(
              store :: term,
              scope :: FlowkitStore.BranchScope.t(),
              revision :: pos_integer
            ) ::
              ok_t(FlowkitStore.BranchPlan.t() | nil)

  @callback record_branch_join(store :: term, join :: FlowkitStore.BranchJoin.t()) :: ok_t(:ok)

  @callback read_branch_join(
              store :: term,
              scope :: FlowkitStore.BranchScope.t(),
              join_key :: String.t()
            ) ::
              ok_t(FlowkitStore.BranchJoin.t() | nil)

  @callback claim_branch(
              store :: term,
              scope :: FlowkitStore.BranchScope.t(),
              plan_revision :: pos_integer,
              owner :: String.t(),
              now :: non_neg_integer,
              lease_ms :: non_neg_integer,
              limit :: pos_integer
            ) ::
              ok_t(FlowkitStore.Task.t() | nil)
end
