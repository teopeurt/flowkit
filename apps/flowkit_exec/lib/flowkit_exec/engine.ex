defmodule FlowkitExec.Engine do
  @moduledoc """
  Runtime engine operations beyond the pump: durable signals, timer/wait ticks
  and logical queue validation (Rust `Runtime::signal`, `Runtime::tick`,
  `Runtime::expire` and the queue-routing part of `validate_definition`).

  An accepted signal persists atomically in one commit: the receipt, the
  `eventApplied` history entry and the stage advance land together, on the
  direct path (run parked on its wait) and on the early-buffered path (receipt
  stored unapplied, applied when the wait opens). A late or invalid signal is
  buffered unapplied; when it arrives past the wait deadline it also drives the
  expiry transition (`waitExpired` + `WAIT_EXPIRED` history, `onExpiry` stage).
  """

  alias FlowkitExec.{Bindings, Recovery, Runtime}
  alias FlowkitStore.{Error, RunKey}

  @max_event_bytes 1024 * 1024

  ## Signals (Rust `Runtime::signal`)

  @doc """
  Delivers an event to a run: accepted while the matching wait is open and
  before its deadline (applied inline), buffered otherwise. Idempotent per
  `event_id` through the store's operation replay.
  """
  def signal(
        runtime,
        namespace,
        run_id,
        event_id,
        occurrence_id,
        event_type,
        correlation,
        payload
      )
      when is_binary(event_id) and is_binary(occurrence_id) and is_binary(event_type) do
    content = %{
      "eventId" => event_id,
      "occurrenceId" => occurrence_id,
      "eventType" => event_type,
      "correlation" => correlation,
      "payload" => payload
    }

    with {:ok, encoded} <- FlowkitLang.Canonical.encode(content),
         :ok <- check_event_size(encoded),
         {:ok, fingerprint} <- FlowkitLang.Canonical.sha256_pin(content),
         {:ok, run} <-
           FlowkitStore.read_run(runtime.store, %RunKey{namespace: namespace, run_id: run_id}),
         {:ok, nil} <-
           FlowkitStore.replay_operation(
             runtime.store,
             %RunKey{namespace: namespace, run_id: run_id},
             "signal:" <> event_id,
             fingerprint
           ) do
      apply_signal(runtime, run, content, fingerprint)
    else
      {:ok, %FlowkitStore.CommitResult{} = replayed} ->
        with {:ok, current} <-
               FlowkitStore.read_run(runtime.store, %RunKey{namespace: namespace, run_id: run_id}),
             :ok <- replay_pump(runtime, namespace, run_id, current) do
          {:ok, replayed.run}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp check_event_size(encoded) when byte_size(encoded) <= @max_event_bytes, do: :ok

  defp check_event_size(_encoded), do: {:error, Error.limit_exceeded("maxEventBytes")}

  defp replay_pump(runtime, namespace, run_id, current) do
    if current["status"] == "Running" and
         current["pin"]["handler_registry_version"] == runtime.registry.version do
      case Recovery.pump_in(runtime, namespace, run_id) do
        {:ok, _} -> :ok
        {:error, error} -> {:error, error}
      end
    else
      :ok
    end
  end

  defp apply_signal(runtime, run, content, fingerprint) do
    now = Runtime.now_ms(runtime)
    native = not Bindings.legacy_run?(run)
    wait = run["wait"]

    valid? =
      wait != nil and wait["occurrence_id"] == content["occurrenceId"] and
        wait["event_type"] == content["eventType"] and
        wait["correlation"] == content["correlation"]

    before_deadline? = wait != nil and now < wait["deadline"]

    run =
      if not before_deadline? and wait != nil do
        run =
          run
          |> Map.put("wait", nil)
          |> maybe_push_wait_expired(runtime, wait, native)
          |> Map.merge(%{
            "stage" => wait["on_expiry"],
            "operation_index" => 0,
            "status" => "Running"
          })

        Recovery.push_history(runtime, run, "WAIT_EXPIRED", nil)
      else
        run
      end

    if not valid? or not before_deadline? do
      receipt = %{
        "event_id" => content["eventId"],
        "key" => %{
          "namespace" => run["pin"]["namespace"],
          "run_id" => run["pin"]["run_id"]
        },
        "occurrence_id" => content["occurrenceId"],
        "event_type" => content["eventType"],
        "correlation" => content["correlation"],
        "payload" => content["payload"],
        "received_at" => now,
        "applied" => false
      }

      run = Map.update(run, "signal_inbox", [receipt], &(&1 ++ [receipt]))
      committed = commit_signal(runtime, run, content, fingerprint, %{"status" => "late"})

      with {:ok, committed} <- committed do
        if before_deadline? do
          {:ok, committed}
        else
          case Recovery.pump_in(runtime, run["pin"]["namespace"], run["pin"]["run_id"]) do
            {:ok, _} -> {:ok, committed}
            {:error, error} -> {:error, error}
          end
        end
      end
    else
      receipt = %{
        "event_id" => content["eventId"],
        "key" => %{
          "namespace" => run["pin"]["namespace"],
          "run_id" => run["pin"]["run_id"]
        },
        "occurrence_id" => content["occurrenceId"],
        "event_type" => content["eventType"],
        "correlation" => content["correlation"],
        "payload" => content["payload"],
        "received_at" => now,
        "applied" => true
      }

      run =
        run
        |> Map.update("signal_inbox", [receipt], &(&1 ++ [receipt]))
        |> maybe_push_event_applied(runtime, content, native)
        |> Map.merge(%{
          "stage" => wait["on_success"],
          "operation_index" => 0,
          "wait" => nil,
          "status" => "Running"
        })

      with {:ok, committed} <-
             commit_signal(runtime, run, content, fingerprint, %{"status" => "accepted"}) do
        case Recovery.pump_in(runtime, run["pin"]["namespace"], run["pin"]["run_id"]) do
          {:ok, _} -> {:ok, committed}
          {:error, error} -> {:error, error}
        end
      end
    end
  end

  defp maybe_push_wait_expired(run, runtime, wait, native) do
    if native do
      Recovery.push_history(runtime, run, "waitExpired", %{
        "occurrenceId" => wait["occurrence_id"],
        "eventType" => wait["event_type"]
      })
    else
      run
    end
  end

  defp maybe_push_event_applied(run, runtime, content, native) do
    if native do
      Recovery.push_history(runtime, run, "eventApplied", %{
        "eventId" => content["eventId"],
        "occurrenceId" => content["occurrenceId"],
        "eventType" => content["eventType"],
        "payload" => content["payload"]
      })
    else
      Recovery.push_history(runtime, run, "event.received", content["payload"])
    end
  end

  defp commit_signal(runtime, run, content, fingerprint, result) do
    Runtime.commit_run_with_id(
      runtime,
      run,
      "signal:" <> content["eventId"],
      fingerprint,
      result,
      []
    )
  end

  ## Ticks (Rust `Runtime::tick` / `Runtime::expire`)

  @doc "Fires due work parked on a run: a wait past its deadline expires to `onExpiry`, a timer past its deadline advances to its next stage."
  def tick(runtime, namespace, run_id) do
    with {:ok, run} <-
           FlowkitStore.read_run(runtime.store, %RunKey{namespace: namespace, run_id: run_id}) do
      now = Runtime.now_ms(runtime)

      cond do
        Recovery.kernel_run?(run) ->
          Recovery.kernel_tick(runtime, namespace, run_id, run)

        run["wait"] != nil and now >= run["wait"]["deadline"] ->
          with {:ok, _} <- expire_wait(runtime, run) do
            Recovery.pump_in(runtime, namespace, run_id)
          end

        run["timer"] != nil and now >= run["timer"]["deadline"] ->
          with {:ok, _} <- fire_timer(runtime, run) do
            Recovery.pump_in(runtime, namespace, run_id)
          end

        true ->
          {:ok, run}
      end
    end
  end

  defp expire_wait(runtime, run) do
    wait = run["wait"]
    native = not Bindings.legacy_run?(run)

    updated =
      run
      |> Map.put("wait", nil)
      |> maybe_push_wait_expired(runtime, wait, native)
      |> Map.merge(%{"stage" => wait["on_expiry"], "operation_index" => 0, "status" => "Running"})

    updated = Recovery.push_history(runtime, updated, "WAIT_EXPIRED", nil)

    Runtime.commit_run(runtime, updated, "wait-expiry", %{"status" => "expired"}, [])
  end

  defp fire_timer(runtime, run) do
    timer = run["timer"]

    case timer["next"] do
      nil ->
        {:error, Error.invalid_definition("timer missing next stage")}

      next ->
        updated =
          run
          |> Map.put("timer", nil)
          |> Map.merge(%{"stage" => next, "operation_index" => 0, "status" => "Running"})

        Runtime.commit_run(runtime, updated, "timer", nil, [])
    end
  end

  ## Logical queue validation (Rust `validate_definition`, queue routing)

  @doc """
  Validates authored logical queues on a definition: only activity operations
  may carry a `queue`, the value must be a stable identifier and authoring one
  requires the `task-queues` capability. Returns `%{op_id => queue}` for every
  activity.
  """
  def validate_queue(definition) when is_map(definition) and not is_struct(definition) do
    capabilities = MapSet.new(definition["capabilities"] || [])
    stages = definition["stages"] || %{}

    Enum.reduce_while(Enum.sort(Map.keys(stages)), {:ok, %{}}, fn stage_name, acc ->
      {:ok, queues} = acc
      operations = get_in(stages, [stage_name, "operations"]) || []

      operations
      |> Enum.reduce_while({:ok, queues}, fn operation, {:ok, queues} ->
        case check_operation_queue(operation, capabilities) do
          :ok -> {:cont, {:ok, Map.put(queues, operation["id"], operation["queue"])}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, queues} -> {:cont, {:ok, queues}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  def validate_queue(_definition),
    do: {:error, %{code: :INVALID_DEFINITION}}

  defp check_operation_queue(operation, capabilities) do
    cond do
      not (is_map(operation) and not is_struct(operation)) ->
        {:error, %{code: :INVALID_DEFINITION}}

      operation["kind"] != "activity" and Map.has_key?(operation, "queue") ->
        {:error, %{code: :INVALID_DEFINITION}}

      operation["kind"] != "activity" ->
        :ok

      operation["queue"] == nil ->
        :ok

      not valid_stable_id?(operation["queue"]) ->
        {:error, %{code: :INVALID_DEFINITION}}

      MapSet.member?(capabilities, "task-queues") ->
        :ok

      true ->
        {:error, %{code: :MISSING_CAPABILITY, capability: "task-queues"}}
    end
  end

  @doc "Whether a queue name is a valid stable identifier (Rust `valid_stable_id`): non-empty, at most 128 bytes, first byte ASCII alphanumeric and later bytes alphanumeric or one of . _ : - ."
  def valid_stable_id?(value) when is_binary(value) and byte_size(value) in 1..128 do
    <<first, rest::binary>> = value
    ascii_alphanumeric?(first) and valid_id_rest?(rest)
  end

  def valid_stable_id?(_value), do: false

  defp ascii_alphanumeric?(byte) do
    byte in ?0..?9 or byte in ?A..?Z or byte in ?a..?z
  end

  defp valid_id_rest?(""), do: true

  defp valid_id_rest?(<<byte, rest::binary>>) do
    (ascii_alphanumeric?(byte) or byte in [?., ?_, ?:, ?-]) and valid_id_rest?(rest)
  end
end
