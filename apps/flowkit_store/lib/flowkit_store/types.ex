defmodule FlowkitStore.Task do
  @moduledoc """
  Wire-shaped task row. `queue` is always the *logical* queue name; the
  physical queue column carries the protocol partition
  (`flowkit.native.protocol/v2:<queue>` for v2, bare for legacy).
  """

  defstruct [
    :namespace,
    :run_id,
    :occurrence_id,
    :attempt,
    :queue,
    :external_activity_id,
    :handler,
    :registry_version,
    :input,
    :available_at,
    :lease,
    :protocol,
    :input_version,
    :input_template
  ]

  @type t :: %__MODULE__{
          namespace: String.t(),
          run_id: String.t(),
          occurrence_id: String.t(),
          attempt: non_neg_integer,
          queue: String.t(),
          external_activity_id: String.t(),
          handler: String.t(),
          registry_version: String.t(),
          input: term,
          available_at: non_neg_integer,
          lease: FlowkitStore.Lease.t() | nil,
          protocol: String.t(),
          input_version: non_neg_integer,
          input_template: map | nil
        }
end

defmodule FlowkitStore.JsonNull do
  @moduledoc """
  Marker for a stored JSON `null` result. Operation results are stored as
  `jsonb`, so "no result" and an explicit JSON null both decode to Elixir
  `nil`; replay paths hand back this unambiguous marker for stored nulls
  (mirroring Rust's `Some(Value::Null)` on replay).
  """

  defstruct []

  @type t :: %__MODULE__{}
end

defmodule FlowkitStore.RunKey do
  @moduledoc "Run identity: namespace + run_id."

  defstruct [:namespace, :run_id]

  @type t :: %__MODULE__{namespace: String.t(), run_id: String.t()}
end

defmodule FlowkitStore.CommitRequest do
  @moduledoc """
  Optimistic run commit request (mirrors Rust `CommitRequest`). `branch_plan`
  and `branch_join` are optional native-v2 branch payloads persisted in the
  same transaction as the run write (fan-out and join are atomic with the run
  advance).
  """

  defstruct [
    :run_id,
    :expected_revision,
    :operation_id,
    :fingerprint,
    :run,
    :add_tasks,
    :result,
    :branch_plan,
    :branch_join
  ]

  @type t :: %__MODULE__{
          run_id: String.t(),
          expected_revision: non_neg_integer,
          operation_id: String.t(),
          fingerprint: String.t(),
          run: map,
          add_tasks: [FlowkitStore.Task.t()],
          result: term | nil,
          branch_plan: FlowkitStore.BranchPlan.t() | nil,
          branch_join: FlowkitStore.BranchJoin.t() | nil
        }
end

defmodule FlowkitStore.CommitResult do
  @moduledoc "Commit outcome (mirrors Rust `CommitResult`)."

  defstruct [:run, :replayed, :result]

  @type t :: %__MODULE__{run: map, replayed: boolean, result: term | nil}
end

defmodule FlowkitStore.CompleteTaskRequest do
  @moduledoc "Lease-fenced task completion (mirrors Rust `CompleteTaskRequest`)."

  defstruct [
    :task,
    :now,
    :expected_revision,
    :run,
    :operation_id,
    :fingerprint,
    :add_tasks,
    :result
  ]

  @type t :: %__MODULE__{
          task: FlowkitStore.Task.t(),
          now: non_neg_integer,
          expected_revision: non_neg_integer,
          run: map,
          operation_id: String.t(),
          fingerprint: String.t(),
          add_tasks: [FlowkitStore.Task.t()],
          result: term | nil
        }
end

defmodule FlowkitStore.DueWork do
  @moduledoc "Due-work entry (activity, wait or timer)."

  defstruct [:namespace, :run_id, :occurrence_id, :due_at, :kind]

  @type t :: %__MODULE__{
          namespace: String.t(),
          run_id: String.t(),
          occurrence_id: String.t(),
          due_at: non_neg_integer,
          kind: String.t()
        }
end
