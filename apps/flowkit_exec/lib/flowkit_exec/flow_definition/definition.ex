defmodule FlowkitExec.FlowDefinition.Definition do
  @moduledoc """
  Decoding of full FlowDefinition execution envelopes.

  Accepts the camelCase canonical snapshots the TS kernel publishes and the
  snake_case legacy spelling of the same fields (`initial_stage`,
  `pending_role`, `entry_notify`, `disabled_global_actions`, `initial_status`).
  Unknown fields fail closed with the offending path, matching the
  mixed-fleet requirement that extra fields never silently strand another
  backend.

  Declaration order (stage and action maps) is taken from the ordered JSON
  decoder's key lists, because the TS kernel publishes snapshots through
  canonical JSON and iterates `Object.keys` in that order.
  """

  @top_level [
    "id",
    "version",
    "roles",
    "tracks",
    "initialStage",
    "initial_stage",
    "initialStatus",
    "initial_status",
    "actions",
    "stages"
  ]
  @stage_fields [
    "pendingRole",
    "pending_role",
    "final",
    "steady",
    "entry",
    "entryNotify",
    "entry_notify",
    "disabledGlobalActions",
    "disabled_global_actions",
    "sla",
    "actions"
  ]
  @action_fields [
    "to",
    "kind",
    "status",
    "pendingRole",
    "pending_role",
    "tracks",
    "guards",
    "policy",
    "notify"
  ]
  @step_fields ["kind", "ref", "gate", "decide"]
  @notification_fields ["template", "channels", "to"]
  @sla_fields ["after", "escalate"]
  @escalation_fields ["notify", "action"]
  @track_fields ["initial", "values"]

  defstruct [
    :id,
    :version,
    :roles,
    :tracks,
    :initial_stage,
    :initial_status,
    stages: %{},
    stages_order: [],
    actions: %{},
    actions_order: []
  ]

  @type t :: %__MODULE__{}

  @doc "Decodes a definition map plus its ordered-key list (from `OrderedJson`)."
  @spec decode!(map(), %{list(String.t()) => [String.t()]}) :: t()
  def decode!(definition, orders) when is_map(definition) do
    check_fields(definition, @top_level, "<root>")

    stages = fetch!(definition, ["stages"], "<root>.stages")

    %__MODULE__{
      id: fetch!(definition, ["id"], "<root>.id"),
      version: fetch!(definition, ["version"], "<root>.version"),
      roles: fetch!(definition, ["roles"], "<root>.roles"),
      tracks: decode_tracks(fetch(definition, ["tracks"]) || %{}),
      initial_stage: fetch!(definition, ["initialStage", "initial_stage"], "<root>.initialStage"),
      initial_status: fetch(definition, ["initialStatus", "initial_status"]),
      actions: decode_actions(fetch(definition, ["actions"]) || %{}),
      actions_order:
        order(orders, ["actions"]) || sorted_keys(fetch(definition, ["actions"]) || %{}),
      stages: decode_stages(stages, orders),
      stages_order: order(orders, ["stages"]) || sorted_keys(stages)
    }
  end

  # --- stage / action accessors ---------------------------------------------

  def stage(definition, name), do: definition.stages[name]

  def stage!(definition, name) do
    case definition.stages[name] do
      nil -> raise ArgumentError, ~s(Unknown stage "#{name}".)
      stage -> stage
    end
  end

  def final?(definition, name) do
    case definition.stages[name] do
      %{final: true} -> true
      _ -> false
    end
  end

  def action_definition(definition, stage_name, action_name) do
    stage =
      definition.stages[stage_name] || raise ArgumentError, ~s(Unknown stage "#{stage_name}".)

    if stage.final do
      nil
    else
      case stage.actions[action_name] do
        nil ->
          if action_name in stage.disabled_global_actions do
            nil
          else
            definition.actions[action_name]
          end

        action ->
          action
      end
    end
  end

  def declared_actions(definition, stage_name) do
    stage =
      definition.stages[stage_name] || raise ArgumentError, ~s(Unknown stage "#{stage_name}".)

    if stage.final do
      []
    else
      local = stage.actions_order
      disabled = stage.disabled_global_actions

      local ++
        Enum.filter(definition.actions_order, fn action ->
          action not in disabled and action not in local
        end)
    end
  end

  def action_source_stages(definition, action_name) do
    Enum.filter(definition.stages_order, fn stage_name ->
      action_definition(definition, stage_name, action_name) != nil
    end)
  end

  def pending_role(stage) do
    case stage.pending_role do
      :omitted -> nil
      :null -> nil
      role -> role
    end
  end

  # --- decoding helpers ------------------------------------------------------

  defp decode_stages(stages, orders) do
    Map.new(stages, fn {name, stage} ->
      path = ["stages", name]
      check_fields(stage, @stage_fields, join(path))
      {name, decode_stage(stage, path, orders)}
    end)
  end

  defp decode_stage(stage, path, orders) do
    %{
      pending_role: decode_pending_role(stage, ["pendingRole", "pending_role"], join(path)),
      final: fetch(stage, ["final"]) || false,
      steady: fetch(stage, ["steady"]),
      entry: decode_steps(fetch(stage, ["entry"]) || [], path ++ ["entry"]),
      entry_notify:
        decode_notifications(
          fetch(stage, ["entryNotify", "entry_notify"]),
          path ++ ["entryNotify"]
        ),
      disabled_global_actions:
        fetch(stage, ["disabledGlobalActions", "disabled_global_actions"]) || [],
      sla: decode_sla(fetch(stage, ["sla"]), path ++ ["sla"]),
      actions: decode_actions(fetch(stage, ["actions"]) || %{}),
      actions_order:
        order(orders, path ++ ["actions"]) || sorted_keys(fetch(stage, ["actions"]) || %{})
    }
  end

  defp decode_actions(actions) when is_map(actions) do
    Map.new(actions, fn {name, action} ->
      path = ["actions", name]
      check_fields(action, @action_fields, join(path))
      {name, decode_action(action, path)}
    end)
  end

  defp decode_action(action, path) do
    %{
      to: fetch!(action, ["to"], join(path ++ ["to"])),
      kind: fetch(action, ["kind"]),
      status: fetch(action, ["status"]),
      pending_role: decode_pending_role(action, ["pendingRole", "pending_role"], join(path)),
      tracks: fetch(action, ["tracks"]),
      guards: fetch(action, ["guards"]),
      policy: fetch(action, ["policy"]),
      notify: decode_notifications(fetch(action, ["notify"]), path ++ ["notify"])
    }
  end

  defp decode_steps(steps, path) when is_list(steps) do
    Enum.with_index(steps, fn step, index ->
      step_path = path ++ [Integer.to_string(index)]
      check_fields(step, @step_fields, join(step_path))

      %{
        kind: fetch!(step, ["kind"], join(step_path ++ ["kind"])),
        ref: fetch!(step, ["ref"], join(step_path ++ ["ref"])),
        gate: fetch(step, ["gate"]),
        decide: fetch(step, ["decide"])
      }
    end)
  end

  defp decode_notifications(nil, _path), do: []

  defp decode_notifications(notifications, path) when is_list(notifications) do
    Enum.with_index(notifications, fn notification, index ->
      decode_notification(notification, path ++ [Integer.to_string(index)])
    end)
  end

  defp decode_notifications(notification, path) when is_map(notification) do
    [decode_notification(notification, path)]
  end

  defp decode_notification(notification, path) when is_map(notification) do
    check_fields(notification, @notification_fields, join(path))

    base = %{
      "template" => fetch!(notification, ["template"], join(path ++ ["template"])),
      "channels" => fetch!(notification, ["channels"], join(path ++ ["channels"]))
    }

    # The TS kernel emits the "to" key only when the binding declares it.
    case fetch(notification, ["to"]) do
      nil -> base
      to -> Map.put(base, "to", to)
    end
  end

  defp decode_sla(nil, _path), do: nil

  defp decode_sla(sla, path) when is_map(sla) do
    check_fields(sla, @sla_fields, join(path))
    escalate = fetch!(sla, ["escalate"], join(path ++ ["escalate"]))
    check_fields(escalate, @escalation_fields, join(path ++ ["escalate"]))

    %{
      after: fetch!(sla, ["after"], join(path ++ ["after"])),
      escalate: %{
        notify: fetch(escalate, ["notify"]),
        action: fetch(escalate, ["action"])
      }
    }
  end

  defp decode_tracks(tracks) when is_map(tracks) do
    Map.new(tracks, fn {name, track} ->
      check_fields(track, @track_fields, "tracks.#{name}")

      {name,
       %{
         initial: fetch!(track, ["initial"], "tracks.#{name}.initial"),
         values: fetch!(track, ["values"], "tracks.#{name}.values")
       }}
    end)
  end

  # Omitted and explicit-null pendingRole stay distinct: only explicit null
  # clears an inherited role (transition.ts uses `!== undefined`).
  defp decode_pending_role(map, names, path) do
    present? = Enum.any?(names, &Map.has_key?(map, &1))

    cond do
      not present? -> :omitted
      fetch(map, names) == nil -> :null
      true -> fetch(map, names)
    end
    |> case do
      :omitted -> :omitted
      :null -> :null
      role when is_binary(role) -> role
      other -> raise ArgumentError, "invalid pendingRole #{inspect(other)} at #{path}"
    end
  end

  # --- field plumbing --------------------------------------------------------

  defp fetch(map, names) do
    case Enum.find(names, &Map.has_key?(map, &1)) do
      nil -> nil
      name -> Map.get(map, name)
    end
  end

  # A required field is missing only when none of its alias keys is present:
  # an explicit null stays a present value and decodes to nil, so omission and
  # null remain distinguishable at the wire level.
  defp fetch!(map, names, path) do
    case Enum.find(names, &Map.has_key?(map, &1)) do
      nil -> raise ArgumentError, "missing field #{path}"
      name -> Map.get(map, name)
    end
  end

  defp check_fields(map, allowed, path) when is_map(map) do
    unknown = Map.keys(map) -- allowed

    if unknown != [] do
      raise ArgumentError, "unknown field #{hd(Enum.sort(unknown))} at #{path}"
    end
  end

  defp order(orders, path), do: orders[path]
  defp sorted_keys(map) when map == %{}, do: []
  defp sorted_keys(map), do: Enum.sort(Map.keys(map))
  defp join(path), do: Enum.join(path, ".")
end
