defmodule FlowkitExec.ServiceTest do
  @moduledoc """
  The E18 service-boundary regression: an explicitly-started gRPC service on a
  restrictive Unix socket, contract handlers that call only the existing
  `Runtime`/`Engine`/`Cancellation` APIs, and restart independence — a fresh
  service (and a fresh runtime/store handle) re-reads run state from
  PostgreSQL and re-streams it from a caller-supplied cursor.

  The tests drive the same handler functions the gRPC surface dispatches to
  (`FlowkitExec.Service.Handler.*` with the generated request structs); the
  wire itself is exercised by the scripted Node round-trip recorded in the
  task receipt.
  """

  use ExUnit.Case, async: false

  alias FlowkitExec.{Registry, Runtime, Service}
  alias FlowkitExec.Service.Handler

  @registry_version "handlers-v1"
  @namespace "service-test"

  setup do
    schema = "flowkit_e18_" <> Integer.to_string(System.unique_integer([:positive]))
    assert {:ok, store} = FlowkitStore.connect(repo_url(), schema)

    on_exit(fn -> FlowkitStore.drop_schema(schema) end)

    socket_path =
      Path.join(System.tmp_dir!(), "flowkit_e18_#{System.unique_integer([:positive])}.sock")

    on_exit(fn -> File.rm(socket_path) end)

    {:ok, store: store, schema: schema, socket_path: socket_path}
  end

  defp repo_url, do: Application.fetch_env!(:flowkit_store, FlowkitStore.Repo)[:url]

  defp handlers(publishes) do
    %{
      "prepare.v1" => fn call ->
        {:ok, %{"prepared" => call.input["request"]}}
      end,
      "publish.v1" => fn call ->
        publish = %{"published" => call.input["prepared"]}
        :ets.insert(publishes, {make_ref(), publish})
        {:ok, publish}
      end
    }
  end

  defp runtime!(store, publishes) do
    Runtime.new(store,
      clock: fn -> System.system_time(:millisecond) end,
      registry: Registry.new(@registry_version, handlers(publishes))
    )
  end

  defp service_opts(socket_path, runtime, name) do
    [
      socket_path: socket_path,
      runtime: runtime,
      name: name,
      stream_poll_ms: 10,
      stream_timeout_ms: 15_000,
      stream_max_events: 1_000
    ]
  end

  defp start_service!(socket_path, runtime, name) do
    {:ok, sup} =
      Supervisor.start_link([{Service, service_opts(socket_path, runtime, name)}],
        strategy: :one_for_one
      )

    assert File.exists?(socket_path), "socket file materialized"

    sup
  end

  defp stub(name), do: %{server: Service.server(name)}

  defp definition_json, do: Jason.encode!(FlowkitLang.Fixtures.load!("portable-approval.json"))

  defp input_json, do: Jason.encode!(%{"request" => "purchase-42"})

  defp start_request(run_id) do
    %FlowkitExecutor.StartRunRequest{
      namespace: @namespace,
      run_id: run_id,
      definition_json: definition_json(),
      input_json: input_json()
    }
  end

  defp decode(json), do: Jason.decode!(json)

  defp collector do
    events = :ets.new(:service_events, [:public, :bag])
    {events, fn event -> :ets.insert(events, {make_ref(), event}) end}
  end

  defp event_kinds(events) do
    events |> :ets.tab2list() |> Enum.map(fn {_, event} -> event.kind end)
  end

  # --- Explicit supervision, socket hygiene and permissions -------------------

  test "nothing starts implicitly; the supervisor child owns the socket lifecycle", %{
    store: store,
    socket_path: socket_path
  } do
    publishes = :ets.new(:publishes, [:public, :bag])
    runtime = runtime!(store, publishes)
    name = :"service_implicit_#{System.unique_integer([:positive])}"

    _spec = Service.child_spec(service_opts(socket_path, runtime, name))

    assert GenServer.whereis(name) == nil, "child_spec construction starts nothing"
    refute File.exists?(socket_path)

    sup = start_service!(socket_path, runtime, name)
    assert GenServer.whereis(name) != nil
    assert File.exists?(socket_path)

    Supervisor.stop(sup, :normal, 5_000)
    assert GenServer.whereis(name) == nil
    refute File.exists?(socket_path), "socket removed on stop"
  end

  test "the socket binds with restrictive permissions — no permissive window after bind", %{
    store: store,
    socket_path: socket_path
  } do
    publishes = :ets.new(:publishes, [:public, :bag])
    runtime = runtime!(store, publishes)
    name = :"service_window_#{System.unique_integer([:positive])}"

    # Watch the path from before the service starts — from two observers on
    # different schedulers: a BEAM poller and an external busy-loop `stat`.
    # The FIRST mode observed once the socket file appears is the post-bind
    # mode. A bind that relies on a later chmod leaves a permissive window
    # (0755) that this catches.
    beam_first_mode = Task.async(fn -> wait_for_first_stat(socket_path) end)
    shell_first_mode = Task.async(fn -> shell_first_stat(socket_path) end)

    sup = start_service!(socket_path, runtime, name)

    for {label, mode} <- [
          {"beam", Task.await(beam_first_mode, 15_000)},
          {"shell", Task.await(shell_first_mode, 15_000)}
        ] do
      assert mode == 0o600,
             "the socket must carry owner-only permissions from the moment it appears (#{label} saw #{mode |> Integer.to_string(8)})"
    end

    %File.Stat{mode: mode} = File.stat!(socket_path)
    assert Bitwise.band(mode, 0o777) == 0o600

    Supervisor.stop(sup, :normal, 5_000)
  end

  defp wait_for_first_stat(socket_path) do
    case File.stat(socket_path) do
      {:ok, %File.Stat{mode: mode}} ->
        Bitwise.band(mode, 0o777)

      {:error, _} ->
        Process.sleep(1)
        wait_for_first_stat(socket_path)
    end
  end

  # A separate OS process busy-polls for the socket and stats it immediately —
  # it sees the socket's mode at creation time without BEAM scheduling delays.
  defp shell_first_stat(socket_path) do
    {out, 0} =
      System.cmd("/bin/sh", [
        "-c",
        "for i in $(seq 1 1000000); do [ -S '#{socket_path}' ] && break; done; " <>
          "if [ -S '#{socket_path}' ]; then stat -c '%a' '#{socket_path}'; else echo 0; fi"
      ])

    case String.trim(out) |> String.to_integer(8) do
      0 -> raise "socket never materialized for the shell observer"
      mode -> mode
    end
  end

  test "stale socket files are reclaimed: a dead socket and a regular file", %{
    store: store,
    socket_path: socket_path
  } do
    publishes = :ets.new(:publishes, [:public, :bag])
    runtime = runtime!(store, publishes)
    name = :"service_stale_#{System.unique_integer([:positive])}"

    # A dead socket left by an unclean shutdown: bind, then close the listener
    # so the path holds a socket file nobody serves.
    {:ok, listener} = :gen_tcp.listen(0, ip: {:local, socket_path})
    :gen_tcp.close(listener)

    sup = start_service!(socket_path, runtime, name)
    Supervisor.stop(sup, :normal, 5_000)

    # A regular file at the path is not a live socket either.
    File.touch!(socket_path)

    sup2 = start_service!(socket_path, runtime, name)
    Supervisor.stop(sup2, :normal, 5_000)
  end

  test "a live socket at the configured path refuses to start and is left intact", %{
    store: store,
    socket_path: socket_path
  } do
    publishes = :ets.new(:publishes, [:public, :bag])
    runtime = runtime!(store, publishes)
    name = :"service_live_#{System.unique_integer([:positive])}"

    {:ok, listener} = :gen_tcp.listen(0, ip: {:local, socket_path})

    assert_raise FlowkitExec.Service.SocketInUse, fn ->
      Service.start_link(service_opts(socket_path, runtime, name))
    end

    # The live listener is untouched: it still accepts connections.
    assert {:ok, client} = :gen_tcp.connect({:local, socket_path}, 0, [], 2_000)
    :gen_tcp.close(client)
    :gen_tcp.close(listener)
    File.rm(socket_path)
  end

  test "service configuration is validated", %{socket_path: socket_path, store: store} do
    publishes = :ets.new(:publishes, [:public, :bag])
    runtime = runtime!(store, publishes)

    assert_raise ArgumentError, ~r/socket_path must be a non-empty binary/, fn ->
      Service.start_link(
        Keyword.delete(service_opts(socket_path, runtime, :svc_cfg), :socket_path)
      )
    end

    assert_raise ArgumentError, ~r/runtime must be a FlowkitExec.Runtime/, fn ->
      Service.start_link(Keyword.delete(service_opts(socket_path, runtime, :svc_cfg2), :runtime))
    end
  end

  # --- The contract drives the full approval run ------------------------------

  test "start, poll, signal, tick and poll publish the intent and complete the run", %{
    store: store,
    socket_path: socket_path
  } do
    publishes = :ets.new(:publishes, [:public, :bag])
    runtime = runtime!(store, publishes)
    name = :"service_contract_#{System.unique_integer([:positive])}"
    sup = start_service!(socket_path, runtime, name)
    stream = stub(name)

    started = Handler.start_run(stream, start_request("approval-1"))
    started_run = decode(started.run_json)
    assert started_run["status"] == "Running"

    polled =
      Handler.poll(stream, %FlowkitExecutor.PollRequest{
        namespace: @namespace,
        queue: "default",
        worker: "test-worker"
      })

    parked = decode(polled.run_json)
    assert parked["status"] == "Waiting" and parked["wait"]["event_type"] == "approval.received"

    # The wait fields come back through the status read (the Node client's path).
    status =
      Handler.status(stream, %FlowkitExecutor.StatusRequest{
        namespace: @namespace,
        run_id: "approval-1"
      })

    wait = decode(status.run_json)["wait"]
    assert wait["occurrence_id"] && wait["correlation"]

    signalled =
      Handler.signal(stream, %FlowkitExecutor.SignalRequest{
        namespace: @namespace,
        run_id: "approval-1",
        event_id: "approval-e18-1",
        occurrence_id: wait["occurrence_id"],
        event_type: wait["event_type"],
        correlation: wait["correlation"],
        payload_json: Jason.encode!(%{"approved" => true})
      })

    signalled_run = decode(signalled.run_json)
    # The signal response is pre-pump; the pump parks the run on the timer.
    assert signalled_run["status"] == "Running"

    parked_status =
      Handler.status(stream, %FlowkitExecutor.StatusRequest{
        namespace: @namespace,
        run_id: "approval-1"
      })

    parked_after_signal = decode(parked_status.run_json)
    assert parked_after_signal["status"] == "Waiting"
    assert parked_after_signal["timer"]["occurrence_id"] == "sleep:cooldown"

    # The cooldown timer (1000ms) must be due before the tick fires it.
    Process.sleep(1_100)

    ticked =
      Handler.tick(stream, %FlowkitExecutor.TickRequest{
        namespace: @namespace,
        run_id: "approval-1"
      })

    assert decode(ticked.run_json)["stage"] == "publish"

    published =
      Handler.poll(stream, %FlowkitExecutor.PollRequest{
        namespace: @namespace,
        queue: "default",
        worker: "test-worker"
      })

    completed = decode(published.run_json)
    assert completed["status"] == "Completed"

    final_status =
      Handler.status(stream, %FlowkitExecutor.StatusRequest{
        namespace: @namespace,
        run_id: "approval-1"
      })

    final = decode(final_status.run_json)
    assert final["terminal_output"] == %{"published" => %{"prepared" => "purchase-42"}}

    assert decode(final_status.kernel_state_json) == %{},
           "scripted runs carry no kernel projection"

    assert length(:ets.tab2list(publishes)) == 1, "exactly one publication"

    Supervisor.stop(sup, :normal, 5_000)
  end

  test "cancel drives a terminal Cancelled stream end", %{store: store, socket_path: socket_path} do
    publishes = :ets.new(:publishes, [:public, :bag])
    runtime = runtime!(store, publishes)
    name = :"service_cancel_#{System.unique_integer([:positive])}"
    sup = start_service!(socket_path, runtime, name)
    stream = stub(name)

    _ = Handler.start_run(stream, start_request("approval-2"))

    {events, emitter} = collector()

    stream_task =
      Task.async(fn ->
        Handler.stream(runtime, @namespace, "approval-2", 0, 1_000, 15_000, emitter)
      end)

    Process.sleep(200)

    cancelled =
      Handler.cancel(stream, %FlowkitExecutor.CancelRequest{
        namespace: @namespace,
        run_id: "approval-2"
      })

    assert decode(cancelled.run_json)["status"] == "Cancelled"

    assert {:ok, :terminated} = Task.await(stream_task, 20_000)
    assert "terminal" in event_kinds(events), "the stream ended with a terminal event"

    status =
      Handler.status(stream, %FlowkitExecutor.StatusRequest{
        namespace: @namespace,
        run_id: "approval-2"
      })

    final = decode(status.run_json)
    assert final["status"] == "Cancelled" and final["terminal_output"] == nil

    Supervisor.stop(sup, :normal, 5_000)
  end

  test "event streams are bounded: max_events caps the emitted events", %{
    store: store,
    socket_path: socket_path
  } do
    publishes = :ets.new(:publishes, [:public, :bag])
    runtime = runtime!(store, publishes)
    name = :"service_bounded_#{System.unique_integer([:positive])}"
    sup = start_service!(socket_path, runtime, name)
    stream = stub(name)

    _ = Handler.start_run(stream, start_request("approval-3"))

    # The run is Running with a pending claim; the event cap bounds the stream.
    {events, emitter} = collector()

    assert {:ok, :bounded} =
             Handler.stream(runtime, @namespace, "approval-3", 0, 1, 15_000, emitter)

    assert length(:ets.tab2list(events)) == 1, "the stream emitted at most max_events events"

    Supervisor.stop(sup, :normal, 5_000)
  end

  # --- Restart independence ---------------------------------------------------

  test "a restarted service re-reads run state and history from PostgreSQL", %{
    schema: schema,
    socket_path: socket_path
  } do
    publishes = :ets.new(:publishes, [:public, :bag])
    name = :"service_restart_#{System.unique_integer([:positive])}"

    assert {:ok, initial_store} = FlowkitStore.connect(repo_url(), schema)
    runtime = runtime!(initial_store, publishes)
    sup = start_service!(socket_path, runtime, name)
    stream = stub(name)

    _ = Handler.start_run(stream, start_request("approval-4"))

    polled =
      Handler.poll(stream, %FlowkitExecutor.PollRequest{
        namespace: @namespace,
        queue: "default",
        worker: "test-worker"
      })

    parked = decode(polled.run_json)
    history_at_park = length(parked["history"])

    # Simulate the process restart: the service supervisor dies (all service
    # memory gone) and a brand-new service comes up with a brand-new store
    # handle and runtime built from configuration.
    Supervisor.stop(sup, :normal, 5_000)

    assert {:ok, fresh_store} = FlowkitStore.connect(repo_url(), schema)
    fresh_runtime = runtime!(fresh_store, publishes)
    _sup2 = start_service!(socket_path, fresh_runtime, name)
    fresh_stream = stub(name)

    # Status is served from PostgreSQL, not memory.
    status =
      Handler.status(fresh_stream, %FlowkitExecutor.StatusRequest{
        namespace: @namespace,
        run_id: "approval-4"
      })

    resumed = decode(status.run_json)
    assert resumed["status"] == "Waiting" and resumed["wait"]["event_type"] == "approval.received"
    assert length(resumed["history"]) == history_at_park

    # A fresh stream re-reads the persisted state from the cursor.
    {events, emitter} = collector()

    assert {:ok, :parked} =
             Handler.stream(fresh_runtime, @namespace, "approval-4", 0, 1_000, 15_000, emitter)

    assert "revision" in event_kinds(events),
           "the restarted stream re-reads state from PostgreSQL"

    last_run =
      events
      |> :ets.tab2list()
      |> Enum.map(fn {_, event} -> event end)
      |> Enum.filter(fn event -> event.kind == "revision" end)
      |> Enum.map(fn event -> decode(event.run_json) end)
      |> List.last()

    assert last_run["status"] == "Waiting" and
             last_run["wait"]["event_type"] == "approval.received",
           "the revision snapshot is re-read from PostgreSQL, not memory"

    # The run is still drivable after the restart: signal, tick, poll complete it.
    signalled =
      Handler.signal(fresh_stream, %FlowkitExecutor.SignalRequest{
        namespace: @namespace,
        run_id: "approval-4",
        event_id: "approval-e18-2",
        occurrence_id: resumed["wait"]["occurrence_id"],
        event_type: resumed["wait"]["event_type"],
        correlation: resumed["wait"]["correlation"],
        payload_json: Jason.encode!(%{"approved" => true})
      })

    # The pump parks the run after the accepted signal; re-read via status.
    assert decode(signalled.run_json)["status"] == "Running"

    parked_status =
      Handler.status(fresh_stream, %FlowkitExecutor.StatusRequest{
        namespace: @namespace,
        run_id: "approval-4"
      })

    assert decode(parked_status.run_json)["timer"]["occurrence_id"] == "sleep:cooldown"

    # The cooldown timer (1000ms) must be due before the tick fires it.
    Process.sleep(1_100)

    _ =
      Handler.tick(fresh_stream, %FlowkitExecutor.TickRequest{
        namespace: @namespace,
        run_id: "approval-4"
      })

    published =
      Handler.poll(fresh_stream, %FlowkitExecutor.PollRequest{
        namespace: @namespace,
        queue: "default",
        worker: "test-worker"
      })

    assert decode(published.run_json)["status"] == "Completed"
    assert length(:ets.tab2list(publishes)) == 1
  end

  # --- Review minors: event stream correctness --------------------------------

  test "history emission never suppresses the revision snapshot of that revision", %{
    store: store,
    socket_path: socket_path
  } do
    # prepare.v1 fails its first attempt (retryable): the run commits
    # ACTIVITY_FAILED history and stays Running with a retry task — the
    # running-with-history shape the revision snapshot must not get lost in.
    fails = :ets.new(:prepare_fails, [:public, :set])
    :ets.insert(fails, {:count, 0})

    handlers = %{
      "prepare.v1" => fn call ->
        if :ets.update_counter(fails, :count, {2, 1}, {:count, 0}) == 1 do
          {:error, FlowkitExec.ActivityError.failed("transient preparation failure", true)}
        else
          {:ok, %{"prepared" => call.input["request"]}}
        end
      end,
      "publish.v1" => fn call -> {:ok, %{"published" => call.input["prepared"]}} end
    }

    runtime =
      Runtime.new(store,
        clock: fn -> System.system_time(:millisecond) end,
        registry: Registry.new(@registry_version, handlers)
      )

    name = :"service_history_#{System.unique_integer([:positive])}"
    sup = start_service!(socket_path, runtime, name)
    stream = stub(name)

    _ = Handler.start_run(stream, start_request("approval-history"))

    polled =
      Handler.poll(stream, %FlowkitExecutor.PollRequest{
        namespace: @namespace,
        queue: "default",
        worker: "test-worker"
      })

    assert decode(polled.run_json)["status"] == "Running",
           "the failed attempt left the run Running"

    status =
      Handler.status(stream, %FlowkitExecutor.StatusRequest{
        namespace: @namespace,
        run_id: "approval-history"
      })

    current = decode(status.run_json)
    assert current["revision"] > 0 and current["history"] != [], "history exists while Running"

    {events, emitter} = collector()

    assert {:ok, :deadline} =
             Handler.stream(runtime, @namespace, "approval-history", 0, 1_000, 600, emitter, 10)

    assert "history" in event_kinds(events)

    revision_events =
      events
      |> :ets.tab2list()
      |> Enum.map(fn {_, event} -> event end)
      |> Enum.filter(fn event -> event.kind == "revision" end)

    assert revision_events != [],
           "a revision whose history was emitted must also have its snapshot emitted"

    snapshot = decode(List.last(revision_events).run_json)

    assert snapshot["revision"] == current["revision"],
           "the snapshot covers the same revision the history came from"

    Supervisor.stop(sup, :normal, 5_000)
  end

  test "a mid-stream store error raises the typed RPC error, like every other path", %{
    store: store
  } do
    publishes = :ets.new(:publishes, [:public, :bag])
    runtime = runtime!(store, publishes)
    {events, emitter} = collector()

    error =
      assert_raise GRPC.RPCError, fn ->
        Handler.stream(runtime, @namespace, "missing-run", 0, 100, 5_000, emitter, 10)
      end

    assert error.status == GRPC.Status.not_found()
    assert :ets.tab2list(events) == []
  end
end
