defmodule FlowkitExec.Pool do
  @moduledoc """
  Bounded-admission worker pool for the managed executor (E6; Rust hardening
  B1/B2). The pool is opt-in and construction never starts workers: the host
  builds a `FlowkitExec.Supervisor` descriptor with `Supervisor.new/1` and
  calls `Supervisor.start/1` explicitly. The manual poll/tick/recovery/cleanup
  primitives are untouched.

  Admission is permit-before-claim per lane: a claim is attempted only after a
  process-local lane permit (an active-slot cap held in this GenServer) is
  acquired, and the permit is released on empty poll, failure, completion or
  worker EXIT/:DOWN — a killed worker cannot leak one. Eligible
  `{namespace, queue, lane}` routes are rotated fairly on every poll cycle and
  saturated lanes are skipped.

  Blocking/CPU/NIF-classified handlers (Rust: dirty-scheduler or port
  boundary) never run inline on an async host: they hand off to the separately
  bounded blocking lane (`FlowkitExec.Pool.Blocking` Task.Supervisor) through
  `blocking_apply/3`, which fails bounded (`:lane_saturated`) instead of
  falling back inline, and rejects nested blocking requests from a
  blocking-lane host (`:nested_blocking`).

  The store stays the queue of record: at most one claim per free permit, so
  no prefetched leased backlog beyond the active slots can exist.

  E7: every admitted active claim runs with a `FlowkitExec.Heartbeat` — a
  control-process renewal loop that keeps the claim's lease alive while the
  handler runs (bounded retries, stops on confirmed ownership loss). Workers
  optionally register with a `FlowkitExec.Cancellation` registry, so a
  durable-first cancel can notify them: a cancelled run or a lost lease
  aborts the attempt before any commit (the store fence backstops either
  way), and lease loss is recorded as lease loss, never as a timeout. Health
  tracks `renew_failures` and `lease_losses` counters (B2 observability,
  without payloads).
  """

  use GenServer

  alias FlowkitExec.{ActivityError, Cancellation, Heartbeat, Runtime}
  alias FlowkitStore.Error

  require Logger

  defstruct [
    :runtime,
    :routes,
    :lanes,
    :permits,
    :lane_overrides,
    :admission,
    :rotation,
    :poll_interval_ms,
    :monitors,
    :workers,
    :lane_sups,
    :handoff_ms,
    :worker_prefix,
    :pending,
    :allow_kill_workers,
    :heartbeat,
    :cancellation,
    :renew_failures,
    :lease_losses
  ]

  @lanes [:async, :blocking]

  ## Client API

  @doc "Starts the pool GenServer; started explicitly under `FlowkitExec.Supervisor`."
  def start_link(opts) do
    cfg = Keyword.fetch!(opts, :config)
    GenServer.start_link(__MODULE__, cfg, name: cfg.name)
  end

  @doc """
  Runs one poll cycle: rotates the routes fairly, acquiring a lane permit
  before each claim and releasing it on an empty poll or error. Returns
  `{:ok, claimed_count}`.
  """
  def poll_once(pool), do: GenServer.call(pool, :poll_once)

  @doc "Point-in-time admission state: counts, caps, workers and rotation."
  def health(pool), do: GenServer.call(pool, :health)

  @doc "Stops new claims; in-flight workers keep running until they finish."
  def stop_admission(pool), do: GenServer.call(pool, :stop_admission)

  @doc "Number of currently active (permit-holding) workers."
  def in_flight(pool), do: GenServer.call(pool, :in_flight)

  @doc """
  Runs `fun` on the bounded blocking lane. Never executes inline on the
  calling host: from a blocking-lane host the request is rejected with
  `{:error, :nested_blocking}`; elsewhere it is handed off under a blocking
  permit and fails bounded with `{:error, :lane_saturated}` rather than
  falling back inline when blocking capacity is exhausted.
  """
  def blocking_apply(pool, fun, timeout \\ 5_000)
      when is_function(fun, 0) and is_integer(timeout) and timeout > 0 do
    case Process.get(:flowkit_lane) do
      :blocking -> {:error, :nested_blocking}
      _ -> do_blocking_apply(pool, fun, timeout)
    end
  end

  defp do_blocking_apply(pool, fun, timeout) do
    case GenServer.call(pool, {:blocking_submit, fun}) do
      {:ok, ref} ->
        receive do
          {:blocking_result, ^ref, result} -> result
        after
          timeout ->
            # deregister the pending relay so the pool swallows the late
            # result instead of leaking it into this mailbox
            :ok = GenServer.call(pool, {:blocking_cancel, ref})

            receive do
              {:blocking_result, ^ref, _stale} -> {:error, :blocking_timeout}
            after
              0 -> {:error, :blocking_timeout}
            end
        end

      {:error, _reason} = error ->
        error
    end
  end

  ## GenServer callbacks

  @impl true
  def init(cfg) do
    state = %__MODULE__{
      runtime: cfg.runtime,
      routes: cfg.routes,
      lanes: cfg.lanes,
      permits: Map.new(@lanes, fn lane -> {lane, Map.fetch!(cfg.lanes, lane)} end),
      lane_overrides: cfg.lane_overrides,
      admission: :open,
      rotation: 0,
      poll_interval_ms: cfg.poll_interval_ms,
      monitors: %{},
      workers: %{},
      lane_sups: cfg.lane_sups,
      handoff_ms: cfg.handoff_ms,
      worker_prefix: Atom.to_string(cfg.name),
      pending: %{},
      allow_kill_workers: Map.get(cfg, :allow_kill_workers, false),
      heartbeat: normalize_heartbeat(Map.get(cfg, :heartbeat, %{})),
      cancellation: Map.get(cfg, :cancellation),
      renew_failures: 0,
      lease_losses: 0
    }

    schedule_poll(state)
    {:ok, state}
  end

  @impl true
  def handle_call(:poll_once, _from, state) do
    {state, claimed} = poll_cycle(state)
    {:reply, {:ok, claimed}, state}
  end

  def handle_call(:health, _from, state) do
    {:reply, health_report(state), state}
  end

  def handle_call(:stop_admission, _from, state) do
    {:reply, :ok, %{state | admission: :closed}}
  end

  def handle_call(:in_flight, _from, state) do
    {:reply, map_size(state.workers), state}
  end

  def handle_call(:kill_workers, _from, state) do
    if state.allow_kill_workers do
      Enum.each(Map.keys(state.workers), &Process.exit(&1, :kill))
      {:reply, :ok, state}
    else
      # gated out of the production API: only pools explicitly configured
      # with `allow_kill_workers: true` (test/debug) accept the raw kill
      {:reply, {:error, :unavailable}, state}
    end
  end

  def handle_call({:blocking_submit, fun}, {parent, _tag}, state) do
    case Map.fetch!(state.permits, :blocking) do
      0 ->
        {:reply, {:error, :lane_saturated}, state}

      _free ->
        # take the permit before any child exists: admission is bounded, and
        # the taken permit is released exactly once through the pid-keyed
        # path (:blocking_done / :DOWN for the registered pid)
        state = take_permit(state, :blocking)
        pool = self()
        ref = make_ref()

        case Task.Supervisor.start_child(state.lane_sups.blocking, fn ->
               Process.put(:flowkit_pool, pool)
               Process.put(:flowkit_lane, :blocking)
               result = blocking_fun_result(fun)
               send(pool, {:blocking_done, self(), ref, result})
             end) do
          {:ok, pid} ->
            {:reply, {:ok, ref},
             track_worker(
               %{state | pending: Map.put(state.pending, ref, parent)},
               pid,
               :blocking,
               ref
             )}

          {:error, reason} ->
            # no pid was registered, so there is no pid-keyed release path;
            # a lane supervisor that cannot spawn is unrecoverable for the
            # pool — stop instead of leaking the taken permit
            {:stop, {:spawn_failed, reason}, {:error, {:spawn_failed, reason}}, state}
        end
    end
  end

  def handle_call({:blocking_cancel, ref}, _from, state) do
    {:reply, :ok, %{state | pending: Map.delete(state.pending, ref)}}
  end

  @impl true
  def handle_info(:poll, state) do
    {state, _claimed} = poll_cycle(state)
    schedule_poll(state)
    {:noreply, state}
  end

  def handle_info({:pool_done, pid, _outcome}, state) do
    {state, _submit_ref} = release_worker(state, pid)
    {:noreply, state}
  end

  # A blocking worker finished: release its permit (pid-keyed, exactly once)
  # and relay the result to the caller unless the caller already cancelled.
  def handle_info({:blocking_done, pid, ref, result}, state) do
    case Map.pop(state.pending, ref) do
      {nil, pending} ->
        {:noreply, release_worker(%{state | pending: pending}, pid) |> elem(0)}

      {parent, pending} ->
        send(parent, {:blocking_result, ref, result})
        {:noreply, release_worker(%{state | pending: pending}, pid) |> elem(0)}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    state = %{state | monitors: Map.delete(state.monitors, ref)}
    {state, _submit_ref} = release_worker(state, pid)
    {:noreply, state}
  end

  # B2 observability: renew failures (renewal retries exhausted without
  # confirmed loss) and confirmed lease losses, counted without payloads.
  def handle_info({:renew_failure, _occurrence}, state) do
    {:noreply, %{state | renew_failures: state.renew_failures + 1}}
  end

  def handle_info({:lease_lost, _occurrence}, state) do
    {:noreply, %{state | lease_losses: state.lease_losses + 1}}
  end

  ## Poll cycle: permit-before-claim with fair rotation

  defp poll_cycle(%__MODULE__{} = state) do
    poll_fill(state, length(state.routes), 0)
  end

  # Fills free permits: the scan cursor advances every iteration, the service
  # rotation only advances when a route was served (empty poll or claim),
  # saturated lanes are skipped and the permit is released on an empty poll.
  # A claim resets the scan budget; everything else decrements it, so the
  # cycle always terminates.
  defp poll_fill(state, tries_left, claimed) do
    poll_fill(state, rem(state.rotation, length(state.routes)), tries_left, claimed)
  end

  defp poll_fill(state, _cursor, tries_left, claimed)
       when tries_left == 0 or state.admission != :open,
       do: {state, claimed}

  defp poll_fill(state, cursor, tries_left, claimed) do
    n = length(state.routes)
    idx = rem(cursor, n)
    route = Enum.at(state.routes, idx)
    lane = elem(route, 2)

    cond do
      Map.fetch!(state.permits, lane) == 0 ->
        # saturated lane: move the scan cursor on, leave the rotation in place
        poll_fill(state, cursor + 1, tries_left - 1, claimed)

      true ->
        case try_claim(state, route, lane) do
          {:ok, nil, state} ->
            # empty poll: release the permit, service the route and keep rotating
            poll_fill(advance_rotation(state, idx), cursor + 1, tries_left - 1, claimed)

          {:ok, %{task: task, run: run, claim_active: active}, state} ->
            state = advance_rotation(state, idx)

            case spawn_worker(state, lane, task, run, active) do
              {:ok, state} -> poll_fill(state, cursor + 1, n, claimed + 1)
              {:error, _reason, state} -> poll_fill(state, cursor + 1, tries_left - 1, claimed)
            end

          {:error, _error, state} ->
            poll_fill(state, cursor + 1, tries_left - 1, claimed)
        end
    end
  end

  defp try_claim(state, route, lane) do
    state = take_permit(state, lane)
    worker = "#{state.worker_prefix}:#{lane}:#{System.unique_integer([:positive])}"

    case Runtime.claim_for_poll(state.runtime, elem(route, 0), elem(route, 1), worker) do
      {:ok, nil} ->
        {:ok, nil, release_permit(state, lane)}

      {:ok, claim} ->
        # the permit stays held by the spawned worker (active slot)
        {:ok, claim, state}

      {:error, error} ->
        # claim/read/verify failure: release the permit; the lease recovers
        # through the store once it expires (Rust claim_for_poll parity)
        {:error, error, release_permit(state, lane)}
    end
  end

  defp advance_rotation(state, idx), do: %{state | rotation: rem(idx + 1, length(state.routes))}

  defp spawn_worker(state, lane, task, run, active) do
    pool = self()
    runtime = lane_runtime(state, task, lane)
    lane_sup = Map.fetch!(state.lane_sups, lane)

    case Task.Supervisor.start_child(lane_sup, fn ->
           Process.put(:flowkit_pool, pool)
           Process.put(:flowkit_lane, lane)

           outcome =
             execute_claim(runtime, task, run, active, state.heartbeat, state.cancellation)

           send(pool, {:pool_done, self(), outcome})
           outcome
         end) do
      {:ok, pid} ->
        {:ok, track_worker(state, pid, lane)}

      {:error, reason} ->
        {:error, reason, release_permit(state, lane)}
    end
  end

  defp execute_claim(_runtime, _task, _run, false, _heartbeat, _cancellation),
    do: {:ok, :inactive}

  defp execute_claim(runtime, task, run, true, heartbeat, cancellation) do
    hb = start_heartbeat(heartbeat, runtime, task)
    register_cancellation(cancellation, task)

    try do
      run_attempt(runtime, task, run, hb)
    rescue
      e -> {:ok, {:error, ActivityError.failed("worker crashed: " <> Exception.message(e))}}
    catch
      kind, reason ->
        {:ok, {:error, ActivityError.failed("worker crashed #{kind}: #{inspect(reason)}")}}
    after
      # a completed, aborted or crashed worker never leaves an orphan renewal
      Heartbeat.stop(hb)
    end
  end

  defp start_heartbeat(nil, _runtime, _task), do: nil

  defp start_heartbeat(cfg, runtime, task) do
    case Heartbeat.start_link(
           runtime: runtime,
           task: task,
           margin_ms: cfg[:margin_ms],
           max_retries: cfg[:max_retries],
           backoff_ms: cfg[:backoff_ms]
         ) do
      {:ok, pid} ->
        pid

      {:error, reason} ->
        # no heartbeat: the claim still runs fenced by the store (renewal,
        # completion and recovery all check owner/token/expiry transactionally)
        Logger.warning(
          "heartbeat failed to start for #{task.external_activity_id}: #{inspect(reason)}"
        )

        nil
    end
  end

  defp register_cancellation(nil, _task), do: :ok

  defp register_cancellation(cancellation, task) do
    Cancellation.register(cancellation, task.namespace, task.run_id, self())
  end

  defp run_attempt(runtime, task, run, hb) do
    # serialize renewal shutdown with completion (B3): no renewal runs
    # against the completion commit; the store fence backstops either way
    case Runtime.attempt_outcome(runtime, run, task) do
      {:ok, outcome} ->
        Heartbeat.stop(hb)
        abort = drain_signals(task.occurrence_id)

        case abort do
          nil -> finish_claim_outcome(runtime, task, run, outcome)
          reason -> abort_outcome(runtime, task, run, reason)
        end

      {:error, error} ->
        Heartbeat.stop(hb)
        abort = drain_signals(task.occurrence_id)

        case abort do
          nil -> {:error, error}
          reason -> abort_outcome(runtime, task, run, reason)
        end
    end
  end

  defp finish_claim_outcome(runtime, task, run, outcome) do
    case Runtime.finish_claim(runtime, task, run, outcome) do
      {:error, %Error{kind: :lease_lost}} ->
        # ownership was confirmed lost between the attempt and the completion:
        # lease loss, never a timeout, never a retry from this claimant
        lease_lost_outcome(runtime, task, run, "completion rejected: lease lost")

      other ->
        other
    end
  end

  defp abort_outcome(_runtime, _task, _run, {:cancelled, {namespace, run_id}}) do
    {:ok, {:cancelled, {namespace, run_id}}}
  end

  defp abort_outcome(runtime, task, run, {:lease_lost, _occurrence}) do
    lease_lost_outcome(runtime, task, run, "heartbeat lost the lease")
  end

  defp lease_lost_outcome(runtime, task, run, cause) do
    send_pool({:lease_lost, task.occurrence_id})
    Runtime.record_lease_lost(runtime, task, run, cause)
    {:ok, {:lease_lost, cause}}
  end

  # Collects the heartbeat/cancellation notifications that accumulated while
  # the handler ran. Terminal cancellation wins over lease loss (the run is
  # fenced either way); `:heartbeat_stopped` (renewal retries exhausted
  # without confirmed loss) never aborts — the store fence decides the commit.
  defp drain_signals(occurrence), do: drain_signals(occurrence, nil)

  defp drain_signals(occurrence, found) do
    receive do
      {:heartbeat_renewed, _occ, _expiry} ->
        drain_signals(occurrence, found)

      {:heartbeat_stopped, _occ, _error} ->
        send_pool({:renew_failure, occurrence})
        drain_signals(occurrence, found)

      {:heartbeat_lease_lost, ^occurrence} ->
        drain_signals(occurrence, worse(found, {:lease_lost, occurrence}))

      {:flowkit_cancelled, namespace, run_id} ->
        drain_signals(occurrence, worse(found, {:cancelled, {namespace, run_id}}))

      {:flowkit_terminated, namespace, run_id} ->
        drain_signals(occurrence, worse(found, {:cancelled, {namespace, run_id}}))

      _other ->
        drain_signals(occurrence, found)
    after
      0 -> found
    end
  end

  defp worse(nil, reason), do: reason
  defp worse({:cancelled, _} = reason, _other), do: reason
  defp worse(_reason, {:cancelled, _} = reason), do: reason
  defp worse(reason, _other), do: reason

  defp send_pool(message) do
    case Process.get(:flowkit_pool) do
      nil -> :ok
      pool -> send(pool, message)
    end
  end

  defp normalize_heartbeat(false), do: nil
  defp normalize_heartbeat(cfg) when is_map(cfg), do: cfg

  ## Lane isolation: blocking handlers never run inline on an async host

  defp lane_runtime(state, task, lane) do
    if lane == :async and Map.get(state.lane_overrides, task.handler) == :blocking do
      pool = self()
      handoff_ms = state.handoff_ms
      inner = Map.fetch!(state.runtime.registry.handlers, task.handler)

      wrapped = fn call ->
        case blocking_apply(pool, fn -> inner.(call) end, handoff_ms) do
          {:ok, outcome} ->
            outcome

          {:error, reason} ->
            {:error,
             ActivityError.failed(
               "blocking lane unavailable (#{inspect(reason)}); attempt failed closed"
             )}
        end
      end

      handlers = Map.put(state.runtime.registry.handlers, task.handler, wrapped)
      %Runtime{state.runtime | registry: %{state.runtime.registry | handlers: handlers}}
    else
      state.runtime
    end
  end

  defp blocking_fun_result(fun) do
    {:ok, fun.()}
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  ## Permit accounting: release on done, failure or EXIT/:DOWN — exactly once

  defp track_worker(state, pid, lane, submit_ref \\ nil) do
    ref = Process.monitor(pid)

    %__MODULE__{
      state
      | monitors: Map.put(state.monitors, ref, pid),
        workers: Map.put(state.workers, pid, %{lane: lane, ref: ref, submit_ref: submit_ref})
    }
  end

  defp release_worker(state, pid) do
    case Map.pop(state.workers, pid) do
      {nil, _workers} ->
        {state, nil}

      {%{lane: lane, ref: ref, submit_ref: submit_ref}, workers} ->
        Process.demonitor(ref, [:flush])
        monitors = Map.delete(state.monitors, ref)
        pending = if submit_ref, do: Map.delete(state.pending, submit_ref), else: state.pending

        {%{state | workers: workers, monitors: monitors, pending: pending}
         |> return_permit(lane), submit_ref}
    end
  end

  defp take_permit(state, lane),
    do: %{state | permits: Map.update!(state.permits, lane, &(&1 - 1))}

  defp return_permit(state, lane),
    do: %{state | permits: Map.update!(state.permits, lane, &(&1 + 1))}

  defp release_permit(state, lane), do: return_permit(state, lane)

  ## Health

  defp health_report(state) do
    %{
      admission: state.admission,
      lanes:
        Map.new(@lanes, fn lane ->
          in_use = Enum.count(state.workers, fn {_pid, w} -> w.lane == lane end)
          {lane, %{cap: Map.fetch!(state.lanes, lane), in_use: in_use}}
        end),
      in_flight: map_size(state.workers),
      workers: Map.keys(state.workers),
      rotation: state.rotation,
      poll_interval_ms: state.poll_interval_ms,
      renew_failures: state.renew_failures,
      lease_losses: state.lease_losses
    }
  end

  defp schedule_poll(%__MODULE__{poll_interval_ms: nil}), do: :ok
  defp schedule_poll(%__MODULE__{poll_interval_ms: ms}), do: Process.send_after(self(), :poll, ms)
end
