defmodule FlowkitLive.SurfaceTest do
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

  test "authorized detail comes from alpha, even on a forged namespace parameter" do
    FlowkitLive.TestPolicy.grant("reader", self())
    conn = Plug.Test.init_test_session(build_conn(), %{"actor" => "reader"})
    {:ok, view, html} = live(conn, "/flowkit?run=approval-demo&namespace=beta")
    assert has_element?(view, "#run-status", "Completed")
    assert has_element?(view, ~s(a[href="/flowkit"]))
    refute html =~ "INSPECTOR_PRIVATE_CANARY"
    patch = view |> element("#refresh") |> render_click()
    assert patch =~ "Completed"
    refute patch =~ "INSPECTOR_PRIVATE_CANARY"
  end

  test "scoped list renders only alpha runs with linked detail and local assets" do
    FlowkitLive.TestPolicy.grant("reader", self())
    conn = Plug.Test.init_test_session(build_conn(), %{"actor" => "reader"})

    http_conn = get(conn, "/flowkit?namespace=beta")
    body = html_response(http_conn, 200)
    assert body =~ "FlowKit Inspector"
    assert body =~ ~s(src="/inspector-assets/phoenix.min.js")
    assert body =~ ~s(src="/inspector-assets/phoenix_live_view.min.js")
    refute body =~ ~r{https?://[^"']*\.js}

    {:ok, view, _html} = live(conn, "/flowkit?namespace=beta")
    assert has_element?(view, "#refresh")
    assert has_element?(view, "#run-approval-demo")
    assert has_element?(view, "#run-second")
    assert has_element?(view, ~s(a[href="/flowkit?run=approval-demo"]))
    refute has_element?(view, "#run-private")
  end

  test "nested mount path keeps list, detail and Back hrefs and navigation under its base" do
    FlowkitLive.TestPolicy.grant("reader", self())
    conn = Plug.Test.init_test_session(build_conn(), %{"actor" => "reader"})

    http_conn = get(conn, "/ops/inspector?namespace=beta")
    body = html_response(http_conn, 200)
    assert body =~ "FlowKit Inspector"
    assert body =~ ~s(href="/ops/inspector?run=approval-demo")
    refute body =~ ~s(href="/flowkit?run=approval-demo")

    {:ok, view, _html} = live(conn, "/ops/inspector?namespace=beta")
    assert has_element?(view, ~s(a[href="/ops/inspector?run=approval-demo"]))
    assert has_element?(view, ~s(a[href="/ops/inspector?run=second"]))
    refute has_element?(view, ~s(a[href="/flowkit?run=approval-demo"]))

    detail_patch = render_patch(view, "/ops/inspector?run=approval-demo&namespace=beta")
    assert has_element?(view, "#run-status", "Completed")
    assert has_element?(view, ~s(a[href="/ops/inspector"]))
    assert detail_patch =~ ~s(href="/ops/inspector")
    refute detail_patch =~ ~s(href="/flowkit")

    back_patch = render_patch(view, "/ops/inspector?namespace=beta")
    assert has_element?(view, "#run-approval-demo")
    assert back_patch =~ ~s(href="/ops/inspector?run=approval-demo")
    refute back_patch =~ ~s(href="/flowkit?run=approval-demo")
  end

  test "unsafe handle_params URI paths fall back to a safe local base" do
    FlowkitLive.TestPolicy.grant("reader", self())

    for {uri, expected} <- [
          {"http://evil.example/ops/inspector?run=approval-demo#frag", "/ops/inspector"},
          {"//evil.example/ops/inspector", "/ops/inspector"},
          {"/\\evil.example/ops", "/"},
          {"javascript:alert(1)", "/"},
          {"/ops/inspector\n", "/"}
        ] do
      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          actor: "reader",
          data: nil,
          rows: nil,
          row: nil,
          error: nil,
          selected_run: nil
        },
        private: %{live_temp: %{}}
      }

      assert {:noreply, updated} = FlowkitLive.Inspector.handle_params(%{}, uri, socket)
      assert updated.assigns.base_path == expected
    end
  end

  test "canaries never appear in HTML, connected diffs, refresh responses or logs" do
    FlowkitLive.TestPolicy.grant("reader", self())
    conn = Plug.Test.init_test_session(build_conn(), %{"actor" => "reader"})

    log =
      capture_log(fn ->
        {:ok, view, html} = live(conn, "/flowkit?run=approval-demo&namespace=beta")
        assert has_element?(view, "#run-status", "Completed")
        detail_html = render(view)
        patch = view |> element("#refresh") |> render_click()
        list_patch = render_patch(view, "/flowkit?namespace=beta")

        for output <- [html, detail_html, patch, list_patch] do
          refute output =~ @canary
        end
      end)

    refute log =~ @canary
  end

  test "unavailable reads show a neutral message instead of success" do
    FlowkitLive.TestPolicy.grant("reader", self())
    {:ok, dead} = Agent.start_link(fn -> :ok end)
    :ok = Agent.stop(dead)
    Application.put_env(:flowkit_live, :reader, dead)

    conn = Plug.Test.init_test_session(build_conn(), %{"actor" => "reader"})
    {:ok, view, html} = live(conn, "/flowkit?run=approval-demo")
    assert has_element?(view, "#run-unavailable")
    assert html =~ "unavailable"
    refute has_element?(view, "#run-status")
    refute html =~ "Completed"
  end

  test "a thrown legacy read callback fails closed to a neutral message" do
    FlowkitLive.TestPolicy.grant("reader", self())
    Application.delete_env(:flowkit_live, :reader)
    Application.put_env(:flowkit_live, :read, fn _namespace -> throw(:secret_payload) end)

    conn = Plug.Test.init_test_session(build_conn(), %{"actor" => "reader"})
    {:ok, view, html} = live(conn, "/flowkit")
    assert has_element?(view, "#run-unavailable")
    refute html =~ "secret_payload"
  end

  test "revoking blocks refresh with zero new reads and clears prior detail assigns" do
    FlowkitLive.TestPolicy.grant("reader", self())
    conn = Plug.Test.init_test_session(build_conn(), %{"actor" => "reader"})
    {:ok, view, _html} = live(conn, "/flowkit?run=approval-demo&namespace=beta")
    assert has_element?(view, "#run-status", "Completed")
    before_count = FlowkitLive.TestPolicy.read_count()
    assert before_count > 0

    FlowkitLive.TestPolicy.revoke("reader")
    trigger_redirect(fn -> view |> element("#refresh") |> render_click() end)
    assert_redirect(view, "/forbidden")
    assert FlowkitLive.TestPolicy.read_count() == before_count

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        actor: "reader",
        data: [:prior],
        rows: [%{id: "approval-demo"}],
        row: %{status: "Completed"},
        selected_run: "approval-demo"
      },
      private: %{live_temp: %{}}
    }

    assert {:noreply, refused} = FlowkitLive.Inspector.handle_event("refresh", %{}, socket)
    assert refused.assigns.data == nil
    assert refused.assigns.rows == nil
    assert refused.assigns.row == nil
    assert refused.redirected == {:redirect, %{to: "/forbidden", status: 302}}
    assert FlowkitLive.TestPolicy.read_count() == before_count
  end

  test "test-only login and revoke controls are CSRF protected and expose read count" do
    csrf_conn = build_conn() |> Plug.Conn.put_private(:plug_skip_csrf_protection, false)

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      post(csrf_conn, "/test/login", %{})
    end

    assert FlowkitLive.TestPolicy.granted?("reader") == false

    conn = get(build_conn(), "/test-controls")
    body = html_response(conn, 200)
    assert body =~ "/test/login"
    assert body =~ "/test/revoke"
    [token] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, body, capture: :all_but_first)

    login_conn = post(recycle(conn), "/test/login", %{"_csrf_token" => token})
    assert redirected_to(login_conn) == "/flowkit"
    assert FlowkitLive.TestPolicy.granted?("reader") == true

    flowkit_conn = get(recycle(login_conn), "/flowkit")
    assert html_response(flowkit_conn, 200) =~ "FlowKit Inspector"

    status_conn = get(build_conn(), "/test/status")
    assert %{"read_count" => count, "granted" => true} = json_response(status_conn, 200)
    assert count > 0

    controls_conn = get(recycle(login_conn), "/test-controls")
    controls_body = html_response(controls_conn, 200)

    [revoke_token] =
      Regex.run(~r/name="_csrf_token" value="([^"]+)"/, controls_body, capture: :all_but_first)

    revoke_conn = post(recycle(controls_conn), "/test/revoke", %{"_csrf_token" => revoke_token})
    assert redirected_to(revoke_conn) == "/test-controls"
    assert FlowkitLive.TestPolicy.granted?("reader") == false

    denied_conn = get(recycle(revoke_conn), "/flowkit")
    assert redirected_to(denied_conn) == "/forbidden"

    after_conn = get(build_conn(), "/test/status")
    assert %{"read_count" => ^count, "granted" => false} = json_response(after_conn, 200)
  end

  defp trigger_redirect(fun) do
    try do
      fun.()
      :ok
    catch
      :exit, _reason -> :ok
    end
  end
end
