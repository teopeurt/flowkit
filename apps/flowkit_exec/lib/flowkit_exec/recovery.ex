defmodule FlowkitExec.Recovery do
  @moduledoc """
  Committed-state pump and namespace recovery (Rust `Runtime::pump_in` /
  `Runtime::recover_in`).

  `pump_in/3` advances a Running run from its committed snapshot: it schedules
  activity work as tasks, parks runs on waits and timers, and completes runs on
  terminal stages — every state change committed transactionally through the
  store. `recover_in/2` re-pumps every Running run in a namespace, restoring
  work after a committed completion was discarded (the stranded-boundary case).

  Operation coverage is bounded to the E4 harness shapes (`activity`,
  `waitForEvent`, `sleep`, `sleepUntil`); durable branch fan-out and full
  FlowDefinition parity land in E8 and E9. Binding execution (native and
  legacy) lives in `FlowkitExec.Bindings`; signals, ticks and queue validation
  in `FlowkitExec.Engine`.

  The E12 kernel bridge drives full-FlowDefinition runs from the committed
  snapshot: the interpreter state (stage, status, tracks, entry epoch, pending
  commands, phase, ordered events) is encoded in the run snapshot's native
  fields — `kernel_definition` (pinned definition, the Rust `RunSnapshot`
  field), `projections.kernelState` (the exported interpreter state plus the
  definition's ordered-key lists) and the existing `stage`/`status`/`timer`/
  `history` fields. `pump_in` advances such a run by exactly one interpreter
  step per pump through the pure `FlowDefinition.advance` step function,
  committing between steps, so a reload resumes losslessly; notification
  intents persist as `notification_intent` history records and are never
  delivered. Orchestration phases bridge onto the durable branch engine
  (E13): when the interpreter records an orchestration job, the pump
  materializes the plan (`FlowDefinition.plan_job`) and opens a durable
  branch plan (`Branch.fan_out`, one branch per planned task in authored
  order) atomically with the interpreter state's commit; the parent run
  stays parked in place at Running (phase `orchestration`, no activity
  slot) while the branch tasks run as ordinary tasks, the pump-owned join
  commits exactly once, and the join's outcome feeds the interpreter
  (`FlowDefinition.advance` with `{:branch_join, key, outcome}`), which
  continues to the next step. A crash anywhere between the last branch
  outcome, the join and the synthesis is recovered from the committed
  snapshot with no double dispatch and no replayed branch.
  """

  alias FlowkitExec.{Bindings, Branch, Runtime, TrustedOwner}
  alias FlowkitExec.FlowDefinition
  alias FlowkitStore.{Error, RunKey, Task}
  alias FlowkitLang.Canonical

  ## Namespace recovery

  @doc "Re-pumps every stranded Running run in the namespace; returns the count inspected."
  def recover_in(runtime, namespace) do
    with {:ok, keys} <- FlowkitStore.list_running(runtime.store, namespace) do
      case Enum.reduce_while(keys, 0, &inspect_run(runtime, namespace, &1, &2)) do
        {:error, error} -> {:error, error}
        count -> {:ok, count}
      end
    end
  end

  defp inspect_run(runtime, namespace, key, count) do
    case read_if_running(runtime, key) do
      :skip ->
        {:cont, count}

      {:ok, run} ->
        result =
          if kernel_run?(run),
            do: pump_kernel(runtime, namespace, key.run_id),
            else: pump_in(runtime, namespace, key.run_id)

        case result do
          {:ok, _} -> {:cont, count + 1}
          {:error, error} -> {:halt, {:error, error}}
        end

      {:error, error} ->
        {:halt, {:error, error}}
    end
  end

  defp read_if_running(runtime, key) do
    with {:ok, run} <- FlowkitStore.read_run(runtime.store, key) do
      if run["status"] == "Running", do: {:ok, run}, else: :skip
    end
  end

  ## The pump

  @doc """
  Advances a Running run from its committed snapshot: schedules activity work,
  parks on waits/timers and completes terminal stages.
  """
  def pump_in(runtime, namespace, run_id) do
    with {:ok, run} <-
           FlowkitStore.read_run(runtime.store, %RunKey{namespace: namespace, run_id: run_id}),
         :ok <- Runtime.verify_pinned(runtime, run) do
      pump_loop(runtime, namespace, run)
    end
  end

  defp pump_loop(runtime, namespace, run) do
    if run["status"] != "Running" do
      {:ok, run}
    else
      cond do
        # A kernel run's interpreter owns the advance: one committed step per
        # pump through FlowDefinition.advance (E12). An active branch plan
        # takes over the join decision when its branches have settled (E13);
        # while the plan is still running the parent is parked in place and
        # only an entry still in progress keeps advancing.
        kernel_run?(run) ->
          cond do
            is_map(run["branches"]) and Branch.settled?(run) ->
              join_and_continue(runtime, namespace, run)

            is_map(run["branches"]) and kernel_phase(run) == "orchestration" ->
              {:ok, run}

            true ->
              kernel_step(runtime, namespace, run)
          end

        is_map(run["branches"]) ->
          # An active branch plan owns the run's advance: the pump only drives
          # the join decision (E8), never stage operations, until the plan
          # completes and is cleared.
          Branch.recover_run(runtime, namespace, run)

        true ->
          stages = run["pin"]["snapshot"]["stages"]

          case Map.fetch(stages, run["stage"]) do
            {:ok, stage} -> step_operation(runtime, namespace, run, stage)
            :error -> {:error, Error.invalid_definition("unknown stage")}
          end
      end
    end
  end

  defp step_operation(runtime, namespace, run, stage) do
    ops = stage["operations"] || []
    index = run["operation_index"]

    cond do
      index < length(ops) ->
        execute_operation(runtime, namespace, run, Enum.at(ops, index))

      stage["terminal"] == true ->
        complete_run(runtime, run)

      true ->
        {:error, Error.invalid_definition("non-terminal stage has no next operation")}
    end
  end

  defp execute_operation(runtime, namespace, run, %{"kind" => kind} = op) do
    case kind do
      "activity" ->
        schedule_activity(runtime, namespace, run, op)

      "waitForEvent" ->
        open_wait(runtime, namespace, run, op)

      "sleep" ->
        {:ok, timer} = sleep_timer(runtime, run, op)
        park(runtime, run, "sleep", timer)

      "sleepUntil" ->
        sleep_until(runtime, run, op)

      other ->
        {:error, Error.invalid_definition("unsupported operation kind #{other}")}
    end
  end

  defp execute_operation(_runtime, _namespace, _run, op) do
    {:error, Error.invalid_definition("operation must be an object: #{inspect(op)}")}
  end

  ## Activity scheduling

  defp schedule_activity(runtime, namespace, run, op) do
    counters = run["occurrence_counters"] || %{}
    activities = run["activities"] || %{}
    counter_key = run["stage"] <> ":" <> op["id"]
    occurrence_number = counters[counter_key] || 0
    occurrence_id = "#{counter_key}:#{occurrence_number}"

    {counters, occurrence_id} =
      if settled?(activities[occurrence_id]) do
        {Map.put(counters, counter_key, occurrence_number + 1),
         "#{counter_key}:#{occurrence_number + 1}"}
      else
        {counters, occurrence_id}
      end

    if Map.has_key?(activities, occurrence_id) do
      {:ok, run}
    else
      with {:ok, schedule} <- native_schedule(runtime, op["input"] || %{}, run) do
        run =
          run
          |> Map.put("occurrence_counters", Map.put(counters, counter_key, occurrence_number))
          |> Map.put(
            "activities",
            Map.put(activities, occurrence_id, %{
              "occurrence_id" => occurrence_id,
              "handler" => op["handler"],
              "attempt" => 0,
              "result" => nil,
              "last_error" => nil
            })
          )

        Runtime.commit_run(
          runtime,
          run,
          "queue-activity",
          nil,
          [activity_task(runtime, run, op, schedule, occurrence_id, namespace)]
        )
      end
    end
  end

  defp settled?(activity) when is_map(activity), do: activity["result"] != nil
  defp settled?(_), do: false

  defp activity_task(runtime, run, op, schedule, occurrence_id, namespace) do
    native = Runtime.native_run?(runtime, run)

    %Task{
      namespace: namespace,
      run_id: run["pin"]["run_id"],
      queue: if(native, do: op["queue"] || "default", else: "default"),
      occurrence_id: occurrence_id,
      external_activity_id: "#{namespace}:#{run["pin"]["run_id"]}:#{occurrence_id}",
      handler: op["handler"],
      registry_version: run["pin"]["handler_registry_version"],
      input: schedule.input,
      attempt: 1,
      available_at: Runtime.now_ms(runtime),
      lease: nil,
      protocol: schedule.protocol,
      input_version: schedule.input_version,
      input_template: schedule.input_template
    }
  end

  ## Waits and timers

  defp open_wait(runtime, namespace, run, op) do
    native = Runtime.native_run?(runtime, run)

    with {:ok, correlation} <- wait_correlation(op, run, native) do
      wait_key = run["stage"] <> ":" <> op["id"]
      counters = run["occurrence_counters"] || %{}
      wait_number = counters[wait_key] || 0
      occurrence = if wait_number == 0, do: wait_key, else: "#{wait_key}:#{wait_number}"
      deadline = Runtime.now_ms(runtime) + op["deadlineMs"]

      wait = %{
        "occurrence_id" => occurrence,
        "event_type" => op["eventType"],
        "correlation" => correlation,
        "deadline" => deadline,
        "on_success" => op["onSuccess"],
        "on_expiry" => op["onExpiry"]
      }

      run =
        run
        |> Map.put("occurrence_counters", Map.put(counters, wait_key, wait_number + 1))
        |> Map.put("wait", wait)

      run =
        if native,
          do:
            push_history(runtime, run, "waitOpened", %{
              "occurrenceId" => occurrence,
              "eventType" => op["eventType"],
              "correlation" => correlation
            }),
          else: run

      case matching_receipt(run, occurrence, op["eventType"], correlation, deadline) do
        nil ->
          Runtime.commit_run(runtime, Map.put(run, "status", "Waiting"), "wait", nil, [])

        index ->
          apply_receipt(runtime, namespace, run, op, index)
      end
    end
  end

  defp wait_correlation(op, run, true) do
    with {:ok, value} <- resolve_durable(op["correlation"]["ref"], run) do
      if is_binary(value) do
        {:ok, value}
      else
        {:error, Error.invalid_binding("wait correlation must resolve to a string")}
      end
    end
  end

  defp wait_correlation(op, run, false) do
    with {:ok, value} <- resolve_durable(op["correlation"]["ref"], run) do
      {:ok, if(is_binary(value), do: value, else: "")}
    end
  end

  defp matching_receipt(run, occurrence, event_type, correlation, deadline) do
    (run["signal_inbox"] || [])
    |> Enum.find_index(fn receipt ->
      receipt["applied"] != true and receipt["occurrence_id"] == occurrence and
        receipt["event_type"] == event_type and receipt["correlation"] == correlation and
        receipt["received_at"] < deadline
    end)
  end

  defp apply_receipt(runtime, namespace, run, op, index) do
    inbox = run["signal_inbox"] || []
    receipt = Enum.at(inbox, index)
    native = Runtime.native_run?(runtime, run)

    run =
      run
      |> Map.put("signal_inbox", List.update_at(inbox, index, &Map.put(&1, "applied", true)))
      |> then(fn run ->
        if native do
          push_history(runtime, run, "eventApplied", %{
            "eventId" => receipt["event_id"],
            "occurrenceId" => receipt["occurrence_id"],
            "eventType" => receipt["event_type"],
            "payload" => receipt["payload"]
          })
        else
          push_history(runtime, run, "event.received", receipt["payload"] || %{})
        end
      end)
      |> Map.put("stage", op["onSuccess"])
      |> Map.put("operation_index", 0)
      |> Map.put("wait", nil)
      |> Map.put("status", "Running")

    with {:ok, _} <- Runtime.commit_run(runtime, run, "early-signal", nil, []) do
      pump_in(runtime, namespace, run["pin"]["run_id"])
    end
  end

  defp park(runtime, run, operation, timer) do
    run = run |> Map.put("timer", timer) |> Map.put("status", "Waiting")
    Runtime.commit_run(runtime, run, operation, nil, [])
  end

  defp sleep_timer(runtime, run, op) do
    {:ok,
     %{
       "occurrence_id" => "#{run["stage"]}:#{op["id"]}",
       "deadline" => Runtime.now_ms(runtime) + op["durationMs"],
       "next" => op["next"]
     }}
  end

  defp sleep_until(runtime, run, op) do
    with {:ok, deadline} <- resolve_durable(op["until"]["ref"], run) do
      if is_integer(deadline) do
        timer = %{
          "occurrence_id" => "#{run["stage"]}:#{op["id"]}",
          "deadline" => deadline,
          "next" => op["next"]
        }

        park(runtime, run, "sleep-until", timer)
      else
        {:error, Error.invalid_binding("sleepUntil is not a millisecond timestamp")}
      end
    end
  end

  ## Terminal completion

  defp complete_run(runtime, run) do
    output =
      case settled_activities(run) do
        [] ->
          nil

        entries ->
          {_, activity} = Enum.max_by(entries, fn {id, _} -> id end)
          activity["result"]
      end

    run = Map.merge(run, %{"status" => "Completed", "terminal_output" => output})

    Runtime.commit_run(runtime, run, "terminal", %{"status" => "completed"}, [])
  end

  defp settled_activities(run) do
    (run["activities"] || %{})
    |> Enum.filter(fn {_id, activity} -> activity["result"] != nil end)
  end

  ## Task input schedules

  defp native_schedule(runtime, input, run) do
    if Runtime.native_run?(runtime, run) do
      with {:ok, template, materialized} <- compile_native_template(input, run) do
        {:ok,
         %{
           input: materialized,
           protocol: FlowkitStore.native_task_protocol(),
           input_version: FlowkitStore.native_input_template_version(),
           input_template: template
         }}
      end
    else
      with {:ok, resolved} <- resolve_legacy(input, run) do
        {:ok,
         %{
           input: resolved,
           protocol: FlowkitStore.legacy_task_protocol(),
           input_version: FlowkitStore.legacy_input_template_version(),
           input_template: nil
         }}
      end
    end
  end

  @doc """
  Compiles a native v2 input template for a committed run: durable refs resolve
  at enqueue time, `$.run.attemptCount` refs freeze into attempt slots replaced
  at dispatch (one-based) and zero outside.
  """
  def compile_native_template(input, run), do: Bindings.compile_native(input, run)

  ## Durable binding resolution (Rust `resolve_durable_binding`)

  @doc "Resolves a `$.`-prefixed durable binding against committed run state: full durable semantics (event history included) for native v2 runs, the legacy resolver for legacy runs."
  def resolve_durable(reference, run) do
    if Bindings.legacy_run?(run) do
      resolve_legacy_ref(reference, run)
    else
      case Bindings.resolve(reference, Bindings.binding_context_for_run(run)) do
        {:ok, resolved} -> {:ok, resolved.value}
        {:error, error} -> {:error, error}
      end
    end
  end

  defp resolve_legacy_ref("$." <> body, run) do
    reference = "$." <> body
    parts = String.split(body, ".")

    if length(parts) < 2 do
      {:error, Error.invalid_binding(reference)}
    else
      case parts do
        ["input" | rest] ->
          case Bindings.lookup_own_path(run["input"], rest) do
            {:ok, value} -> {:ok, value}
            :error -> {:error, Error.invalid_binding(reference)}
          end

        ["run", field] ->
          case legacy_run_field(field, run) do
            {:ok, value} -> {:ok, value}
            :error -> {:error, Error.invalid_binding(reference)}
          end

        ["activities", activity_id, "result"] ->
          case Bindings.latest_activity_result(run, activity_id) do
            nil -> {:error, Error.invalid_binding(reference)}
            result -> {:ok, result}
          end

        _ ->
          {:error, Error.invalid_binding(reference)}
      end
    end
  end

  defp resolve_legacy_ref(reference, _run), do: {:error, Error.invalid_binding(reference)}

  defp legacy_run_field("runId", run), do: {:ok, run["pin"]["run_id"]}
  defp legacy_run_field("workflowId", run), do: {:ok, run["pin"]["workflow_id"]}
  defp legacy_run_field("definitionId", run), do: {:ok, run["pin"]["definition_id"]}
  defp legacy_run_field("definitionVersion", run), do: {:ok, run["pin"]["version"]}
  defp legacy_run_field("namespace", run), do: {:ok, run["pin"]["namespace"]}
  defp legacy_run_field(_field, _run), do: :error

  ## Legacy binding resolution (Rust `resolve_bindings`)

  def resolve_legacy(value, run) when is_list(value) do
    Enum.reduce_while(value, {:ok, []}, fn item, {:ok, resolved} ->
      case resolve_legacy(item, run) do
        {:ok, resolved_item} -> {:cont, {:ok, [resolved_item | resolved]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      {:error, error} -> {:error, error}
    end
  end

  def resolve_legacy(value, run) when is_map(value) and not is_struct(value) do
    if map_size(value) == 1 and Map.has_key?(value, "ref") do
      resolve_durable(value["ref"], run)
    else
      Enum.reduce_while(value, {:ok, %{}}, fn {key, child}, acc ->
        case resolve_legacy(child, run) do
          {:ok, resolved} -> {:cont, {:ok, Map.put(elem(acc, 1), key, resolved)}}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)
    end
  end

  def resolve_legacy(value, _run), do: {:ok, value}

  ## History

  @doc "Appends a history entry with the next sequence number at the clock time."
  def push_history(runtime, run, kind, data) do
    history = run["history"] || []

    entry = %{
      "sequence" => length(history),
      "at" => Runtime.now_ms(runtime),
      "kind" => kind,
      "data" => data
    }

    Map.put(run, "history", history ++ [entry])
  end

  ## Kernel bridge (E12): durable full-FlowDefinition interpreter state

  @max_kernel_steps 4_096

  # Bounded re-parks of the branch launch after a concurrent kernel writer
  # advanced the committed kernel state under the overlay (E13 stale-base
  # guard): each restart re-runs the plan activity from the fresh snapshot,
  # so the bound keeps a persistently-racing writer from looping the pump.
  @max_launch_restarts 4

  @doc "Whether a run is a full-FlowDefinition kernel run (a pinned kernel definition drives the interpreter)."
  def kernel_run?(run) when is_map(run), do: is_map(run["kernel_definition"])
  def kernel_run?(_), do: false

  @doc """
  Starts a full-profile FlowDefinition run: pins a durable envelope plus the
  kernel definition, boots the interpreter into the snapshot's native fields
  and pumps it, one committed interpreter step per pump, to its first park.
  """
  def start_kernel(runtime, definition, run_id, subject, namespace, opts \\ [])
      when is_map(definition) and is_binary(run_id) and is_binary(namespace) and is_map(subject) do
    orders = Keyword.get(opts, :orders) || %{}
    now = Runtime.now_ms(runtime)
    envelope = kernel_envelope(definition)

    with {:ok, decoded} <- decode_kernel_definition(definition, orders),
         {:ok, hash} <- Canonical.sha256_pin(envelope),
         {:ok, kernel_hash} <- Canonical.sha256_pin(definition) do
      engine =
        FlowDefinition.boot(
          %{"subject" => subject, "initialState" => Keyword.get(opts, :initial_state)},
          definition: decoded,
          handlers: kernel_handlers(runtime),
          max_automatic_transitions_per_turn:
            Keyword.get(opts, :max_automatic_transitions_per_turn)
        )

      engine =
        case FlowDefinition.begin_entry(engine, "initial") do
          {:cont, engine} -> engine
          {:parked, engine} -> engine
        end

      state =
        FlowDefinition.export(engine)
        |> Map.put("definitionOrders", orders)
        |> Map.put("kernelDefinitionHash", kernel_hash)

      run = kernel_initial_run(runtime, definition, envelope, hash, run_id, namespace, now, state)
      fingerprint = hash <> ":" <> Canonical.encode!(subject)

      with {:ok, :ok} <- FlowkitStore.create_run(runtime.store, run, "start", fingerprint) do
        pump_kernel(runtime, namespace, run_id)
      end
    end
  end

  @doc """
  Applies a consumer update to a kernel run (Rust `Runtime::update`): the
  command is durably accepted into the interpreter's pending commands in one
  idempotent committed write, then the pump advances the interpreter one
  committed step per pump to quiescence.
  """
  def update_kernel(runtime, namespace, run_id, operation_id, origin, command)
      when is_binary(operation_id) and is_binary(origin) and is_map(command) do
    key = %RunKey{namespace: namespace, run_id: run_id}
    content = %{"operationId" => operation_id, "origin" => origin, "command" => command}

    with {:ok, fingerprint} <- Canonical.sha256_pin(content),
         {:ok, run} <- FlowkitStore.read_run(runtime.store, key),
         :ok <- Runtime.verify_pinned(runtime, run),
         {:ok, nil} <-
           FlowkitStore.replay_operation(
             runtime.store,
             key,
             "kernel-update:" <> operation_id,
             fingerprint
           ) do
      accept_kernel_update(runtime, namespace, run, operation_id, origin, command, fingerprint)
    else
      {:ok, %FlowkitStore.CommitResult{}} ->
        with {:ok, current} <- FlowkitStore.read_run(runtime.store, key),
             :ok <- Runtime.verify_pinned(runtime, current) do
          if current["status"] == "Running",
            do: pump_kernel(runtime, namespace, run_id),
            else: {:ok, current}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Applies the private authenticated human Update RPC to a kernel run.

  Authorization is verified by the service before this call. This path enforces
  the bound single-owner scope, exact expected revision CAS, content-bound
  durable idempotency before stale checks, the eligible explicit `owner`
  human wait, a declared human action and an optional bounded note. Replay
  re-reads and returns the current snapshot without re-executing the accepted
  command. The generic internal `update_kernel/6` path is untouched.
  """
  def update_human_kernel(
        runtime,
        namespace,
        run_id,
        operation_id,
        action,
        expected_revision,
        project_id,
        card_id
      ) do
    update_human_kernel(
      runtime,
      namespace,
      run_id,
      operation_id,
      action,
      expected_revision,
      project_id,
      card_id,
      nil
    )
  end

  def update_human_kernel(
        runtime,
        namespace,
        run_id,
        operation_id,
        action,
        expected_revision,
        project_id,
        card_id,
        note
      )
      when is_binary(namespace) and is_binary(run_id) and is_binary(operation_id) and
             is_binary(action) and is_integer(expected_revision) and expected_revision >= 0 and
             is_binary(project_id) and is_binary(card_id) and
             (is_nil(note) or is_binary(note)) do
    key = %RunKey{namespace: namespace, run_id: run_id}
    command = human_update_command(action, note)
    actor = TrustedOwner.actor(project_id)
    provenance = TrustedOwner.provenance(project_id, card_id)

    content = %{
      "expectedRevision" => expected_revision,
      "operationId" => operation_id,
      "origin" => "human",
      "command" => command,
      "actor" => actor,
      "facts" => %{},
      "scope" => %{"projectId" => project_id, "cardId" => card_id},
      "provenance" => provenance
    }

    with {:ok, fingerprint} <- Canonical.sha256_pin(content),
         {:ok, run} <- FlowkitStore.read_run(runtime.store, key),
         :ok <- Runtime.verify_pinned(runtime, run),
         :ok <- require_kernel_update_run(run),
         :ok <- TrustedOwner.validate_scope(run["input"] || %{}, project_id, card_id),
         {:ok, nil} <-
           FlowkitStore.replay_operation(
             runtime.store,
             key,
             "kernel-human-update:" <> operation_id,
             fingerprint
           ) do
      with :ok <- expected_revision_check(run, expected_revision),
           :ok <- eligible_owner_wait(run),
           :ok <- valid_human_action(runtime, run, action) do
        accept_human_update(
          runtime,
          namespace,
          run,
          operation_id,
          command,
          fingerprint,
          provenance
        )
      end
    else
      {:ok, %FlowkitStore.CommitResult{}} ->
        replay_human_update(runtime, namespace, run_id)

      {:error, error} ->
        {:error, error}
    end
  end

  def update_human_kernel(_, _, _, _, _, _, _, _, _) do
    {:error, %Error{kind: :invalid_argument, message: "malformed private human update arguments"}}
  end

  defp human_update_command(action, note) when is_binary(note) and note != "" do
    %{"action" => action, "note" => note}
  end

  defp human_update_command(action, _note), do: %{"action" => action}

  defp require_kernel_update_run(run) do
    if kernel_run?(run) do
      :ok
    else
      {:error,
       Error.capability(
         "human-update",
         "run.kind",
         "Update is only served for kernel runs started through StartKernel."
       )}
    end
  end

  defp expected_revision_check(run, expected_revision) do
    actual = run["revision"]

    if actual == expected_revision,
      do: :ok,
      else: {:error, Error.conflict(expected_revision, actual)}
  end

  defp eligible_owner_wait(run) do
    state = (run["projections"] || %{})["kernelState"] || %{}
    pending_role = get_in(state, ["state", "pendingRole"])

    cond do
      run["status"] != "Waiting" ->
        {:error,
         Error.capability(
           "human-update",
           "run.status",
           "run is #{run["status"]} and cannot accept a human action."
         )}

      state["phase"] != "human" ->
        {:error,
         Error.capability(
           "human-update",
           "kernelState.phase",
           "run is not parked on an eligible human wait (phase #{inspect(state["phase"])})."
         )}

      pending_role != "owner" ->
        {:error,
         Error.capability(
           "human-update",
           "kernelState.state.pendingRole",
           ~s(human wait pendingRole must be "owner", got #{inspect(pending_role)}.)
         )}

      true ->
        :ok
    end
  end

  defp valid_human_action(runtime, run, action) do
    with {:ok, engine} <- kernel_engine(runtime, run) do
      stage = engine.state["stage"]

      case FlowDefinition.Definition.action_definition(engine.definition, stage, action) do
        %{kind: kind} when kind in [nil, "human"] ->
          :ok

        _missing_or_other_kind ->
          {:error,
           %Error{
             kind: :invalid_argument,
             message: ~s(Action "#{action}" is not a valid human action from stage "#{stage}".)
           }}
      end
    end
  end

  defp accept_human_update(
         runtime,
         namespace,
         run,
         operation_id,
         command,
         fingerprint,
         provenance
       ) do
    with :ok <-
           verify_registered_resolver(
             runtime,
             run,
             provenance,
             operation_id,
             command
           ),
         {:ok, engine} <- kernel_engine(runtime, run) do
      engine =
        FlowDefinition.enqueue(
          engine,
          {:apply, "human", operation_id, command},
          provenance
        )

      updated =
        embed_kernel_state(runtime, run, engine)
        |> Map.put("stage", engine.state["stage"])
        |> Map.put("operation_index", 0)
        |> Map.put("status", "Running")

      with {:ok, committed} <-
             Runtime.commit_run_with_id(
               runtime,
               updated,
               "kernel-human-update:" <> operation_id,
               fingerprint,
               %{"status" => "accepted"},
               []
             ) do
        if committed["status"] == "Running",
          do: pump_kernel(runtime, namespace, committed["pin"]["run_id"]),
          else: {:ok, committed}
      end
    end
  end

  defp verify_registered_resolver(runtime, run, provenance, operation_id, command) do
    handlers = runtime.registry.handlers
    state = (run["projections"] || %{})["kernelState"] || %{}

    case Map.get(handlers, "kernel.resolve_context") do
      resolver when is_function(resolver, 1) ->
        result =
          try do
            resolver.(%{
              origin: "human",
              operation_id: operation_id,
              command: command,
              state: state["state"] || %{},
              provenance: provenance
            })
          rescue
            _error -> {:error, "trusted resolver failed"}
          catch
            _kind, _reason -> {:error, "trusted resolver failed"}
          end

        verify_resolver_result(result, provenance["projectId"])

      _absent ->
        {:error,
         %Error{
           kind: :permission_denied,
           message: "trusted resolver is not registered for private human update"
         }}
    end
  end

  defp verify_resolver_result({:error, reason}, _project_id), do: resolver_error(reason)

  defp verify_resolver_result({:ok, context}, project_id),
    do: verify_resolver_actor(context, project_id)

  defp verify_resolver_result(context, project_id) when is_map(context),
    do: verify_resolver_actor(context, project_id)

  defp verify_resolver_result(_other, _project_id) do
    resolver_error("trusted resolver returned no context")
  end

  defp verify_resolver_actor(context, project_id) when is_map(context) do
    actor = context["actor"] || context[:actor]
    expected = TrustedOwner.actor(project_id)

    if actor == expected do
      :ok
    else
      resolver_error("trusted resolver did not return the bound owner actor")
    end
  end

  defp verify_resolver_actor(_context, _project_id),
    do: resolver_error("trusted resolver returned a malformed context")

  defp resolver_error(%Error{} = error), do: {:error, error}

  defp resolver_error(reason) when is_binary(reason),
    do: {:error, %Error{kind: :permission_denied, message: reason}}

  defp resolver_error(reason),
    do: {:error, %Error{kind: :permission_denied, message: inspect(reason)}}

  defp replay_human_update(runtime, namespace, run_id) do
    key = %RunKey{namespace: namespace, run_id: run_id}

    with {:ok, current} <- FlowkitStore.read_run(runtime.store, key),
         :ok <- Runtime.verify_pinned(runtime, current),
         :ok <- ensure_private_resolver(runtime, current) do
      if current["status"] == "Running",
        do: pump_kernel(runtime, namespace, run_id),
        else: {:ok, current}
    end
  end

  defp ensure_private_resolver(runtime, run) do
    cond do
      run["status"] != "Running" ->
        :ok

      is_function(Map.get(runtime.registry.handlers, "kernel.resolve_context"), 1) ->
        :ok

      true ->
        {:error,
         %Error{
           kind: :permission_denied,
           message: "trusted resolver is not registered for private human update"
         }}
    end
  end

  @doc """
  Advances a kernel run one committed interpreter step per `pump_in` until it
  parks (`Waiting`/`Completed`), fails or errors; bounded fail-closed.
  """
  def pump_kernel(runtime, namespace, run_id), do: pump_kernel(runtime, namespace, run_id, 0)

  defp pump_kernel(_runtime, _namespace, _run_id, steps) when steps >= @max_kernel_steps do
    {:error,
     Error.invalid_definition("kernel pump exceeded #{@max_kernel_steps} steps without parking")}
  end

  defp pump_kernel(runtime, namespace, run_id, steps) do
    case pump_in(runtime, namespace, run_id) do
      {:ok, %{"status" => "Running"} = run} ->
        if kernel_branch_parked?(run),
          do: {:ok, run},
          else: pump_kernel(runtime, namespace, run_id, steps + 1)

      {:ok, run} ->
        {:ok, run}

      {:error, error} ->
        {:error, error}
    end
  end

  # A kernel run parked on an active branch plan (phase `orchestration`): the
  # branch engine owns progress, so the pump rests instead of looping. While
  # the plan runs but an entry step is still in progress the pump keeps
  # advancing — the orchestration is detached from the entry.
  defp kernel_branch_parked?(run) do
    is_map(run["branches"]) and kernel_phase(run) == "orchestration"
  end

  @doc "Fires a kernel run's due SLA timer through the interpreter's SLA branch."
  def kernel_tick(runtime, namespace, run_id, run) do
    timer = run["timer"]
    state = (run["projections"] || %{})["kernelState"] || %{}
    epoch = state["entryEpoch"] || 0
    now = Runtime.now_ms(runtime)

    cond do
      # A stale timer from a previous entry epoch cannot advance the run: the
      # interpreter only arms and consumes the SLA of its own entry epoch.
      timer == nil or timer["occurrence_id"] != "sla:#{epoch}" or now < timer["deadline"] ->
        {:ok, run}

      true ->
        case kernel_step(runtime, namespace, run, :sla_expire) do
          {:ok, %{"status" => "Running"}} -> pump_kernel(runtime, namespace, run_id)
          committed -> committed
        end
    end
  end

  # One interpreter step: restore from the committed snapshot, advance exactly
  # once, commit. `trigger` is a driver-initiated step — the SLA firing or the
  # durable branch join (E13) — that is not a pending command or an entry step.
  # `launch_restarts` bounds how many times the launch may re-park from fresh
  # after a concurrent kernel writer advanced the state under it (E13).
  defp kernel_step(runtime, _namespace, run, trigger \\ nil, launch_restarts \\ 0) do
    with {:ok, engine} <- kernel_engine(runtime, run) do
      trigger = trigger || branch_join_trigger(engine, run)

      advanced =
        if trigger == nil do
          FlowDefinition.advance(engine)
        else
          FlowDefinition.advance(engine, trigger)
        end

      case advanced do
        {:cont, engine} ->
          commit_kernel(runtime, run, engine, "Running")

        {:parked, engine} ->
          park_kernel(runtime, run, engine, launch_restarts)

        {:abort, engine, message} ->
          fail_kernel(runtime, run, engine, message)
      end
    end
  end

  # The interpreter parked: settle stale orchestration scopes (the durable
  # equivalent of the cancelled-scope tick arm), then open a durable branch
  # plan for a pending orchestration (the durable equivalent of
  # `wait_planned` + the plan materialization), or rest at the park status.
  # `launch_restarts` bounds the launch's re-parks from fresh (E13).
  defp park_kernel(runtime, run, engine, launch_restarts) do
    engine = FlowDefinition.supersede_stale(engine)

    case branch_launch(engine, run) do
      nil ->
        commit_kernel(runtime, run, engine, parked_status(engine, run))

      job_key ->
        launch_plan(runtime, run, engine, job_key, launch_restarts)
    end
  end

  defp parked_status(engine, run) do
    cond do
      engine.completed ->
        "Completed"

      branch_pending?(engine, run) ->
        # Parked on an active branch plan: the run stays Running (branch
        # claims require it) while the interpreter makes no progress and the
        # parent consumes no activity slot.
        "Running"

      true ->
        "Waiting"
    end
  end

  defp branch_pending?(engine, run),
    do:
      is_map(run["branches"]) or
        Enum.any?(engine.orchestrations, fn {_key, job} ->
          job.epoch == engine.entry_epoch and job.phase == :plan
        end)

  # The first orchestration job in authored order whose epoch is current and
  # whose plan has not materialized yet; nil while a plan is already active
  # (one plan per run) — the remaining jobs queue behind it.
  defp branch_launch(engine, run) do
    if is_map(run["branches"]) do
      nil
    else
      Enum.find(engine.orchestration_order, fn key ->
        case Map.get(engine.orchestrations, key) do
          %{epoch: epoch, phase: :plan} when epoch == engine.entry_epoch -> true
          _ -> false
        end
      end)
    end
  end

  # Opens the durable branch plan for a materialized orchestration: the plan
  # handler runs (the `wait_planned` equivalent), then one branch per planned
  # task fans out in authored order — atomically with the interpreter state's
  # commit, as one launch commit: the persistence upgrade, the post-plan
  # kernel state and the Running status ride the fan-out commit as an overlay
  # that `Branch.fan_out` re-applies to every CAS retry's fresh re-read. A
  # degraded plan (handler error, limit violation) re-parks without a plan.
  defp launch_plan(runtime, run, engine, job_key, launch_restarts)

  # The launch kept losing the window to concurrent kernel writers past the
  # restart bound: fail closed with the stale-base diagnostic. The committed
  # kernel state is the other writer's — the overlay never overwrote it — and
  # the driver can re-pump the run from there.
  defp launch_plan(_runtime, _run, _engine, _job_key, launch_restarts)
       when launch_restarts >= @max_launch_restarts do
    {:error, stale_kernel_base_error()}
  end

  defp launch_plan(runtime, run, engine, job_key, launch_restarts) do
    engine = FlowDefinition.plan_job(engine, job_key)

    case Map.get(engine.orchestrations, job_key) do
      %{phase: :tasks} = job ->
        task_ids = Enum.map(job.tasks, & &1["id"])

        opts = [overlay: kernel_launch_overlay(runtime, engine, run)] ++ branch_plan_opts(job)

        case Branch.fan_out(runtime, run, job.step.ref, "entry", job_key, task_ids, opts) do
          {:ok, %{run: committed}} ->
            {:ok, committed}

          # A concurrent kernel writer (a Runtime.update accept, an SLA tick)
          # advanced the committed kernel state inside the launch window: the
          # overlay refused to overwrite it. Re-park from the fresh snapshot —
          # the plan activity runs again from the advanced state
          # (at-least-once) and supersession applies legally when the update
          # moved the entry epoch.
          {:error, %Error{kind: :stale_kernel_base}} ->
            re_park_from_fresh(runtime, run, launch_restarts)

          {:error, error} ->
            {:error, error}
        end

      _ ->
        commit_kernel(runtime, run, engine, parked_status(engine, run))
    end
  end

  # Re-parks after a stale-base abort: the fresh snapshot owns the truth. If
  # the concurrent writer's own launch landed (or the run went terminal) the
  # branch engine or terminal state owns progress now — commit nothing else
  # and let supersession handle the stale scope legally. Otherwise the pump
  # advances one committed step from fresh (pending commands apply here) and
  # re-parks, which re-runs the plan activity from the advanced state.
  defp re_park_from_fresh(runtime, run, launch_restarts) do
    key = %RunKey{namespace: run["pin"]["namespace"], run_id: run["pin"]["run_id"]}

    with {:ok, fresh} <- FlowkitStore.read_run(runtime.store, key) do
      if is_map(fresh["branches"]) or fresh["status"] in ["Completed", "Failed", "Cancelled"] do
        {:ok, fresh}
      else
        kernel_step(runtime, run["pin"]["namespace"], fresh, nil, launch_restarts + 1)
      end
    end
  end

  # The branch plan of a kernel orchestration: each planned task is an
  # ordinary branch task whose handler is the registered `kernel.branch_task`
  # activity. The branch input is persisted canonical JSON, so it carries the
  # wire (string-keyed) task-activity shape; the worker adapter maps it onto
  # the interpreter's atom-keyed task-activity input. The join feeds the
  # interpreter directly (no downstream task).
  @kernel_branch_task "kernel.branch_task"

  defp branch_plan_opts(job) do
    tasks = Map.new(job.tasks, fn task -> {task["id"], task} end)

    [
      handler: @kernel_branch_task,
      entry_epoch: job.epoch,
      limit: job.limits.max_concurrency,
      fail_fast: job.limits.fail_fast,
      # The registration may carry a branch retry policy (the Deepkode
      # `engineering` registration retries a retryable attempt — a bridge or
      # Deepkode process failure mid-activity — while keeping the same
      # occurrence/effect identity so Deepkode's activity-state replay
      # resolves the same operation key). Parity fixtures carry none and keep
      # the one-attempt default.
      retry: registration_retry(job.registration),
      timeout_ms: registration_timeout_ms(job.registration),
      input_builder: fn task_id, _position ->
        task = Map.fetch!(tasks, task_id)

        %{
          "taskId" => task_id,
          "agent" => task["agent"],
          "entryEpoch" => job.epoch,
          "stepIndex" => job.index,
          "input" => task["input"] || %{}
        }
      end,
      join_handler: nil
    ]
  end

  defp registration_retry(registration) when is_map(registration) do
    case registration["retry"] || registration[:retry] do
      %{"maxAttempts" => attempts} = retry when is_integer(attempts) and attempts >= 1 ->
        %{
          "maxAttempts" => attempts,
          "backoffMs" => retry["backoffMs"] || 0,
          "multiplier" => retry["multiplier"] || 2.0,
          "maxBackoffMs" => retry["maxBackoffMs"] || 0
        }

      _ ->
        nil
    end
  end

  defp registration_retry(_registration), do: nil

  defp registration_timeout_ms(registration) when is_map(registration) do
    case registration["timeoutMs"] || registration[:timeoutMs] do
      timeout_ms when is_integer(timeout_ms) and timeout_ms > 0 -> timeout_ms
      _other -> nil
    end
  end

  defp registration_timeout_ms(_registration), do: nil

  # The join decision on a settled plan, then the interpreter continues on the
  # committed snapshot: the join feeding may synthesize (with a gate command)
  # or supersede a stale scope, and further orchestration jobs queue behind.
  defp join_and_continue(runtime, namespace, run) do
    with {:ok, joined} <- Branch.recover_run(runtime, namespace, run) do
      pump_kernel(runtime, namespace, joined["pin"]["run_id"])
    end
  end

  # A driver trigger for a recorded branch join: any orchestration job still
  # parked post-plan whose join key is recorded in the committed history
  # (recorded atomically with the join row). Feeding is exactly-once — the
  # job leaves the interpreter's state when its join has been consumed.
  defp branch_join_trigger(engine, run) do
    if is_map(run["branches"]) do
      nil
    else
      Enum.find_value(engine.orchestration_order, fn key ->
        case Map.get(engine.orchestrations, key) do
          %{phase: phase} when phase in [:plan, :tasks] ->
            case recorded_join(run, key) do
              nil -> nil
              outcome -> {:branch_join, key, outcome}
            end

          _ ->
            nil
        end
      end)
    end
  end

  defp recorded_join(run, key) do
    Enum.find_value(run["history"] || [], fn entry ->
      if entry["kind"] == "BRANCH_JOINED" and entry["data"]["joinKey"] == key,
        do: entry["data"]["outcome"]
    end)
  end

  defp kernel_phase(run),
    do: ((run["projections"] || %{})["kernelState"] || %{})["phase"]

  # Kernel runs persist through the native v2 snapshot fields once their
  # orchestration opens a branch plan (branch claims and plan rows require
  # it; the branch engine gates on the runtime's native-v2 protocol).
  defp kernel_persistence do
    %{
      "inputVersion" => 2,
      "policyVersion" => 2,
      "branchVersion" => 2,
      "execution" => %{"version" => 2, "attemptBudget" => nil, "branchExecution" => true}
    }
  end

  # The kernel launch overlay: the native v2 persistence upgrade, the
  # interpreter's post-plan state and the Running park status, folded into
  # the fan-out commit (`Branch.fan_out` re-applies it to every CAS retry's
  # fresh re-read) — the whole launch is one commit, so a concurrent run
  # advance cannot persist a stale pre-plan interpreter state behind the
  # plan, fail the retry with a branch-execution capability error, or race
  # a second commit against a concurrent branch claim.
  #
  # The overlay pins the kernel state the launch was planned on: the
  # committed snapshot the interpreter advanced from. If a concurrent kernel
  # writer — a `Runtime.update` accept, an SLA tick — has advanced the
  # committed kernel state by the time a CAS retry re-reads the run,
  # re-applying the overlay would overwrite that advance (and recompute the
  # notification intents from the stale events), so the overlay refuses with
  # a typed diagnostic and the launch re-parks from fresh. A revision bump
  # without a kernel-state change (a bookkeeping writer) keeps fan-out's
  # revision-conflict retry.
  defp kernel_launch_overlay(runtime, engine, run) do
    base = (run["projections"] || %{})["kernelState"]

    fn fresh ->
      fresh_state = (fresh["projections"] || %{})["kernelState"]

      if fresh_state == base do
        fresh
        |> kernel_persistence_upgrade()
        |> then(&embed_kernel_state(runtime, &1, engine))
        |> Map.put("stage", engine.state["stage"])
        |> Map.put("operation_index", 0)
        |> Map.put("status", "Running")
      else
        {:error, stale_kernel_base_error()}
      end
    end
  end

  # The executor-side diagnostic kind for the launch overlay's stale base:
  # the store taxonomy mirrors the Rust RuntimeError variants, and this
  # concurrency diagnostic is local to the E13 kernel bridge.
  defp stale_kernel_base_error do
    %Error{
      kind: :stale_kernel_base,
      message:
        "kernel launch overlay refused to overwrite a kernel state advanced by " <>
          "another writer inside the launch window"
    }
  end

  # Branch claims and plan rows require the native v2 snapshot fields; the
  # upgrade is idempotent (a re-park after a joined plan keeps its fields).
  defp kernel_persistence_upgrade(run) do
    if is_map(run["persistence"]),
      do: run,
      else: Map.put(run, "persistence", kernel_persistence())
  end

  defp commit_kernel(runtime, run, engine, status) do
    updated =
      embed_kernel_state(runtime, run, engine)
      |> Map.put("stage", engine.state["stage"])
      |> Map.put("operation_index", 0)
      |> Map.put("status", status)

    Runtime.commit_run(runtime, updated, "kernel:#{run["revision"]}", nil, [])
  end

  defp fail_kernel(runtime, run, engine, message) do
    message = kernel_failure_message(message)

    updated =
      embed_kernel_state(runtime, run, engine)
      |> Map.put("stage", engine.state["stage"])
      |> Map.put("operation_index", 0)
      |> Map.put("status", "Failed")

    updated = push_history(runtime, updated, "kernel_failed", %{"message" => message})

    Runtime.commit_run(runtime, updated, "kernel:#{run["revision"]}", %{"status" => "failed"}, [])
  end

  # Kernel handlers can return a plain string, a structured map, or an
  # ActivityError. History/fingerprint data must stay canonical JSON, so
  # normalize every failure reason to a bounded string before committing.
  defp kernel_failure_message(message) when is_binary(message), do: message

  defp kernel_failure_message(%FlowkitExec.ActivityError{message: message})
       when is_binary(message),
       do: message

  defp kernel_failure_message(%{message: message}) when is_binary(message), do: message
  defp kernel_failure_message(other), do: inspect(other)

  # Encodes the interpreter state into the snapshot's native fields. The
  # committed history carries every notification intent as data (delivery
  # stays with the consumer); the timer carries the armed SLA deadline of the
  # current entry epoch only.
  defp embed_kernel_state(runtime, run, engine) do
    previous = (run["projections"] || %{})["kernelState"] || %{}
    events = FlowDefinition.events(engine)
    intents = kernel_intents(events)
    new_intents = Enum.drop(intents, previous["intentCount"] || 0)

    kernel_state =
      FlowDefinition.export(engine)
      |> Map.put("definitionOrders", previous["definitionOrders"] || %{})
      |> Map.put("kernelDefinitionHash", previous["kernelDefinitionHash"])
      |> Map.put("intentCount", length(intents))
      |> preserve_private_update_notes(previous)

    run =
      run
      |> Map.put("projections", Map.put(run["projections"] || %{}, "kernelState", kernel_state))
      |> Map.put("timer", kernel_timer(runtime, run, engine))

    if new_intents == [] do
      run
    else
      intents_history =
        Enum.reduce(new_intents, run["history"] || [], fn intent, history ->
          history ++
            [
              %{
                "sequence" => length(history),
                "at" => Runtime.now_ms(runtime),
                "kind" => "notification_intent",
                "data" => intent
              }
            ]
        end)

      Map.put(run, "history", intents_history)
    end
  end

  # The interpreter transition event projects only action/actorId. Preserve the
  # bounded private human Update note on the matching stored transition command
  # from the queued private envelope; generic updates never carry provenance
  # and keep their wire shape.
  defp preserve_private_update_notes(kernel_state, previous) do
    notes =
      (previous["commands"] || [])
      |> Enum.reduce(%{}, fn envelope, acc ->
        provenance = envelope["provenance"]
        command = envelope["command"] || %{}
        note = command["note"]

        if is_map(provenance) and provenance["kind"] == "private-human-update" and
             is_binary(note) and note != "" do
          Map.put(acc, envelope["operationId"], note)
        else
          acc
        end
      end)

    if map_size(notes) == 0 do
      kernel_state
    else
      events =
        Enum.map(kernel_state["events"] || [], fn
          %{"t" => "transition", "operationId" => operation_id, "command" => command} = event ->
            case Map.get(notes, operation_id) do
              nil ->
                event

              note ->
                if command["note"] == note,
                  do: event,
                  else: put_in(event, ["command", "note"], note)
            end

          event ->
            event
        end)

      Map.put(kernel_state, "events", events)
    end
  end

  defp kernel_timer(runtime, run, engine) do
    previous = run["timer"]
    epoch = engine.entry_epoch

    cond do
      # Only the current entry's armed SLA produces a timer (workflow.ts:454
      # anchors the deadline at the arm moment, per entry epoch): a stale
      # epoch deadline neither arms the next entry nor mints its timer here.
      not FlowDefinition.sla_armed?(engine) ->
        nil

      is_map(previous) and previous["occurrence_id"] == "sla:#{epoch}" ->
        # keep the armed absolute deadline across re-parks
        previous

      true ->
        %{
          "occurrence_id" => "sla:#{epoch}",
          "deadline" => Runtime.now_ms(runtime) + engine.sla_deadline[:ms],
          "next" => nil
        }
    end
  end

  # Ordered notification intents carried by the interpreter's events.
  defp kernel_intents(events) do
    Enum.flat_map(events, fn
      %{"t" => "sla_notification"} = event ->
        [
          %{
            "operationKey" => event["operationKey"],
            "template" => event["template"],
            "channels" => event["channels"]
          }
        ]

      %{"t" => "transition"} = event ->
        Enum.map(event["notifications"] || [], fn notification ->
          intent = %{
            "template" => notification["template"],
            "channels" => notification["channels"]
          }

          if notification["to"], do: Map.put(intent, "to", notification["to"]), else: intent
        end)

      _event ->
        []
    end)
  end

  defp accept_kernel_update(runtime, namespace, run, operation_id, origin, command, fingerprint) do
    cond do
      origin not in ["human", "signal"] ->
        {:error, Error.invalid_definition(~s(unsupported update origin "#{origin}"))}

      run["status"] not in ["Running", "Waiting"] ->
        {:error, Error.invalid_definition("run is #{run["status"]} and cannot accept updates")}

      true ->
        with {:ok, engine} <- kernel_engine(runtime, run) do
          engine = FlowDefinition.enqueue(engine, {:apply, origin, operation_id, command})

          updated =
            embed_kernel_state(runtime, run, engine)
            |> Map.put("stage", engine.state["stage"])
            |> Map.put("operation_index", 0)
            |> Map.put("status", "Running")

          with {:ok, committed} <-
                 Runtime.commit_run_with_id(
                   runtime,
                   updated,
                   "kernel-update:" <> operation_id,
                   fingerprint,
                   %{"status" => "accepted"},
                   []
                 ) do
            if committed["status"] == "Running",
              do: pump_kernel(runtime, namespace, committed["pin"]["run_id"]),
              else: {:ok, committed}
          end
        end
    end
  end

  # Restores the interpreter from the committed snapshot: the pinned raw
  # definition re-decodes with the snapshot's ordered-key lists and the
  # re-registered consumer handlers.
  defp kernel_engine(runtime, run) do
    raw = run["kernel_definition"]
    state = (run["projections"] || %{})["kernelState"] || %{}
    orders = state["definitionOrders"] || %{}

    with {:ok, decoded} <- decode_kernel_definition(raw, orders),
         :ok <- verify_kernel_definition(state, raw) do
      {:ok, FlowDefinition.restore(state, decoded, kernel_handlers(runtime))}
    end
  end

  defp kernel_initial_run(runtime, definition, envelope, hash, run_id, namespace, now, state) do
    %{
      "pin" => %{
        "namespace" => namespace,
        "workflow_id" => envelope["workflow_id"],
        "run_id" => run_id,
        "definition_id" => envelope["definition_id"],
        "version" => envelope["version"],
        "definition_hash" => hash,
        "handler_registry_version" => runtime.registry.version,
        "snapshot" => envelope
      },
      "kernel_definition" => definition,
      "input" => state["subject"],
      "status" => "Running",
      "stage" => state["state"]["stage"],
      "operation_index" => 0,
      "revision" => 0,
      "activities" => %{},
      "wait" => nil,
      "timer" => nil,
      "history" => [],
      "projections" => %{"kernelState" => state},
      "terminal_output" => nil,
      "reconciliation_required" => false,
      "created_at" => now,
      "updated_at" => now,
      "occurrence_counters" => %{},
      "signal_inbox" => []
    }
  end

  # The durable envelope of a kernel run: the durable-operation view of the
  # same definition (no operations — the interpreter owns the advance), valid
  # `flowkit.durable/v1` for pin verification and the Rust `DurableDefinition`.
  defp kernel_envelope(definition) do
    %{
      "format" => "flowkit.durable/v1",
      "workflow_id" => definition["id"],
      "definition_id" => definition["id"],
      "version" => definition["version"],
      "initial_stage" => definition["initialStage"] || definition["initial_stage"],
      "stages" =>
        Map.new(definition["stages"] || %{}, fn {name, stage} ->
          {name, %{"terminal" => stage["final"] == true}}
        end),
      "capabilities" => ["kernel-flowdefinition"]
    }
  end

  defp decode_kernel_definition(raw, orders) when is_map(raw) do
    {:ok, FlowDefinition.Definition.decode!(raw, orders)}
  rescue
    error -> {:error, Error.invalid_definition(Exception.message(error))}
  end

  defp decode_kernel_definition(_raw, _orders),
    do: {:error, Error.invalid_definition("kernel run without a pinned kernel definition")}

  defp verify_kernel_definition(state, raw) do
    case state["kernelDefinitionHash"] do
      nil ->
        :ok

      pinned ->
        case Canonical.sha256_pin(raw) do
          {:ok, ^pinned} -> :ok
          {:ok, _other} -> {:error, Error.pin_mismatch()}
          {:error, error} -> {:error, Error.invalid_definition(inspect(error))}
        end
    end
  end

  # Kernel activities are registered activities: `kernel.<role>` names in the
  # pinned runtime registry build the interpreter's Handlers at restore time,
  # fenced by the registry version. Notification delivery stays with the
  # consumer — intents persist as history data and are never dispatched.
  defp kernel_handlers(%Runtime{registry: registry}) do
    handlers = registry.handlers

    %FlowDefinition.Handlers{
      policies: kernel_named(handlers, "kernel.policy:"),
      guards: kernel_named(handlers, "kernel.guard:"),
      rules: kernel_named(handlers, "kernel.rule:"),
      orchestrators: kernel_named(handlers, "kernel.orchestrator:"),
      system_step: handlers["kernel.system_step"],
      ai_step: handlers["kernel.ai_step"],
      resolve_context: handlers["kernel.resolve_context"],
      record_transition: handlers["kernel.record_transition"],
      record_stage_ready: handlers["kernel.record_stage_ready"],
      plan: handlers["kernel.plan"],
      task: handlers["kernel.task"],
      synthesize: handlers["kernel.synthesize"]
    }
  end

  defp kernel_named(handlers, prefix) do
    Map.new(
      Enum.filter(handlers, fn {name, _} -> String.starts_with?(name, prefix) end),
      fn {name, handler} ->
        {binary_part(name, byte_size(prefix), byte_size(name) - byte_size(prefix)), handler}
      end
    )
  end
end
