defmodule FlowkitLive.ExplorerTest do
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

  defp unauthenticated_conn do
    Plug.Test.init_test_session(build_conn(), %{"actor" => "reader"})
  end

  defp link_href(view, selector) do
    html = view |> element(selector) |> render()
    [href] = Regex.run(~r/href="([^"]+)"/, html, capture: :all_but_first)
    href |> String.replace("&amp;", "&")
  end

  test "unauthorised filtered list and trace redirect with read_count unchanged" do
    before_count = FlowkitLive.TestPolicy.read_count()

    for path <- [
          "/flowkit?status=Waiting",
          "/flowkit?status=Waiting&limit=2",
          "/flowkit?run=approval-demo&view=trace",
          "/ops/inspector?status=Waiting",
          "/ops/inspector?run=approval-demo&view=trace"
        ] do
      conn = get(unauthenticated_conn(), path)
      assert redirected_to(conn) == "/forbidden"
      assert FlowkitLive.TestPolicy.read_count() == before_count
    end

    assert FlowkitLive.TestPolicy.read_count() == before_count
  end

  test "status filters preserve base path, highlight active state and filter the list" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, view, html} = live(reader_conn(), "/flowkit?status=Waiting")

    assert has_element?(view, "#run-second")
    assert has_element?(view, "#run-kernel-review")
    refute has_element?(view, "#run-approval-demo")

    assert has_element?(view, "#filter-all")
    assert has_element?(view, "#filter-running")
    assert has_element?(view, "#filter-completed")
    assert has_element?(view, "#filter-failed")
    assert has_element?(view, "#filter-cancelled")
    assert has_element?(view, "#filter-waiting[aria-current='page']")
    assert html =~ ~s(href="/flowkit?status=Waiting")
    assert html =~ ~s(href="/flowkit?status=Completed")

    second = view |> element("#run-second") |> render()
    assert second =~ "Waiting"
    assert second =~ "stage prepare"
    assert second =~ "revision"
    assert second =~ "waiting for approval.received until"
    assert second =~ ~r/\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} UTC/

    kernel_review = view |> element("#run-kernel-review") |> render()
    assert kernel_review =~ "Waiting"
    assert kernel_review =~ "stage review"
    refute kernel_review =~ "waiting for"
    refute kernel_review =~ "sleeping until"

    {:ok, nested, nested_html} = live(reader_conn(), "/ops/inspector?status=Completed")
    assert has_element?(nested, "#run-approval-demo")
    assert has_element?(nested, "#filter-completed[aria-current='page']")
    assert nested_html =~ ~s(href="/ops/inspector?status=Waiting")
    refute nested_html =~ ~s(href="/flowkit?status=)

    {:ok, limited, _html} = live(reader_conn(), "/flowkit?status=Waiting&limit=1")
    assert has_element?(limited, "#run-second")
    next_href = link_href(limited, "#next-page")
    assert %URI{query: query} = URI.parse(next_href)
    assert URI.decode_query(query)["status"] == "Waiting"

    render_patch(limited, next_href)
    assert has_element?(limited, "#run-kernel-review")
    refute has_element?(limited, "#run-approval-demo")
  end

  test "next-page link returns the remaining alpha row without duplicates" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, view, html} = live(reader_conn(), "/flowkit?limit=2")

    assert has_element?(view, "#run-second")
    assert has_element?(view, "#run-kernel-review")
    refute has_element?(view, "#run-approval-demo")
    assert html =~ "Page one"

    next_href = link_href(view, "#next-page")
    %URI{query: next_query} = URI.parse(next_href)
    params = URI.decode_query(next_query)

    assert params["cursor"] =~ ~r/\A[0-9]+\z/
    assert params["cursor_id"] == "kernel-review"
    assert params["limit"] == "2"
    refute Map.has_key?(params, "status")

    first_ids =
      Regex.scan(~r/id="run-(approval-demo|second|kernel-review|diagnostics-parked)"/, html,
        capture: :all_but_first
      )

    next_html = render_patch(view, next_href)
    page_two = render(view)

    assert has_element?(view, "#run-diagnostics-parked")
    assert has_element?(view, "#run-approval-demo")
    refute has_element?(view, "#run-second")
    refute has_element?(view, "#run-kernel-review")
    assert has_element?(view, "#page-reset")

    second_ids =
      Regex.scan(~r/id="run-(approval-demo|second|kernel-review|diagnostics-parked)"/, page_two,
        capture: :all_but_first
      )

    assert Enum.map(second_ids, &List.first/1) == ["diagnostics-parked", "approval-demo"]
    all_ids = Enum.map(first_ids ++ second_ids, &List.first/1)
    assert Enum.uniq(all_ids) == all_ids

    assert MapSet.new(all_ids) ==
             MapSet.new(["approval-demo", "second", "kernel-review", "diagnostics-parked"])

    reset_href = link_href(view, "#page-reset")
    render_patch(view, reset_href)
    assert has_element?(view, "#run-second")
    assert has_element?(view, "#run-kernel-review")
    refute has_element?(view, "#run-approval-demo")
    refute has_element?(view, "#run-diagnostics-parked")

    assert next_html =~ "approval-demo"
  end

  test "invalid status, cursor and limit params never crash" do
    FlowkitLive.TestPolicy.grant("reader", self())

    for path <- [
          "/flowkit?status=bogus",
          "/flowkit?status=Completed&cursor=notanumber&cursor_id=second",
          "/flowkit?cursor=1",
          "/flowkit?cursor_id=second",
          "/flowkit?cursor=99999999999999999999&cursor_id=second",
          "/flowkit?limit=0",
          "/flowkit?limit=1000",
          "/flowkit?limit=abc",
          "/flowkit?status=%20&cursor=-1&cursor_id=second"
        ] do
      {:ok, view, html} = live(reader_conn(), path)
      assert html =~ "FlowKit Inspector"
      assert has_element?(view, "#run-list")
    end

    {:ok, bogus, _html} = live(reader_conn(), "/flowkit?status=bogus")
    assert has_element?(bogus, "#run-approval-demo")

    {:ok, empty_page, _html} = live(reader_conn(), "/flowkit?cursor=999&cursor_id=second")
    refute has_element?(empty_page, "#run-approval-demo")
    assert has_element?(empty_page, "#run-empty")
  end

  test "run detail keeps summary and links statechart, workflow and trace views" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, detail, detail_html} = live(reader_conn(), "/flowkit?run=approval-demo")
    assert has_element?(detail, "#run-status", "Completed")
    assert detail_html =~ ~s(href="/flowkit?run=approval-demo&amp;view=statechart")
    assert detail_html =~ ~s(href="/flowkit?run=approval-demo&amp;view=workflow")
    assert detail_html =~ ~s(href="/flowkit?run=approval-demo&amp;view=trace")
    assert has_element?(detail, "#run-id", "approval-demo")
    refute has_element?(detail, "#run-trace")
  end

  test "trace for approval-demo shows durable history and separate interpreter section" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, view, html} = live(reader_conn(), "/flowkit?run=approval-demo&view=trace")

    assert has_element?(view, "#run-trace")
    assert has_element?(view, "#trace-definition-id", "approval-v1")
    assert has_element?(view, "#trace-version", "1")
    assert has_element?(view, "#trace-stage", "publish")
    assert has_element?(view, "#trace-entry-epoch", "—")

    hash_html = view |> element("#trace-definition-hash") |> render()
    assert hash_html =~ ~r/sha256:[0-9a-f]{64}/

    assert html =~ "Durable history (history sequence)"
    assert html =~ "Interpreter transitions (kernel event order)"
    assert has_element?(view, "#trace-history-heading")
    assert has_element?(view, "#trace-kernel-heading")

    note_html = view |> element("#trace-note") |> render()
    assert note_html =~ "durations and retry attempts"
    assert note_html =~ "not recorded for this run"

    history_row = view |> element("#history-0") |> render()
    assert history_row =~ "event.received"
    assert history_row =~ ~r/\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} UTC/
    refute history_row =~ "unavailable"

    kernel_section = view |> element("#trace-kernel") |> render()
    assert kernel_section =~ "No interpreter transitions recorded."
    refute kernel_section =~ "submit"
  end

  test "trace for kernel-review shows submit draft to review with pending status" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, view, html} = live(reader_conn(), "/flowkit?run=kernel-review&view=trace")

    assert has_element?(view, "#run-trace")
    assert has_element?(view, "#trace-definition-id", "kernel-review")
    assert has_element?(view, "#trace-version", "1")
    assert has_element?(view, "#trace-stage", "review")
    assert has_element?(view, "#trace-entry-epoch", "1")
    assert html =~ "Durable history (history sequence)"
    assert html =~ "Interpreter transitions (kernel event order)"

    history_section = view |> element("#trace-history") |> render()
    assert history_section =~ "No durable history recorded."
    refute history_section =~ "event.received"

    transition = view |> element("#kernel-event-1") |> render()
    assert transition =~ "submit"
    assert transition =~ "draft → review"
    assert transition =~ "pending"
  end

  test "canaries never appear in explorer or trace responses, diffs or logs" do
    FlowkitLive.TestPolicy.grant("reader", self())

    log =
      capture_log(fn ->
        {:ok, list_view, list_html} = live(reader_conn(), "/flowkit?status=Waiting&limit=1")
        list_refresh = list_view |> element("#refresh") |> render_click()
        next_href_for_status = link_href(list_view, "#next-page")
        assert next_href_for_status =~ "status=Waiting"
        list_patch = render_patch(list_view, next_href_for_status)
        all_patch = render_patch(list_view, "/flowkit?limit=2")

        {:ok, trace_view, trace_html} =
          live(reader_conn(), "/flowkit?run=approval-demo&view=trace")

        trace_refresh = trace_view |> element("#refresh") |> render_click()
        kernel_patch = render_patch(trace_view, "/flowkit?run=kernel-review&view=trace")

        for output <- [
              list_html,
              list_refresh,
              list_patch,
              all_patch,
              trace_html,
              trace_refresh,
              kernel_patch
            ] do
          refute output =~ @canary
        end
      end)

    refute log =~ @canary
  end
end
