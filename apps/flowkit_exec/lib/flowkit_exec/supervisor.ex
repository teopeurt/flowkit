defmodule FlowkitExec.Supervisor do
  @moduledoc """
  Opt-in managed-pool supervisor (E6; Rust hardening B1). Construction never
  starts workers: `new/1` validates the configuration and returns a
  descriptor; the host calls `start/1` explicitly. The manual poll, tick,
  recovery and cleanup primitives stay unchanged, and the pool is never part
  of any application supervision tree.

  Lifecycle: `start` → `health` → `stop_admission` → `drain` → bounded
  `shutdown`. While draining, every in-flight claim keeps its heartbeat, so
  leases stay live until the drain ends; after a bounded shutdown the
  unfinished claims stop being renewed and recover through the store (E7).
  Lane caps are process-local: requests for fleet-wide or
  orchestration-wide limits are rejected at construction (B2 — a single
  process cannot honor them).
  """

  defstruct [:name, :pool, :async, :blocking, :config]

  @fleet_keys [:fleet_max, :orchestration_cap, :global_max, :fleet_cap, :max_orchestrations]
  @heartbeat_keys [:margin_ms, :max_retries, :backoff_ms]
  @allowed_keys [
    :runtime,
    :routes,
    :lanes,
    :lane_overrides,
    :poll_interval_ms,
    :name,
    :handoff_ms,
    :allow_kill_workers,
    :heartbeat,
    :cancellation
  ]

  @doc "Validates the pool configuration and returns a descriptor. Starts nothing."
  def new(config) when is_map(config) do
    validate!(config)

    name = Map.get(config, :name) || :"flowkit_pool_#{System.unique_integer([:positive])}"

    %__MODULE__{
      name: name,
      pool: :"#{name}.pool",
      async: :"#{name}.lane.async",
      blocking: :"#{name}.lane.blocking",
      config: config
    }
  end

  defp validate!(config) do
    fleet = Enum.filter(@fleet_keys, &Map.has_key?(config, &1))

    if fleet != [] do
      raise ArgumentError,
            "fleet-wide limits #{inspect(fleet)} are unsupported: a managed pool enforces " <>
              "process-local caps only (durable per-orchestration caps are not a pool concern)"
    end

    unknown = Map.keys(config) -- @allowed_keys

    if unknown != [] do
      raise ArgumentError, "unknown pool config keys #{inspect(unknown)}"
    end

    unless is_struct(Map.fetch!(config, :runtime), FlowkitExec.Runtime) do
      raise ArgumentError, "config.runtime must be a FlowkitExec.Runtime"
    end

    routes = Map.fetch!(config, :routes)

    unless is_list(routes) and routes != [] and Enum.all?(routes, &valid_route?/1) do
      raise ArgumentError,
            "config.routes must be a nonempty list of {namespace, queue, lane} tuples " <>
              "with lane in [:async, :blocking]"
    end

    lanes = Map.get(config, :lanes, %{async: 4, blocking: 2})

    unless is_map(lanes) and Map.keys(lanes) -- [:async, :blocking] == [] and
             Enum.all?([:async, :blocking], fn lane ->
               is_integer(Map.get(lanes, lane, 0)) and Map.get(lanes, lane, 0) >= 0
             end) do
      raise ArgumentError,
            "config.lanes must set non-negative integer caps for :async and :blocking"
    end

    lane_overrides = Map.get(config, :lane_overrides, %{})

    unless is_map(lane_overrides) and
             Enum.all?(lane_overrides, fn {handler, lane} ->
               is_binary(handler) and lane == :blocking
             end) do
      raise ArgumentError,
            "config.lane_overrides must map handler names to :blocking"
    end

    poll_interval_ms = Map.get(config, :poll_interval_ms)

    unless poll_interval_ms == nil or (is_integer(poll_interval_ms) and poll_interval_ms > 0) do
      raise ArgumentError, "config.poll_interval_ms must be a positive integer or nil"
    end

    allow_kill_workers = Map.get(config, :allow_kill_workers, false)

    unless is_boolean(allow_kill_workers) do
      raise ArgumentError,
            "config.allow_kill_workers must be a boolean (test/debug only; the raw worker " <>
              "kill is not part of the production API)"
    end

    heartbeat = Map.get(config, :heartbeat, %{})

    unless heartbeat == false or valid_heartbeat?(heartbeat) do
      raise ArgumentError,
            "config.heartbeat must be false or a map with optional positive integer keys " <>
              "#{inspect(@heartbeat_keys)}"
    end

    cancellation = Map.get(config, :cancellation)

    unless is_nil(cancellation) or is_atom(cancellation) or is_pid(cancellation) do
      raise ArgumentError,
            "config.cancellation must be a registered FlowkitExec.Cancellation name (atom), " <>
              "a pid or nil"
    end
  end

  defp valid_heartbeat?(heartbeat) when is_map(heartbeat) do
    Map.keys(heartbeat) -- @heartbeat_keys == [] and
      Enum.all?(@heartbeat_keys, fn key ->
        case Map.get(heartbeat, key) do
          nil -> true
          value -> is_integer(value) and value > 0
        end
      end)
  end

  defp valid_heartbeat?(_), do: false

  defp valid_route?({ns, queue, lane})
       when is_binary(ns) and is_binary(queue) and lane in [:async, :blocking],
       do: ns != "" and queue != ""

  defp valid_route?(_), do: false

  @doc "Starts the managed pool: lane supervisors plus the pool GenServer. Never called implicitly."
  def start(%__MODULE__{} = sup) do
    children = [
      %{
        id: sup.blocking,
        start: {Task.Supervisor, :start_link, [[name: sup.blocking]]},
        type: :supervisor,
        restart: :temporary,
        shutdown: :infinity
      },
      %{
        id: sup.async,
        start: {Task.Supervisor, :start_link, [[name: sup.async]]},
        type: :supervisor,
        restart: :temporary,
        shutdown: :infinity
      },
      %{
        id: sup.pool,
        start: {FlowkitExec.Pool, :start_link, [[config: pool_config(sup)]]},
        type: :worker,
        restart: :temporary
      }
    ]

    Elixir.Supervisor.start_link(children, strategy: :one_for_one, name: sup.name)
  end

  defp pool_config(sup) do
    cfg = sup.config

    %{
      name: sup.pool,
      runtime: cfg.runtime,
      routes: cfg.routes,
      lanes: Map.get(cfg, :lanes, %{async: 4, blocking: 2}),
      lane_overrides: Map.get(cfg, :lane_overrides, %{}),
      poll_interval_ms: Map.get(cfg, :poll_interval_ms),
      lane_sups: %{async: sup.async, blocking: sup.blocking},
      handoff_ms: Map.get(cfg, :handoff_ms, 5_000),
      allow_kill_workers: Map.get(cfg, :allow_kill_workers, false),
      heartbeat: Map.get(cfg, :heartbeat, %{}),
      cancellation: Map.get(cfg, :cancellation)
    }
  end

  @doc "Point-in-time admission health: counts, caps, worker pids and rotation."
  def health(%__MODULE__{} = sup), do: GenServer.call(sup.pool, :health)

  @doc "Stops new claims; in-flight workers continue until they finish."
  def stop_admission(%__MODULE__{} = sup), do: GenServer.call(sup.pool, :stop_admission)

  @doc "Waits (bounded) until every active worker finished: `:ok` or `{:error, :timeout}`."
  def drain(%__MODULE__{} = sup, timeout) when is_integer(timeout) and timeout >= 0 do
    deadline = System.monotonic_time(:millisecond) + timeout
    drain_loop(sup, deadline)
  end

  defp drain_loop(sup, deadline) do
    if GenServer.call(sup.pool, :in_flight) == 0 do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        {:error, :timeout}
      else
        Process.sleep(5)
        drain_loop(sup, deadline)
      end
    end
  end

  @doc """
  Bounded shutdown: stop admission, drain within `timeout`, then stop the
  supervision tree. Stragglers after a timed-out drain are terminated by the
  tree stop (the lane supervisors kill their children). Unfinished claims
  keep their store leases and recover through the store once they expire.
  A pool that was never started reports `{:error, :not_started}`.
  """
  def shutdown(%__MODULE__{} = sup, timeout) when is_integer(timeout) and timeout >= 0 do
    case GenServer.whereis(sup.pool) do
      nil ->
        {:error, :not_started}

      _pool ->
        :ok = GenServer.call(sup.pool, :stop_admission)
        # children terminate per their shutdown values regardless of the stop
        # reason; :normal avoids a :shutdown exit signal reaching the host
        case GenServer.whereis(sup.name) do
          nil -> {:error, :not_started}
          pid -> Elixir.Supervisor.stop(pid, :normal, timeout)
        end
    end
  end
end
