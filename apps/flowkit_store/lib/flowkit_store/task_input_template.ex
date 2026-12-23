defmodule FlowkitStore.TaskInputTemplate do
  @moduledoc """
  Versioned task input template (wire shape mirrors Rust `TaskInputTemplate`):
  `%{"version" => 2, "value" => term, "attemptSlots" => [pointer, ...]}`.

  Attempt slots are slash-prefixed JSON pointers into `value`; each must
  resolve to an object containing only `%{"ref" => "$.run.attemptCount"}`.
  Materialization replaces every slot with the attempt value.
  """

  alias FlowkitStore.Error

  @attempt_count_ref "$.run.attemptCount"
  @template_version FlowkitStore.native_input_template_version()
  @template_fields ["version", "value", "attemptSlots"]

  @spec validate(map) :: :ok | {:error, Error.t()}
  def validate(%{"version" => @template_version} = template) do
    with :ok <- deny_unknown_fields(template) do
      slots = template["attemptSlots"] || []

      case unique_slots(slots) do
        :ok ->
          Enum.reduce_while(slots, :ok, fn slot, :ok ->
            case check_slot(template["value"], slot) do
              :ok -> {:cont, :ok}
              {:error, error} -> {:halt, {:error, error}}
            end
          end)

        {:error, error} ->
          {:error, error}
      end
    end
  end

  def validate(%{"version" => version}) do
    {:error,
     Error.capability(
       "persistence-version",
       "task.input_template.version",
       "Task input template version #{to_string(version)} is not supported by this native runtime."
     )}
  end

  def validate(_), do: {:error, Error.storage("task input template must be an object")}

  @spec materialized_input(map) :: {:ok, term} | {:error, Error.t()}
  def materialized_input(template), do: materialize(template, 0)

  @doc """
  Materializes the template for a one-based dispatch attempt (Rust
  `materialize_for_attempt`): every authored attempt slot becomes `attempt`.
  """
  @spec materialize_for_attempt(map, non_neg_integer) :: {:ok, term} | {:error, Error.t()}
  def materialize_for_attempt(template, attempt)

  def materialize_for_attempt(template, attempt) when is_integer(attempt) and attempt >= 1 do
    materialize(template, attempt)
  end

  def materialize_for_attempt(_template, attempt) when is_integer(attempt) do
    {:error,
     Error.invalid_binding("INVALID_ATTEMPT_COUNT: activity dispatch attempt must be one-based")}
  end

  def materialize_for_attempt(_, _),
    do: {:error, Error.storage("attempt must be an integer")}

  defp materialize(template, attempt) do
    with :ok <- validate(template) do
      slots = template["attemptSlots"] || []

      Enum.reduce_while(slots, {:ok, template["value"]}, fn slot, {:ok, value} ->
        case replace_slot(value, parse_pointer(slot), attempt) do
          {:ok, replaced} -> {:cont, {:ok, replaced}}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)
    end
  end

  ## Slot pointers

  defp deny_unknown_fields(template) do
    unknown = Map.keys(template) -- @template_fields

    if unknown == [] do
      :ok
    else
      {:error,
       Error.invalid_definition(
         "task input template has unknown fields: #{Enum.sort(unknown) |> Enum.join(", ")}"
       )}
    end
  end

  defp unique_slots(slots) do
    if length(Enum.uniq(slots)) == length(slots) do
      :ok
    else
      {:error, Error.invalid_definition("duplicate attempt slot in task input template")}
    end
  end

  defp check_slot(value, slot) do
    slot_path = "task.input_template.attemptSlots[#{slot}]"

    case resolve_slot(value, parse_pointer(slot)) do
      {:ok, %{"ref" => @attempt_count_ref} = object} when map_size(object) == 1 ->
        :ok

      {:ok, _} ->
        {:error,
         Error.capability(
           "input-template",
           slot_path,
           "attempt slot must contain only the authored attemptCount ref"
         )}

      :error ->
        {:error,
         Error.capability(
           "input-template",
           slot_path,
           "attempt slot does not exist in task input template"
         )}
    end
  end

  defp parse_pointer(pointer) when is_binary(pointer) do
    if pointer == "" do
      {:ok, []}
    else
      case pointer do
        "/" <> body ->
          segments = String.split(body, "/", parts: :infinity)

          if Enum.any?(segments, &(&1 == "")) do
            {:error, pointer_error()}
          else
            {:ok, Enum.map(segments, &unescape_segment/1)}
          end

        _ ->
          {:error, pointer_error()}
      end
    end
  end

  defp parse_pointer(_), do: {:error, pointer_error()}

  defp pointer_error do
    Error.capability(
      "input-template",
      "task.input_template.attemptSlots",
      "attempt slot pointer must be the empty string for the template root or a slash-prefixed chain of non-empty segments"
    )
  end

  defp unescape_segment(segment) do
    segment
    |> String.replace("~1", "/")
    |> String.replace("~0", "~")
  end

  defp resolve_slot(_value, {:error, error}), do: {:error, error}
  defp resolve_slot(value, {:ok, segments}), do: do_resolve(value, segments)

  defp do_resolve(value, []), do: {:ok, value}

  defp do_resolve(value, [segment]) when is_map(value) and not is_struct(value) do
    if Map.has_key?(value, segment), do: {:ok, value[segment]}, else: :error
  end

  defp do_resolve(value, [segment]) when is_list(value) do
    case Integer.parse(segment) do
      {index, ""} when index >= 0 -> {:ok, Enum.at(value, index)}
      _ -> :error
    end
  end

  defp do_resolve(_value, [_segment]), do: :error

  defp do_resolve(value, [segment | rest]) when is_map(value) and not is_struct(value) do
    do_resolve(value[segment], rest)
  end

  defp do_resolve(value, [segment | rest]) when is_list(value) do
    case Integer.parse(segment) do
      {index, ""} when index >= 0 -> do_resolve(Enum.at(value, index), rest)
      _ -> :error
    end
  end

  defp do_resolve(_value, [_segment | _rest]), do: :error

  defp replace_slot(_value, {:error, error}, _replacement), do: {:error, error}
  defp replace_slot(_value, {:ok, []}, replacement), do: {:ok, replacement}

  defp replace_slot(value, {:ok, segments}, replacement),
    do: do_replace(value, segments, replacement)

  defp do_replace(value, [segment], replacement) when is_map(value) and not is_struct(value) do
    if Map.has_key?(value, segment) do
      {:ok, Map.put(value, segment, replacement)}
    else
      {:error, slot_missing(segment)}
    end
  end

  defp do_replace(value, [segment], replacement) when is_list(value) do
    case Integer.parse(segment) do
      {index, ""} when index >= 0 and index < length(value) ->
        {:ok, List.replace_at(value, index, replacement)}

      _ ->
        {:error, slot_missing(segment)}
    end
  end

  defp do_replace(_value, [segment], _replacement), do: {:error, slot_missing(segment)}

  defp do_replace(value, [segment | rest], replacement)
       when is_map(value) and not is_struct(value) do
    if Map.has_key?(value, segment) do
      case do_replace(value[segment], rest, replacement) do
        {:ok, replaced} -> {:ok, Map.put(value, segment, replaced)}
        {:error, error} -> {:error, error}
      end
    else
      {:error, slot_missing(segment)}
    end
  end

  defp do_replace(value, [segment | rest], replacement) when is_list(value) do
    case Integer.parse(segment) do
      {index, ""} when index >= 0 and index < length(value) ->
        case do_replace(Enum.at(value, index), rest, replacement) do
          {:ok, replaced} -> {:ok, List.replace_at(value, index, replaced)}
          {:error, error} -> {:error, error}
        end

      _ ->
        {:error, slot_missing(segment)}
    end
  end

  defp do_replace(_value, [segment | _rest], _replacement), do: {:error, slot_missing(segment)}

  defp slot_missing(segment),
    do: Error.storage("attempt slot path does not exist in task input template: #{segment}")
end
