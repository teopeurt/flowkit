defmodule FlowkitExec.Bindings do
  @moduledoc """
  Binding execution (Rust `resolve_durable_binding`, `select_current_event`,
  `compile_durable_activity_input_template`, `materialize_durable_activity_input`,
  `compile_native_task_input_template` and the binding-context builder).

  Durable refs (`$.input.*`, `$.run.<field>`, `$.activities.<id>.result[.path]`,
  `$.events.<type>[.path]`) resolve against a binding context with own-property
  lookup: missing ≠ explicit null. Event refs select the current applied event
  from the committed history; per-occurrence states (`waitOpened` /
  `eventApplied` / `waitExpired` / superseded) decide whether a stale expiry,
  duplicate or late delivery can resurrect or replace a settled value.

  Non-attempt values freeze into templates at scheduling time; authored
  `$.run.attemptCount` slots stay one-based at dispatch and zero outside.
  """

  alias FlowkitStore.{Error, TaskInputTemplate}

  @attempt_count_ref "$.run.attemptCount"
  @language_template_version FlowkitStore.legacy_input_template_version()

  ## Durable binding resolution

  @doc """
  Resolves a `$.`-prefixed durable binding against a binding context
  (`input`, `run`, `activityResults`, `eventTypes`, `events`). Returns
  `%{value, event_id, occurrence_id, event_type}` where the event fields are
  populated only for `$.events.*` refs.
  """
  def resolve(reference, context)

  def resolve("$." <> body, context) do
    segments = String.split(body, ".")

    cond do
      length(segments) < 2 or Enum.any?(segments, &invalid_ref_segment?/1) ->
        {:error,
         Error.invalid_binding(
           "INVALID_BINDING_REF: Binding ref \"$.#{body}\" is not a valid explicit reference."
         )}

      true ->
        resolve_root(segments, context, "$." <> body)
    end
  end

  def resolve(reference, _context) do
    {:error,
     Error.invalid_binding(
       "INVALID_BINDING_REF: Binding ref \"#{reference}\" must start with \"$.\"."
     )}
  end

  defp resolve_root(["input" | rest], context, reference) do
    case lookup_own_path(context["input"], rest) do
      {:ok, value} -> {:ok, resolved(value)}
      :error -> {:error, missing_value(reference)}
    end
  end

  defp resolve_root(["run", field], context, reference) do
    case run_field_value(field, context) do
      {:ok, value} ->
        {:ok, resolved(value)}

      :invalid ->
        {:error,
         Error.invalid_binding(
           "INVALID_BINDING_REF: Binding ref \"#{reference}\" does not name a run field."
         )}

      :error ->
        {:error, missing_value(reference)}
    end
  end

  defp resolve_root(["run" | _rest], _context, reference) do
    {:error,
     Error.invalid_binding(
       "INVALID_BINDING_REF: Binding ref \"#{reference}\" does not name a run field."
     )}
  end

  defp resolve_root(["activities", activity_id, "result" | rest], context, reference) do
    case Map.fetch(context["activityResults"] || %{}, activity_id) do
      {:ok, result} ->
        case lookup_own_path(result, rest) do
          {:ok, value} -> {:ok, resolved(value)}
          :error -> {:error, missing_value(reference)}
        end

      :error ->
        {:error, missing_value(reference)}
    end
  end

  defp resolve_root(["activities" | rest], _context, reference) do
    {:error,
     Error.invalid_binding(
       "INVALID_BINDING_REF: Binding ref \"#{reference}\" must select \".result\" from activity \"#{hd(rest)}\"."
     )}
  end

  defp resolve_root(["events" | rest], context, reference) do
    suffix = Enum.join(rest, ".")

    with {:ok, matched} <- match_declared_event_type(suffix, context["eventTypes"] || []),
         {:ok, selected} <-
           (case select_current_event(context["events"] || [], matched.event_type) do
              nil -> {:error, missing_value(reference)}
              selected -> {:ok, selected}
            end),
         {:ok, value} <-
           (cond do
              matched.path == [] ->
                case selected.payload do
                  {:present, payload} -> {:ok, payload}
                  :absent -> {:error, missing_value(reference)}
                end

              true ->
                case selected.payload do
                  {:present, payload} ->
                    case lookup_own_path(payload, matched.path) do
                      {:ok, value} -> {:ok, value}
                      :error -> {:error, missing_value(reference)}
                    end

                  :absent ->
                    {:error, missing_value(reference)}
                end
            end) do
      {:ok,
       %{
         value: value,
         event_id: selected.event_id,
         occurrence_id: selected.occurrence_id,
         event_type: selected.event_type
       }}
    end
  end

  defp resolve_root(segments, _context, reference) do
    [root | _] = segments

    {:error,
     Error.invalid_binding(
       "INVALID_BINDING_REF: Binding ref \"#{reference}\" has unsupported root \"#{root}\"."
     )}
  end

  defp resolved(value),
    do: %{value: value, event_id: nil, occurrence_id: nil, event_type: nil}

  defp missing_value(reference),
    do:
      Error.invalid_binding(
        "MISSING_BINDING_VALUE: Binding ref \"#{reference}\" did not resolve to a value."
      )

  defp run_field_value("attemptCount", _context), do: {:ok, 0}

  defp run_field_value("namespace", context) do
    case context["run"]["namespace"] do
      nil -> :error
      namespace when is_binary(namespace) -> {:ok, namespace}
      _ -> :error
    end
  end

  defp run_field_value("workflowId", context),
    do: {:ok, context["run"]["workflowId"]}

  defp run_field_value("runId", context), do: {:ok, context["run"]["runId"]}
  defp run_field_value("definitionId", context), do: {:ok, context["run"]["definitionId"]}

  defp run_field_value("definitionVersion", context),
    do: {:ok, context["run"]["definitionVersion"]}

  defp run_field_value(_, _context), do: :invalid

  @doc "Own-property lookup: every segment must name a property on an object; explicit null is a value."
  def lookup_own_path(root, []) when not is_struct(root), do: {:ok, root}
  def lookup_own_path(nil, _rest), do: :error

  def lookup_own_path(root, [segment | rest]) when is_map(root) and not is_struct(root) do
    case Map.fetch(root, segment) do
      {:ok, value} -> lookup_own_path(value, rest)
      :error -> :error
    end
  end

  def lookup_own_path(_root, _rest), do: :error

  defp invalid_ref_segment?(""), do: true

  defp invalid_ref_segment?(segment) do
    not Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_-]*\z/, segment)
  end

  ## Declared event-type matching (longest declared dotted prefix)

  @doc "Matches the longest declared event type that equals the suffix or prefixes it at a dot boundary."
  def match_declared_event_type(suffix, event_types) do
    case best_declared_event_type(suffix, event_types, nil) do
      nil ->
        {:error,
         Error.invalid_binding(
           "MISSING_BINDING_REF: Binding ref \"$.events.#{suffix}\" names no declared event type."
         )}

      event_type ->
        # the suffix equals the type or continues it at a dot boundary (Rust
        # `strip_prefix` semantics: exactly one separator is consumed)
        remainder =
          if suffix == event_type,
            do: "",
            else:
              binary_part(
                suffix,
                byte_size(event_type) + 1,
                byte_size(suffix) - byte_size(event_type) - 1
              )

        path = if remainder == "", do: [], else: String.split(remainder, ".")

        {:ok, %{event_type: event_type, path: path}}
    end
  end

  defp best_declared_event_type(_suffix, [], best), do: best

  defp best_declared_event_type(suffix, [type | rest], best) do
    matches? = suffix == type or String.starts_with?(suffix, type <> ".")
    longer? = is_nil(best) or byte_size(type) > byte_size(best)

    if matches? and longer? do
      best_declared_event_type(suffix, rest, type)
    else
      best_declared_event_type(suffix, rest, best)
    end
  end

  ## Event history state machine (Rust `select_current_event`)

  @doc """
  Selects the current applied event of `event_type` from the binding history:
  a new wait invalidates the previous value, a settled occurrence survives a
  stale/late expiry and duplicate applies, expired waits are never resurrected
  and superseded occurrences are ignored.
  """
  def select_current_event(events, event_type) do
    state =
      Enum.reduce(events, %{current: nil, open: nil, occurrences: %{}}, fn record, state ->
        step_event(record, event_type, state)
      end)

    state.current
  end

  defp step_event(%{"kind" => "waitOpened"} = record, event_type, state) do
    occurrence = record["occurrenceId"]

    if record["eventType"] != event_type or not is_binary(occurrence) or
         Map.has_key?(state.occurrences, occurrence) do
      state
    else
      occurrences =
        case state.open && state.occurrences[state.open] do
          :open -> Map.put(state.occurrences, state.open, :superseded)
          _ -> state.occurrences
        end

      %{
        state
        | current: nil,
          open: occurrence,
          occurrences: Map.put(occurrences, occurrence, :open)
      }
    end
  end

  defp step_event(%{"kind" => "waitExpired"} = record, event_type, state) do
    occurrence = record["occurrenceId"]

    if record["eventType"] != event_type or not is_binary(occurrence) or
         state.occurrences[occurrence] in [:settled, :expired, :superseded] do
      state
    else
      open = if state.open == occurrence, do: nil, else: state.open

      %{state | open: open, occurrences: Map.put(state.occurrences, occurrence, :expired)}
    end
  end

  defp step_event(%{"kind" => "eventApplied"} = record, event_type, state) do
    occurrence = record["occurrenceId"]

    if record["eventType"] != event_type or not is_binary(occurrence) do
      state
    else
      case state.occurrences[occurrence] do
        settled when settled in [:settled, :expired, :superseded] ->
          state

        :open ->
          if state.open == occurrence,
            do: apply_event(record, occurrence, event_type, state),
            else: state

        nil ->
          if state.open != nil and state.open != occurrence do
            state
          else
            apply_event(record, occurrence, event_type, state)
          end
      end
    end
  end

  defp step_event(_record, _event_type, state), do: state

  defp apply_event(record, occurrence, event_type, state) do
    event_id = record["eventId"]

    if is_binary(event_id) do
      current = %{
        event_id: event_id,
        occurrence_id: occurrence,
        event_type: event_type,
        payload: record_payload(record)
      }

      open = if state.open == occurrence, do: nil, else: state.open

      %{
        state
        | current: current,
          open: open,
          occurrences: Map.put(state.occurrences, occurrence, :settled)
      }
    else
      state
    end
  end

  defp record_payload(record) do
    if Map.has_key?(record, "payload"), do: {:present, record["payload"]}, else: :absent
  end

  ## Binding context from committed run state (Rust `binding_context_for_run`)

  @doc "Builds the binding context of a committed run snapshot: declared event types, latest settled activity results and the binding event history."
  def binding_context_for_run(run) do
    stages = run["pin"]["snapshot"]["stages"] || %{}

    operations =
      stages |> Map.values() |> Enum.flat_map(&(&1["operations"] || []))

    activity_ids =
      operations
      |> Enum.filter(&(&1["kind"] == "activity"))
      |> Enum.map(& &1["id"])
      |> Enum.uniq()

    event_types =
      operations
      |> Enum.filter(&(&1["kind"] == "waitForEvent"))
      |> Enum.map(& &1["eventType"])
      |> Enum.uniq()
      |> Enum.sort()

    activity_results =
      activity_ids
      |> Enum.sort()
      |> Enum.reduce(%{}, fn id, acc ->
        case latest_activity_result(run, id) do
          nil -> acc
          result -> Map.put(acc, id, result)
        end
      end)

    %{
      "input" => run["input"],
      "run" => %{
        "workflowId" => run["pin"]["workflow_id"],
        "runId" => run["pin"]["run_id"],
        "definitionId" => run["pin"]["definition_id"],
        "definitionVersion" => run["pin"]["version"],
        "namespace" => run["pin"]["namespace"]
      },
      "activityResults" => activity_results,
      "eventTypes" => event_types,
      "events" => binding_events(run["history"] || [])
    }
  end

  @doc "Latest settled result of an activity occurrence across stages (Rust `latest_activity_result`)."
  def latest_activity_result(run, activity_id) do
    stages = run["pin"]["snapshot"]["stages"] || %{}
    activities = run["activities"] || %{}

    stages
    |> Enum.sort_by(fn {stage, _} -> stage end)
    |> Enum.flat_map(fn {stage, _} ->
      prefix = "#{stage}:#{activity_id}:"

      activities
      |> Enum.flat_map(fn {occurrence, activity} ->
        settled = activity["result"] != nil

        case activity_suffix(occurrence, prefix) do
          {:ok, number} when settled ->
            [{number, stage, activity["result"]}]

          _ ->
            []
        end
      end)
    end)
    |> case do
      [] ->
        nil

      candidates ->
        candidates |> Enum.sort_by(fn {n, stage, _} -> {n, stage} end) |> List.last() |> elem(2)
    end
  end

  defp activity_suffix(occurrence, prefix) do
    if String.starts_with?(occurrence, prefix) do
      suffix =
        binary_part(occurrence, byte_size(prefix), byte_size(occurrence) - byte_size(prefix))

      case Integer.parse(suffix) do
        {number, ""} -> {:ok, number}
        _ -> :error
      end
    else
      :error
    end
  end

  @event_history_kinds ~w(waitOpened waitExpired eventBuffered eventDuplicate eventRejected eventApplied)

  defp binding_events(history) do
    history
    |> Enum.filter(&(&1["kind"] in @event_history_kinds))
    |> Enum.map(fn entry ->
      data = entry["data"] || %{}

      record = %{
        "kind" => entry["kind"],
        "occurrenceId" => data["occurrenceId"],
        "eventType" => data["eventType"]
      }

      record =
        if Map.has_key?(data, "eventId"),
          do: Map.put(record, "eventId", data["eventId"]),
          else: record

      if Map.has_key?(data, "payload"),
        do: Map.put(record, "payload", data["payload"]),
        else: record
    end)
  end

  ## Persistence classification (Rust `PersistenceMetadata::is_legacy`)

  @doc "Whether a committed run snapshot uses the legacy v1 persistence shape."
  def legacy_run?(run) do
    case run["persistence"] do
      persistence when is_map(persistence) and not is_struct(persistence) ->
        execution = persistence["execution"] || %{}

        not (persistence["inputVersion"] == 2 and persistence["policyVersion"] == 2 and
               persistence["branchVersion"] == 2 and execution["version"] == 2)

      _ ->
        true
    end
  end

  ## Language input template (v1) compile and materialize

  @doc "Compiles an authored activity input into the frozen language template (v1): non-attempt refs resolve to literals at scheduling, `$.run.attemptCount` stays an authored slot."
  def compile_template(input, context) do
    case build_language_node(input, context) do
      {:ok, root} -> {:ok, %{"version" => @language_template_version, "root" => root}}
      {:error, error} -> {:error, error}
    end
  end

  @doc "Freezes an already-materialized legacy input as a literal template."
  def freeze_legacy(input) do
    %{
      "version" => @language_template_version,
      "root" => %{"kind" => "literal", "value" => input}
    }
  end

  defp build_language_node(value, context) when is_list(value) do
    Enum.reduce_while(value, {:ok, []}, fn item, {:ok, rendered} ->
      case build_language_node(item, context) do
        {:ok, node} -> {:cont, {:ok, [node | rendered]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, %{"kind" => "array", "items" => Enum.reverse(reversed)}}
      {:error, error} -> {:error, error}
    end
  end

  defp build_language_node(%{"ref" => _} = value, context) when map_size(value) == 1 do
    case value["ref"] do
      @attempt_count_ref ->
        {:ok, %{"kind" => "attemptCount"}}

      reference when is_binary(reference) ->
        case resolve(reference, context) do
          {:ok, resolved} -> {:ok, %{"kind" => "literal", "value" => resolved.value}}
          {:error, error} -> {:error, error}
        end

      _ ->
        {:error, authored_ref_error()}
    end
  end

  defp build_language_node(%{"ref" => _}, _context), do: {:error, authored_ref_error()}

  defp build_language_node(value, context) when is_map(value) and not is_struct(value) do
    Enum.reduce_while(value, {:ok, []}, fn {key, child}, {:ok, entries} ->
      case build_language_node(child, context) do
        {:ok, node} -> {:cont, {:ok, [%{"key" => key, "node" => node} | entries]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, %{"kind" => "object", "entries" => Enum.reverse(reversed)}}
      {:error, error} -> {:error, error}
    end
  end

  defp build_language_node(value, _context)
       when is_binary(value) or is_integer(value) or is_float(value) or
              value in [nil, true, false],
       do: {:ok, %{"kind" => "literal", "value" => value}}

  defp authored_ref_error,
    do:
      Error.invalid_binding(
        "INVALID_BINDING_REF: Authored binding must contain only a string \"ref\" field."
      )

  @doc "Materializes a persisted language template for a one-based dispatch attempt (Rust `materialize_durable_activity_input`)."
  def materialize_template(template, attempt)

  def materialize_template(template, attempt)
      when is_map(template) and not is_struct(template) do
    cond do
      template["version"] != @language_template_version ->
        {:error, invalid_template("Unsupported durable input template version.")}

      not is_integer(attempt) or attempt < 1 ->
        {:error,
         Error.invalid_binding(
           "INVALID_ATTEMPT_COUNT: Activity attemptCount must be a positive integer; received #{format_attempt(attempt)}."
         )}

      true ->
        case Map.fetch(template, "root") do
          {:ok, root} -> render_language_node(root, attempt)
          :error -> {:error, invalid_template("Malformed durable input template.")}
        end
    end
  end

  def materialize_template(_template, _attempt),
    do: {:error, invalid_template("Malformed durable input template.")}

  defp format_attempt(attempt) when is_integer(attempt), do: Integer.to_string(attempt)
  defp format_attempt(attempt), do: inspect(attempt)

  defp render_language_node(node, _attempt) when not is_map(node) or is_struct(node),
    do: {:error, invalid_template("Malformed durable input template node.")}

  defp render_language_node(%{"kind" => "literal"} = node, _attempt) do
    if Map.has_key?(node, "value") do
      {:ok, node["value"]}
    else
      {:error, invalid_template("Malformed durable input literal node.")}
    end
  end

  defp render_language_node(%{"kind" => "attemptCount"}, attempt), do: {:ok, attempt}

  defp render_language_node(%{"kind" => "array"} = node, attempt) do
    case node["items"] do
      items when is_list(items) ->
        Enum.reduce_while(items, {:ok, []}, fn item, {:ok, rendered} ->
          case render_language_node(item, attempt) do
            {:ok, value} -> {:cont, {:ok, [value | rendered]}}
            {:error, error} -> {:halt, {:error, error}}
          end
        end)
        |> case do
          {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
          {:error, error} -> {:error, error}
        end

      _ ->
        {:error, invalid_template("Malformed durable input array node.")}
    end
  end

  defp render_language_node(%{"kind" => "object"} = node, attempt) do
    case node["entries"] do
      entries when is_list(entries) ->
        Enum.reduce_while(entries, {:ok, %{}, MapSet.new()}, fn entry, {:ok, output, seen} ->
          with {:ok, entry} <- check_entry_shape(entry),
               {:ok, key} <- check_entry_key(entry),
               :ok <- check_entry_unique(key, seen),
               {:ok, child} <- check_entry_node(entry),
               {:ok, value} <- render_language_node(child, attempt) do
            {:cont, {:ok, Map.put(output, key, value), MapSet.put(seen, key)}}
          else
            {:error, error} -> {:halt, {:error, error}}
          end
        end)
        |> case do
          {:ok, output, _seen} -> {:ok, output}
          {:error, error} -> {:error, error}
        end

      _ ->
        {:error, invalid_template("Malformed durable input object entries.")}
    end
  end

  defp render_language_node(_node, _attempt),
    do: {:error, invalid_template("Malformed durable input template node.")}

  defp check_entry_shape(entry) when is_map(entry) and not is_struct(entry), do: {:ok, entry}

  defp check_entry_shape(_entry),
    do: {:error, invalid_template("Malformed durable input object entry.")}

  defp check_entry_key(%{"key" => key}) when is_binary(key), do: {:ok, key}

  defp check_entry_key(_entry),
    do: {:error, invalid_template("Malformed durable input object entry key.")}

  defp check_entry_unique(key, seen) do
    if MapSet.member?(seen, key) do
      {:error, invalid_template("Duplicate durable input template object key \"#{key}\".")}
    else
      :ok
    end
  end

  defp check_entry_node(%{"node" => child}) when is_map(child) and not is_struct(child),
    do: {:ok, child}

  defp check_entry_node(_entry),
    do: {:error, invalid_template("Malformed durable input object entry node.")}

  defp invalid_template(message),
    do: Error.invalid_binding("INVALID_INPUT_TEMPLATE: #{message}")

  ## Native v2 task input template (Rust `compile_native_task_input_template`)

  @doc "Compiles a native v2 task input template against a binding context: refs freeze at scheduling, `$.run.attemptCount` refs become authored attempt slots."
  def compile_native_value(input, context) do
    case build_native_value(input, context, "", []) do
      {:ok, value, slots} -> {:ok, value, slots}
      {:error, error} -> {:error, error}
    end
  end

  @doc "Compiles and validates the native v2 template of a committed run; returns the template and its zeroed materialization (Rust `contract_native_schedule`)."
  def compile_native(input, run) do
    case compile_native_value(input, binding_context_for_run(run)) do
      {:ok, value, slots} ->
        template = %{
          "version" => FlowkitStore.native_input_template_version(),
          "value" => value,
          "attemptSlots" => slots
        }

        with :ok <- TaskInputTemplate.validate(template),
             {:ok, materialized} <- TaskInputTemplate.materialized_input(template) do
          {:ok, template, materialized}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp build_native_value(value, context, pointer, slots) when is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, [], slots}, fn {item, index}, {:ok, rendered, slots} ->
      case build_native_value(item, context, pointer <> "/" <> Integer.to_string(index), slots) do
        {:ok, child, slots} -> {:cont, {:ok, [child | rendered], slots}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, reversed, slots} -> {:ok, Enum.reverse(reversed), slots}
      {:error, error} -> {:error, error}
    end
  end

  defp build_native_value(%{"ref" => _} = value, context, pointer, slots)
       when map_size(value) == 1 do
    case value["ref"] do
      @attempt_count_ref ->
        {:ok, %{"ref" => @attempt_count_ref}, slots ++ [pointer]}

      reference when is_binary(reference) ->
        case resolve(reference, context) do
          {:ok, resolved} -> {:ok, resolved.value, slots}
          {:error, error} -> {:error, error}
        end

      _ ->
        {:error,
         Error.invalid_binding("INVALID_BINDING_REF: binding object must contain only string ref")}
    end
  end

  defp build_native_value(%{"ref" => _}, _context, _pointer, _slots) do
    {:error,
     Error.invalid_binding("INVALID_BINDING_REF: binding object must contain only string ref")}
  end

  defp build_native_value(value, context, pointer, slots)
       when is_map(value) and not is_struct(value) do
    Enum.reduce_while(value, {:ok, %{}, slots}, fn {key, child}, {:ok, rendered, slots} ->
      child_pointer = pointer <> "/" <> escape_segment(key)

      case build_native_value(child, context, child_pointer, slots) do
        {:ok, rendered_child, slots} ->
          {:cont, {:ok, Map.put(rendered, key, rendered_child), slots}}

        {:error, error} ->
          {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, rendered, slots} -> {:ok, rendered, slots}
      {:error, error} -> {:error, error}
    end
  end

  defp build_native_value(value, _context, _pointer, slots)
       when is_binary(value) or is_integer(value) or is_float(value) or
              value in [nil, true, false],
       do: {:ok, value, slots}

  defp escape_segment(segment),
    do: segment |> String.replace("~", "~0") |> String.replace("/", "~1")
end
