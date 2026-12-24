defmodule FlowkitExec.Service.Handler do
  @moduledoc """
  The bounded contract handlers behind the `FlowkitExecutor.Executor` gRPC
  surface. Every handler calls only the existing FlowkitExec
  `Runtime`/`Engine`/`Cancellation` APIs and the store's read paths — no
  execution semantics are implemented here (E18 invariant).

  Streaming is transport, not semantics: `stream/7` re-reads the run from the
  store on every step (PostgreSQL is the only source of run state), emits
  persisted history entries and revision snapshots, and ends the stream at a
  terminal status or at a park. Every stream is bounded by `max_events` and
  `timeout_ms` (the service configuration clamps the caller's request).
  """

  alias FlowkitExec.{Cancellation, Engine, Runtime}
  alias FlowkitStore.{Error, RunKey}

  alias FlowkitExecutor.{
    CancelResponse,
    PollResponse,
    RunEvent,
    SignalResponse,
    StartRunResponse,
    StatusResponse,
    TickResponse
  }

  @terminal_statuses ["Completed", "Failed", "Cancelled", "Terminated"]

  ## Unary contract handlers

  @doc "Runtime.start over the pinned definition (StartRun)."
  def start_run(stream, request) do
    runtime = runtime!(stream)

    definition = decode_json!(request.definition_json)
    input = decode_json!(request.input_json)

    %StartRunResponse{}
    |> put_run(fn ->
      Runtime.start(runtime, definition, request.run_id, input, request.namespace)
    end)
  end

  @doc "Engine.signal (Signal)."
  def signal(stream, request) do
    runtime = runtime!(stream)
    payload = decode_json!(request.payload_json)

    %SignalResponse{}
    |> put_run(fn ->
      Engine.signal(
        runtime,
        request.namespace,
        request.run_id,
        request.event_id,
        request.occurrence_id,
        request.event_type,
        request.correlation,
        payload
      )
    end)
  end

  @doc "Runtime.poll_and_execute_in (Poll). An unclaimed poll returns an empty run field."
  def poll(stream, request) do
    runtime = runtime!(stream)

    %PollResponse{}
    |> put_run(fn ->
      Runtime.poll_and_execute_in(
        runtime,
        request.namespace,
        poll_queue(request),
        poll_worker(request)
      )
    end)
  end

  @doc "Engine.tick (Tick)."
  def tick(stream, request) do
    runtime = runtime!(stream)

    %TickResponse{}
    |> put_run(fn -> Engine.tick(runtime, request.namespace, request.run_id) end)
  end

  @doc "Cancellation.cancel (Cancel). Durable fence first, local notification after."
  def cancel(stream, request) do
    runtime = runtime!(stream)

    %CancelResponse{}
    |> put_run(fn -> Cancellation.cancel(runtime, request.namespace, request.run_id) end)
  end

  @doc "A store read (Status): the run snapshot plus the interpreter projection."
  def status(stream, request) do
    runtime = runtime!(stream)

    case read_run(runtime, request.namespace, request.run_id) do
      {:ok, run} ->
        %StatusResponse{
          run_json: canonical!(run),
          kernel_state_json: canonical!(kernel_state(run))
        }

      {:error, error} ->
        raise_rpc(error)
    end
  end

  ## Streaming

  @doc "StreamEvents: history entries, revision snapshots and the terminal end."
  def stream_events(stream, request) do
    config = config!(stream)
    emit = fn event -> GRPC.Server.send_reply(stream, event) end

    stream(
      runtime!(stream),
      request.namespace,
      request.run_id,
      clamp(request.since_sequence, 0),
      clamp(request.max_events, config.stream_max_events),
      clamp(request.timeout_ms, config.stream_timeout_ms),
      emit,
      config.stream_poll_ms
    )
  end

  @doc """
  The stream loop itself (also the in-process entry used by the tests): reads
  the run from the store each step, emits `history` and `revision` events and
  ends on a `terminal` event, a park, the event cap or the deadline. Returns
  `{:ok, :terminated}` or `{:ok, :parked}` on natural ends and
  `{:ok, :bounded}`/`{:ok, :deadline}` when a bound stopped the stream first.
  """
  def stream(runtime, namespace, run_id, since, max_events, timeout_ms, emit, poll_ms \\ 25) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    state = %{last_seq: since, last_revision: nil, emitted: 0}

    loop(runtime, namespace, run_id, max_events, deadline, poll_ms, emit, state)
  end

  defp loop(runtime, namespace, run_id, max_events, deadline, poll_ms, emit, state) do
    cond do
      System.monotonic_time(:millisecond) >= deadline ->
        {:ok, :deadline}

      true ->
        case read_run(runtime, namespace, run_id) do
          {:ok, run} ->
            case emit_history(run, state, max_events, emit) do
              {:stop, _state} ->
                {:ok, :bounded}

              state ->
                step(runtime, namespace, run_id, run, max_events, deadline, poll_ms, emit, state)
            end

          # A mid-stream store failure translates exactly like the unary paths.
          {:error, error} ->
            raise_rpc(error)
        end
    end
  end

  defp step(runtime, namespace, run_id, run, max_events, deadline, poll_ms, emit, state) do
    cond do
      terminal?(run) ->
        emit.(%RunEvent{kind: "terminal", run_json: canonical!(run)})
        {:ok, :terminated}

      state.emitted >= max_events ->
        {:ok, :bounded}

      run["status"] != "Running" ->
        emit.(%RunEvent{kind: "revision", run_json: canonical!(run)})
        {:ok, :parked}

      run["revision"] != state.last_revision ->
        emit.(%RunEvent{kind: "revision", run_json: canonical!(run)})
        state = %{state | last_revision: run["revision"], emitted: state.emitted + 1}
        nap(poll_ms)
        loop(runtime, namespace, run_id, max_events, deadline, poll_ms, emit, state)

      true ->
        nap(poll_ms)
        loop(runtime, namespace, run_id, max_events, deadline, poll_ms, emit, state)
    end
  end

  defp emit_history(run, state, max_events, emit) do
    new_entries =
      (run["history"] || [])
      |> Enum.filter(fn entry -> entry["sequence"] >= state.last_seq end)
      |> Enum.sort_by(fn entry -> entry["sequence"] end)

    case Enum.reduce_while(new_entries, state, fn entry, state ->
           if state.emitted >= max_events do
             {:halt, {:stop, state}}
           else
             emit.(%RunEvent{
               kind: "history",
               sequence: entry["sequence"],
               history_json: canonical!(entry)
             })

             # last_revision is NOT advanced here: this revision's snapshot is
             # emitted by the step that follows, so history emission can never
             # suppress the run snapshot of the same revision.
             {:cont, %{state | last_seq: entry["sequence"] + 1, emitted: state.emitted + 1}}
           end
         end) do
      {:stop, state} -> {:stop, state}
      # completed: the plain accumulator
      state -> state
    end
  end

  defp nap(poll_ms), do: Process.sleep(poll_ms)

  ## Shared plumbing

  defp put_run(response, fun) do
    case fun.() do
      {:ok, run} when is_map(run) -> %{response | run_json: canonical!(run)}
      {:ok, nil} -> %{response | run_json: ""}
      {:error, error} -> raise_rpc(error)
    end
  end

  defp read_run(runtime, namespace, run_id) do
    FlowkitStore.read_run(runtime.store, %RunKey{namespace: namespace, run_id: run_id})
  end

  defp kernel_state(run), do: (run["projections"] || %{})["kernelState"] || %{}

  defp terminal?(run), do: run["status"] in @terminal_statuses

  defp poll_queue(%{queue: ""}), do: "default"
  defp poll_queue(%{queue: queue}), do: queue

  defp poll_worker(%{worker: ""}), do: "service-worker"
  defp poll_worker(%{worker: worker}), do: worker

  defp clamp(value, bound) when value > bound, do: bound
  defp clamp(value, _bound), do: value

  defp decode_json!(nil), do: %{}

  defp decode_json!(binary) when is_binary(binary) do
    case Jason.decode(binary) do
      {:ok, decoded} -> decoded
      {:error, error} -> rpc_error(:invalid_argument, "invalid JSON: #{Exception.message(error)}")
    end
  end

  defp canonical!(value) do
    case FlowkitLang.Canonical.encode(value) do
      {:ok, json} -> json
      {:error, error} -> rpc_error(:internal, "canonical encoding failed: #{inspect(error)}")
    end
  end

  # Both clauses raise the typed gRPC error; the return type is honest so the
  # error mapping stays a raise-only helper (no caller can depend on a value).
  @spec raise_rpc(Error.t() | term()) :: no_return()
  defp raise_rpc(%Error{} = error), do: raise_rpc(error.kind, error_message(error))
  defp raise_rpc(other), do: rpc_error(:internal, inspect(other))

  defp raise_rpc(kind, message) when is_atom(kind) do
    raise GRPC.RPCError, status: status_code(kind), message: message
  end

  defp status_code(:not_found), do: :not_found

  defp status_code(kind) when kind in [:invalid_definition, :invalid_binding],
    do: :invalid_argument

  defp status_code(kind) when kind in [:conflict, :contention, :duplicate_operation], do: :aborted

  defp status_code(kind)
       when kind in [:pin_mismatch, :handler_registry_mismatch, :unsupported_capability],
       do: :failed_precondition

  defp status_code(:limit_exceeded), do: :out_of_range
  defp status_code(:lease_lost), do: :aborted
  defp status_code(:cross_run_enqueue), do: :invalid_argument
  defp status_code(_other), do: :internal

  defp error_message(%Error{} = error) do
    base = error.message || Atom.to_string(error.kind)

    if error.reason do
      "#{base} (#{error.path}: #{error.reason})"
    else
      base
    end
  end

  defp rpc_error(status, message) do
    raise GRPC.RPCError, status: status, message: message
  end

  ## Configuration access (see FlowkitExec.Service.GrpcServer.build/0)

  defp runtime!(stream) do
    config!(stream).runtime
  end

  defp config!(stream) do
    key = {__MODULE__, :config, stream.server}

    case :persistent_term.get(key, :missing) do
      :missing ->
        raise GRPC.RPCError, status: :internal, message: "service configuration not registered"

      config ->
        config
    end
  end
end
