defmodule FlowkitExec.Service.Handler do
  @moduledoc """
  The bounded contract handlers behind the `FlowkitExecutor.Executor` gRPC
  surface. Every handler calls only the existing FlowkitExec
  `Runtime`/`Engine`/`Cancellation`/`Branch`/`Recovery` APIs and the store's
  read paths — no execution semantics are implemented here (E18 invariant).

  Streaming is transport, not semantics: `stream/7` re-reads the run from the
  store on every step (PostgreSQL is the only source of run state), emits
  persisted history entries and revision snapshots, and ends the stream at a
  terminal status or at a park. Every stream is bounded by `max_events` and
  `timeout_ms` (the service configuration clamps the caller's request).
  """

  alias FlowkitExec.{ActivityError, Branch, Cancellation, Engine, Heartbeat, Recovery, Runtime}
  alias FlowkitStore.{Error, RunKey}

  require Logger

  alias FlowkitExecutor.{
    CancelResponse,
    PollResponse,
    RunEvent,
    SignalResponse,
    StartRunResponse,
    StatusResponse,
    TickResponse,
    UpdateResponse,
    WorkResponse
  }

  @terminal_statuses ["Completed", "Failed", "Cancelled", "Terminated"]
  @max_revision 9_223_372_036_854_775_807
  @max_note_chars 4_000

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

  @doc """
  Runtime.start_kernel over a per-run runtime (StartKernel): the request
  reuses the StartRun shapes — `definition_json` carries the full
  FlowDefinition and `input_json` the subject — and the runtime is built by
  the service's `runtime_factory` when configured (the static runtime
  otherwise).
  """
  def start_kernel(stream, request) do
    definition = decode_json!(request.definition_json)
    subject = decode_json!(request.input_json)
    runtime = runtime_for(stream, request.namespace, request.run_id, subject)

    %StartRunResponse{}
    |> put_run(fn ->
      Runtime.start_kernel(runtime, definition, request.run_id, subject, request.namespace)
    end)
  end

  @doc """
  One kernel work unit (Work): claim/attempt/complete one branch task when one
  is runnable, otherwise pump the run (`Recovery.pump_in`) so the join and the
  interpreter advance. Returns the latest canonical run JSON and `worked`
  (state changed or a branch task was executed). Only served for kernel runs.
  """
  def work(stream, request) do
    base = runtime!(stream)
    namespace = request.namespace
    run_id = request.run_id
    worker = request.worker

    with {:ok, before} <- read_run(base, namespace, run_id),
         :ok <- ensure_kernel_run(before) do
      work_step(
        stream,
        runtime_for(stream, namespace, run_id, before["input"] || %{}),
        base,
        namespace,
        run_id,
        worker,
        before
      )
    else
      {:error, error} -> raise_rpc(error)
    end
  end

  defp work_step(stream, runtime, base, namespace, run_id, worker, before) do
    case Branch.claim(runtime, namespace, run_id, worker) do
      {:ok, nil} ->
        put_work(stream, fn ->
          with {:ok, after_run} <- Recovery.pump_in(runtime, namespace, run_id) do
            %WorkResponse{
              run_json: canonical!(after_run),
              worked: after_run["revision"] != before["revision"]
            }
          end
        end)

      {:ok, task} ->
        heartbeat = start_heartbeat(runtime, task)

        try do
          with {:ok, current} <- read_run(base, namespace, run_id),
               {:ok, outcome} <- Branch.attempt_outcome(runtime, task, current) do
            Heartbeat.stop(heartbeat)
            outcome = normalize_branch_outcome(outcome)

            case Branch.complete(runtime, task, outcome) do
              {:ok, %{run: committed}} ->
                %WorkResponse{run_json: canonical!(committed), worked: true}

              {:error, error} ->
                raise_rpc(error)
            end
          else
            {:error, error} -> raise_rpc(error)
          end
        after
          # A completed, aborted or crashed attempt never leaves an orphan
          # renewal: the heartbeat is already stopped before the outcome
          # commit, and this guarantees it on every raise/exit path.
          Heartbeat.stop(heartbeat)
        end

      {:error, error} ->
        raise_rpc(error)
    end
  end

  # A bare `{:error, message}` handler result becomes the typed ActivityError
  # the branch outcome commit needs; existing ActivityError values pass
  # through unchanged (the durable driver's adapter, lifted to the service).
  defp normalize_branch_outcome({:error, message}) when is_binary(message),
    do: {:error, ActivityError.failed(message)}

  defp normalize_branch_outcome(outcome), do: outcome

  # Work only ever advances a full-FlowDefinition kernel run: a portable run
  # (StartRun) has no branch plan and no kernel pump, so the request fails
  # typed instead of silently re-pumping an interpreted run.
  defp ensure_kernel_run(run) do
    if Recovery.kernel_run?(run),
      do: :ok,
      else:
        {:error,
         Error.capability(
           "kernel-work",
           "run.kind",
           "Work is only served for kernel runs started through StartKernel."
         )}
  end

  # Raise-only: the caller's `with`/closure hands every error back here.
  defp put_work(_stream, fun) do
    case fun.() do
      %WorkResponse{} = response -> response
      {:error, error} -> raise_rpc(error)
    end
  end

  @doc """
  Private human Update: authenticates the host token before any run disclosure,
  validates the canonical expected revision, request scope and optional bounded
  note, uses the per-run runtime and delegates the enforced owner/action/CAS/replay
  rules to `Recovery.update_human_kernel/9`.
  """
  def update(stream, request) do
    config = config!(stream)
    verify_update_authorization!(config, request.authorization)
    expected_revision = parse_expected_revision!(request.expected_revision)
    validate_update_fields!(request)
    note = validate_update_note!(request.note)

    namespace = request.namespace
    run_id = request.run_id
    base = runtime!(stream)

    case read_run(base, namespace, run_id) do
      {:ok, run} ->
        runtime = runtime_for(stream, namespace, run_id, run["input"] || %{})

        %UpdateResponse{}
        |> put_run(fn ->
          Recovery.update_human_kernel(
            runtime,
            namespace,
            run_id,
            request.operation_id,
            request.action,
            expected_revision,
            request.project_id,
            request.card_id,
            note
          )
        end)

      {:error, error} ->
        raise_rpc(error)
    end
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
    base = runtime!(stream)
    namespace = request.namespace
    run_id = request.run_id

    %TickResponse{}
    |> put_run(fn ->
      with {:ok, run} <- read_run(base, namespace, run_id) do
        runtime = runtime_for(stream, namespace, run_id, run["input"] || %{})
        Engine.tick(runtime, namespace, run_id)
      end
    end)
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

  defp start_heartbeat(runtime, task) do
    case Heartbeat.start_link(runtime: runtime, task: task) do
      {:ok, pid} ->
        pid

      {:error, reason} ->
        Logger.warning(
          "heartbeat failed to start for #{task.external_activity_id}: #{inspect(reason)}"
        )

        nil
    end
  end

  defp kernel_state(run), do: (run["projections"] || %{})["kernelState"] || %{}

  defp terminal?(run), do: run["status"] in @terminal_statuses

  defp poll_queue(%{queue: ""}), do: "default"
  defp poll_queue(%{queue: queue}), do: queue

  defp poll_worker(%{worker: ""}), do: "service-worker"
  defp poll_worker(%{worker: worker}), do: worker

  defp clamp(value, bound) when value > bound, do: bound
  defp clamp(value, _bound), do: value

  defp verify_update_authorization!(config, supplied) do
    expected_digest = config[:authorization_token_digest]

    cond do
      not is_binary(expected_digest) ->
        rpc_error(:failed_precondition, "Update is not configured with private authorization")

      not is_binary(supplied) ->
        rpc_error(:unauthenticated, "Update authorization failed")

      not secure_compare(expected_digest, :crypto.hash(:sha256, supplied)) ->
        rpc_error(:unauthenticated, "Update authorization failed")

      true ->
        :ok
    end
  end

  defp secure_compare(left, right) when is_binary(left) and is_binary(right) do
    if byte_size(left) == byte_size(right) do
      secure_compare_bytes(left, right, 0) == 0
    else
      false
    end
  end

  defp secure_compare_bytes(<<left_byte, left::binary>>, <<right_byte, right::binary>>, acc) do
    secure_compare_bytes(
      left,
      right,
      Bitwise.bor(acc, Bitwise.bxor(left_byte, right_byte))
    )
  end

  defp secure_compare_bytes(<<>>, <<>>, acc), do: acc

  defp parse_expected_revision!(value) when is_binary(value) do
    if Regex.match?(~r/\A(?:0|[1-9][0-9]*)\z/, value) do
      revision = String.to_integer(value)

      if revision <= @max_revision do
        revision
      else
        rpc_error(:invalid_argument, "expected_revision is out of range")
      end
    else
      rpc_error(
        :invalid_argument,
        "expected_revision must be a canonical nonnegative decimal string"
      )
    end
  end

  defp parse_expected_revision!(_value) do
    rpc_error(
      :invalid_argument,
      "expected_revision must be a canonical nonnegative decimal string"
    )
  end

  defp validate_update_fields!(request) do
    fields = [
      {"namespace", request.namespace},
      {"run_id", request.run_id},
      {"operation_id", request.operation_id},
      {"action", request.action},
      {"project_id", request.project_id},
      {"card_id", request.card_id}
    ]

    Enum.each(fields, fn {field, value} ->
      unless is_binary(value) and String.trim(value) != "" do
        rpc_error(:invalid_argument, "#{field} must be a non-empty string")
      end
    end)
  end

  defp validate_update_note!(note) when note in [nil, ""], do: nil

  defp validate_update_note!(note) when is_binary(note) do
    cond do
      not String.valid?(note) ->
        rpc_error(:invalid_argument, "note must be valid UTF-8")

      note_length(note) > @max_note_chars ->
        rpc_error(:invalid_argument, "note must be at most 4000 UTF-8 characters")

      invalid_note_character?(note) ->
        rpc_error(
          :invalid_argument,
          "note must not contain control characters other than newline, tab or carriage return"
        )

      true ->
        note
    end
  end

  defp validate_update_note!(_note) do
    rpc_error(:invalid_argument, "note must be a string")
  end

  defp note_length(note), do: length(String.to_charlist(note))

  defp invalid_note_character?(note) do
    note
    |> String.to_charlist()
    |> Enum.any?(fn codepoint ->
      (codepoint < 0x20 and codepoint not in [0x09, 0x0A, 0x0D]) or
        codepoint == 0x7F or codepoint in 0x80..0x9F
    end)
  end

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

  defp status_code(kind) when kind in [:conflict, :contention, :duplicate_operation, :lease_lost],
    do: :aborted

  defp status_code(kind)
       when kind in [:pin_mismatch, :handler_registry_mismatch, :unsupported_capability],
       do: :failed_precondition

  defp status_code(:failed_precondition), do: :failed_precondition
  defp status_code(:invalid_argument), do: :invalid_argument
  defp status_code(:permission_denied), do: :permission_denied
  defp status_code(:unauthenticated), do: :unauthenticated

  defp status_code(:limit_exceeded), do: :out_of_range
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

  # Kernel runs are served through the service's optional `runtime_factory` —
  # a 1-arity function of `%{namespace, run_id, subject}` — so a co-located
  # host can bind per-run handler closures to the run's context. Every other
  # (and every fallback) path uses the static runtime.
  defp runtime_for(stream, namespace, run_id, subject) do
    config = config!(stream)

    case config.runtime_factory do
      factory when is_function(factory, 1) ->
        factory.(%{namespace: namespace, run_id: run_id, subject: subject})

      _factory ->
        config.runtime
    end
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
