defmodule FlowkitExec.PoolTest do
  @moduledoc """
  E6 worker-pool regression (Rust hardening B1/B2): opt-in managed supervisor
  with bounded admission (permit-before-claim per lane), fair rotation that
  skips saturated queues, lane isolation for blocking/CPU work (never nested
  inside an async host), no prefetched leased backlog beyond active slots and
  no permit leaks on empty poll, failure or worker EXIT/:DOWN. Manual
  poll/tick/recovery/cleanup primitives stay unchanged.
  """

  use ExUnit.Case, async: false

  alias FlowkitExec.{ManualClock, Pool, Recorder, Registry, Runtime, Supervisor, TestHarness}
  alias FlowkitStore.{CommitResult, Repo, Task}

  import FlowkitExec.TestHarness

  setup do
    schema = fresh_schema()
    store = connect_store(schema, :native_v2)

    on_exit(fn -> FlowkitStore.drop_schema(schema) end)

    {:ok, store: store, schema: schema}
  end

  # --- helpers ---------------------------------------------------------------

  defp make_sup(store, opts) do
    {:ok, clock} = start_supervised({ManualClock, Keyword.get(opts, :now, 4_000)})
    name = :"pool_#{System.unique_integer([:positive])}"
    rec = start_supervised!(Recorder)

    registry = Registry.new("handlers-v1", Keyword.fetch!(opts, :registry).(name, rec))

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry: registry,
        native_v2: true,
        lease_ms: Keyword.get(opts, :lease_ms, 30_000)
      )

    sup =
      Supervisor.new(%{
        runtime: runtime,
        routes: Keyword.fetch!(opts, :routes),
        lanes: Keyword.get(opts, :lanes, %{async: 2, blocking: 1}),
        lane_overrides: Keyword.get(opts, :lane_overrides, %{}),
        poll_interval_ms: Keyword.get(opts, :poll_interval_ms),
        name: name
      })

    {sup, %{clock: clock, rec: rec, runtime: runtime, schema: store.schema}}
  end

  defp ext(ns, run), do: "#{ns}:#{run}:prepare:prepare:0"

  defp ok_handler(rec) do
    fn call ->
      Recorder.record(rec, {:done, call.external_activity_id})
      {:ok, %{}}
    end
  end

  defp hold_handler(rec, ms) do
    fn call ->
      id = call.external_activity_id
      Recorder.record(rec, {:enter, id})
      Process.sleep(ms)
      Recorder.record(rec, {:exit, id})
      {:ok, %{}}
    end
  end

  defp fail_handler(rec) do
    fn call ->
      id = call.external_activity_id
      Recorder.record(rec, {:enter, id})
      Recorder.record(rec, {:exit, id})
      {:error, FlowkitExec.ActivityError.failed("boom")}
    end
  end

  defp pair_handler(rec, target, timeout_ms) do
    fn call ->
      id = call.external_activity_id
      Recorder.record(rec, {:enter, id, self()})

      case wait_rec(rec, fn calls -> enters(calls) >= target end, timeout_ms) do
        :ok -> Recorder.record(rec, {:barrier, :passed, id})
        {:error, :timeout} -> Recorder.record(rec, {:barrier, :timeout, id})
      end

      Recorder.record(rec, {:exit, id, self()})
      {:ok, %{}}
    end
  end

  defp gate_handler(rec) do
    fn call ->
      id = call.external_activity_id
      Recorder.record(rec, {:enter, id})

      case wait_rec(rec, fn calls -> {:release, :now} in calls end, 3_000) do
        :ok -> Recorder.record(rec, {:exit, id})
        {:error, :timeout} -> Recorder.record(rec, {:gate_timeout, id})
      end

      {:ok, %{}}
    end
  end

  defp deep_handler(rec) do
    fn _call ->
      Recorder.record(rec, {:deep, self(), Process.get(:"$ancestors")})
      {:ok, %{}}
    end
  end

  defp cpu_handler(rec, pool) do
    fn _call ->
      Recorder.record(rec, {:enter, self(), Process.get(:"$ancestors")})

      nested =
        Pool.blocking_apply(pool, fn ->
          Recorder.record(rec, {:inner, self(), Process.get(:"$ancestors")})
          :inner_value
        end)

      Recorder.record(rec, {:nested_outcome, nested})
      Recorder.record(rec, {:exit, self()})
      {:ok, %{}}
    end
  end

  defp enters(calls), do: Enum.count(calls, &match?({:enter, _, _}, &1))

  defp wait_rec(rec, pred, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_rec(rec, pred, deadline)
  end

  defp do_wait_rec(rec, pred, deadline) do
    if pred.(Recorder.calls(rec)) do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        {:error, :timeout}
      else
        Process.sleep(5)
        do_wait_rec(rec, pred, deadline)
      end
    end
  end

  defp assert_eventually(fun, timeout \\ 3_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_assert_eventually(fun, deadline)
  end

  defp do_assert_eventually(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline,
        do: flunk("condition not reached within timeout"),
        else: Process.sleep(5) && do_assert_eventually(fun, deadline)
    end
  end

  defp serialized?(calls) do
    {max_open, _} =
      Enum.reduce(calls, {0, MapSet.new()}, fn
        {:enter, id}, {m, open} ->
          {max(m, MapSet.size(MapSet.put(open, id))), MapSet.put(open, id)}

        {:exit, id}, {m, open} ->
          {m, MapSet.delete(open, id)}

        _, acc ->
          acc
      end)

    max_open <= 1
  end

  defp seed_task(store, ns, run_id, queue, handler) do
    snapshot =
      TestHarness.snapshot(ns, run_id)
      |> Map.put("activities", %{
        "prepare:prepare:0" => %{
          "occurrence_id" => "prepare:prepare:0",
          "handler" => handler,
          "attempt" => 0,
          "result" => nil,
          "last_error" => nil
        }
      })

    assert {:ok, :ok} = FlowkitStore.create_run(store, snapshot, "#{run_id}-start", "pool-seed")

    task = %Task{
      namespace: ns,
      run_id: run_id,
      occurrence_id: "prepare:prepare:0",
      attempt: 1,
      queue: queue,
      external_activity_id: ext(ns, run_id),
      handler: handler,
      registry_version: "handlers-v1",
      input: %{"request" => "native-v2", "attempt" => 0},
      available_at: 1_000,
      lease: nil,
      protocol: native_protocol(),
      input_version: 2,
      input_template: input_template()
    }

    next = Map.put(snapshot, "revision", 1)

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(
               store,
               TestHarness.commit_req(run_id, 0, "#{run_id}-queue", next, [task], %{
                 "queued" => true
               })
             )

    task
  end

  defp leased_count(schema, extra_sql \\ "") do
    Repo.query!(
      "SELECT count(*) FROM \"#{schema}\".tasks WHERE lease_owner IS NOT NULL" <> extra_sql
    ).rows
    |> hd
    |> hd
  end

  defp unleased?(schema, run_id) do
    Repo.query!("SELECT lease_owner IS NULL FROM \"#{schema}\".tasks WHERE run_id=$1", [run_id]).rows
    |> hd
    |> hd
  end

  # --- construction and lifecycle --------------------------------------------

  test "construction never starts workers; empty poll releases its permit", %{store: store} do
    {sup, _ctx} =
      make_sup(store,
        routes: [{"pool-construct", "default", :async}],
        lanes: %{async: 1, blocking: 1},
        registry: fn _pool, rec -> %{"ok.v1" => ok_handler(rec)} end
      )

    assert %Supervisor{} = sup
    assert Process.whereis(sup.pool) == nil, "construction must not start the pool"
    assert Process.whereis(sup.name) == nil

    assert {:ok, _pid} = Supervisor.start(sup)

    health = Supervisor.health(sup)
    assert health.admission == :open
    assert health.in_flight == 0
    assert health.workers == []
    assert health.lanes.async == %{cap: 1, in_use: 0}

    assert {:ok, 0} = Pool.poll_once(sup.pool)
    assert Supervisor.health(sup).lanes.async.in_use == 0

    seed_task(store, "pool-construct", "r1", "default", "ok.v1")
    assert {:ok, 1} = Pool.poll_once(sup.pool), "an empty poll must not leak its permit"
    assert Supervisor.health(sup).in_flight == 1

    assert_eventually(fn -> Supervisor.health(sup).in_flight == 0 end)
  end

  test "automatic polling admits work without manual driving", %{store: store} do
    {sup, ctx} =
      make_sup(store,
        routes: [{"pool-auto", "default", :async}],
        poll_interval_ms: 10,
        registry: fn _pool, rec -> %{"ok.v1" => ok_handler(rec)} end
      )

    {:ok, _} = Supervisor.start(sup)
    seed_task(store, "pool-auto", "r1", "default", "ok.v1")

    assert_eventually(fn ->
      Enum.any?(Recorder.calls(ctx.rec), &match?({:done, _}, &1))
    end)

    assert_eventually(fn -> Supervisor.health(sup).in_flight == 0 end)
  end

  test "stop_admission closes admission; bounded drain waits for in-flight work", %{
    store: store
  } do
    {sup, ctx} =
      make_sup(store,
        routes: [{"pool-life", "default", :async}],
        lanes: %{async: 1, blocking: 1},
        registry: fn _pool, rec ->
          %{"gate.v1" => gate_handler(rec), "ok.v1" => ok_handler(rec)}
        end
      )

    {:ok, _} = Supervisor.start(sup)
    seed_task(store, "pool-life", "r1", "default", "gate.v1")
    assert {:ok, 1} = Pool.poll_once(sup.pool)

    assert :ok = Supervisor.stop_admission(sup)
    assert Supervisor.health(sup).admission == :closed

    seed_task(store, "pool-life", "r2", "default", "ok.v1")
    assert {:ok, 0} = Pool.poll_once(sup.pool), "closed admission claims nothing"

    assert {:error, :timeout} = Supervisor.drain(sup, 200),
           "drain is bounded while a handler hangs"

    Recorder.record(ctx.rec, {:release, :now})
    assert :ok = Supervisor.drain(sup, 3_000)
    assert Supervisor.health(sup).in_flight == 0
  end

  test "bounded shutdown stops the pool and leaves unfinished work recoverable", %{
    store: store
  } do
    {sup, ctx} =
      make_sup(store,
        routes: [{"pool-shut", "default", :async}],
        lanes: %{async: 1, blocking: 1},
        lease_ms: 100,
        registry: fn _pool, rec -> %{"gate.v1" => gate_handler(rec)} end
      )

    {:ok, _} = Supervisor.start(sup)
    seed_task(store, "pool-shut", "r1", "default", "gate.v1")
    assert {:ok, 1} = Pool.poll_once(sup.pool)

    assert :ok = Supervisor.shutdown(sup, 250)
    assert Process.whereis(sup.pool) == nil
    assert Process.whereis(sup.name) == nil
    assert Process.whereis(sup.async) == nil
    assert Process.whereis(sup.blocking) == nil

    ManualClock.advance(ctx.clock, 300)

    assert {:ok, 1} = FlowkitStore.recover_expired(store, ManualClock.now(ctx.clock)),
           "unfinished work stays recoverable through the store primitives"
  end

  test "fleet-wide limits are rejected; pools enforce process-local caps only", %{store: store} do
    {:ok, clock} = start_supervised({ManualClock, 4_000})

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry: Registry.new("handlers-v1", %{}),
        native_v2: true
      )

    for fleet_key <- [:fleet_max, :orchestration_cap, :global_max] do
      assert_raise ArgumentError, ~r/fleet/i, fn ->
        Supervisor.new(
          Map.put(%{runtime: runtime, routes: [{"ns", "default", :async}]}, fleet_key, 3)
        )
      end
    end
  end

  # --- bounded admission -----------------------------------------------------

  test "independent handlers overlap on distinct worker processes", %{store: store} do
    {sup, ctx} =
      make_sup(store,
        routes: [{"pool-overlap", "default", :async}],
        lanes: %{async: 2, blocking: 1},
        registry: fn _pool, rec -> %{"pair.v1" => pair_handler(rec, 2, 2_000)} end
      )

    {:ok, _} = Supervisor.start(sup)
    seed_task(store, "pool-overlap", "r1", "default", "pair.v1")
    seed_task(store, "pool-overlap", "r2", "default", "pair.v1")

    assert {:ok, 2} = Pool.poll_once(sup.pool)
    assert length(Supervisor.health(sup).workers) == 2

    assert :ok =
             wait_rec(
               ctx.rec,
               fn calls -> Enum.count(calls, &match?({:exit, _, _}, &1)) == 2 end,
               3_000
             )

    calls = Recorder.calls(ctx.rec)
    pids = for {:enter, _id, pid} <- calls, do: pid
    assert length(Enum.uniq(pids)) == 2, "handlers must run on distinct worker processes"

    assert Enum.any?(calls, &match?({:barrier, :passed, _}, &1)),
           "both handlers were in flight simultaneously"

    refute Enum.any?(calls, &match?({:barrier, :timeout, _}, &1))
    assert_eventually(fn -> Supervisor.health(sup).in_flight == 0 end)
  end

  test "a single slot serializes; permits release on completion and failure", %{store: store} do
    {sup, ctx} =
      make_sup(store,
        routes: [{"pool-serial", "default", :async}],
        lanes: %{async: 1, blocking: 1},
        registry: fn _pool, rec ->
          %{"hold.v1" => hold_handler(rec, 40), "fail.v1" => fail_handler(rec)}
        end
      )

    {:ok, _} = Supervisor.start(sup)
    seed_task(store, "pool-serial", "r1", "default", "hold.v1")
    seed_task(store, "pool-serial", "r2", "default", "fail.v1")
    seed_task(store, "pool-serial", "r3", "default", "hold.v1")

    assert {:ok, 1} = Pool.poll_once(sup.pool)
    assert Supervisor.health(sup).in_flight == 1
    assert leased_count(ctx.schema) == 1, "one claim per active slot"

    assert unleased?(ctx.schema, "r2") and unleased?(ctx.schema, "r3"),
           "no prefetched leased backlog beyond active slots"

    assert :ok =
             wait_rec(ctx.rec, fn calls -> {:exit, ext("pool-serial", "r1")} in calls end, 3_000)

    assert_eventually(fn -> Supervisor.health(sup).in_flight == 0 end)

    assert_eventually(fn -> match?({:ok, 1}, Pool.poll_once(sup.pool)) end)
    assert_eventually(fn -> Supervisor.health(sup).in_flight == 0 end)
    assert read_run!(store, "pool-serial", "r2")["status"] == "Failed"

    assert_eventually(fn -> match?({:ok, 1}, Pool.poll_once(sup.pool)) end)

    assert :ok =
             wait_rec(ctx.rec, fn calls -> {:enter, ext("pool-serial", "r3")} in calls end, 3_000)

    calls = Recorder.calls(ctx.rec)
    assert serialized?(calls), "a single slot must never overlap handlers: #{inspect(calls)}"

    r1_exit = Enum.find_index(calls, &(&1 == {:exit, ext("pool-serial", "r1")}))
    r2_enter = Enum.find_index(calls, &(&1 == {:enter, ext("pool-serial", "r2")}))
    r3_enter = Enum.find_index(calls, &(&1 == {:enter, ext("pool-serial", "r3")}))
    assert r1_exit < r2_enter and r2_enter < r3_enter
  end

  test "leases never exceed active slots and no backlog is prefetched", %{store: store} do
    {sup, ctx} =
      make_sup(store,
        routes: [{"pool-lease", "default", :async}],
        lanes: %{async: 2, blocking: 1},
        registry: fn _pool, rec -> %{"hold.v1" => hold_handler(rec, 40)} end
      )

    {:ok, _} = Supervisor.start(sup)

    for r <- ["r1", "r2", "r3"], do: seed_task(store, "pool-lease", r, "default", "hold.v1")

    assert {:ok, 2} = Pool.poll_once(sup.pool)
    health = Supervisor.health(sup)
    assert health.in_flight == 2
    assert health.lanes.async == %{cap: 2, in_use: 2}
    assert leased_count(ctx.schema) == 2, "exactly one lease per active slot"
    assert unleased?(ctx.schema, "r3"), "the third task stays unleased (no prefetch)"

    assert :ok =
             wait_rec(
               ctx.rec,
               fn calls -> Enum.count(calls, &match?({:exit, _}, &1)) == 2 end,
               3_000
             )

    assert_eventually(fn -> Supervisor.health(sup).in_flight == 0 end)
    assert_eventually(fn -> Supervisor.health(sup).lanes.async.in_use == 0 end)

    assert_eventually(fn -> match?({:ok, 1}, Pool.poll_once(sup.pool)) end)
    assert leased_count(ctx.schema) == 1
  end

  test "killing a worker leaks no permit", %{store: store} do
    {sup, ctx} =
      make_sup(store,
        routes: [{"pool-kill", "default", :async}],
        lanes: %{async: 1, blocking: 1},
        lease_ms: 60,
        registry: fn _pool, rec ->
          %{"gate.v1" => gate_handler(rec), "ok.v1" => ok_handler(rec)}
        end
      )

    {:ok, _} = Supervisor.start(sup)
    seed_task(store, "pool-kill", "r1", "default", "gate.v1")
    assert {:ok, 1} = Pool.poll_once(sup.pool)

    assert [worker] = Supervisor.health(sup).workers
    Process.exit(worker, :kill)

    assert_eventually(fn -> Supervisor.health(sup).in_flight == 0 end)
    assert Supervisor.health(sup).workers == [], "the killed worker's permit was released"

    assert [[true]] =
             Repo.query!(
               "SELECT lease_owner IS NOT NULL FROM \"#{ctx.schema}\".tasks WHERE run_id='r1'"
             ).rows,
           "the killed claim's store lease remains for recovery"

    seed_task(store, "pool-kill", "r2", "default", "ok.v1")
    assert_eventually(fn -> match?({:ok, 1}, Pool.poll_once(sup.pool)) end)

    assert :ok =
             wait_rec(ctx.rec, fn calls -> {:done, ext("pool-kill", "r2")} in calls end, 3_000)

    ManualClock.advance(ctx.clock, 200)

    assert match?(
             {:ok, recovered} when recovered >= 1,
             FlowkitStore.recover_expired(store, ManualClock.now(ctx.clock))
           ),
           "the killed attempt recovers through the store once its lease expires"
  end

  # --- rotation and lane isolation --------------------------------------------

  test "saturating one queue still admits injected work on another lane", %{store: store} do
    {sup, ctx} =
      make_sup(store,
        routes: [{"pool-sat", "a.q", :async}, {"pool-sat", "b.q", :blocking}],
        lanes: %{async: 1, blocking: 1},
        registry: fn _pool, rec ->
          %{"gate.v1" => gate_handler(rec), "deep.v1" => deep_handler(rec)}
        end
      )

    {:ok, _} = Supervisor.start(sup)
    blocking_sup = GenServer.whereis(sup.blocking)
    async_sup = GenServer.whereis(sup.async)

    seed_task(store, "pool-sat", "r1", "a.q", "gate.v1")
    assert {:ok, 1} = Pool.poll_once(sup.pool)
    assert Supervisor.health(sup).lanes.async.in_use == 1

    seed_task(store, "pool-sat", "r2", "b.q", "deep.v1")

    assert {:ok, 1} = Pool.poll_once(sup.pool),
           "rotation skips the saturated async queue and admits blocking-lane work"

    assert :ok =
             wait_rec(
               ctx.rec,
               fn calls -> Enum.count(calls, &match?({:deep, _, _}, &1)) == 1 end,
               3_000
             )

    [{:deep, _pid, ancestors}] = Enum.filter(Recorder.calls(ctx.rec), &match?({:deep, _, _}, &1))

    assert blocking_sup in ancestors,
           "blocking-lane work runs under the blocking supervisor"

    refute async_sup in ancestors,
           "blocking-lane work never runs under the async supervisor"

    assert Supervisor.health(sup).lanes.async.in_use == 1, "the async slot stays occupied"

    Recorder.record(ctx.rec, {:release, :now})
    assert_eventually(fn -> Supervisor.health(sup).in_flight == 0 end)

    run = read_run!(store, "pool-sat", "r1")
    assert is_map(run["activities"]["prepare:prepare:0"]["result"])
  end

  test "blocking handlers hand off and never run inline on an async host; nesting is rejected", %{
    store: store
  } do
    {sup, ctx} =
      make_sup(store,
        routes: [{"pool-block", "default", :async}],
        lanes: %{async: 1, blocking: 1},
        lane_overrides: %{"cpu.v1" => :blocking},
        registry: fn pool, rec -> %{"cpu.v1" => cpu_handler(rec, pool)} end
      )

    {:ok, _} = Supervisor.start(sup)
    blocking_sup = GenServer.whereis(sup.blocking)
    async_sup = GenServer.whereis(sup.async)

    seed_task(store, "pool-block", "r1", "default", "cpu.v1")
    assert {:ok, 1} = Pool.poll_once(sup.pool)

    assert :ok =
             wait_rec(
               ctx.rec,
               fn calls -> Enum.count(calls, &match?({:nested_outcome, _}, &1)) == 1 end,
               3_000
             )

    calls = Recorder.calls(ctx.rec)
    [{:enter, handler_pid, handler_ancestors}] = Enum.filter(calls, &match?({:enter, _, _}, &1))
    [{:nested_outcome, outcome}] = Enum.filter(calls, &match?({:nested_outcome, _}, &1))
    [{:exit, exit_pid}] = Enum.filter(calls, &match?({:exit, _}, &1))

    assert blocking_sup in handler_ancestors,
           "the blocking-classified handler ran under the blocking supervisor"

    refute async_sup in handler_ancestors,
           "the blocking-classified handler never ran inline on the async host"

    assert exit_pid == handler_pid

    assert outcome == {:error, :nested_blocking},
           "a blocking-lane host must reject nested blocking capacity requests"

    refute Enum.any?(calls, &match?({:inner, _, _}, &1)),
           "the rejected nested request consumed no blocking capacity"

    assert_eventually(fn -> Supervisor.health(sup).in_flight == 0 end)

    run = read_run!(store, "pool-block", "r1")
    assert is_map(run["activities"]["prepare:prepare:0"]["result"])
  end

  test "exhausted blocking capacity fails closed instead of running inline on the async host", %{
    store: store
  } do
    {sup, ctx} =
      make_sup(store,
        routes: [{"pool-satb", "b.q", :blocking}, {"pool-satb", "default", :async}],
        lanes: %{async: 1, blocking: 1},
        lane_overrides: %{"cpu.v1" => :blocking},
        registry: fn pool, rec ->
          %{"gate.v1" => gate_handler(rec), "cpu.v1" => cpu_handler(rec, pool)}
        end
      )

    {:ok, _} = Supervisor.start(sup)
    seed_task(store, "pool-satb", "r1", "b.q", "gate.v1")
    assert {:ok, 1} = Pool.poll_once(sup.pool), "the blocking lane is saturated by the gate"

    seed_task(store, "pool-satb", "r2", "default", "cpu.v1")
    assert {:ok, 1} = Pool.poll_once(sup.pool), "the async claim is admitted"

    # the failed attempt releases its async permit
    assert_eventually(fn -> Supervisor.health(sup).lanes.async.in_use == 0 end)

    run = read_run!(store, "pool-satb", "r2")
    assert run["status"] == "Failed", "the exhausted blocking lane fails the attempt closed"

    cause =
      run["history"]
      |> Enum.find(&(&1["kind"] == "ACTIVITY_FAILED"))
      |> Map.fetch!("data")
      |> Map.fetch!("cause")

    assert cause =~ "lane_saturated",
           "the failure cause is the saturated handoff, not an inline fallback: #{cause}"

    calls = Recorder.calls(ctx.rec)

    refute Enum.any?(calls, &match?({:inner, _, _}, &1)) or
             Enum.any?(calls, &match?({:enter, _, _}, &1)),
           "the cpu handler body never executed inline on the async host"

    Recorder.record(ctx.rec, {:release, :now})

    assert :ok =
             wait_rec(ctx.rec, fn calls -> {:exit, ext("pool-satb", "r1")} in calls end, 3_000)
  end

  # --- blocking permit accounting (E6 review) ---------------------------------

  test "concurrent blocking_apply never exceeds the blocking cap", %{store: store} do
    {sup, ctx} =
      make_sup(store,
        routes: [{"pool-cap", "default", :async}],
        lanes: %{async: 1, blocking: 1},
        registry: fn _pool, _rec -> %{} end
      )

    {:ok, _} = Supervisor.start(sup)
    pool = sup.pool
    me = self()

    for _ <- 1..4 do
      spawn(fn ->
        send(
          me,
          {:apply_res,
           Pool.blocking_apply(
             pool,
             fn ->
               Recorder.record(ctx.rec, {:b_enter, self()})
               Process.sleep(30)
               :done
             end,
             2_000
           )}
        )
      end)
    end

    results =
      for _ <- 1..4 do
        receive do
          {:apply_res, r} -> r
        end
      end

    oks = Enum.count(results, &match?({:ok, _}, &1))
    saturated = Enum.count(results, &(&1 == {:error, :lane_saturated}))
    assert oks == 1, "cap 1 admits exactly one concurrent blocking worker: #{inspect(results)}"
    assert saturated == 3, "the bounded rejects fail closed: #{inspect(results)}"

    enters =
      ctx.rec |> Recorder.calls() |> Enum.count(&match?({:b_enter, _}, &1))

    assert enters == 1, "at most one concurrent blocking worker ever ran"

    assert_eventually(fn -> Supervisor.health(sup).lanes.blocking.in_use == 0 end)

    assert match?({:ok, _}, Pool.blocking_apply(pool, fn -> :later end, 2_000)),
           "the permit is released after the blocking worker exits"
  end

  test "repeated blocking handoffs never drift the permit", %{store: store} do
    {sup, _ctx} =
      make_sup(store,
        routes: [{"pool-drift", "default", :async}],
        lanes: %{async: 1, blocking: 1},
        registry: fn _pool, _rec -> %{} end
      )

    {:ok, _} = Supervisor.start(sup)
    pool = sup.pool

    for _ <- 1..3 do
      assert {:ok, _} = Pool.blocking_apply(pool, fn -> Process.sleep(5) end, 2_000)
      assert_eventually(fn -> Supervisor.health(sup).lanes.blocking.in_use == 0 end)
    end

    # after repeated handoffs the cap still bounds: a held slot saturates
    me = self()

    spawn(fn ->
      send(me, {:holder, Pool.blocking_apply(pool, fn -> Process.sleep(60) end, 2_000)})
    end)

    Process.sleep(20)

    assert {:error, :lane_saturated} =
             Pool.blocking_apply(pool, fn -> :never end, 500),
           "the saturation gate survives repeated handoffs"

    assert_eventually(fn -> Supervisor.health(sup).lanes.blocking.in_use == 0 end)

    receive do
      {:holder, _} -> :ok
    after
      2_000 -> flunk("the holder never finished")
    end
  end

  test "a timed-out blocking_apply leaves no stale result in the caller mailbox", %{
    store: store
  } do
    {sup, _ctx} =
      make_sup(store,
        routes: [{"pool-timeout", "default", :async}],
        lanes: %{async: 1, blocking: 1},
        registry: fn _pool, _rec -> %{} end
      )

    {:ok, _} = Supervisor.start(sup)

    assert {:error, :blocking_timeout} =
             Pool.blocking_apply(
               sup.pool,
               fn ->
                 Process.sleep(80)
                 :late
               end,
               20
             )

    # capacity stays accounted until the blocking work actually exits
    assert_eventually(fn -> Supervisor.health(sup).lanes.blocking.in_use == 0 end)

    Process.sleep(120)

    receive do
      {:blocking_result, _ref, _res} ->
        flunk("a stale blocking result leaked into the caller mailbox")
    after
      50 -> :ok
    end
  end

  test "raw :kill_workers is not part of the production API", %{store: store} do
    {sup, _ctx} =
      make_sup(store,
        routes: [{"pool-gate", "default", :async}],
        registry: fn _pool, _rec -> %{} end
      )

    {:ok, _} = Supervisor.start(sup)

    assert GenServer.call(sup.pool, :kill_workers) == {:error, :unavailable},
           "the raw worker kill is gated out of the production API"
  end

  test "shutdown on a never-started pool reports :not_started", %{store: store} do
    {sup, _ctx} =
      make_sup(store,
        routes: [{"pool-notstarted", "default", :async}],
        registry: fn _pool, _rec -> %{} end
      )

    assert {:error, :not_started} = Supervisor.shutdown(sup, 100)
    assert Process.whereis(sup.pool) == nil
  end

  # --- manual mode unchanged ---------------------------------------------------

  test "manual poll/tick/recovery/cleanup primitives are unchanged", %{store: store} do
    {sup, ctx} =
      make_sup(store,
        routes: [{"pool-manual", "default", :async}],
        registry: fn _pool, rec -> %{"ok.v1" => ok_handler(rec)} end
      )

    {:ok, _} = Supervisor.start(sup)
    assert :ok = Supervisor.stop_admission(sup), "the pool is inert; manual mode owns the work"

    seed_task(store, "pool-manual", "r1", "default", "ok.v1")

    assert {:ok, run} =
             Runtime.poll_and_execute_in(ctx.runtime, "pool-manual", "default", "manual-worker")

    assert run["status"] == "Waiting",
           "prepare completed and the run parked on its waitForEvent"

    assert run["activities"]["prepare:prepare:0"]["result"] == %{}
    assert Enum.any?(Recorder.calls(ctx.rec), &(&1 == {:done, ext("pool-manual", "r1")}))

    assert {:ok, nil} =
             Runtime.poll_and_execute_in(ctx.runtime, "pool-manual", "default", "manual-worker")

    assert match?({:ok, _count}, Runtime.cleanup(ctx.runtime))
    assert Pool.poll_once(sup.pool) == {:ok, 0}, "the closed pool never competes with manual mode"
  end
end
