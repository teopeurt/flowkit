defmodule FlowkitLive.ViewsTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import ExUnit.CaptureLog

  @endpoint FlowkitLive.TestEndpoint
  @canary "INSPECTOR_PRIVATE_CANARY"
  @pinned_hash "sha256:3c1b1abfc33c676745822e044497deb38497c177a94fe7bc27354cce6c214e7b"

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
      Application.delete_env(:flowkit_live, :definitions)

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
    Application.put_env(:flowkit_live, :definitions, &FlowkitLive.TestHost.definitions/0)

    %{db: db}
  end

  defp reader_conn do
    Plug.Test.init_test_session(build_conn(), %{"actor" => "reader"})
  end

  test "unauthorised definition routes redirect with zero reads" do
    for path <- [
          "/flowkit/definitions",
          "/flowkit/definitions?id=review-flow",
          "/ops/inspector/definitions"
        ] do
      before_count = FlowkitLive.TestPolicy.read_count()
      conn = get(reader_conn(), path)
      assert redirected_to(conn) == "/forbidden"
      assert FlowkitLive.TestPolicy.read_count() == before_count
    end
  end

  test "authorised catalogue lists configured definitions under its base path" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, view, html} = live(reader_conn(), "/flowkit/definitions")

    assert html =~ "Review flow"
    assert html =~ "review-flow"
    assert html =~ "Portable approval"
    assert html =~ "approval-portable"
    assert html =~ "approval-v1"
    assert html =~ "flowkit.durable/v1"
    assert html =~ "Kernel review (latest)"
    assert has_element?(view, ~s(a[href="/flowkit/definitions?id=review-flow"]))
    assert has_element?(view, ~s(a[href="/flowkit/definitions?id=approval-portable"]))

    {:ok, nested, nested_html} = live(reader_conn(), "/ops/inspector/definitions")
    assert has_element?(nested, ~s(a[href="/ops/inspector/definitions?id=review-flow"]))
    assert has_element?(nested, ~s(a[href="/ops/inspector/definitions?id=kernel-review"]))
    refute nested_html =~ ~s(href="/flowkit/definitions)
  end

  test "unknown definition key and invalid view show a neutral message" do
    FlowkitLive.TestPolicy.grant("reader", self())

    {:ok, missing_view, missing_html} = live(reader_conn(), "/flowkit/definitions?id=missing")
    assert missing_html =~ "Definition not available"
    refute has_element?(missing_view, "#definition-detail")

    {:ok, invalid_view, invalid_html} =
      live(reader_conn(), "/flowkit/definitions?id=review-flow&view=bogus")

    assert invalid_html =~ "Definition not available"
    refute has_element?(invalid_view, "#definition-detail")
  end

  test "review-flow statechart renders stages, transitions, guards, SLA and global actions" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, view, _html} = live(reader_conn(), "/flowkit/definitions?id=review-flow")

    statechart = view |> element("#definition-statechart") |> render()

    assert statechart =~ "Initial"
    assert statechart =~ "Final"
    assert has_element?(view, "#stage-draft[data-initial='true']")
    assert has_element?(view, "#stage-done[data-final='true']")
    assert statechart =~ "revise ↺ self"
    assert statechart =~ "submit → review"
    assert statechart =~ "hasContent"
    assert statechart =~ "Policy"
    assert statechart =~ "human"
    assert statechart =~ "reviewer"
    assert statechart =~ "archived"
    assert statechart =~ "Global actions"
    assert statechart =~ "escalate → review"
    assert statechart =~ "SLA"
    assert statechart =~ "72h"
    assert statechart =~ "supervisor"
    assert statechart =~ "visibility"
  end

  test "review-flow workflow renders entry, gate, orchestrate placeholder and SLA" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, view, _html} = live(reader_conn(), "/flowkit/definitions?id=review-flow")

    workflow = view |> element("#definition-workflow") |> render()

    assert workflow =~ "system: prepareDraft"
    assert workflow =~ "ai: reviewDraft"
    assert workflow =~ "gate: human"
    assert workflow =~ "orchestrate: fanOut"
    assert workflow =~ "tasks: dynamic"
    assert workflow =~ "action: submit"
    assert workflow =~ "72h"
    assert workflow =~ "supervisor"
  end

  test "durable definition renders workflow operations and neutral statechart message" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, view, _html} = live(reader_conn(), "/flowkit/definitions?id=approval-portable")

    statechart = view |> element("#definition-statechart") |> render()
    workflow = view |> element("#definition-workflow") |> render()

    assert statechart =~ "not available for this definition format"
    assert workflow =~ "activity"
    assert workflow =~ "prepare.v1"
    assert workflow =~ "waitForEvent"
    assert workflow =~ "approval.received"
    assert workflow =~ "sleep"
    assert workflow =~ "cooldown"
    assert workflow =~ "1000ms"
  end

  test "run overlay uses the pinned definition and highlights current and visited stages" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, view, html} = live(reader_conn(), "/flowkit?run=kernel-review&view=statechart")

    assert html =~ @pinned_hash
    assert has_element?(view, "#overlay-definition-hash", @pinned_hash)
    assert has_element?(view, "#overlay-definition-id", "kernel-review")
    assert has_element?(view, "#overlay-workflow-id", "kernel-review")
    assert has_element?(view, "#overlay-version", "1")
    assert has_element?(view, "#overlay-stage", "review")
    assert has_element?(view, "#overlay-entry-epoch", "1")

    assert has_element?(view, "#stage-review[aria-current='step'][data-current='true']")
    assert has_element?(view, "#stage-review[data-visited='true']")
    assert has_element?(view, "#stage-draft[data-current='false']")
    assert has_element?(view, "#overlay-visits", "1: review")

    refute html =~ "v2-only"
    refute html =~ ~r/version\s+2/i
  end

  test "canaries never appear in definition pages, overlay, refresh diffs or logs" do
    FlowkitLive.TestPolicy.grant("reader", self())
    assert inspect(FlowkitLive.TestHost.definitions()) =~ @canary

    log =
      capture_log(fn ->
        {:ok, def_view, def_html} = live(reader_conn(), "/flowkit/definitions?id=review-flow")
        def_render = render(def_view)
        def_patch = def_view |> element("#refresh") |> render_click()

        durable_patch =
          render_patch(def_view, "/flowkit/definitions?id=approval-portable")

        {:ok, overlay_view, overlay_html} =
          live(reader_conn(), "/flowkit?run=kernel-review&view=statechart")

        overlay_patch = overlay_view |> element("#refresh") |> render_click()

        {:ok, run_view, run_html} = live(reader_conn(), "/flowkit?run=approval-demo")
        run_patch = run_view |> element("#refresh") |> render_click()

        for output <- [
              def_html,
              def_render,
              def_patch,
              durable_patch,
              overlay_html,
              overlay_patch,
              run_html,
              run_patch
            ] do
          refute output =~ @canary
        end
      end)

    refute log =~ @canary
  end
end
