defmodule FlowkitLive.LiveFollowTest do
  use ExUnit.Case, async: false

  alias FlowkitLive.Follow
  alias FlowkitLive.Inspector

  @pubsub FlowkitLive.TestPubSub
  @watch_topic "flowkit_follow:" <>
                 Base.url_encode64("alpha", padding: false) <>
                 ":" <> Base.url_encode64("run-1", padding: false)

  setup do
    {:ok, _pubsub} = start_supervised({Phoenix.PubSub, name: @pubsub})

    on_exit(fn ->
      for key <- [:policy, :reader, :read_observer, :follow, :pubsub, :follow_server] do
        Application.delete_env(:flowkit_live, key)
      end
    end)

    :ok
  end

  test "coalesces one poll per tick regardless of watchers and broadcasts the first snapshot" do
    stub = start_stub(%{revision: 1, status: "Waiting", lease_signature: "sig-1"})
    server = start_follow(server_opts(stub))
    watchers = for _ <- 1..3, do: spawn_watcher(server, "alpha", "run-1")

    assert length(Follow.watchers(server, "alpha", "run-1")) == 3

    tick(server)
    assert_receive {:watch_poll, "alpha", "run-1"}, 500

    for watcher <- watchers do
      assert_receive {:followed, ^watcher,
                      %{
                        namespace: "alpha",
                        run_id: "run-1",
                        revision: 1,
                        status: "Waiting",
                        lease_signature: "sig-1"
                      }},
                     500
    end

    assert Agent.get(stub.agent, & &1.calls) == 1

    Agent.update(stub.agent, fn state ->
      %{state | snapshot: %{revision: 2, status: "Waiting", lease_signature: "sig-2"}}
    end)

    tick(server)
    assert_receive {:watch_poll, "alpha", "run-1"}, 500

    for watcher <- watchers do
      assert_receive {:followed, ^watcher,
                      %{
                        namespace: "alpha",
                        run_id: "run-1",
                        revision: 2,
                        status: "Waiting",
                        lease_signature: "sig-2"
                      }},
                     500
    end

    assert Agent.get(stub.agent, & &1.calls) == 2

    tick(server)
    assert_receive {:watch_poll, "alpha", "run-1"}, 500
    _ = :sys.get_state(server)
    assert Agent.get(stub.agent, & &1.calls) == 3
    refute_receive {:followed, _, _}, 50

    :ok = GenServer.stop(server)
    assert Agent.get(stub.agent, & &1.calls) == 3
  end

  test "terminal status broadcasts once, evicts the watch and stops polling" do
    stub = start_stub(%{revision: 1, status: "Running", lease_signature: "sig-1"})
    server = start_follow(server_opts(stub))
    watcher = spawn_watcher(server, "alpha", "run-1")

    tick(server)
    assert_receive {:watch_poll, "alpha", "run-1"}, 500

    assert_receive {:followed, ^watcher, %{namespace: "alpha", revision: 1, status: "Running"}},
                   500

    Agent.update(stub.agent, fn state ->
      %{state | snapshot: %{revision: 2, status: "Completed", lease_signature: "sig-2"}}
    end)

    tick(server)
    assert_receive {:watch_poll, "alpha", "run-1"}, 500

    assert_receive {:followed, ^watcher,
                    %{namespace: "alpha", run_id: "run-1", revision: 2, status: "Completed"}},
                   500

    assert Follow.watchers(server, "alpha", "run-1") == []
    assert Agent.get(stub.agent, & &1.calls) == 2

    tick(server)
    _ = :sys.get_state(server)
    assert Agent.get(stub.agent, & &1.calls) == 2
    refute_received {:watch_poll, "alpha", "run-1"}
    refute_received {:followed, ^watcher, _payload}
  end

  test "namespaces with the same run id use isolated topics and watch entries" do
    alpha_stub = start_stub(%{revision: 1, status: "Running", lease_signature: "a-1"})
    beta_stub = start_stub(%{revision: 1, status: "Waiting", lease_signature: "b-1"})
    report = self()

    watch_reader = fn _conn, namespace, run_id ->
      Agent.update(alpha_stub.agent, fn state -> %{state | calls: state.calls + 1} end)
      send(report, {:watch_poll, namespace, run_id})

      snapshot =
        case namespace do
          "alpha" -> Agent.get(alpha_stub.agent, & &1.snapshot)
          "beta" -> Agent.get(beta_stub.agent, & &1.snapshot)
        end

      {:ok, snapshot}
    end

    server =
      start_follow(
        reader: fn -> {:ok, :stub} end,
        watch_reader: watch_reader,
        pubsub: @pubsub,
        interval_ms: 60_000
      )

    alpha_watcher = spawn_watcher(server, "alpha", "shared")
    beta_watcher = spawn_watcher(server, "beta", "shared")

    refute Follow.topic("alpha", "shared") == Follow.topic("beta", "shared")
    refute Follow.topic("a:b", "c") == Follow.topic("a", "b:c")

    tick(server)
    assert_receive {:watch_poll, "alpha", "shared"}, 500
    assert_receive {:watch_poll, "beta", "shared"}, 500

    assert_receive {:followed, ^alpha_watcher,
                    %{namespace: "alpha", run_id: "shared", revision: 1, lease_signature: "a-1"}},
                   500

    assert_receive {:followed, ^beta_watcher,
                    %{namespace: "beta", run_id: "shared", revision: 1, lease_signature: "b-1"}},
                   500

    Agent.update(alpha_stub.agent, fn state ->
      %{state | snapshot: %{revision: 2, status: "Running", lease_signature: "a-2"}}
    end)

    tick(server)
    assert_receive {:watch_poll, "alpha", "shared"}, 500
    assert_receive {:watch_poll, "beta", "shared"}, 500

    assert_receive {:followed, ^alpha_watcher,
                    %{namespace: "alpha", run_id: "shared", revision: 2, lease_signature: "a-2"}},
                   500

    refute_receive {:followed, ^beta_watcher, _payload}, 50

    Agent.update(beta_stub.agent, fn state ->
      %{state | snapshot: %{revision: 3, status: "Waiting", lease_signature: "b-3"}}
    end)

    tick(server)
    assert_receive {:watch_poll, "alpha", "shared"}, 500
    assert_receive {:watch_poll, "beta", "shared"}, 500

    assert_receive {:followed, ^beta_watcher,
                    %{namespace: "beta", run_id: "shared", revision: 3, lease_signature: "b-3"}},
                   500

    refute_received {:followed, ^alpha_watcher, _payload}
    refute_received {:followed, ^beta_watcher, %{namespace: "alpha"}}

    :ok = GenServer.stop(server)
  end

  test "stale marker keeps the last good data when a follow reload fails" do
    server =
      start_follow(reader: fn -> {:ok, :stub} end, watch_reader: no_watch(), pubsub: @pubsub)

    dead = dead_conn()
    parent = self()
    Application.put_env(:flowkit_live, :reader, dead)
    Application.put_env(:flowkit_live, :read_observer, fn -> send(parent, :observed) end)
    Application.put_env(:flowkit_live, :policy, fn %{"actor" => "reader"} -> {:ok, "alpha"} end)

    socket = loaded_socket(follow_subscribed: true, follow_seen: nil, stale: false)

    payload = %{
      namespace: "alpha",
      run_id: "run-1",
      revision: 2,
      status: "Waiting",
      lease_signature: "sig-2"
    }

    assert {:noreply, updated} = Inspector.handle_info({:flowkit_follow, payload}, socket)

    assert_receive :observed, 500
    assert updated.assigns.row == socket.assigns.row
    assert updated.assigns.data == :ok
    assert updated.assigns.stale == true
    assert updated.assigns.stale_at != nil
    assert updated.assigns.last_loaded_at == socket.assigns.last_loaded_at
    assert updated.assigns.follow_seen.revision == 2
    assert updated.assigns.follow_seen.lease_signature == "sig-2"
    assert Process.alive?(Process.whereis(server))
  end

  test "malformed follow payloads are ignored without reloading or crashing" do
    parent = self()
    Application.put_env(:flowkit_live, :read_observer, fn -> send(parent, :observed) end)
    Application.put_env(:flowkit_live, :policy, fn %{"actor" => "reader"} -> {:ok, "alpha"} end)
    socket = loaded_socket(follow_subscribed: true)

    malformed_payloads = [
      %{namespace: "alpha", run_id: "run-1"},
      %{
        namespace: "alpha",
        run_id: "run-1",
        revision: "2",
        status: "Waiting",
        lease_signature: "s"
      },
      %{namespace: "alpha", run_id: "run-1", revision: 2, status: "Waiting", lease_signature: 7},
      %{namespace: "", run_id: "run-1", revision: 2, status: "Waiting", lease_signature: "s"},
      %{
        namespace: "alpha",
        run_id: "run-1",
        revision: -1,
        status: "Waiting",
        lease_signature: "s"
      },
      "not-a-map",
      nil
    ]

    for payload <- malformed_payloads do
      assert {:noreply, unchanged} = Inspector.handle_info({:flowkit_follow, payload}, socket)
      assert unchanged.assigns.row == socket.assigns.row
      assert unchanged.assigns.follow_seen == socket.assigns.follow_seen
    end

    refute_receive :observed, 50
  end

  test "authorization denial on follow clears prior row data and redirects" do
    server =
      start_follow(
        reader: fn -> {:ok, :stub} end,
        watch_reader: fn _conn, _namespace, _run_id ->
          {:ok, %{revision: 1, status: "Running", lease_signature: "sig-1"}}
        end,
        pubsub: @pubsub,
        interval_ms: 60_000
      )

    parent = self()
    Application.put_env(:flowkit_live, :read_observer, fn -> send(parent, :observed) end)
    Application.put_env(:flowkit_live, :policy, fn _session -> :denied end)

    :ok = Phoenix.PubSub.subscribe(@pubsub, @watch_topic)
    :ok = Follow.watch(server, "alpha", "run-1", self())

    socket =
      loaded_socket(
        follow_subscribed: true,
        stale: true,
        stale_at: ~U[2026-12-24 12:05:00Z],
        follow_seen: %{revision: 1, status: "Running", lease_signature: "sig-1"},
        follow: %{
          namespace: "alpha",
          run_id: "run-1",
          topic: @watch_topic,
          server: server,
          pubsub: @pubsub
        }
      )

    payload = %{
      namespace: "alpha",
      run_id: "run-1",
      revision: 2,
      status: "Waiting",
      lease_signature: "sig-2"
    }

    assert {:noreply, denied} = Inspector.handle_info({:flowkit_follow, payload}, socket)

    assert denied.redirected == {:redirect, %{to: "/forbidden", status: 302}}
    assert denied.assigns.row == nil
    assert denied.assigns.data == nil
    assert denied.assigns.rows == nil
    assert denied.assigns.error == nil
    assert denied.assigns.selected_run == nil
    assert denied.assigns.overlay_detail == nil
    assert denied.assigns.trace_detail == nil
    assert denied.assigns.diagnostics_detail == nil
    assert denied.assigns.follow == nil
    assert denied.assigns.follow_subscribed == false
    assert denied.assigns.follow_paused == false
    assert denied.assigns.follow_terminal == false
    assert denied.assigns.follow_unavailable == false
    assert denied.assigns.follow_seen == nil
    assert denied.assigns.stale == false
    assert denied.assigns.stale_at == nil
    assert denied.assigns.last_loaded_at == nil
    assert Follow.watchers(server, "alpha", "run-1") == []
    refute_receive :observed, 50
  end

  test "pause ignores follow messages without reloading and resume reloads once" do
    server =
      start_follow(
        reader: fn -> {:ok, :stub} end,
        watch_reader: fn _conn, _namespace, _run_id ->
          {:ok, %{revision: 1, status: "Running", lease_signature: "sig-1"}}
        end,
        pubsub: @pubsub,
        interval_ms: 60_000
      )

    dead = dead_conn()
    parent = self()
    Application.put_env(:flowkit_live, :reader, dead)
    Application.put_env(:flowkit_live, :read_observer, fn -> send(parent, :observed) end)
    Application.put_env(:flowkit_live, :policy, fn %{"actor" => "reader"} -> {:ok, "alpha"} end)

    :ok = Phoenix.PubSub.subscribe(@pubsub, @watch_topic)
    :ok = Follow.watch(server, "alpha", "run-1", self())

    socket =
      loaded_socket(
        follow_subscribed: true,
        stale: false,
        follow: %{
          namespace: "alpha",
          run_id: "run-1",
          topic: @watch_topic,
          server: server,
          pubsub: @pubsub
        }
      )

    assert {:noreply, paused} = Inspector.handle_event("pause", %{}, socket)
    assert paused.assigns.follow_paused == true
    assert paused.assigns.follow_unavailable == false
    assert paused.assigns.row == socket.assigns.row
    assert paused.assigns.last_loaded_at == socket.assigns.last_loaded_at
    assert Follow.watchers(server, "alpha", "run-1") == []

    payload = %{
      namespace: "alpha",
      run_id: "run-1",
      revision: 2,
      status: "Waiting",
      lease_signature: "sig-2"
    }

    assert {:noreply, still_paused} = Inspector.handle_info({:flowkit_follow, payload}, paused)
    assert still_paused.assigns.row == socket.assigns.row
    assert still_paused.assigns.follow_seen == nil
    refute_receive :observed, 50

    assert {:noreply, resumed} = Inspector.handle_event("resume", %{}, still_paused)
    assert resumed.assigns.follow_paused == false
    assert resumed.assigns.follow_unavailable == false
    assert Follow.watchers(server, "alpha", "run-1") == [self()]
    assert_receive :observed, 500
    assert resumed.assigns.row == socket.assigns.row
    assert resumed.assigns.stale == true
  end

  test "resume surfaces unavailable follow and retries when Follow starts" do
    dead = dead_conn()
    parent = self()
    Application.put_env(:flowkit_live, :reader, dead)
    Application.put_env(:flowkit_live, :read_observer, fn -> send(parent, :observed) end)
    Application.put_env(:flowkit_live, :policy, fn %{"actor" => "reader"} -> {:ok, "alpha"} end)

    server_name = :"flowkit_follow_missing_#{System.unique_integer([:positive])}"

    socket =
      loaded_socket(
        follow_paused: true,
        follow_subscribed: false,
        follow_unavailable: false,
        follow: %{
          namespace: "alpha",
          run_id: "run-1",
          topic: @watch_topic,
          server: server_name,
          pubsub: @pubsub
        }
      )

    assert {:noreply, resumed} = Inspector.handle_event("resume", %{}, socket)
    assert resumed.assigns.follow_unavailable == true
    assert resumed.assigns.follow_paused == true
    assert resumed.assigns.follow_subscribed == false
    assert Process.whereis(server_name) == nil
    assert_receive :observed, 500

    _ =
      start_follow_named(
        server_name,
        reader: fn -> {:ok, :stub} end,
        watch_reader: fn _conn, _namespace, _run_id ->
          {:ok, %{revision: 1, status: "Running", lease_signature: "sig-1"}}
        end,
        pubsub: @pubsub,
        interval_ms: 60_000
      )

    assert {:noreply, retried} = Inspector.handle_event("resume", %{}, resumed)
    assert retried.assigns.follow_unavailable == false
    assert retried.assigns.follow_paused == false
    assert retried.assigns.follow_subscribed == true
    assert Follow.watchers(server_name, "alpha", "run-1") == [self()]
    assert_receive :observed, 500
  end

  test "dead watcher pids are dropped on DOWN" do
    parent = self()

    watch_reader = fn _conn, namespace, run_id ->
      send(parent, {:watch_poll, namespace, run_id})
      {:ok, %{revision: 1, status: "Running", lease_signature: "sig-1"}}
    end

    server =
      start_follow(
        reader: fn -> {:ok, :stub} end,
        watch_reader: watch_reader,
        pubsub: @pubsub,
        interval_ms: 60_000
      )

    watcher =
      spawn(fn ->
        :ok = Follow.watch(server, "alpha", "run-1", self())
        send(parent, {:watcher_ready, self()})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:watcher_ready, ^watcher}, 500
    assert Follow.watchers(server, "alpha", "run-1") == [watcher]

    ref = Process.monitor(watcher)
    send(watcher, :stop)
    assert_receive {:DOWN, ^ref, :process, ^watcher, _reason}, 500

    wait_until(fn -> Follow.watchers(server, "alpha", "run-1") == [] end)

    tick(server)
    _ = :sys.get_state(server)
    refute_received {:watch_poll, "alpha", "run-1"}
  end

  test "terminate unsubscribes and removes the watcher" do
    server =
      start_follow(
        reader: fn -> {:ok, :stub} end,
        watch_reader: fn _conn, _namespace, _run_id ->
          {:ok, %{revision: 1, status: "Running", lease_signature: "sig-1"}}
        end,
        pubsub: @pubsub,
        interval_ms: 60_000
      )

    :ok = Phoenix.PubSub.subscribe(@pubsub, @watch_topic)
    :ok = Follow.watch(server, "alpha", "run-1", self())
    assert Follow.watchers(server, "alpha", "run-1") == [self()]

    socket =
      loaded_socket(
        follow_subscribed: true,
        follow: %{
          namespace: "alpha",
          run_id: "run-1",
          topic: @watch_topic,
          server: server,
          pubsub: @pubsub
        }
      )

    assert :ok = Inspector.terminate(:normal, socket)
    assert Follow.watchers(server, "alpha", "run-1") == []
  end

  defp server_opts(stub) do
    [
      reader: fn -> {:ok, :stub} end,
      watch_reader: stub_watch(stub, self()),
      pubsub: @pubsub,
      interval_ms: 60_000
    ]
  end

  defp start_follow(opts) do
    name = :"flowkit_follow_test_#{System.unique_integer([:positive])}"
    start_follow_named(name, opts)
  end

  defp start_follow_named(name, opts) do
    opts = Keyword.put(opts, :name, name)
    _pid = start_supervised!(%{id: name, start: {Follow, :start_link, [opts]}})
    name
  end

  defp start_stub(snapshot) do
    {:ok, agent} = Agent.start_link(fn -> %{calls: 0, snapshot: snapshot} end)
    {:ok, report} = Agent.start_link(fn -> %{calls: 0} end)
    on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)
    %{agent: agent, report: report}
  end

  defp stub_watch(stub, report) do
    fn _conn, namespace, run_id ->
      Agent.update(stub.agent, fn state -> %{state | calls: state.calls + 1} end)
      send(report, {:watch_poll, namespace, run_id})
      {:ok, Agent.get(stub.agent, & &1.snapshot)}
    end
  end

  defp spawn_watcher(server, namespace, run_id) do
    parent = self()

    watcher =
      spawn(fn ->
        :ok = Phoenix.PubSub.subscribe(@pubsub, Follow.topic(namespace, run_id))
        :ok = Follow.watch(server, namespace, run_id, self())
        send(parent, {:watcher_ready, self()})
        watch_loop(parent)
      end)

    receive do
      {:watcher_ready, ^watcher} -> watcher
    after
      1_000 -> flunk("watcher did not register")
    end
  end

  defp watch_loop(parent) do
    receive do
      {:flowkit_follow, payload} ->
        send(parent, {:followed, self(), payload})
        watch_loop(parent)
    end
  end

  defp tick(server), do: send(server, :tick)

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() ->
        :ok

      attempts <= 0 ->
        flunk("condition did not become true")

      true ->
        Process.sleep(5)
        wait_until(fun, attempts - 1)
    end
  end

  defp no_watch do
    fn _conn, _namespace, _run_id -> {:error, :unavailable} end
  end

  defp dead_conn do
    {:ok, pid} = Agent.start_link(fn -> :ok end)
    :ok = Agent.stop(pid)
    pid
  end

  defp loaded_socket(overrides) do
    base = %{
      __changed__: %{},
      actor: "reader",
      page: :index,
      data: :ok,
      rows: nil,
      row: %{id: "run-1", status: "Running", revision: 1, updated_at: 1_700_000_000_000},
      error: nil,
      selected_run: "run-1",
      selected_view: nil,
      selected_definition: nil,
      selected_status: nil,
      selected_cursor: nil,
      selected_limit: 50,
      next_cursor: nil,
      base_path: "/",
      definitions: nil,
      definition_detail: nil,
      definition_error: nil,
      overlay_detail: nil,
      overlay_error: nil,
      trace_detail: nil,
      trace_error: nil,
      diagnostics_detail: nil,
      diagnostics_error: nil,
      follow: %{
        namespace: "alpha",
        run_id: "run-1",
        topic: @watch_topic,
        server: FlowkitLive.Follow,
        pubsub: @pubsub
      },
      follow_subscribed: false,
      follow_paused: false,
      follow_terminal: false,
      follow_unavailable: false,
      follow_seen: nil,
      stale: false,
      stale_at: nil,
      last_loaded_at: ~U[2026-12-24 12:00:00Z]
    }

    %Phoenix.LiveView.Socket{
      assigns: Map.merge(base, Map.new(overrides)),
      private: %{live_temp: %{}},
      transport_pid: self()
    }
  end
end
