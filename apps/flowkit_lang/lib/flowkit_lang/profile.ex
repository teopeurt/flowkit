defmodule FlowkitLang.Profile do
  @moduledoc """
  Profile-aware strict decoding of pinned FlowKit definitions.

  Mirrors `flowkit_core::decode_profile_definition` (Rust language layer):

  - Input is a tagged object `%{"profile" => "reduced" | "full", "definition" => map}`.
  - Unknown fields at every level are malformed `UNKNOWN_FIELD` errors with dotted
    paths; the scan is deterministic (lexicographic) and shared by both profiles.
  - Full syntax/semantics validation always runs BEFORE the reduced-profile
    unsupported scan, so a structurally invalid full-only field under `reduced`
    is `malformed`, not `unsupported`.
  - The canonical form is computed from the normalized input itself, so omitted
    and explicit-null optional fields stay distinct and hash distinctly.
  - Identity integers must be safe (`<= 9007199254740991`); integral decimal
    floats are normalized to integers before canonicalization.
  - Input strings are never converted to atoms; dynamic keys stay binaries and
    only fixed whitelist matches produce known atoms.

  Success result:

      {:ok, %{profile: :reduced | :full,
              definition: validated_map(),
              canonical: String.t(),
              hash: String.t(),
              pin: String.t()}}

  Failure result:

      {:error, %{ok: false, kind: "malformed" | "unsupported",
                 code: String.t(), path: String.t(), message: String.t()}}

  `pending_role` fields of decoded actions use `:omitted` (field absent), `:null`
  (explicit null, clears the role) or the role string itself; stage-level
  `pending_role` collapses omitted and null to `nil` like the Rust structs.

  Legacy wire envelopes (`FlowkitLang.Profile.decode_state/1` and
  `decode_command/1`) keep the Rust `FlowState`/`FlowCommand` behaviour: unknown
  fields are dropped (legacy markers survive), `null` and absent optionals both
  decode to `nil`, and declared JSON payloads are preserved verbatim.
  """

  alias FlowkitLang.Canonical

  @max_safe_integer 9_007_199_254_740_991

  @top_level_fields [
    "id",
    "version",
    "roles",
    "tracks",
    "initialStage",
    "initialStatus",
    "actions",
    "stages"
  ]
  @track_fields ["initial", "values"]
  @action_fields ["to", "kind", "status", "pendingRole", "tracks", "guards", "policy", "notify"]
  @stage_fields [
    "pendingRole",
    "final",
    "steady",
    "entry",
    "entryNotify",
    "disabledGlobalActions",
    "sla",
    "actions"
  ]
  @step_fields ["kind", "ref", "gate", "decide"]
  @notification_fields ["template", "channels", "to"]
  @sla_fields ["after", "escalate"]
  @escalation_fields ["notify", "action"]
  @reduced_forbidden_stage_fields ["entry", "entryNotify", "sla", "steady"]

  defmodule DecodeError do
    @moduledoc false
    defexception [:kind, :code, :path, :message]

    @impl true
    def message(%__MODULE__{kind: kind, code: code, path: path, message: message}) do
      "#{kind} #{code} at #{path}: #{message}"
    end
  end

  @doc """
  Decode a JSON document (binary) holding the tagged profile input.
  """
  @spec decode_json(String.t()) ::
          {:ok, map()}
          | {:error,
             %{
               ok: false,
               kind: String.t(),
               code: String.t(),
               path: String.t(),
               message: String.t()
             }}
  def decode_json(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, value} ->
        decode(value)

      {:error, %Jason.DecodeError{} = error} ->
        {:error,
         %{
           ok: false,
           kind: "malformed",
           code: "INVALID_PROFILE_INPUT",
           path: "<root>",
           message: Exception.message(error)
         }}
    end
  end

  @doc """
  Decode a tagged profile input `%{"profile" => ..., "definition" => ...}`.
  """
  @spec decode(term()) ::
          {:ok,
           %{
             profile: :reduced | :full,
             definition: map(),
             canonical: String.t(),
             hash: String.t(),
             pin: String.t()
           }}
          | {:error,
             %{
               ok: false,
               kind: String.t(),
               code: String.t(),
               path: String.t(),
               message: String.t()
             }}
  def decode(input) do
    {:ok, decode!(input)}
  rescue
    error in DecodeError ->
      {:error,
       %{ok: false, kind: error.kind, code: error.code, path: error.path, message: error.message}}
  end

  defp decode!(input) do
    object = require_profile_object(input)
    reject_unknown_input_fields(object)
    profile = required_profile(object)
    definition = required_definition(object)

    scan_unknown_fields(definition)
    validate_flow_definition(definition)

    if profile == :reduced do
      scan_unsupported_reduced(definition)
    end

    normalized = normalize_identity_numbers(definition)

    case Canonical.encode(normalized) do
      {:ok, canonical} ->
        pin = "sha256:" <> Base.encode16(:crypto.hash(:sha256, canonical), case: :lower)

        validated =
          case profile do
            :reduced -> build_reduced(normalized)
            :full -> build_full(normalized)
          end

        %{profile: profile, definition: validated, canonical: canonical, hash: pin, pin: pin}

      {:error, {:unsupported, term}} ->
        invalid!(
          "<root>",
          "Definition is not valid JSON: unsupported canonical value #{inspect(term)}."
        )
    end
  end

  # -- Profile input envelope -------------------------------------------------

  defp require_profile_object(%{} = value) when not is_struct(value), do: value

  defp require_profile_object(_) do
    malformed!("INVALID_PROFILE_INPUT", "<root>", "Expected a profile-tagged definition input.")
  end

  defp reject_unknown_input_fields(object) do
    Enum.find(Enum.sort(Map.keys(object)), &(&1 not in ["profile", "definition"]))
    |> case do
      nil ->
        :ok

      key ->
        malformed!("INVALID_PROFILE_INPUT", key, "Unknown profile input field \"#{key}\".")
    end
  end

  defp required_profile(object) do
    case Map.fetch(object, "profile") do
      :error ->
        malformed!("INVALID_PROFILE_INPUT", "profile", "Missing profile tag.")

      {:ok, "reduced"} ->
        :reduced

      {:ok, "full"} ->
        :full

      {:ok, value} when is_binary(value) ->
        malformed!("INVALID_PROFILE_INPUT", "profile", "Unknown definition profile \"#{value}\".")

      {:ok, _} ->
        malformed!("INVALID_PROFILE_INPUT", "profile", "Profile tag must be a string.")
    end
  end

  defp required_definition(object) do
    case Map.fetch(object, "definition") do
      {:ok, value} ->
        value

      :error ->
        malformed!("INVALID_PROFILE_INPUT", "definition", "Missing tagged definition.")
    end
  end

  # -- Error helpers ----------------------------------------------------------

  # These helpers exist to raise; "no local return" is their contract.
  @dialyzer {:nowarn_function, [invalid!: 2, unsupported_notify: 1]}

  defp malformed!(code, path, message) do
    raise DecodeError, kind: "malformed", code: code, path: path, message: message
  end

  defp invalid!(path, message), do: malformed!("INVALID_DEFINITION", path, message)

  defp unsupported!(path, message) do
    raise DecodeError,
      kind: "unsupported",
      code: "UNSUPPORTED_PROFILE_FIELD",
      path: path,
      message: message
  end

  defp join_path("", field), do: field
  defp join_path(base, field), do: base <> "." <> field

  defp sorted_keys(%{} = object) when not is_struct(object), do: Enum.sort(Map.keys(object))

  # -- Generic structure helpers ----------------------------------------------

  defp check_fields(object, path, allowed) when is_map(object) and not is_struct(object) do
    Enum.find(sorted_keys(object), &(&1 not in allowed))
    |> case do
      nil ->
        :ok

      key ->
        malformed!("UNKNOWN_FIELD", join_path(path, key), "Unknown field \"#{key}\".")
    end
  end

  defp require_object(%{} = value, _path) when not is_struct(value), do: value

  defp require_object(_value, "") do
    invalid!("<root>", "Expected an object.")
  end

  defp require_object(_value, path), do: invalid!(path, "Expected an object.")

  defp require_array(value, _path) when is_list(value), do: value
  defp require_array(_value, path), do: invalid!(path, "Expected an array.")

  defp required(object, key, path) do
    case Map.fetch(object, key) do
      {:ok, value} ->
        value

      :error ->
        invalid!(join_path(path, key), "Missing required field \"#{key}\".")
    end
  end

  defp required_string(object, key, path) do
    case required(object, key, path) do
      value when is_binary(value) -> value
      _ -> invalid!(join_path(path, key), "Expected a string.")
    end
  end

  defp optional_string(object, key, path) do
    case Map.fetch(object, key) do
      :error -> nil
      {:ok, value} when is_binary(value) -> value
      {:ok, _} -> invalid!(join_path(path, key), "Expected a string.")
    end
  end

  defp optional_bool(object, key, path) do
    case Map.fetch(object, key) do
      :error -> nil
      {:ok, value} when is_boolean(value) -> value
      {:ok, _} -> invalid!(join_path(path, key), "Expected a boolean.")
    end
  end

  defp string_array(values, path) do
    values
    |> require_array(path)
    |> Enum.with_index()
    |> Enum.map(fn
      {item, _index} when is_binary(item) -> item
      {_item, index} -> invalid!("#{path}.#{index}", "Expected a string.")
    end)
  end

  defp required_string_array(object, key, path) do
    object
    |> required(key, path)
    |> string_array(join_path(path, key))
  end

  defp optional_string_array(object, key, path) do
    case Map.fetch(object, key) do
      :error -> []
      {:ok, value} -> string_array(value, join_path(path, key))
    end
  end

  defp validate_nonnegative_integer(value, path) when is_integer(value) do
    if value in 0..@max_safe_integer do
      :ok
    else
      invalid!(path, "Expected a safe non-negative integer.")
    end
  end

  defp validate_nonnegative_integer(value, path) when is_float(value) do
    if value >= 0.0 and value <= @max_safe_integer and value == trunc(value) do
      :ok
    else
      invalid!(path, "Expected a safe non-negative integer.")
    end
  end

  defp validate_nonnegative_integer(_value, path) do
    invalid!(path, "Expected a safe non-negative integer.")
  end

  defp normalize_identity_numbers(%{} = definition) when not is_struct(definition) do
    case Map.fetch(definition, "version") do
      {:ok, value} when is_float(value) ->
        if integral_identity_float?(value) do
          Map.put(definition, "version", trunc(value))
        else
          definition
        end

      _ ->
        definition
    end
  end

  defp normalize_identity_numbers(definition), do: definition

  defp integral_identity_float?(value) do
    value >= 0.0 and value <= @max_safe_integer and value == trunc(value)
  end

  # -- Unknown-field scan (shared by both profiles) ----------------------------

  defp scan_unknown_fields(%{} = root) when not is_struct(root) do
    check_fields(root, "", @top_level_fields)

    case Map.fetch(root, "actions") do
      {:ok, actions} -> scan_action_unknowns(actions, "actions")
      :error -> :ok
    end

    case Map.fetch(root, "stages") do
      {:ok, %{} = stages} when not is_struct(stages) ->
        Enum.each(sorted_keys(stages), fn name ->
          case Map.fetch!(stages, name) do
            %{} = stage when not is_struct(stage) -> scan_stage_unknowns(stage, "stages." <> name)
            _ -> :ok
          end
        end)

      _ ->
        :ok
    end

    case Map.fetch(root, "tracks") do
      {:ok, %{} = tracks} when not is_struct(tracks) ->
        Enum.each(sorted_keys(tracks), fn name ->
          case Map.fetch!(tracks, name) do
            %{} = track when not is_struct(track) ->
              check_fields(track, "tracks." <> name, @track_fields)

            _ ->
              :ok
          end
        end)

      _ ->
        :ok
    end

    :ok
  end

  defp scan_unknown_fields(_definition), do: :ok

  defp scan_action_unknowns(%{} = actions, path) when not is_struct(actions) do
    Enum.each(sorted_keys(actions), fn name ->
      case Map.fetch!(actions, name) do
        %{} = action when not is_struct(action) ->
          action_path = join_path(path, name)
          check_fields(action, action_path, @action_fields)

          case Map.fetch(action, "notify") do
            {:ok, notify} -> scan_notification_unknowns(notify, join_path(action_path, "notify"))
            :error -> :ok
          end

        _ ->
          :ok
      end
    end)

    :ok
  end

  defp scan_action_unknowns(_value, _path), do: :ok

  defp scan_notification_unknowns(%{} = object, path) when not is_struct(object) do
    check_fields(object, path, @notification_fields)
  end

  defp scan_notification_unknowns(items, path) when is_list(items) do
    items
    |> Enum.with_index()
    |> Enum.each(fn
      {%{} = item, index} when not is_struct(item) ->
        check_fields(item, "#{path}.#{index}", @notification_fields)

      _ ->
        :ok
    end)

    :ok
  end

  defp scan_notification_unknowns(_value, _path), do: :ok

  defp scan_stage_unknowns(stage, path) do
    check_fields(stage, path, @stage_fields)

    case Map.fetch(stage, "actions") do
      {:ok, actions} -> scan_action_unknowns(actions, join_path(path, "actions"))
      :error -> :ok
    end

    case Map.fetch(stage, "entry") do
      {:ok, steps} when is_list(steps) ->
        steps
        |> Enum.with_index()
        |> Enum.each(fn
          {%{} = step, index} when not is_struct(step) ->
            step_path = join_path(join_path(path, "entry"), Integer.to_string(index))
            check_fields(step, step_path, @step_fields)

          _ ->
            :ok
        end)

      _ ->
        :ok
    end

    case Map.fetch(stage, "entryNotify") do
      {:ok, notify} -> scan_notification_unknowns(notify, join_path(path, "entryNotify"))
      :error -> :ok
    end

    case Map.fetch(stage, "sla") do
      {:ok, %{} = sla} when not is_struct(sla) ->
        sla_path = join_path(path, "sla")
        check_fields(sla, sla_path, @sla_fields)

        case Map.fetch(sla, "escalate") do
          {:ok, %{} = escalate} when not is_struct(escalate) ->
            check_fields(escalate, join_path(sla_path, "escalate"), @escalation_fields)

          _ ->
            :ok
        end

      _ ->
        :ok
    end

    :ok
  end

  # -- Reduced-profile unsupported scan (runs after validation) ----------------

  defp scan_unsupported_reduced(%{} = root) when not is_struct(root) do
    case Map.fetch(root, "stages") do
      {:ok, %{} = stages} when not is_struct(stages) ->
        Enum.each(sorted_keys(stages), fn stage_name ->
          scan_stage_unsupported_reduced(Map.fetch!(stages, stage_name), stage_name)
        end)

      _ ->
        :ok
    end

    case Map.fetch(root, "actions") do
      {:ok, %{} = actions} when not is_struct(actions) ->
        Enum.each(sorted_keys(actions), fn action_name ->
          case Map.fetch!(actions, action_name) do
            %{} = action when not is_struct(action) ->
              if Map.has_key?(action, "notify") do
                unsupported_notify("actions." <> action_name <> ".notify")
              end

            _ ->
              :ok
          end
        end)

      _ ->
        :ok
    end

    :ok
  end

  defp scan_unsupported_reduced(_definition), do: :ok

  defp scan_stage_unsupported_reduced(%{} = stage, stage_name) when not is_struct(stage) do
    Enum.find(sorted_keys(stage), &(&1 in @reduced_forbidden_stage_fields))
    |> case do
      nil ->
        case Map.fetch(stage, "actions") do
          {:ok, %{} = actions} when not is_struct(actions) ->
            Enum.each(sorted_keys(actions), fn action_name ->
              case Map.fetch!(actions, action_name) do
                %{} = action when not is_struct(action) ->
                  if Map.has_key?(action, "notify") do
                    unsupported_notify(
                      "stages." <> stage_name <> ".actions." <> action_name <> ".notify"
                    )
                  end

                _ ->
                  :ok
              end
            end)

          _ ->
            :ok
        end

      key ->
        unsupported!(
          "stages." <> stage_name <> "." <> key,
          "Field \"#{key}\" is valid in the full FlowDefinition profile but unsupported by the reduced profile."
        )
    end
  end

  defp scan_stage_unsupported_reduced(_stage, _stage_name), do: :ok

  defp unsupported_notify(path) do
    unsupported!(
      path,
      "Field \"notify\" is valid in the full FlowDefinition profile but unsupported by the reduced profile."
    )
  end

  # -- Structural and semantic validation (both profiles) ----------------------

  defp validate_flow_definition(definition) do
    root = require_object(definition, "")
    check_fields(root, "", @top_level_fields)
    required_string(root, "id", "")

    root
    |> required("version", "")
    |> validate_nonnegative_integer("version")

    roles = required_string_array(root, "roles", "")
    tracks = validate_tracks_record(root, "")
    initial_stage = required_string(root, "initialStage", "")
    optional_string(root, "initialStatus", "")
    global_actions = validate_actions_record(Map.get(root, "actions"), "actions")
    stages = validate_stages_record(root, "")

    stage_names = MapSet.new(stages, & &1.name)

    if MapSet.size(stage_names) == 0 do
      invalid!("stages", "Expected at least one stage.")
    end

    role_set =
      Enum.reduce(roles, MapSet.new(), fn role, seen ->
        if MapSet.member?(seen, role) do
          invalid!("roles", "Duplicate role \"#{role}\".")
        end

        MapSet.put(seen, role)
      end)

    unless MapSet.member?(stage_names, initial_stage) do
      invalid!("initialStage", "Unknown initial stage \"#{initial_stage}\".")
    end

    tracks_map =
      Enum.reduce(tracks, %{}, fn track, acc ->
        values_seen =
          Enum.reduce(track.values, MapSet.new(), fn value, seen ->
            if MapSet.member?(seen, value) do
              invalid!(
                "tracks.#{track.name}.values",
                "Track \"#{track.name}\" contains duplicate value \"#{value}\"."
              )
            end

            MapSet.put(seen, value)
          end)

        unless MapSet.member?(values_seen, track.initial) do
          invalid!(
            "tracks.#{track.name}.initial",
            "Track \"#{track.name}\" initial value \"#{track.initial}\" is not declared in values."
          )
        end

        Map.put(acc, track.name, track)
      end)

    global_actions_map = Map.new(global_actions, fn {name, summary} -> {name, summary} end)

    Enum.each(stages, fn stage ->
      validate_stage_semantics(stage, stage_names, role_set, tracks_map, global_actions_map)
    end)

    Enum.each(global_actions, fn {name, summary} ->
      validate_global_action_semantics(name, summary, stage_names, role_set, tracks_map)
    end)

    :ok
  end

  defp validate_tracks_record(root, base) do
    case Map.fetch(root, "tracks") do
      :error ->
        []

      {:ok, value} ->
        tracks_path = join_path(base, "tracks")
        tracks_object = require_object(value, tracks_path)

        Enum.map(sorted_keys(tracks_object), fn name ->
          path = join_path(tracks_path, name)
          track_object = require_object(Map.fetch!(tracks_object, name), path)
          check_fields(track_object, path, @track_fields)
          initial = required_string(track_object, "initial", path)
          values = required_string_array(track_object, "values", path)
          %{name: name, initial: initial, values: values}
        end)
    end
  end

  defp validate_actions_record(nil, _path), do: []

  defp validate_actions_record(value, path) do
    object = require_object(value, path)

    Enum.map(sorted_keys(object), fn name ->
      {name, validate_action_structure(Map.fetch!(object, name), join_path(path, name))}
    end)
  end

  defp validate_action_structure(value, path) do
    object = require_object(value, path)
    check_fields(object, path, @action_fields)
    to = required_string(object, "to", path)

    kind =
      case Map.fetch(object, "kind") do
        :error ->
          "human"

        {:ok, kind_value}
        when is_binary(kind_value) and kind_value in ["human", "system", "signal"] ->
          kind_value

        {:ok, kind_value} when is_binary(kind_value) ->
          invalid!(join_path(path, "kind"), "Unknown action kind \"#{kind_value}\".")

        {:ok, _} ->
          invalid!(join_path(path, "kind"), "Expected a string.")
      end

    optional_string(object, "status", path)

    pending_role =
      case Map.fetch(object, "pendingRole") do
        :error -> nil
        {:ok, nil} -> nil
        {:ok, role} when is_binary(role) -> role
        {:ok, _} -> invalid!(join_path(path, "pendingRole"), "Expected a string or null.")
      end

    tracks =
      case Map.fetch(object, "tracks") do
        :error ->
          []

        {:ok, tracks_value} ->
          tracks_path = join_path(path, "tracks")
          tracks_object = require_object(tracks_value, tracks_path)

          Enum.map(sorted_keys(tracks_object), fn track_name ->
            track_value = Map.fetch!(tracks_object, track_name)

            unless is_binary(track_value) do
              invalid!(join_path(tracks_path, track_name), "Expected a string.")
            end

            {track_name, track_value}
          end)
      end

    optional_string_array(object, "guards", path)
    optional_string(object, "policy", path)

    notify_roles =
      case Map.fetch(object, "notify") do
        :error ->
          []

        {:ok, notify_value} ->
          validate_notification_binding(notify_value, join_path(path, "notify"))
      end

    %{to: to, kind: kind, pending_role: pending_role, notify_roles: notify_roles, tracks: tracks}
  end

  defp validate_stages_record(root, base) do
    stages_path = join_path(base, "stages")
    stages_value = required(root, "stages", base)
    stages_object = require_object(stages_value, stages_path)

    Enum.map(sorted_keys(stages_object), fn name ->
      validate_stage_structure(
        name,
        Map.fetch!(stages_object, name),
        join_path(stages_path, name)
      )
    end)
  end

  defp validate_stage_structure(name, value, path) do
    object = require_object(value, path)
    check_fields(object, path, @stage_fields)

    pending_role =
      case Map.fetch(object, "pendingRole") do
        :error -> nil
        {:ok, nil} -> nil
        {:ok, role} when is_binary(role) -> role
        {:ok, _} -> invalid!(join_path(path, "pendingRole"), "Expected a string or null.")
      end

    final_stage = optional_bool(object, "final", path) || false
    steady = optional_bool(object, "steady", path) || false

    case Map.fetch(object, "entry") do
      :error ->
        :ok

      {:ok, entry_value} ->
        entry_path = join_path(path, "entry")
        steps = require_array(entry_value, entry_path)

        orchestrations =
          steps
          |> Enum.with_index()
          |> Enum.flat_map(fn {step, index} ->
            case validate_step(step, join_path(entry_path, Integer.to_string(index))) do
              :orchestrate -> [index]
              _ -> []
            end
          end)

        if length(orchestrations) > 1 do
          [_first, second | _] = orchestrations

          invalid!(
            join_path(entry_path, Integer.to_string(second)),
            "A stage may declare at most one orchestrate step."
          )
        end
    end

    entry_notify_roles =
      case Map.fetch(object, "entryNotify") do
        :error -> []
        {:ok, notify} -> validate_notification_binding(notify, join_path(path, "entryNotify"))
      end

    disabled_global_actions = optional_string_array(object, "disabledGlobalActions", path)

    sla =
      case Map.fetch(object, "sla") do
        :error ->
          nil

        {:ok, sla_value} ->
          sla_path = join_path(path, "sla")
          sla_object = require_object(sla_value, sla_path)
          check_fields(sla_object, sla_path, @sla_fields)
          required_string(sla_object, "after", sla_path)
          escalate_path = join_path(sla_path, "escalate")
          escalate_value = required(sla_object, "escalate", sla_path)
          escalate_object = require_object(escalate_value, escalate_path)
          check_fields(escalate_object, escalate_path, @escalation_fields)

          %{
            notify_role: optional_string(escalate_object, "notify", escalate_path),
            action: optional_string(escalate_object, "action", escalate_path)
          }
      end

    has_actions = Map.has_key?(object, "actions")
    actions = validate_actions_record(Map.get(object, "actions"), join_path(path, "actions"))

    %{
      name: name,
      path: path,
      pending_role: pending_role,
      final_stage: final_stage,
      steady: steady,
      has_actions: has_actions,
      disabled_global_actions: disabled_global_actions,
      entry_notify_roles: entry_notify_roles,
      actions: actions,
      sla: sla
    }
  end

  defp validate_step(value, path) do
    object = require_object(value, path)
    check_fields(object, path, @step_fields)
    kind_string = required_string(object, "kind", path)

    kind =
      case kind_string do
        "system" -> :system
        "ai" -> :ai
        "rule" -> :rule
        "orchestrate" -> :orchestrate
        _ -> invalid!(join_path(path, "kind"), "Unknown step kind \"#{kind_string}\".")
      end

    required_string(object, "ref", path)
    gate = optional_string(object, "gate", path)

    if is_binary(gate) and gate not in ["human", "auto"] do
      invalid!(join_path(path, "gate"), "Unknown step gate \"#{gate}\".")
    end

    optional_string(object, "decide", path)

    gated = kind in [:ai, :orchestrate]
    gate_path = join_path(path, "gate")
    decide_path = join_path(path, "decide")

    if gate != nil and not gated do
      invalid!(gate_path, "Step gate is only accepted on AI and orchestrate steps.")
    end

    if gated and gate == nil do
      invalid!(gate_path, "AI and orchestrate steps must declare a gate.")
    end

    if gate == "auto" and not Map.has_key?(object, "decide") do
      invalid!(decide_path, "Auto-gated steps must name a deciding rule in \"decide\".")
    end

    if Map.has_key?(object, "decide") and gate != "auto" do
      invalid!(decide_path, "Step \"decide\" is only accepted with gate \"auto\".")
    end

    kind
  end

  defp validate_notification_binding(%{} = value, path) when not is_struct(value) do
    validate_notification(value, path)
  end

  defp validate_notification_binding(items, path) when is_list(items) do
    if items == [] do
      invalid!(path, "Expected at least one notification.")
    end

    items
    |> Enum.with_index()
    |> Enum.flat_map(fn {item, index} ->
      validate_notification(item, join_path(path, Integer.to_string(index)))
    end)
  end

  defp validate_notification_binding(_value, path) do
    invalid!(path, "Expected a notification object or array.")
  end

  defp validate_notification(value, path) do
    object = require_object(value, path)
    check_fields(object, path, @notification_fields)
    required_string(object, "template", path)
    required_string_array(object, "channels", path)

    case Map.fetch(object, "to") do
      :error -> []
      {:ok, to} -> string_array(to, join_path(path, "to"))
    end
  end

  # -- Semantic checks ---------------------------------------------------------

  defp validate_stage_semantics(stage, stage_names, role_set, tracks_map, global_actions_map) do
    if is_binary(stage.pending_role) and stage.pending_role != "" do
      unless MapSet.member?(role_set, stage.pending_role) do
        invalid!(
          join_path(stage.path, "pendingRole"),
          "Stage \"#{stage.name}\" references undeclared role \"#{stage.pending_role}\"."
        )
      end
    end

    if stage.final_stage and stage.has_actions do
      invalid!(
        join_path(stage.path, "actions"),
        "Final stage \"#{stage.name}\" cannot declare actions."
      )
    end

    if stage.final_stage and stage.steady do
      invalid!(
        join_path(stage.path, "steady"),
        "Final stage \"#{stage.name}\" cannot also be steady."
      )
    end

    Enum.each(stage.disabled_global_actions, fn action_name ->
      unless Map.has_key?(global_actions_map, action_name) do
        invalid!(
          join_path(stage.path, "disabledGlobalActions"),
          "Stage \"#{stage.name}\" disables undeclared global action \"#{action_name}\"."
        )
      end
    end)

    Enum.each(stage.entry_notify_roles, fn role ->
      unless MapSet.member?(role_set, role) do
        invalid!(
          join_path(stage.path, "entryNotify.to"),
          "Stage \"#{stage.name}\" entry notification targets undeclared role \"#{role}\"."
        )
      end
    end)

    Enum.each(stage.actions, fn {action_name, action} ->
      validate_stage_action_semantics(
        stage,
        action_name,
        action,
        stage_names,
        role_set,
        tracks_map
      )
    end)

    if stage.sla != nil do
      validate_sla_semantics(stage, stage.sla, role_set, global_actions_map)
    end
  end

  defp validate_stage_action_semantics(
         stage,
         action_name,
         action,
         stage_names,
         role_set,
         tracks_map
       ) do
    action_path = join_path(join_path(stage.path, "actions"), action_name)

    unless MapSet.member?(stage_names, action.to) do
      invalid!(
        join_path(action_path, "to"),
        "Action \"#{stage.name}.#{action_name}\" targets unknown stage \"#{action.to}\"."
      )
    end

    if is_binary(action.pending_role) and action.pending_role != "" do
      unless MapSet.member?(role_set, action.pending_role) do
        invalid!(
          join_path(action_path, "pendingRole"),
          "Action \"#{stage.name}.#{action_name}\" references undeclared role \"#{action.pending_role}\"."
        )
      end
    end

    Enum.each(action.notify_roles, fn role ->
      unless MapSet.member?(role_set, role) do
        invalid!(
          join_path(join_path(action_path, "notify"), "to"),
          "Action \"#{stage.name}.#{action_name}\" notification targets undeclared role \"#{role}\"."
        )
      end
    end)

    Enum.each(action.tracks, fn {track_name, track_value} ->
      track_path = join_path(join_path(action_path, "tracks"), track_name)

      case Map.fetch(tracks_map, track_name) do
        :error ->
          invalid!(
            track_path,
            "Action \"#{stage.name}.#{action_name}\" updates undeclared track \"#{track_name}\"."
          )

        {:ok, track} ->
          unless Enum.member?(track.values, track_value) do
            invalid!(
              track_path,
              "Action \"#{stage.name}.#{action_name}\" assigns undeclared value \"#{track_value}\" to track \"#{track_name}\"."
            )
          end
      end
    end)
  end

  defp validate_sla_semantics(stage, sla, role_set, global_actions_map) do
    has_notify = is_binary(sla.notify_role) and sla.notify_role != ""
    has_action = is_binary(sla.action) and sla.action != ""

    unless has_notify or has_action do
      invalid!(
        join_path(join_path(stage.path, "sla"), "escalate"),
        "Stage \"#{stage.name}\" SLA escalation must declare notify or action."
      )
    end

    if is_binary(sla.notify_role) and sla.notify_role != "" do
      unless MapSet.member?(role_set, sla.notify_role) do
        invalid!(
          join_path(join_path(stage.path, "sla"), "escalate.notify"),
          "Stage \"#{stage.name}\" SLA notify role \"#{sla.notify_role}\" is undeclared."
        )
      end
    end

    if is_binary(sla.action) and sla.action != "" do
      validate_sla_action_semantics(stage, sla.action, global_actions_map)
    end
  end

  defp validate_sla_action_semantics(stage, action_name, global_actions_map) do
    stage_target = Enum.find(stage.actions, fn {name, _summary} -> name == action_name end)

    disabled = Enum.member?(stage.disabled_global_actions, action_name)
    global_target = Map.get(global_actions_map, action_name)

    target =
      cond do
        stage_target != nil -> elem(stage_target, 1)
        disabled -> nil
        true -> global_target
      end

    action_path = join_path(join_path(stage.path, "sla"), "escalate.action")

    cond do
      target == nil ->
        invalid!(
          action_path,
          "Stage \"#{stage.name}\" SLA action \"#{action_name}\" is not declared on the stage or as an eligible top-level action."
        )

      target.kind != "system" ->
        invalid!(
          action_path,
          "Stage \"#{stage.name}\" SLA action \"#{action_name}\" must target a system action."
        )

      true ->
        :ok
    end
  end

  defp validate_global_action_semantics(action_name, action, stage_names, role_set, tracks_map) do
    action_path = "actions." <> action_name

    unless MapSet.member?(stage_names, action.to) do
      invalid!(
        join_path(action_path, "to"),
        "Global action \"#{action_name}\" targets unknown stage \"#{action.to}\"."
      )
    end

    if is_binary(action.pending_role) and action.pending_role != "" do
      unless MapSet.member?(role_set, action.pending_role) do
        invalid!(
          join_path(action_path, "pendingRole"),
          "Global action \"#{action_name}\" references undeclared role \"#{action.pending_role}\"."
        )
      end
    end

    Enum.each(action.notify_roles, fn role ->
      unless MapSet.member?(role_set, role) do
        invalid!(
          join_path(join_path(action_path, "notify"), "to"),
          "Global action \"#{action_name}\" notification targets undeclared role \"#{role}\"."
        )
      end
    end)

    Enum.each(action.tracks, fn {track_name, track_value} ->
      track_path = join_path(join_path(action_path, "tracks"), track_name)

      case Map.fetch(tracks_map, track_name) do
        :error ->
          invalid!(
            track_path,
            "Global action \"#{action_name}\" updates undeclared track \"#{track_name}\"."
          )

        {:ok, track} ->
          unless Enum.member?(track.values, track_value) do
            invalid!(
              track_path,
              "Global action \"#{action_name}\" assigns undeclared value \"#{track_value}\" to track \"#{track_name}\"."
            )
          end
      end
    end)
  end

  # -- Validated structure builders (post-validation, cannot fail) -------------

  defp build_reduced(root) do
    %{
      id: Map.fetch!(root, "id"),
      version: Map.fetch!(root, "version"),
      roles: Map.fetch!(root, "roles"),
      tracks: build_tracks(root),
      initial_stage: Map.fetch!(root, "initialStage"),
      initial_status: Map.get(root, "initialStatus"),
      actions: build_reduced_actions(Map.get(root, "actions")),
      stages: build_reduced_stages(Map.fetch!(root, "stages"))
    }
  end

  defp build_reduced_actions(nil), do: %{}

  defp build_reduced_actions(actions) do
    Map.new(actions, fn {name, action} ->
      {name,
       %{
         to: Map.fetch!(action, "to"),
         kind: build_action_kind(Map.get(action, "kind")),
         status: Map.get(action, "status"),
         pending_role: pending_role_field(action),
         tracks: Map.get(action, "tracks", %{}),
         guards: Map.get(action, "guards", []),
         policy: Map.get(action, "policy")
       }}
    end)
  end

  defp build_reduced_stages(stages) do
    Map.new(stages, fn {name, stage} ->
      {name,
       %{
         pending_role: Map.get(stage, "pendingRole"),
         final: Map.get(stage, "final") == true,
         actions: build_reduced_actions(Map.get(stage, "actions")),
         disabled_global_actions: Map.get(stage, "disabledGlobalActions", [])
       }}
    end)
  end

  defp build_full(root) do
    %{
      id: Map.fetch!(root, "id"),
      version: Map.fetch!(root, "version"),
      roles: Map.fetch!(root, "roles"),
      tracks: build_tracks(root),
      initial_stage: Map.fetch!(root, "initialStage"),
      initial_status: Map.get(root, "initialStatus"),
      actions: build_full_actions(Map.get(root, "actions")),
      stages: build_full_stages(Map.fetch!(root, "stages"))
    }
  end

  defp build_full_actions(nil), do: %{}

  defp build_full_actions(actions) do
    Map.new(actions, fn {name, action} ->
      {name,
       %{
         to: Map.fetch!(action, "to"),
         kind: build_action_kind(Map.get(action, "kind")),
         status: Map.get(action, "status"),
         pending_role: pending_role_field(action),
         tracks: Map.get(action, "tracks"),
         guards: Map.get(action, "guards"),
         policy: Map.get(action, "policy"),
         notify: build_notification_binding(Map.get(action, "notify"))
       }}
    end)
  end

  defp build_full_stages(stages) do
    Map.new(stages, fn {name, stage} ->
      {name,
       %{
         pending_role: pending_role_field(stage),
         final: Map.get(stage, "final"),
         steady: Map.get(stage, "steady"),
         entry: build_entry(Map.get(stage, "entry")),
         entry_notify: build_notification_binding(Map.get(stage, "entryNotify")),
         disabled_global_actions: Map.get(stage, "disabledGlobalActions"),
         sla: build_sla(Map.get(stage, "sla")),
         actions: build_full_actions(Map.get(stage, "actions"))
       }}
    end)
  end

  defp build_entry(nil), do: nil

  defp build_entry(steps) when is_list(steps) do
    Enum.map(steps, fn step ->
      %{
        kind: build_step_kind(Map.fetch!(step, "kind")),
        ref: Map.fetch!(step, "ref"),
        gate: build_gate(Map.get(step, "gate")),
        decide: Map.get(step, "decide")
      }
    end)
  end

  defp build_sla(nil), do: nil

  defp build_sla(sla) do
    escalate = Map.fetch!(sla, "escalate")

    %{
      after: Map.fetch!(sla, "after"),
      escalate: %{
        notify: Map.get(escalate, "notify"),
        action: Map.get(escalate, "action")
      }
    }
  end

  defp build_notification_binding(nil), do: nil
  defp build_notification_binding(%{} = notification), do: build_notification(notification)

  defp build_notification_binding(items) when is_list(items) do
    Enum.map(items, &build_notification/1)
  end

  defp build_notification(notification) do
    %{
      template: Map.fetch!(notification, "template"),
      channels: Map.fetch!(notification, "channels"),
      to: Map.get(notification, "to", [])
    }
  end

  defp build_tracks(root) do
    case Map.get(root, "tracks") do
      nil ->
        %{}

      tracks ->
        Map.new(tracks, fn {name, track} ->
          {name, %{initial: Map.fetch!(track, "initial"), values: Map.fetch!(track, "values")}}
        end)
    end
  end

  defp pending_role_field(object) do
    case Map.fetch(object, "pendingRole") do
      :error -> :omitted
      {:ok, nil} -> :null
      {:ok, role} when is_binary(role) -> role
    end
  end

  defp build_action_kind(nil), do: nil

  defp build_action_kind(kind) when is_binary(kind) do
    case kind do
      "human" -> :human
      "system" -> :system
      "signal" -> :signal
    end
  end

  defp build_step_kind(kind) when is_binary(kind) do
    case kind do
      "system" -> :system
      "ai" -> :ai
      "rule" -> :rule
      "orchestrate" -> :orchestrate
    end
  end

  defp build_gate(nil), do: nil

  defp build_gate(gate) when is_binary(gate) do
    case gate do
      "human" -> :human
      "auto" -> :auto
    end
  end

  # -- Legacy FlowState / FlowCommand envelopes --------------------------------

  @doc """
  Decode a legacy `FlowState` envelope. Unknown fields are dropped (legacy
  markers survive), `null` and absent optionals both decode to `nil`.
  """
  @spec decode_state(term()) ::
          {:ok,
           %{stage: String.t(), status: String.t(), pending_role: String.t() | nil, tracks: map()}}
          | {:error, %{code: String.t(), path: String.t(), message: String.t()}}
  def decode_state(state) do
    {:ok, decode_state!(state)}
  rescue
    error in DecodeError ->
      {:error, %{code: error.code, path: error.path, message: error.message}}
  end

  @doc """
  Decode a legacy `FlowCommand` envelope. Declared JSON payloads are preserved
  verbatim; unknown fields are dropped.
  """
  @spec decode_command(term()) ::
          {:ok,
           %{
             action: String.t(),
             actor_id: String.t() | nil,
             comment: String.t() | nil,
             payload: map() | nil
           }}
          | {:error, %{code: String.t(), path: String.t(), message: String.t()}}
  def decode_command(command) do
    {:ok, decode_command!(command)}
  rescue
    error in DecodeError ->
      {:error, %{code: error.code, path: error.path, message: error.message}}
  end

  defp decode_state!(state) do
    object = require_legacy_object(state, "state", "INVALID_STATE")

    %{
      stage: legacy_string(object, "stage", "INVALID_STATE"),
      status: legacy_string(object, "status", "INVALID_STATE"),
      pending_role: legacy_optional_string(object, "pendingRole", "INVALID_STATE"),
      tracks: legacy_tracks(object, "INVALID_STATE")
    }
  end

  defp decode_command!(command) do
    object = require_legacy_object(command, "command", "INVALID_COMMAND")

    %{
      action: legacy_string(object, "action", "INVALID_COMMAND"),
      actor_id: legacy_optional_string(object, "actorId", "INVALID_COMMAND"),
      comment: legacy_optional_string(object, "comment", "INVALID_COMMAND"),
      payload: legacy_payload(object, "INVALID_COMMAND")
    }
  end

  defp require_legacy_object(%{} = value, _what, _code) when not is_struct(value), do: value

  defp require_legacy_object(_value, what, code) do
    raise DecodeError,
      kind: "malformed",
      code: code,
      path: "",
      message: "Expected #{what} to be an object."
  end

  defp legacy_string(object, key, code) do
    case Map.fetch(object, key) do
      {:ok, value} when is_binary(value) ->
        value

      {:ok, _} ->
        raise DecodeError,
          kind: "malformed",
          code: code,
          path: key,
          message: "Expected \"#{key}\" to be a string."

      :error ->
        raise DecodeError,
          kind: "malformed",
          code: code,
          path: key,
          message: "Missing required field \"#{key}\"."
    end
  end

  defp legacy_optional_string(object, key, code) do
    case Map.fetch(object, key) do
      {:ok, value} when is_binary(value) ->
        value

      {:ok, nil} ->
        nil

      :error ->
        nil

      {:ok, _} ->
        raise DecodeError,
          kind: "malformed",
          code: code,
          path: key,
          message: "Expected \"#{key}\" to be a string or null."
    end
  end

  defp legacy_tracks(object, code) do
    case Map.fetch(object, "tracks") do
      {:ok, %{} = tracks} when not is_struct(tracks) ->
        Map.new(tracks, fn {name, value} ->
          if is_binary(value) do
            {name, value}
          else
            raise DecodeError,
              kind: "malformed",
              code: code,
              path: "tracks." <> name,
              message: "Expected a string."
          end
        end)

      {:ok, _} ->
        raise DecodeError,
          kind: "malformed",
          code: code,
          path: "tracks",
          message: "Expected \"tracks\" to be an object."

      :error ->
        raise DecodeError,
          kind: "malformed",
          code: code,
          path: "tracks",
          message: "Missing required field \"tracks\"."
    end
  end

  defp legacy_payload(object, code) do
    case Map.fetch(object, "payload") do
      {:ok, %{} = payload} when not is_struct(payload) ->
        payload

      {:ok, nil} ->
        nil

      :error ->
        nil

      {:ok, _} ->
        raise DecodeError,
          kind: "malformed",
          code: code,
          path: "payload",
          message: "Expected \"payload\" to be an object or null."
    end
  end
end
