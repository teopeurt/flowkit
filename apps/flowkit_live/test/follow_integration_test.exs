defmodule FlowkitLive.FollowIntegrationTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias FlowkitLive.Follow
  alias FlowkitLive.Reader

  @endpoint FlowkitLive.TestEndpoint
  @pubsub FlowkitLive.TestPubSub
  @run "second"

  setup do
    {:ok, _pubsub} = start_supervised({Phoenix.PubSub, name: @pubsub})
    {:ok, _endpoint} = start_supervised(FlowkitLive.TestEndpoint)
    {:ok, _policy} = start_supervised(FlowkitLive.TestPolicy)

    {:ok, db} = Postgrex.start_link(FlowkitLive.TestHost.reader_opts())

    case Postgrex.query(db, "SELECT 1", [], timeout: 5_000) do
      {:ok, _result} -> :ok
      _ -> raise "reader connection is unavailable"
    end

    FlowkitLive.TestHost.enable_follow()
    FlowkitLive.TestPolicy.reset()

    Application.put_env(:flowkit_live, :policy, &FlowkitLive.TestPolicy.authorize/1)
    Application.put_env(:flowkit_live, :reader, db)
    Application.put_env(:flowkit_live, :read_observer, &FlowkitLive.TestPolicy.record_read/0)

    follow_opts = FlowkitLive.TestHost.follow_opts(db, interval_ms: 60_000)

    {:ok, _follow} =
      start_supervised(%{id: :follow, start: {FlowkitLive.Follow, :start_link, [follow_opts]}})

    on_exit(fn ->
      for key <- [:policy, :reader, :read_observer, :follow, :pubsub, :follow_server] do
        Application.delete_env(:flowkit_live, key)
      end

      if Process.alive?(db) do
        try do
          GenServer.stop(db, :normal, 5_000)
        catch
          :exit, _reason -> :ok
        end
      end
    end)

    %{db: db}
  end

  test "run detail subscribes on mount and re-reads on a follow broadcast" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, view, html} = live(reader_conn(), "/flowkit?run=#{@run}")
    assert html =~ "FlowKit Inspector"
    assert has_element?(view, "#follow-pause")
    assert view.pid in Follow.watchers(FlowkitLive.Follow, "alpha", @run)

    flush_reads()
    before_count = FlowkitLive.TestPolicy.read_count()
    broadcast_follow("alpha", @run, 999, "Waiting", "sig-change")

    _rendered = render(view)
    assert FlowkitLive.TestPolicy.read_count() > before_count
    assert has_element?(view, "#run-status", "Waiting")
  end

  test "static HTTP run view registers no watcher" do
    FlowkitLive.TestPolicy.grant("reader", self())
    conn = get(reader_conn(), "/flowkit?run=#{@run}")
    assert html_response(conn, 200) =~ "FlowKit Inspector"
    assert Follow.watchers(FlowkitLive.Follow, "alpha", @run) == []

    payload = follow_payload("alpha", @run, 999, "Waiting", "sig-static")
    broadcast_follow_payload("alpha", @run, payload)
    refute_receive {:flowkit_follow, _payload}, 50
  end

  test "revocation on a follow broadcast clears data and redirects" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, view, _html} = live(reader_conn(), "/flowkit?run=#{@run}")
    flush_reads()

    FlowkitLive.TestPolicy.revoke("reader")
    before_count = FlowkitLive.TestPolicy.read_count()
    broadcast_follow("alpha", @run, 999, "Completed", "sig-revoked")

    assert_redirect(view, "/forbidden")
    assert FlowkitLive.TestPolicy.read_count() == before_count
    assert Follow.watchers(FlowkitLive.Follow, "alpha", @run) == []
  end

  test "pause shows data-as-of, ignores broadcasts and does not reload" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, view, _html} = live(reader_conn(), "/flowkit?run=#{@run}")
    flush_reads()

    paused_html = view |> element("#follow-pause") |> render_click()
    assert paused_html =~ "Paused — showing data as of"
    assert paused_html =~ "UTC"
    assert has_element?(view, "#follow-resume")
    refute has_element?(view, "#follow-pause")
    assert Follow.watchers(FlowkitLive.Follow, "alpha", @run) == []

    before_count = FlowkitLive.TestPolicy.read_count()

    payload = follow_payload("alpha", @run, 999, "Waiting", "sig-paused")
    broadcast_follow_payload("alpha", @run, payload)
    send(view.pid, {:flowkit_follow, payload})
    rendered = render(view)

    assert rendered =~ "Paused — showing data as of"
    assert rendered =~ "UTC"
    assert has_element?(view, "#run-status", "Waiting")
    refute_receive {:read, "alpha"}, 100
    assert FlowkitLive.TestPolicy.read_count() == before_count
  end

  test "resume re-watches and reloads once" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, view, _html} = live(reader_conn(), "/flowkit?run=#{@run}")
    flush_reads()

    _ = view |> element("#follow-pause") |> render_click()
    before_resume = FlowkitLive.TestPolicy.read_count()

    resumed_html = view |> element("#follow-resume") |> render_click()

    refute resumed_html =~ "Paused — showing data as of"
    assert has_element?(view, "#follow-pause")
    assert view.pid in Follow.watchers(FlowkitLive.Follow, "alpha", @run)
    assert FlowkitLive.TestPolicy.read_count() > before_resume
    assert has_element?(view, "#run-status", "Waiting")
  end

  test "lease signature changes reload diagnostics without reloading detail for lease-only changes" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, detail_view, _html} = live(reader_conn(), "/flowkit?run=#{@run}")
    flush_reads()
    before_detail = FlowkitLive.TestPolicy.read_count()

    broadcast_follow("alpha", @run, 999, "Waiting", "lease-1")
    _ = render(detail_view)
    after_first = FlowkitLive.TestPolicy.read_count()
    assert after_first > before_detail

    broadcast_follow("alpha", @run, 999, "Waiting", "lease-2")
    _ = render(detail_view)
    assert FlowkitLive.TestPolicy.read_count() == after_first

    {:ok, diagnostics_view, _html} = live(reader_conn(), "/flowkit?run=#{@run}&view=diagnostics")
    flush_reads()
    before_diagnostics = FlowkitLive.TestPolicy.read_count()

    broadcast_follow("alpha", @run, 999, "Waiting", "diag-lease-1")
    _ = render(diagnostics_view)
    after_diag_first = FlowkitLive.TestPolicy.read_count()
    assert after_diag_first > before_diagnostics

    broadcast_follow("alpha", @run, 999, "Waiting", "diag-lease-2")
    _ = render(diagnostics_view)
    assert FlowkitLive.TestPolicy.read_count() > after_diag_first
  end

  test "terminal status reloads once, stops following and ignores later broadcasts" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, view, _html} = live(reader_conn(), "/flowkit?run=#{@run}")
    flush_reads()
    before_terminal = FlowkitLive.TestPolicy.read_count()

    broadcast_follow("alpha", @run, 999, "Completed", "sig-terminal")

    html = render(view)
    assert html =~ "Run finished — follow stopped"
    assert has_element?(view, "#follow-terminal")
    refute has_element?(view, "#follow-pause")
    refute has_element?(view, "#follow-resume")
    assert Follow.watchers(FlowkitLive.Follow, "alpha", @run) == []

    after_terminal = FlowkitLive.TestPolicy.read_count()
    assert after_terminal > before_terminal

    payload = follow_payload("alpha", @run, 1_000, "Completed", "sig-after")
    broadcast_follow_payload("alpha", @run, payload)
    send(view.pid, {:flowkit_follow, payload})
    still = render(view)

    assert FlowkitLive.TestPolicy.read_count() == after_terminal
    assert still =~ "Run finished — follow stopped"
  end

  test "stale marker keeps last rows and shows the last-good time when a reload fails" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, view, _html} = live(reader_conn(), "/flowkit?run=#{@run}")
    flush_reads()

    {:ok, dead} = Agent.start_link(fn -> :ok end)
    :ok = Agent.stop(dead)
    Application.put_env(:flowkit_live, :reader, dead)
    before_stale = FlowkitLive.TestPolicy.read_count()

    broadcast_follow("alpha", @run, 999, "Waiting", "sig-stale")

    html = render(view)

    assert FlowkitLive.TestPolicy.read_count() > before_stale
    assert html =~ "Live follow reload failed"
    assert html =~ "stale data as of"
    assert html =~ "UTC"
    assert has_element?(view, "#follow-stale")
    assert has_element?(view, "#run-status", "Waiting")
  end

  test "Reader.watch validates identifiers and reflects lease metadata", %{db: db} do
    assert {:ok, %{revision: revision, status: "Running", lease_signature: signature}} =
             Reader.watch(db, "alpha", "diagnostics-parked")

    assert is_integer(revision)
    assert String.match?(signature, ~r/\A[0-9a-f]{32}\z/)

    assert {:ok, diagnostics} = Reader.diagnostics(db, "alpha", "diagnostics-parked")

    expected_source =
      diagnostics.tasks
      |> Enum.sort_by(&{&1.occurrence_id, &1.attempt})
      |> Enum.map_join("|", fn task ->
        [
          task.occurrence_id,
          ":",
          Integer.to_string(task.attempt),
          ":",
          Integer.to_string(task.available_at),
          ":",
          if(task.lease_expires_at, do: Integer.to_string(task.lease_expires_at), else: "")
        ]
        |> IO.iodata_to_binary()
      end)

    expected = :crypto.hash(:md5, expected_source) |> Base.encode16(case: :lower)
    assert signature == expected

    assert {:ok, %{status: "Completed"}} = Reader.watch(db, "alpha", "approval-demo")
    assert {:ok, %{status: "Waiting"}} = Reader.watch(db, "beta", "approval-demo")
    assert :not_found = Reader.watch(db, "alpha", "missing")
    assert {:error, :invalid} = Reader.watch(db, "", "approval-demo")
    assert {:error, :invalid} = Reader.watch(db, "alpha", "")
    assert {:error, :invalid} = Reader.watch(db, "alpha", 7)
  end

  defp reader_conn do
    Plug.Test.init_test_session(build_conn(), %{"actor" => "reader"})
  end

  defp follow_payload(namespace, run_id, revision, status, signature) do
    %{
      namespace: namespace,
      run_id: run_id,
      revision: revision,
      status: status,
      lease_signature: signature
    }
  end

  defp broadcast_follow(namespace, run_id, revision, status, signature) do
    payload = follow_payload(namespace, run_id, revision, status, signature)
    broadcast_follow_payload(namespace, run_id, payload)
  end

  defp broadcast_follow_payload(namespace, run_id, payload) do
    :ok =
      Phoenix.PubSub.broadcast(
        @pubsub,
        Follow.topic(namespace, run_id),
        {:flowkit_follow, payload}
      )
  end

  defp flush_reads do
    receive do
      {:read, _namespace} -> flush_reads()
    after
      0 -> :ok
    end
  end
end
