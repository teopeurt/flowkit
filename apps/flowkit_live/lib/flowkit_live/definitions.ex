defmodule FlowkitLive.Definitions do
  @moduledoc """
  Pure projections of FlowKit kernel and durable definitions into read-only UI models.

  Only allowlisted structural fields are copied. Payloads, inputs, templates,
  secrets and notification bodies are never carried into the models.
  """

  @durable_format "flowkit.durable/v1"

  @spec catalogue() :: [%{key: binary(), label: binary(), definition: map()}]
  def catalogue do
    case Application.get_env(:flowkit_live, :definitions) do
      source when is_function(source, 0) ->
        source
        |> invoke_entries()
        |> Enum.flat_map(&normalize_entry/1)

      _other ->
        []
    end
  end

  @spec fetch(binary()) :: {:ok, %{key: binary(), label: binary(), definition: map()}} | :error
  def fetch(key) when is_binary(key) do
    case Enum.find(catalogue(), &(&1.key == key)) do
      nil -> :error
      entry -> {:ok, entry}
    end
  end

  def fetch(_key), do: :error

  @spec statechart(map() | term()) :: {:ok, map()} | {:error, :unsupported}
  def statechart(%{"format" => @durable_format}), do: {:error, :unsupported}
  def statechart(%{"format" => _format}), do: {:error, :unsupported}

  def statechart(%{"stages" => stages} = definition) when is_map(stages) do
    if has_initial_key?(definition) do
      kernel_statechart(definition, initial_value(definition))
    else
      {:error, :unsupported}
    end
  end

  def statechart(_definition), do: {:error, :unsupported}

  @spec workflow(map() | term()) :: {:ok, map()} | {:error, :unsupported}
  def workflow(%{"format" => @durable_format} = definition), do: durable_workflow(definition)
  def workflow(%{"format" => _format}), do: {:error, :unsupported}

  def workflow(%{"stages" => stages} = definition) when is_map(stages) do
    if has_initial_key?(definition) do
      kernel_workflow(definition, initial_value(definition))
    else
      {:error, :unsupported}
    end
  end

  def workflow(_definition), do: {:error, :unsupported}

  defp invoke_entries(source) do
    try do
      case source.() do
        entries when is_list(entries) -> entries
        _other -> []
      end
    rescue
      _error -> []
    catch
      _kind, _reason -> []
    end
  end

  defp normalize_entry(%{key: key, label: label, definition: definition})
       when is_binary(key) and is_binary(label) and is_map(definition) do
    if key == "" or label == "" do
      []
    else
      [%{key: key, label: label, definition: definition}]
    end
  end

  defp normalize_entry(_entry), do: []

  defp has_initial_key?(definition) do
    Map.has_key?(definition, "initialStage") or Map.has_key?(definition, "initial_stage")
  end

  defp initial_value(definition) do
    if Map.has_key?(definition, "initialStage") do
      definition["initialStage"]
    else
      definition["initial_stage"]
    end
  end

  defp valid_initial?(initial), do: is_binary(initial) or is_nil(initial)

  defp valid_stages?(stages) when is_map(stages) do
    Enum.all?(stages, fn {id, stage} -> is_binary(id) and is_map(stage) end)
  end

  defp valid_stages?(_stages), do: false

  defp kernel_statechart(definition, initial) do
    stages = definition["stages"]

    if valid_initial?(initial) and valid_stages?(stages) do
      {:ok,
       %{
         kind: :kernel,
         initial: initial,
         stages: project_kernel_statechart_stages(stages, initial),
         global_actions: project_actions(definition["actions"], nil),
         tracks: project_tracks(definition["tracks"])
       }}
    else
      {:error, :unsupported}
    end
  end

  defp project_kernel_statechart_stages(stages, initial) do
    stages
    |> ordered_stages()
    |> Enum.map(fn {id, stage} ->
      %{
        id: id,
        initial?: id == initial,
        final?: stage["final"] == true,
        pending_role: pending_role(stage),
        steady?: stage["steady"] == true,
        entry: project_entry(stage["entry"]),
        sla: project_sla(stage["sla"]),
        actions: project_actions(stage["actions"], id)
      }
    end)
  end

  defp kernel_workflow(definition, initial) do
    stages = definition["stages"]

    if valid_initial?(initial) and valid_stages?(stages) do
      {:ok,
       %{
         kind: :kernel,
         initial: initial,
         stages: project_kernel_workflow_stages(stages, initial),
         global_actions: project_actions(definition["actions"], nil),
         tracks: project_tracks(definition["tracks"])
       }}
    else
      {:error, :unsupported}
    end
  end

  defp project_kernel_workflow_stages(stages, initial) do
    stages
    |> ordered_stages()
    |> Enum.map(fn {id, stage} ->
      actions = project_actions(stage["actions"], id)

      %{
        id: id,
        terminal?: stage["final"] == true,
        initial?: id == initial,
        steps: kernel_entry_steps(stage["entry"]) ++ action_steps(actions),
        actions: actions,
        sla: project_sla(stage["sla"])
      }
    end)
  end

  defp durable_workflow(definition) do
    stages = definition["stages"]
    initial = definition["initialStage"] || definition["initial_stage"]

    if valid_initial?(initial) and valid_stages?(stages) do
      {:ok,
       %{
         kind: :durable,
         initial: initial,
         stages: project_durable_stages(stages, initial),
         global_actions: [],
         tracks: []
       }}
    else
      {:error, :unsupported}
    end
  end

  defp project_durable_stages(stages, initial) do
    stages
    |> ordered_stages()
    |> Enum.map(fn {id, stage} ->
      %{
        id: id,
        terminal?: stage["terminal"] == true,
        initial?: id == initial,
        steps: project_durable_operations(stage["operations"]),
        actions: [],
        sla: nil
      }
    end)
  end

  defp ordered_stages(stages), do: Enum.sort_by(stages, fn {id, _stage} -> id end)

  defp project_entry(entry) when is_list(entry) do
    Enum.flat_map(entry, fn
      %{"kind" => kind} = step when is_binary(kind) ->
        [
          %{
            kind: kind,
            ref: string_or_nil(step["ref"]),
            gate: string_or_nil(step["gate"])
          }
        ]

      _other ->
        []
    end)
  end

  defp project_entry(_entry), do: []

  defp kernel_entry_steps(entry) when is_list(entry) do
    Enum.flat_map(entry, fn
      %{"kind" => kind} = step when is_binary(kind) ->
        projected = %{
          kind: kind,
          ref: string_or_nil(step["ref"]),
          gate: string_or_nil(step["gate"])
        }

        if kind == "orchestrate" do
          [Map.put(projected, :tasks, :dynamic)]
        else
          [projected]
        end

      _other ->
        []
    end)
  end

  defp kernel_entry_steps(_entry), do: []

  defp action_steps(actions) do
    Enum.map(actions, fn action ->
      %{
        kind: "action",
        name: action.name,
        action_kind: action.kind,
        to: action.to
      }
    end)
  end

  defp project_actions(actions, stage_id) when is_map(actions) do
    Enum.flat_map(actions, fn
      {name, action} when is_binary(name) and is_map(action) ->
        case project_action(name, action, stage_id) do
          nil -> []
          projected -> [projected]
        end

      _other ->
        []
    end)
  end

  defp project_actions(_actions, _stage_id), do: []

  defp project_action(name, action, stage_id) do
    case action["to"] do
      to when is_binary(to) ->
        %{
          name: name,
          to: to,
          kind: string_or_nil(action["kind"]),
          status: string_or_nil(action["status"]),
          policy: string_or_nil(action["policy"]),
          pending_role: pending_role(action),
          guards: string_list(action["guards"]),
          tracks: string_map(action["tracks"]),
          self_loop: not is_nil(stage_id) and to == stage_id
        }

      _other ->
        nil
    end
  end

  defp project_sla(sla) when is_map(sla) do
    case sla["after"] do
      after_value when is_binary(after_value) ->
        escalate = if is_map(sla["escalate"]), do: sla["escalate"], else: %{}

        %{
          after: after_value,
          action: string_or_nil(escalate["action"]) || string_or_nil(sla["action"]),
          notify: string_or_nil(escalate["notify"]) || string_or_nil(sla["notify"])
        }

      _other ->
        nil
    end
  end

  defp project_sla(_sla), do: nil

  defp project_tracks(tracks) when is_map(tracks) do
    Enum.flat_map(tracks, fn
      {name, track} when is_binary(name) and is_map(track) ->
        [
          %{
            name: name,
            initial: string_or_nil(track["initial"]),
            values: string_list(track["values"])
          }
        ]

      _other ->
        []
    end)
  end

  defp project_tracks(_tracks), do: []

  defp project_durable_operations(operations) when is_list(operations) do
    Enum.map(operations, &project_durable_operation/1)
  end

  defp project_durable_operations(_operations), do: []

  defp project_durable_operation(%{"kind" => "activity"} = operation) do
    %{
      kind: "activity",
      id: string_or_nil(operation["id"]),
      handler: string_or_nil(operation["handler"]),
      next: string_or_nil(operation["next"]),
      retry: project_retry(operation["retry"]),
      timeout_ms: integer_or_nil(operation["timeoutMs"] || operation["timeout_ms"])
    }
  end

  defp project_durable_operation(%{"kind" => "waitForEvent"} = operation) do
    %{
      kind: "waitForEvent",
      id: string_or_nil(operation["id"]),
      event_type: string_or_nil(operation["eventType"] || operation["event_type"]),
      deadline_ms: integer_or_nil(operation["deadlineMs"] || operation["deadline_ms"]),
      on_success: string_or_nil(operation["onSuccess"] || operation["on_success"]),
      on_expiry: string_or_nil(operation["onExpiry"] || operation["on_expiry"])
    }
  end

  defp project_durable_operation(%{"kind" => "sleep"} = operation) do
    %{
      kind: "sleep",
      id: string_or_nil(operation["id"]),
      duration_ms: integer_or_nil(operation["durationMs"] || operation["duration_ms"]),
      next: string_or_nil(operation["next"])
    }
  end

  defp project_durable_operation(%{"kind" => "sleepUntil"} = operation) do
    %{
      kind: "sleepUntil",
      id: string_or_nil(operation["id"]),
      deadline_ms: integer_or_nil(operation["deadlineMs"] || operation["deadline_ms"]),
      next: string_or_nil(operation["next"])
    }
  end

  defp project_durable_operation(_operation), do: %{kind: "unknown"}

  defp project_retry(retry) when is_map(retry) do
    %{
      max_attempts: integer_or_nil(retry["maxAttempts"] || retry["max_attempts"]),
      backoff_ms: integer_or_nil(retry["backoffMs"] || retry["backoff_ms"]),
      max_backoff_ms: integer_or_nil(retry["maxBackoffMs"] || retry["max_backoff_ms"])
    }
  end

  defp project_retry(_retry), do: nil

  defp pending_role(payload) when is_map(payload) do
    string_or_nil(payload["pendingRole"]) || string_or_nil(payload["pending_role"])
  end

  defp string_or_nil(value) when is_binary(value), do: value
  defp string_or_nil(_value), do: nil

  defp integer_or_nil(value) when is_integer(value), do: value
  defp integer_or_nil(_value), do: nil

  defp string_list(values) when is_list(values), do: Enum.filter(values, &is_binary/1)
  defp string_list(_values), do: []

  defp string_map(map) when is_map(map) do
    for {key, value} <- map, is_binary(key) and is_binary(value), into: %{}, do: {key, value}
  end

  defp string_map(_map), do: %{}
end
