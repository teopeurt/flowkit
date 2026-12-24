defmodule FlowkitLive.DiagnosticsTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import ExUnit.CaptureLog

  @endpoint FlowkitLive.TestEndpoint
  @canary "INSPECTOR_PRIVATE_CANARY"

  setup do
    {:ok, _pubsub} = start_supervised({Phoenix.PubSub, name: FlowkitLive.TestPubSub})
    {:ok, _endpoint} = start_supervised(FlowkitLive.TestEndpoint)
    {:ok, _policy} = start_supervised(FlowkitLive.TestPolicy)

    {:ok, db} = Postgrex.start_link(FlowkitLive.TestHost.reader_opts())

    case Postgrex.query(db, "SELECT 1", [], timeout: 5_000) do
      {:ok, _result} -> :ok
      _ -> raise "reader connection is unavailable"
    end

    on_exit(fn ->
      Application.delete_env(:flowkit_live, :policy)
      Application.delete_env(:flowkit_live, :reader)
      Application.delete_env(:flowkit_live, :read)
      Application.delete_env(:flowkit_live, :read_observer)

      if Process.alive?(db) do
        try do
          GenServer.stop(db, :normal, 5_000)
        catch
          :exit, _reason -> :ok
        end
      end
    end)

    FlowkitLive.TestPolicy.reset()
    Application.put_env(:flowkit_live, :policy, &FlowkitLive.TestPolicy.authorize/1)
    Application.put_env(:flowkit_live, :reader, db)
    Application.put_env(:flowkit_live, :read_observer, &FlowkitLive.TestPolicy.record_read/0)

    %{db: db}
  end

  defp reader_conn do
    Plug.Test.init_test_session(build_conn(), %{"actor" => "reader"})
  end

  test "unauthorised diagnostics redirect with read_count unchanged" do
    before_count = FlowkitLive.TestPolicy.read_count()

    for path <- [
          "/flowkit?run=diagnostics-parked&view=diagnostics",
          "/ops/inspector?run=diagnostics-parked&view=diagnostics"
        ] do
      conn = get(reader_conn(), path)
      assert redirected_to(conn) == "/forbidden"
      assert FlowkitLive.TestPolicy.read_count() == before_count
    end

    assert FlowkitLive.TestPolicy.read_count() == before_count
  end

  test "run detail links diagnostics view and keeps existing links" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, detail, detail_html} = live(reader_conn(), "/flowkit?run=diagnostics-parked")

    assert has_element?(detail, "#run-status", "Running")
    assert detail_html =~ ~s(href="/flowkit?run=diagnostics-parked&amp;view=statechart")
    assert detail_html =~ ~s(href="/flowkit?run=diagnostics-parked&amp;view=workflow")
    assert detail_html =~ ~s(href="/flowkit?run=diagnostics-parked&amp;view=trace")
    assert detail_html =~ ~s(href="/flowkit?run=diagnostics-parked&amp;view=diagnostics")

    {:ok, _nested, nested_html} =
      live(reader_conn(), "/ops/inspector?run=diagnostics-parked")

    assert nested_html =~ ~s(href="/ops/inspector?run=diagnostics-parked&amp;view=diagnostics")
  end

  test "diagnostics page renders pinned identity, parked task and neutral empty branches" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, view, html} = live(reader_conn(), "/flowkit?run=diagnostics-parked&view=diagnostics")

    assert has_element?(view, "#run-diagnostics")
    assert has_element?(view, "#diagnostics-definition-id", "parked-v1")
    assert has_element?(view, "#diagnostics-workflow-id", "parked-flow")
    assert has_element?(view, "#diagnostics-version", "1")
    assert has_element?(view, "#diagnostics-stage", "work")
    assert has_element?(view, "#diagnostics-entry-epoch", "—")

    hash_html = view |> element("#diagnostics-definition-hash") |> render()
    assert hash_html =~ ~r/sha256:[0-9a-f]{64}/

    assert html =~ "Tasks"
    assert html =~ "Branch plans"
    assert html =~ "Branches"
    assert html =~ "Joins"
    assert html =~ "Operations"

    tasks = view |> element("#diagnostics-tasks") |> render()
    assert tasks =~ "work:park:0"
    assert tasks =~ "parked.v1"
    assert tasks =~ "default"
    assert tasks =~ "unleased"
    assert tasks =~ ~r/\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} UTC/
    assert tasks =~ "2"

    assert view |> element("#diagnostics-plans") |> render() =~ "No branch plans recorded."
    assert view |> element("#diagnostics-branches") |> render() =~ "No branches recorded."
    assert view |> element("#diagnostics-joins") |> render() =~ "No joins recorded."

    note = view |> element("#diagnostics-lease-note") |> render()
    assert note =~ "recorded metadata"
    assert note =~ "worker health is not observed"

    count = view |> element("#diagnostics-operations-count") |> render()
    assert count =~ ~r/[0-9]+/
    refute html =~ @canary
    refute html =~ "parked retryable failure"
  end

  test "empty diagnostics and malformed or unknown runs stay neutral" do
    FlowkitLive.TestPolicy.grant("reader", self())

    {:ok, empty_view, empty_html} =
      live(reader_conn(), "/flowkit?run=kernel-review&view=diagnostics")

    assert has_element?(empty_view, "#run-diagnostics")
    assert empty_html =~ "No tasks recorded."
    assert empty_html =~ "No branch plans recorded."
    assert empty_html =~ "No branches recorded."
    assert empty_html =~ "No joins recorded."

    {:ok, missing_view, missing_html} =
      live(reader_conn(), "/flowkit?run=missing&view=diagnostics")

    assert has_element?(missing_view, "#diagnostics-unavailable")
    assert missing_html =~ "Run not found in your authorized scope."

    {:ok, invalid_view, invalid_html} =
      live(reader_conn(), "/flowkit?run=&view=diagnostics")

    assert has_element?(invalid_view, "#run-unavailable")
    assert invalid_html =~ "unavailable"
  end

  test "unavailable reader renders a neutral diagnostics message" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, dead} = Agent.start_link(fn -> :ok end)
    :ok = Agent.stop(dead)
    Application.put_env(:flowkit_live, :reader, dead)

    {:ok, view, html} =
      live(reader_conn(), "/flowkit?run=diagnostics-parked&view=diagnostics")

    assert has_element?(view, "#diagnostics-unavailable")
    assert html =~ "Diagnostics are currently unavailable"
    refute has_element?(view, "#run-diagnostics")
  end

  test "canaries, lease tokens and inputs never appear in diagnostics responses or logs" do
    FlowkitLive.TestPolicy.grant("reader", self())

    log =
      capture_log(fn ->
        {:ok, view, html} =
          live(reader_conn(), "/flowkit?run=diagnostics-parked&view=diagnostics")

        diagnostics_html = render(view)
        refresh = view |> element("#refresh") |> render_click()
        other_run = render_patch(view, "/flowkit?run=approval-demo&view=diagnostics")
        back = render_patch(view, "/flowkit?run=diagnostics-parked&view=diagnostics")

        for output <- [html, diagnostics_html, refresh, other_run, back] do
          refute output =~ @canary
          refute output =~ "lease_token"
          refute output =~ "parked retryable failure"
          refute output =~ "synthetic_input"
          refute output =~ "synthetic_lease_token"
        end
      end)

    refute log =~ @canary
  end
end
