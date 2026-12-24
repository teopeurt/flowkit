defmodule FlowkitExec.SupervisionTest do
  @moduledoc """
  E7 heartbeat/cancellation/drain regression (Rust hardening B3/B4): bounded
  lease renewal for live claims, durable-first cancellation with monitor-based
  local notification, and bounded draining shutdown with recoverable
  unfinished work.

  Gates proven against real PostgreSQL 16 (schema per test):

  - renewals stop on losing ownership — after a competing takeover no further
    renewal call succeeds and the defunct claimant's heartbeat is dead;
  - renewal before expiry works, survives store contention through bounded
    retries with backoff, and stops bounded on non-lease renewal failures;
  - durable cancel/terminate fence the run in the store FIRST (one
    transactional status change) and only then notify local registered
    processes (monitor-based); a handler racing a cancel cannot commit after
    the cancel fences (persisted-row assertion);
  - a cancelled run cannot advance: signals are fenced, the pump refuses;
  - lease loss is recorded as lease loss, never as a timeout;
  - drain is bounded while heartbeats keep renewing the draining leases;
    bounded shutdown releases unfinished work for recovery by a fresh runtime
    with no double effects (each attempt invokes the handler exactly once).
  """

  use ExUnit.Case, async: false

  alias FlowkitExec.{
    Cancellation,
    Engine,
    Heartbeat,
    ManualClock,
    Pool,
    Recorder,
    Recovery,
    Registry,
    Runtime,
    Supervisor,
    TestHarness
  }

  alias FlowkitStore.{CompleteTaskRequest, Error, Repo}

  import FlowkitExec.TestHarness

  @lease_ms 300
  @margin 20

  setup do
    schema = fresh_schema()
    store = connect_store(schema, :native_v2)

    on_exit(fn -> FlowkitStore.drop_schema(schema) end)

    {:ok, store: store, schema: schema}
  end

  # --- helpers ---------------------------------------------------------------

  defp ext(ns, run), do: "#{ns}:#{run}:prepare:prepare:0"

  defp make_runtime(store, clock, opts) do
    registry = Registry.new("handlers-v1", Keyword.fetch!(opts, :handlers))

    Runtime.new(store,
      clock: clock,
      registry: registry,
      native_v2: true,
      lease_ms: Keyword.get(opts, :lease_ms, @lease_ms)
    )
  end

  defp make_sup(store, opts) do
    {:ok, clock} = start_supervised({ManualClock, Keyword.get(opts, :now, 4_000)})
    name = :"sup_e7_#{System.unique_integer([:positive])}"
    rec = start_supervised!(Recorder)

    registry = Registry.new("handlers-v1", Keyword.fetch!(opts, :registry).(name, rec))

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry: registry,
        native_v2: true,
        lease_ms: Keyword.get(opts, :lease_ms, @lease_ms)
      )

    config = %{runtime: runtime, routes: Keyword.fetch!(opts, :routes), name: name}

    config =
      Map.merge(config, Map.new(Keyword.take(opts, [:lanes, :lane_overrides, :poll_interval_ms])))

    config =
      case Keyword.get(opts, :heartbeat, %{}) do
        false -> Map.put(config, :heartbeat, false)
        cfg when is_map(cfg) -> Map.put(config, :heartbeat, cfg)
      end

    config =
      case Keyword.get(opts, :cancellation) do
        nil -> config
        cancellation -> Map.put(config, :cancellation, cancellation)
      end

    sup = Supervisor.new(config)
    {sup, %{clock: clock, rec: rec, runtime: runtime, schema: store.schema, name: name}}
  end

  defp gate_handler(rec) do
    fn call ->
      id = call.external_activity_id
      attempt = call.input["attempt"]
      Recorder.record(rec, {:enter, id, attempt})

      case wait_rec(rec, fn calls -> {:release, :now} in calls end, 5_000) do
        :ok -> Recorder.record(rec, {:exit, id, attempt})
        {:error, :timeout} -> Recorder.record(rec, {:gate_timeout, id})
      end

      {:ok, %{}}
    end
  end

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

  defp claim!(store, ns, run_id, owner, now, lease_ms \\ @lease_ms) do
    {:ok, task} =
      FlowkitStore.claim_task_protocol(
        store,
        ns,
        "default",
        native_protocol(),
        owner,
        now,
        lease_ms
      )

    refute task == nil, "expected a claimable task for #{ns}/#{run_id}"
    task
  end

  defp task_row(schema, run_id) do
    rows =
      Repo.query!(
        "SELECT attempt, lease_owner, lease_token, lease_expires_at FROM \"#{schema}\".tasks WHERE run_id=$1",
        [run_id]
      ).rows

    case rows do
      [[attempt, owner, token, expires]] ->
        %{attempt: attempt, owner: owner, token: token, expires: expires}

      [] ->
        nil
    end
  end

  defp history_kinds(run), do: Enum.map(run["history"], & &1["kind"])

  defp drain_renewed do
    receive do
      {:heartbeat_renewed, _, _} -> drain_renewed()
    after
      0 -> :ok
    end
  end

  defp start_ticker(clock, every_ms \\ 10, step_ms \\ 2) do
    {:ok, pid} = Task.start_link(fn -> ticker_loop(clock, every_ms, step_ms) end)
    pid
  end

  defp ticker_loop(clock, every_ms, step_ms) do
    Process.sleep(every_ms)
    ManualClock.advance(clock, step_ms)
    ticker_loop(clock, every_ms, step_ms)
  end

  # --- heartbeat: renewal before expiry, takeover, bounded retries -----------

  test "heartbeat renews before expiry and stops on a competing takeover", %{
    store: store,
    schema: schema
  } do
    ns = "sup-hb"
    {:ok, clock} = start_supervised({ManualClock, 4_000})
    runtime = make_runtime(store, ManualClock.clock(clock), handlers: %{})
    seed_lease_fixture(store, ns, "r1", nil)
    claimed = claim!(store, ns, "r1", "owner-a", 4_000)
    assert claimed.lease.owner == "owner-a"

    {:ok, hb} =
      Heartbeat.start_link(runtime: runtime, task: claimed, worker: self(), margin_ms: @margin)

    # renewals succeed while the claim is live (stored expiry stays ahead)
    assert_receive {:heartbeat_renewed, "prepare:prepare:0", 4_300}, 2_000
    assert_receive {:heartbeat_renewed, "prepare:prepare:0", 4_300}, 2_000

    # competing takeover: the lease expires, recovery frees the occurrence
    # (attempt bumped) and a competitor claims it with a fresh owner+token
    ManualClock.advance(clock, 400)

    {:ok, taken} =
      FlowkitStore.claim_task_protocol(
        store,
        ns,
        "default",
        native_protocol(),
        "owner-b",
        4_400,
        @lease_ms
      )

    assert taken.attempt == 2
    assert taken.lease.owner == "owner-b"

    # the stale claimant loses ownership and its heartbeat stops for good
    assert_receive {:heartbeat_lease_lost, "prepare:prepare:0"}, 3_000
    assert_eventually(fn -> not Process.alive?(hb) end)

    assert {:error, %Error{kind: :lease_lost}} =
             FlowkitStore.renew_task(store, claimed, 4_400, @lease_ms)

    drain_renewed()
    refute_receive {:heartbeat_renewed, _, _}, 400

    row = task_row(schema, "r1")
    assert row.attempt == 2
    assert row.owner == "owner-b"
    assert row.token != claimed.lease.token
  end

  test "heartbeat renews with bounded retries and backoff through store contention", %{
    store: store,
    schema: schema
  } do
    ns = "sup-contention"
    {:ok, clock} = start_supervised({ManualClock, 4_000})
    runtime = make_runtime(store, ManualClock.clock(clock), handlers: %{})
    seed_lease_fixture(store, ns, "r1", nil)
    claimed = claim!(store, ns, "r1", "owner-a", 4_000)

    {:ok, hb} =
      Heartbeat.start_link(runtime: runtime, task: claimed, worker: self(), margin_ms: @margin)

    assert_receive {:heartbeat_renewed, "prepare:prepare:0", 4_300}, 3_000

    # hold the task row locked on a second connection: every renewal blocks on
    # the row lock and fails bounded (lock_timeout → contention)
    parent = self()

    locker =
      Task.async(fn ->
        Repo.transaction(fn ->
          Repo.query!(
            "SELECT lease_owner FROM \"#{schema}\".tasks WHERE run_id=$1 FOR UPDATE",
            ["r1"]
          )

          send(parent, :locked)

          receive do
            {:release, :lock} -> :ok
          after
            5_000 -> :ok
          end

          :ok
        end)
      end)

    assert_receive :locked, 2_000
    Process.sleep(800)

    # the loop keeps retrying with backoff and succeeds once the lock releases
    send(locker.pid, {:release, :lock})
    assert_receive {:heartbeat_renewed, "prepare:prepare:0", 4_300}, 8_000
    assert Process.alive?(hb)
  end

  test "heartbeat stops bounded after exhausting retries on a non-lease renewal failure", %{
    store: store,
    schema: schema
  } do
    ns = "sup-exhaust"
    {:ok, clock} = start_supervised({ManualClock, 4_000})
    runtime = make_runtime(store, ManualClock.clock(clock), handlers: %{})
    seed_lease_fixture(store, ns, "r1", nil)
    claimed = claim!(store, ns, "r1", "owner-a", 4_000)

    {:ok, hb} =
      Heartbeat.start_link(
        runtime: runtime,
        task: claimed,
        worker: self(),
        margin_ms: @margin,
        max_retries: 2,
        backoff_ms: 10
      )

    assert_receive {:heartbeat_renewed, "prepare:prepare:0", 4_300}, 3_000

    Repo.query!("DELETE FROM \"#{schema}\".runs WHERE run_id=$1", ["r1"])

    assert_receive {:heartbeat_stopped, "prepare:prepare:0", %Error{kind: :not_found}}, 5_000
    assert_eventually(fn -> not Process.alive?(hb) end)
  end

  # --- durable-first cancellation --------------------------------------------

  test "durable cancel fences the store first, then notifies local processes; " <>
         "a cancelled run cannot advance",
       %{store: store} do
    ns = "sup-cancel"
    cancellation = start_supervised!({Cancellation, name: :e7_cancel_a})
    {:ok, clock} = start_supervised({ManualClock, 4_000})
    runtime = make_runtime(store, ManualClock.clock(clock), handlers: %{})
    seed_lease_fixture(store, ns, "r1", nil)
    claimed = claim!(store, ns, "r1", "owner-a", 4_000)

    {:ok, hb} =
      Heartbeat.start_link(runtime: runtime, task: claimed, worker: self(), margin_ms: @margin)

    assert_receive {:heartbeat_renewed, "prepare:prepare:0", _}, 3_000

    :ok = Cancellation.register(cancellation, ns, "r1", self())

    # the fence is durable: one transactional status change, committed first
    {:ok, cancelled} = Cancellation.cancel(runtime, ns, "r1", cancellation)
    assert cancelled["status"] == "Cancelled"
    assert cancelled["wait"] == nil and cancelled["timer"] == nil
    assert Enum.any?(cancelled["history"], &(&1["kind"] == "WORKFLOW_CANCELLED"))

    # only after the fence do local registered processes get notified
    assert_received {:flowkit_cancelled, ^ns, "r1"}

    # the heartbeat can no longer renew a cancelled run: ownership is lost
    assert_receive {:heartbeat_lease_lost, "prepare:prepare:0"}, 3_000
    assert_eventually(fn -> not Process.alive?(hb) end)

    assert {:error, %Error{kind: :lease_lost}} =
             FlowkitStore.renew_task(store, claimed, 4_000, @lease_ms)

    # idempotent: a second cancel returns the fenced run unchanged
    {:ok, again} = Cancellation.cancel(runtime, ns, "r1", cancellation)
    assert again["revision"] == cancelled["revision"]
    refute_received {:flowkit_cancelled, ^ns, "r1"}

    # a cancelled run cannot advance: signals are fenced, the pump refuses
    assert {:error, _error} =
             Engine.signal(
               runtime,
               ns,
               "r1",
               "evt-1",
               "prepare:approval:0",
               "approval.received",
               "r1",
               %{
                 "x" => 1
               }
             )

    assert {:ok, run} = Recovery.pump_in(runtime, ns, "r1")
    assert run["status"] == "Cancelled"
    assert run["revision"] == cancelled["revision"]

    # even a lease-valid post-cancel completion is rejected by the store fence
    updated =
      cancelled
      |> Map.put("revision", cancelled["revision"] + 1)
      |> Map.put("updated_at", 4_000)

    assert {:error, %Error{kind: :pin_mismatch}} =
             FlowkitStore.complete_task(store, %CompleteTaskRequest{
               task: claimed,
               now: 4_000,
               expected_revision: cancelled["revision"],
               run: updated,
               operation_id: "post-cancel-complete",
               fingerprint: "post-cancel-complete",
               add_tasks: [],
               result: %{"status" => "succeeded"}
             })

    assert {:error, %Error{kind: :unsupported}} =
             FlowkitStore.commit(
               store,
               commit_req("r1", cancelled["revision"], "post-cancel-commit", updated, [])
             )

    fenced = read_run!(store, ns, "r1")
    assert fenced["revision"] == cancelled["revision"]
    assert fenced["activities"]["prepare:prepare:0"]["result"] == nil
  end

  test "terminate marks reconciliation_required and notifies locals; terminal runs refuse terminate",
       %{store: store} do
    ns = "sup-term"
    cancellation = start_supervised!({Cancellation, name: :e7_cancel_c})
    {:ok, clock} = start_supervised({ManualClock, 4_000})
    runtime = make_runtime(store, ManualClock.clock(clock), handlers: %{})
    seed_lease_fixture(store, ns, "r1", nil)

    :ok = Cancellation.register(cancellation, ns, "r1", self())

    {:ok, terminated} = Cancellation.terminate(runtime, ns, "r1", cancellation)
    assert terminated["status"] == "Terminated"
    assert terminated["reconciliation_required"] == true
    assert Enum.any?(terminated["history"], &(&1["kind"] == "WORKFLOW_TERMINATED"))
    assert_received {:flowkit_terminated, ^ns, "r1"}

    # Rust parity: terminate does not early-return on a terminal run — the
    # store fence rejects it
    snapshot = TestHarness.snapshot(ns, "r2") |> Map.put("status", "Completed")
    assert {:ok, :ok} = FlowkitStore.create_run(store, snapshot, "r2-start", "term-seed")

    assert {:error, %Error{kind: :unsupported}} =
             Cancellation.terminate(runtime, ns, "r2", cancellation)
  end

  test "a handler racing a cancel cannot commit after the cancel fences (persisted rows)", %{
    store: store,
    schema: schema
  } do
    ns = "sup-race"
    cancellation = start_supervised!({Cancellation, name: :e7_cancel_b})

    {sup, ctx} =
      make_sup(store,
        routes: [{ns, "default", :async}],
        heartbeat: %{margin_ms: @margin},
        cancellation: cancellation,
        registry: fn _name, rec -> %{"prepare.v1" => gate_handler(rec)} end
      )

    {:ok, _} = Supervisor.start(sup)
    seed_lease_fixture(store, ns, "r1", nil)
    assert {:ok, 1} = Pool.poll_once(sup.pool)

    assert_eventually(fn -> {:enter, ext(ns, "r1"), 1} in Recorder.calls(ctx.rec) end)

    :ok = Cancellation.register(cancellation, ns, "r1", self())

    # the cancel fences durably while the handler is still blocked
    {:ok, cancelled} = Cancellation.cancel(ctx.runtime, ns, "r1", cancellation)
    assert_received {:flowkit_cancelled, ^ns, "r1"}

    Recorder.record(ctx.rec, {:release, :now})
    assert_eventually(fn -> Supervisor.health(sup).in_flight == 0 end, 5_000)

    # persisted rows: the cancel fence is the last write — no post-cancel commit
    run = read_run!(store, ns, "r1")
    assert run["status"] == "Cancelled"
    assert run["revision"] == cancelled["revision"]
    assert run["activities"]["prepare:prepare:0"]["result"] == nil
    assert Enum.any?(run["history"], &(&1["kind"] == "WORKFLOW_CANCELLED"))
    refute "ACTIVITY_TIMEOUT" in history_kinds(run)
    refute "ACTIVITY_LEASE_LOST" in history_kinds(run)
    assert task_row(schema, "r1") != nil, "the fenced occurrence was never committed away"
  end

  # --- lease loss is not a timeout --------------------------------------------

  test "lease loss is recorded as lease loss, never as a timeout", %{store: store, schema: schema} do
    ns = "sup-loss"

    {sup, ctx} =
      make_sup(store,
        routes: [{ns, "default", :async}],
        heartbeat: %{margin_ms: @margin},
        registry: fn _name, rec -> %{"prepare.v1" => gate_handler(rec)} end
      )

    {:ok, _} = Supervisor.start(sup)
    seed_lease_fixture(store, ns, "r1", 10)
    assert {:ok, 1} = Pool.poll_once(sup.pool)

    assert_eventually(fn -> {:enter, ext(ns, "r1"), 1} in Recorder.calls(ctx.rec) end)

    # competing takeover mid-handler: recovery bumps the attempt, a competitor
    # claims the occurrence with a fresh lease
    ManualClock.advance(ctx.clock, 400)

    {:ok, taken} =
      FlowkitStore.claim_task_protocol(
        store,
        ns,
        "default",
        native_protocol(),
        "owner-b",
        4_400,
        @lease_ms
      )

    assert taken.attempt == 2

    # release the stranded handler: the worker must abort with lease loss
    Recorder.record(ctx.rec, {:release, :now})
    assert_eventually(fn -> Supervisor.health(sup).in_flight == 0 end, 5_000)
    assert_eventually(fn -> Supervisor.health(sup).lease_losses == 1 end, 3_000)

    run = read_run!(store, ns, "r1")
    kinds = history_kinds(run)
    assert "ACTIVITY_LEASE_LOST" in kinds, "lease loss must be durably recorded as lease loss"
    refute "ACTIVITY_TIMEOUT" in kinds
    refute "RETRY_EXHAUSTED" in kinds
    assert run["status"] == "Running"
    assert run["activities"]["prepare:prepare:0"]["result"] == nil

    # the loser scheduled nothing: the store's recovery owns the reclaim
    row = task_row(schema, "r1")
    assert row.attempt == 2
    assert row.owner == "owner-b"
  end

  # --- drain and bounded shutdown ---------------------------------------------

  test "drain is bounded while heartbeats keep renewing the draining leases", %{
    store: store,
    schema: schema
  } do
    ns = "sup-drain"

    {sup, ctx} =
      make_sup(store,
        routes: [{ns, "default", :async}],
        heartbeat: %{margin_ms: @margin},
        registry: fn _name, rec -> %{"prepare.v1" => gate_handler(rec)} end
      )

    {:ok, _} = Supervisor.start(sup)
    start_ticker(ctx.clock)
    seed_lease_fixture(store, ns, "r1", nil)
    assert {:ok, 1} = Pool.poll_once(sup.pool)

    assert_eventually(fn -> {:enter, ext(ns, "r1"), 1} in Recorder.calls(ctx.rec) end)

    # heartbeats extend the authoritative lease while the handler is draining
    assert_eventually(fn -> task_row(schema, "r1").expires > 4_300 end, 5_000)

    :ok = Supervisor.stop_admission(sup)

    assert {:error, :timeout} = Supervisor.drain(sup, 200),
           "drain is bounded while a handler hangs"

    Recorder.record(ctx.rec, {:release, :now})
    assert :ok = Supervisor.drain(sup, 5_000)
    assert Supervisor.health(sup).in_flight == 0

    run = read_run!(store, ns, "r1")
    assert run["status"] == "Waiting", "the run advanced normally through the pump"
    assert task_row(schema, "r1") == nil, "a completed claim releases its lease row"
  end

  test "bounded shutdown releases unfinished work; a fresh runtime recovers it without double effects",
       %{store: store} do
    ns = "sup-shutdown"

    {sup, ctx} =
      make_sup(store,
        routes: [{ns, "default", :async}],
        heartbeat: %{margin_ms: @margin},
        registry: fn _name, rec -> %{"prepare.v1" => gate_handler(rec)} end
      )

    {:ok, _} = Supervisor.start(sup)
    seed_lease_fixture(store, ns, "r1", 10)
    assert {:ok, 1} = Pool.poll_once(sup.pool)

    assert_eventually(fn -> {:enter, ext(ns, "r1"), 1} in Recorder.calls(ctx.rec) end)

    # bounded shutdown stops admission, drains bounded and kills the straggler;
    # no heartbeat is left renewing the abandoned claim
    assert :ok = Supervisor.shutdown(sup, 200)
    assert Process.whereis(sup.pool) == nil
    assert Process.whereis(sup.name) == nil

    # fresh runtime: the released claim recovers through the store primitives
    fresh =
      make_runtime(store, ManualClock.clock(ctx.clock),
        handlers: %{
          "prepare.v1" => fn call ->
            Recorder.record(ctx.rec, {:enter, call.external_activity_id, call.input["attempt"]})
            {:ok, %{}}
          end
        }
      )

    ManualClock.advance(ctx.clock, 1_400)
    assert {:ok, recovered} = FlowkitStore.recover_expired(store, ManualClock.now(ctx.clock))
    assert recovered >= 1

    {:ok, claim} = Runtime.claim_for_poll(fresh, ns, "default", "fresh-owner")
    assert claim.claim_active
    assert claim.task.attempt == 2, "the reclaimed attempt consumes the attempt budget"

    {:ok, outcome} = Runtime.attempt_outcome(fresh, claim.run, claim.task)
    assert {:ok, _run} = Runtime.finish_claim(fresh, claim.task, claim.run, outcome)

    # no double effects: the killed attempt 1 ran exactly once, the recovered
    # attempt 2 ran exactly once
    enters = Enum.filter(Recorder.calls(ctx.rec), &match?({:enter, _, _}, &1))
    assert Enum.count(enters, &match?({:enter, _, 1}, &1)) == 1
    assert Enum.count(enters, &match?({:enter, _, 2}, &1)) == 1

    run = read_run!(store, ns, "r1")
    assert run["status"] == "Waiting"
    assert run["activities"]["prepare:prepare:0"]["result"] != nil
  end

  # --- configuration -----------------------------------------------------------

  test "pool config accepts heartbeat/cancellation options and rejects invalid shapes", %{
    store: store
  } do
    {:ok, clock} = start_supervised({ManualClock, 4_000})
    runtime = make_runtime(store, ManualClock.clock(clock), handlers: %{})

    assert %Supervisor{} =
             Supervisor.new(%{
               runtime: runtime,
               routes: [{"sup-cfg", "default", :async}],
               heartbeat: %{margin_ms: 5, max_retries: 2, backoff_ms: 1},
               cancellation: :e7_cancel_cfg
             })

    assert %Supervisor{} =
             Supervisor.new(%{
               runtime: runtime,
               routes: [{"ns2", "default", :async}],
               heartbeat: false
             })

    assert_raise ArgumentError, ~r/heartbeat/i, fn ->
      Supervisor.new(%{
        runtime: runtime,
        routes: [{"ns3", "default", :async}],
        heartbeat: %{nope: 1}
      })
    end

    assert_raise ArgumentError, ~r/heartbeat/i, fn ->
      Supervisor.new(%{
        runtime: runtime,
        routes: [{"ns4", "default", :async}],
        heartbeat: %{margin_ms: 0}
      })
    end

    assert_raise ArgumentError, ~r/cancellation/i, fn ->
      Supervisor.new(%{
        runtime: runtime,
        routes: [{"ns5", "default", :async}],
        cancellation: "named"
      })
    end

    assert_raise ArgumentError, ~r/unknown pool config keys/, fn ->
      Supervisor.new(%{runtime: runtime, routes: [{"ns6", "default", :async}], renewal: %{}})
    end
  end

  test "a pool without heartbeat/cancellation behaves unchanged", %{store: store} do
    ns = "sup-plain"

    {sup, ctx} =
      make_sup(store,
        routes: [{ns, "default", :async}],
        heartbeat: false,
        registry: fn _name, rec ->
          %{
            "prepare.v1" => fn call ->
              Recorder.record(rec, {:done, call.external_activity_id})
              {:ok, %{}}
            end
          }
        end
      )

    {:ok, _} = Supervisor.start(sup)
    seed_lease_fixture(store, ns, "r1", nil)
    assert {:ok, 1} = Pool.poll_once(sup.pool)

    assert_eventually(fn -> {:done, ext(ns, "r1")} in Recorder.calls(ctx.rec) end)
    assert_eventually(fn -> read_run!(store, ns, "r1")["status"] == "Waiting" end)
  end
end
