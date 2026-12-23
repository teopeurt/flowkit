defmodule FlowkitStore.BranchScope do
  @moduledoc """
  Branch scope (Rust `flowkit_runtime::BranchScope`): namespace + run + entry
  epoch + step + phase identity a branch fan-out is scoped to.
  """

  defstruct [:namespace, :run_id, :entry_epoch, :step, :phase]

  @type t :: %__MODULE__{
          namespace: String.t(),
          run_id: String.t(),
          entry_epoch: non_neg_integer,
          step: String.t(),
          phase: String.t()
        }
end

defmodule FlowkitStore.BranchTaskPlan do
  @moduledoc "One ordered branch of a plan (Rust `BranchTaskPlan`)."

  defstruct [:branch_id, :task_id, :position, :external_effect_key, :queue]

  @type t :: %__MODULE__{
          branch_id: String.t(),
          task_id: String.t(),
          position: non_neg_integer,
          external_effect_key: String.t(),
          queue: String.t() | nil
        }
end

defmodule FlowkitStore.BranchPlan do
  @moduledoc "Validated ordered branch fan-out plan (Rust `BranchPlan`)."

  defstruct [:scope, :revision, :join_key, :tasks]

  @type t :: %__MODULE__{
          scope: FlowkitStore.BranchScope.t(),
          revision: pos_integer,
          join_key: String.t(),
          tasks: [FlowkitStore.BranchTaskPlan.t()]
        }
end

defmodule FlowkitStore.BranchJoin do
  @moduledoc "The one join decision of a branch scope (Rust `BranchJoin`)."

  defstruct [:scope, :join_key, :plan_revision, :revision, :outcome]

  @type t :: %__MODULE__{
          scope: FlowkitStore.BranchScope.t(),
          join_key: String.t(),
          plan_revision: pos_integer,
          revision: pos_integer,
          outcome: term
        }
end

defmodule FlowkitStore.Branch do
  @moduledoc """
  Versioned branch identities and validation, ported from
  `flowkit_runtime` (`BranchScope::branch_id`, `external_effect_key`,
  `BranchPlan::try_new`/`validate`, `BranchJoin::validate`,
  `valid_stable_id`).

  Identity components are length-prefixed (`"<byte-len>:<value>"`), so
  colon-bearing namespace/run/step/phase/task ids can never collide across
  different scopes. The JSON shape matches Rust serde exactly (`scope`,
  `revision`, `join_key`, `tasks`; task: `branch_id`, `task_id`, `position`,
  `external_effect_key`, `queue`).
  """

  alias FlowkitStore.{BranchJoin, BranchPlan, BranchScope, BranchTaskPlan, Error}

  @id_max_bytes 128
  @branch_prefix "flowkit.branch/v1/"
  @effect_prefix "flowkit.effect/v1/"

  ## Identity encoding

  @doc "Length-prefixed component: Rust `encode_branch_component`."
  def encode_component(value) when is_binary(value),
    do: Integer.to_string(byte_size(value)) <> ":" <> value

  @doc "Versioned branch identity for one planned task in a scope."
  def scope_branch_id(scope, task_id) do
    @branch_prefix <>
      Enum.map_join(
        [
          encode_component(scope.namespace),
          encode_component(scope.run_id),
          Integer.to_string(scope.entry_epoch),
          encode_component(scope.step),
          encode_component(scope.phase),
          encode_component(task_id)
        ],
        "/",
        & &1
      )
  end

  @doc "Versioned external effect identity for one planned task in a scope."
  def scope_effect_key(scope, task_id) do
    @effect_prefix <>
      Enum.map_join(
        [
          encode_component(scope.namespace),
          encode_component(scope.run_id),
          Integer.to_string(scope.entry_epoch),
          encode_component(scope.step),
          encode_component(scope.phase),
          encode_component(task_id)
        ],
        "/",
        & &1
      )
  end

  @doc "Stable id: alphanumeric, `.` `_` `:` `-`, leading alphanumeric, ≤ 128 bytes."
  def valid_stable_id(value) when is_binary(value) do
    case byte_size(value) do
      0 ->
        false

      size when size > @id_max_bytes ->
        false

      _ ->
        String.graphemes(value)
        |> valid_stable_id_chars()
    end
  end

  def valid_stable_id(_), do: false

  defp valid_stable_id_chars([first | rest]) do
    alpha?(first) and Enum.all?(rest, &(alpha?(&1) or &1 in [".", "_", ":", "-"]))
  end

  defp valid_stable_id_chars(_), do: false

  defp alpha?(char) do
    Regex.match?(~r/^[A-Za-z0-9]$/, char)
  end

  ## Construction and validation

  @doc "Builds a validated plan from ordered task ids (Rust `BranchPlan::try_new`)."
  def try_new(scope, revision, join_key, ordered_task_ids, queue \\ nil) do
    with :ok <- validate_scope(scope),
         :ok <- positive("branch plan revision", revision),
         :ok <- stable_id("branch join key", join_key) do
      tasks =
        ordered_task_ids
        |> Enum.with_index()
        |> Enum.map(fn {task_id, index} ->
          %BranchTaskPlan{
            branch_id: scope_branch_id(scope, task_id),
            external_effect_key: scope_effect_key(scope, task_id),
            task_id: task_id,
            position: index,
            queue: queue
          }
        end)

      plan = %BranchPlan{scope: scope, revision: revision, join_key: join_key, tasks: tasks}

      case validate_plan(plan) do
        :ok -> {:ok, plan}
        {:error, error} -> {:error, error}
      end
    end
  end

  @doc "Bang variant of `try_new/5` for callers that pre-validated inputs."
  def try_new!(scope, revision, join_key, ordered_task_ids, queue \\ nil) do
    case try_new(scope, revision, join_key, ordered_task_ids, queue) do
      {:ok, plan} -> plan
      {:error, %Error{message: message}} -> raise ArgumentError, message
    end
  end

  @doc "Validates a plan struct (Rust `BranchPlan::validate`)."
  def validate_plan(%BranchPlan{} = plan) do
    with :ok <- validate_scope(plan.scope),
         :ok <- positive("branch plan revision", plan.revision),
         :ok <- stable_id("branch join key", plan.join_key) do
      validate_tasks(plan.scope, plan.tasks)
    end
  end

  def validate_plan(_), do: {:error, Error.invalid_definition("branch plan must be a struct")}

  defp validate_tasks(scope, tasks) when is_list(tasks) do
    tasks
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, MapSet.new(), MapSet.new(), MapSet.new()}, fn
      {task, index}, {:ok, task_ids, branch_ids, effect_keys} ->
        cond do
          not match?(%BranchTaskPlan{}, task) ->
            {:halt, invalid("branch tasks must be plan structs")}

          task.position != index ->
            {:halt, invalid("branch tasks must be ordered by sequential position")}

          not stable_id?(task.task_id) ->
            {:halt, invalid("invalid branch task id")}

          task.branch_id != scope_branch_id(scope, task.task_id) or
              task.external_effect_key != scope_effect_key(scope, task.task_id) ->
            {:halt, invalid("branch identity must be derived from its scope and task id")}

          MapSet.member?(task_ids, task.task_id) or MapSet.member?(branch_ids, task.branch_id) or
              MapSet.member?(effect_keys, task.external_effect_key) ->
            {:halt, invalid("duplicate branch task identity")}

          not valid_queue?(task.queue) ->
            {:halt, invalid("invalid branch task queue")}

          true ->
            {:cont,
             {:ok, MapSet.put(task_ids, task.task_id), MapSet.put(branch_ids, task.branch_id),
              MapSet.put(effect_keys, task.external_effect_key)}}
        end
    end)
    |> case do
      {:ok, _, _, _} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp validate_tasks(_scope, _tasks), do: invalid("branch tasks must be a list")

  @doc "Validates a scope (Rust `validate_branch_scope`)."
  def validate_scope(%BranchScope{} = scope) do
    cond do
      scope.namespace in [nil, ""] or scope.run_id in [nil, ""] ->
        invalid("invalid branch scope")

      not stable_id?(scope.step) or not stable_id?(scope.phase) ->
        invalid("invalid branch scope")

      not epoch?(scope.entry_epoch) ->
        invalid("invalid branch scope entry epoch")

      true ->
        :ok
    end
  end

  def validate_scope(_), do: invalid("branch scope must be a struct")

  @doc "Validates a join struct (Rust `BranchJoin::validate`)."
  def validate_join(%BranchJoin{} = join) do
    with :ok <- validate_scope(join.scope),
         :ok <- stable_id("branch join key", join.join_key),
         :ok <- positive("branch join plan revision", join.plan_revision),
         :ok <- positive("branch join revision", join.revision) do
      if join.revision >= join.plan_revision do
        :ok
      else
        invalid("branch join revision must be at least the plan revision")
      end
    end
  end

  def validate_join(_), do: {:error, Error.invalid_definition("branch join must be a struct")}

  ## JSON round-trip (Rust serde shape)

  @doc """
  Versioned, colon-collision-safe operation identity for a scoped branch
  operation (`flowkit.branch-plan/v1`, `flowkit.branch-join/v1`,
  `flowkit.branch-join-advance/v1`): every scope component is length-prefixed,
  so `step="a:b", phase="c"` and `step="a", phase="b:c"` never collide.
  """
  def scoped_operation_id(prefix, %BranchScope{} = scope, join_key, revision)
      when is_binary(prefix) and is_binary(join_key) and is_integer(revision) do
    prefix <>
      "/" <>
      Enum.map_join(
        [
          encode_component(scope.namespace),
          encode_component(scope.run_id),
          Integer.to_string(scope.entry_epoch),
          encode_component(scope.step),
          encode_component(scope.phase),
          encode_component(join_key),
          Integer.to_string(revision)
        ],
        "/",
        & &1
      )
  end

  @doc "Encodes a plan to the Rust serde JSON shape."
  def plan_to_map(%BranchPlan{} = plan) do
    %{
      "scope" => scope_to_map(plan.scope),
      "revision" => plan.revision,
      "join_key" => plan.join_key,
      "tasks" => Enum.map(plan.tasks, &task_to_map/1)
    }
  end

  def scope_to_map(%BranchScope{} = scope) do
    %{
      "namespace" => scope.namespace,
      "run_id" => scope.run_id,
      "entry_epoch" => scope.entry_epoch,
      "step" => scope.step,
      "phase" => scope.phase
    }
  end

  defp task_to_map(%BranchTaskPlan{} = task) do
    task_map = %{
      "branch_id" => task.branch_id,
      "task_id" => task.task_id,
      "position" => task.position,
      "external_effect_key" => task.external_effect_key
    }

    # Rust skips `queue` when None (skip_serializing_if); match that shape.
    if task.queue == nil do
      task_map
    else
      Map.put(task_map, "queue", task.queue)
    end
  end

  @doc "Decodes and validates a plan from its stored JSON shape."
  def plan_from_map(
        %{"scope" => scope, "revision" => revision, "join_key" => join_key, "tasks" => tasks} =
          map
      )
      when is_map(scope) and is_integer(revision) and is_binary(join_key) and is_list(tasks) do
    with :ok <- exact_fields(map, ["scope", "revision", "join_key", "tasks"], "branchPlan"),
         {:ok, scope} <- scope_from_map(scope),
         {:ok, tasks} <- decode_tasks(tasks) do
      plan = %BranchPlan{scope: scope, revision: revision, join_key: join_key, tasks: tasks}

      case validate_plan(plan) do
        :ok -> {:ok, plan}
        {:error, error} -> {:error, error}
      end
    end
  end

  def plan_from_map(_), do: {:error, Error.invalid_definition("branch plan is not an object")}

  # Rust `BranchPlan`/`BranchTaskPlan`/`BranchScope` use `deny_unknown_fields`:
  # a mixed fleet would strand Rust readers on extra fields, so decoding fails
  # closed and names the offending path. The non-object catch-all stays
  # defensive for future callers; dialyzer proves today's call sites only pass
  # maps, hence the suppressed pattern_match_cov.
  @dialyzer {:nowarn_function, [exact_fields: 3]}
  defp exact_fields(map, allowed, path) when is_map(map) do
    unknown = Map.keys(map) -- allowed

    if unknown == [] do
      :ok
    else
      {:error,
       Error.invalid_definition(
         "#{path} has unknown fields (Rust deny_unknown_fields): #{unknown |> Enum.sort() |> Enum.join(", ")}"
       )}
    end
  end

  defp exact_fields(_, _, path),
    do: {:error, Error.invalid_definition("#{path} is not an object")}

  defp decode_tasks(tasks) do
    tasks
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {task, index}, {:ok, acc} ->
      case task_from_map(task, "branchPlan.tasks[#{index}]") do
        {:ok, decoded} -> {:cont, {:ok, acc ++ [decoded]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp task_from_map(
         %{
           "branch_id" => branch_id,
           "task_id" => task_id,
           "position" => position,
           "external_effect_key" => external_effect_key
         } = task,
         path
       )
       when is_binary(branch_id) and is_binary(task_id) and is_integer(position) and
              is_binary(external_effect_key) do
    with :ok <-
           exact_fields(
             task,
             ["branch_id", "task_id", "position", "external_effect_key", "queue"],
             path
           ) do
      {:ok,
       %BranchTaskPlan{
         branch_id: branch_id,
         task_id: task_id,
         position: position,
         external_effect_key: external_effect_key,
         queue: Map.get(task, "queue")
       }}
    end
  end

  defp task_from_map(_, path),
    do: {:error, Error.invalid_definition("#{path} is malformed")}

  defp scope_from_map(
         %{
           "namespace" => namespace,
           "run_id" => run_id,
           "entry_epoch" => entry_epoch,
           "step" => step,
           "phase" => phase
         } = scope
       )
       when is_binary(namespace) and is_binary(run_id) and is_integer(entry_epoch) and
              is_binary(step) and is_binary(phase) do
    with :ok <-
           exact_fields(
             scope,
             ["namespace", "run_id", "entry_epoch", "step", "phase"],
             "branchPlan.scope"
           ) do
      {:ok,
       %BranchScope{
         namespace: namespace,
         run_id: run_id,
         entry_epoch: entry_epoch,
         step: step,
         phase: phase
       }}
    end
  end

  defp scope_from_map(_),
    do: {:error, Error.invalid_definition("branchPlan.scope is malformed")}

  ## Guards

  defp positive(_label, value) when is_integer(value) and value >= 1, do: :ok
  defp positive(label, _), do: invalid("#{label} must be a positive integer")

  defp epoch?(value) when is_integer(value) and value >= 0 and value <= 9_223_372_036_854_775_807,
    do: true

  defp epoch?(_), do: false

  defp stable_id(label, value) do
    if stable_id?(value), do: :ok, else: invalid("invalid #{label}")
  end

  defp stable_id?(value), do: valid_stable_id(value)

  defp valid_queue?(nil), do: true
  defp valid_queue?(value), do: stable_id?(value)

  defp invalid(message), do: {:error, Error.invalid_definition(message)}
end
