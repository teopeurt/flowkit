defmodule FlowkitStore.Persistence do
  @moduledoc """
  Persistence metadata validation and gate checks, ported from
  `flowkit_runtime` (`PersistenceMetadata`, `validate_run_for_gate`,
  `validate_task_for_gate`, `validate_claim_protocol` and friends).

  Snapshot `persistence` metadata is optional: absent means legacy (v1), and a
  fully-legacy metadata object is still storage version 1. The store does not
  reimplement FlowKit language rules; it only fails closed on persistence
  shapes it cannot interpret.
  """

  alias FlowkitStore.{Branch, Error, Task, TaskInputTemplate}

  @legacy_protocol FlowkitStore.legacy_task_protocol()
  @native_protocol FlowkitStore.native_task_protocol()

  ## Run snapshots

  def validate_run(run) when is_map(run) do
    case Map.get(run, "persistence") do
      nil -> :ok
      persistence when is_map(persistence) -> validate_persistence(persistence)
      _ -> {:error, Error.storage("persistence metadata must be an object")}
    end
  end

  def validate_run(_), do: {:error, Error.storage("run snapshot must be an object")}

  defp validate_persistence(persistence) do
    execution = persistence["execution"]

    with :ok <-
           version(
             Map.get(persistence, "inputVersion", 1),
             "persistence.input_version",
             "input version"
           ),
         :ok <-
           version(
             Map.get(persistence, "policyVersion", 1),
             "persistence.policy_version",
             "policy version"
           ),
         :ok <-
           version(
             Map.get(persistence, "branchVersion", 1),
             "persistence.branch_version",
             "branch version"
           ),
         :ok <-
           version(
             execution_version(execution),
             "persistence.execution.version",
             "execution policy version"
           ) do
      validate_branch_plan(persistence)
    end
  end

  defp execution_version(nil), do: 1
  defp execution_version(execution) when is_map(execution), do: execution["version"]
  defp execution_version(_), do: :invalid

  defp version(value, _path, _label) when value in [1, 2], do: :ok

  defp version(value, path, label) do
    {:error,
     Error.capability(
       "persistence-version",
       path,
       "Snapshot #{label} #{to_string(value)} is not supported by this native runtime."
     )}
  end

  defp validate_branch_plan(persistence) do
    case persistence["branchPlan"] do
      nil ->
        :ok

      plan ->
        if persistence["branchVersion"] == 2 do
          deep_validate_branch_plan(plan)
        else
          {:error,
           Error.invalid_definition("persisted branch plan requires native branch version")}
        end
    end
  end

  defp deep_validate_branch_plan(plan) do
    case Branch.plan_from_map(plan) do
      {:ok, _plan} -> :ok
      {:error, %Error{} = error} -> {:error, error}
    end
  end

  def run_legacy?(run) when is_map(run) do
    case Map.get(run, "persistence") do
      nil ->
        true

      persistence when is_map(persistence) ->
        Map.get(persistence, "inputVersion", 1) == 1 and
          Map.get(persistence, "policyVersion", 1) == 1 and
          Map.get(persistence, "branchVersion", 1) == 1 and
          execution_legacy?(persistence["execution"]) and
          is_nil(persistence["branchPlan"])

      _ ->
        false
    end
  end

  def run_legacy?(_), do: false

  defp execution_legacy?(nil), do: true

  defp execution_legacy?(execution) when is_map(execution) do
    Map.get(execution, "version", 1) == 1 and
      Map.get(execution, "attemptBudget") == nil and
      Map.get(execution, "branchExecution", false) == false
  end

  defp execution_legacy?(_), do: false

  def storage_version(run) do
    if run_legacy?(run), do: 1, else: 2
  end

  ## Tasks

  def validate_task(%Task{} = task) do
    cond do
      task.protocol not in [@legacy_protocol, @native_protocol] ->
        {:error,
         Error.capability(
           "persistence-version",
           "task.protocol",
           "Task protocol #{task.protocol} is not supported by this native runtime."
         )}

      task.input_version not in [1, 2] ->
        {:error,
         Error.capability(
           "persistence-version",
           "task.input_version",
           "Task input version #{to_string(task.input_version)} is not supported by this native runtime."
         )}

      task.protocol == @legacy_protocol and
          (task.input_version != 1 or not is_nil(task.input_template)) ->
        {:error, Error.invalid_definition("legacy task protocol requires materialized v1 input")}

      task.protocol == @native_protocol and task.input_version != 2 ->
        {:error,
         Error.invalid_definition("native v2 task protocol requires versioned input template")}

      task.protocol == @native_protocol and is_nil(task.input_template) ->
        {:error, Error.invalid_definition("native v2 task requires a persisted input template")}

      task.protocol == @native_protocol ->
        case TaskInputTemplate.validate(task.input_template) do
          :ok -> materialized_input_matches(task)
          {:error, error} -> {:error, error}
        end

      true ->
        :ok
    end
  end

  def validate_task(_), do: {:error, Error.storage("task must be a FlowkitStore.Task")}

  defp materialized_input_matches(task) do
    case TaskInputTemplate.materialized_input(task.input_template) do
      {:ok, materialized} when materialized == task.input ->
        :ok

      {:ok, _} ->
        {:error,
         Error.invalid_definition(
           "stored task input must equal the frozen template with zeros only at authored attempt slots"
         )}

      {:error, error} ->
        {:error, error}
    end
  end

  def task_legacy?(%Task{} = task) do
    task.protocol == @legacy_protocol and task.input_version == 1 and is_nil(task.input_template)
  end

  ## Gates

  def validate_run_for_gate(run, gate) do
    with :ok <- validate_run(run) do
      if native_gate?(gate) or run_legacy?(run) do
        :ok
      else
        {:error,
         Error.capability(
           "persistence-reader",
           "persistence",
           "Legacy reader cannot interpret native v2 snapshot state."
         )}
      end
    end
  end

  def validate_run_for_write_gate(run, gate) do
    with :ok <- validate_run(run) do
      if native_gate?(gate) or run_legacy?(run) do
        :ok
      else
        {:error,
         Error.capability(
           "writer-gate",
           "persistence",
           "Native v2 snapshot writes require an enabled writer gate."
         )}
      end
    end
  end

  def validate_task_for_gate(task, gate) do
    with :ok <- validate_task(task) do
      if native_gate?(gate) or task_legacy?(task) do
        :ok
      else
        {:error,
         Error.capability(
           "persistence-reader",
           "task.protocol",
           "Legacy reader cannot interpret native v2 task state."
         )}
      end
    end
  end

  def validate_task_for_write_gate(task, gate) do
    with :ok <- validate_task(task) do
      if native_gate?(gate) or task_legacy?(task) do
        :ok
      else
        {:error,
         Error.capability(
           "writer-gate",
           "task.protocol",
           "Native v2 task writes require an enabled writer gate."
         )}
      end
    end
  end

  def validate_claim_protocol(protocol, gate) do
    cond do
      protocol not in [@legacy_protocol, @native_protocol] ->
        {:error,
         Error.capability(
           "persistence-version",
           "task.protocol",
           "Task protocol #{protocol} is not supported by this native runtime."
         )}

      not native_gate?(gate) and protocol != @legacy_protocol ->
        {:error,
         Error.capability(
           "persistence-reader",
           "task.protocol",
           "Legacy reader cannot claim native v2 tasks."
         )}

      true ->
        :ok
    end
  end

  defp native_gate?(:native_v2), do: true
  defp native_gate?(_), do: false
end
