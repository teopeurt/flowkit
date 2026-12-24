defmodule FlowkitLive.MountTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint FlowkitLive.TestEndpoint

  alias FlowkitLive.Access

  setup do
    {:ok, _pubsub} = start_supervised({Phoenix.PubSub, name: FlowkitLive.TestPubSub})
    {:ok, _endpoint} = start_supervised(FlowkitLive.TestEndpoint)
    {:ok, _policy} = start_supervised(FlowkitLive.TestPolicy)

    FlowkitLive.TestPolicy.reset()
    Application.put_env(:flowkit_live, :policy, &FlowkitLive.TestPolicy.authorize/1)
    Application.put_env(:flowkit_live, :read, &FlowkitLive.TestPolicy.read/1)

    on_exit(fn ->
      Application.delete_env(:flowkit_live, :policy)
      Application.delete_env(:flowkit_live, :read)
    end)

    :ok
  end

  test "only a positive server decision grants a namespace" do
    policy = fn
      %{"actor" => "reader"} -> {:ok, "alpha"}
      _ -> :denied
    end

    assert Access.scope(policy, %{"actor" => "reader", "namespace" => "beta"}) == {:ok, "alpha"}
    assert Access.scope(policy, %{}) == :denied
    assert Access.scope(nil, %{}) == :denied
    assert Access.scope(fn _ -> {:ok, ""} end, %{}) == :denied
    assert Access.scope(fn _ -> {:ok, 123} end, %{}) == :denied
    assert Access.scope(fn _ -> raise "unavailable" end, %{}) == :denied
    assert Access.scope(fn _ -> exit(:unavailable) end, %{}) == :denied
    assert Access.scope(fn _ -> throw(:unavailable) end, %{}) == :denied

    valid = %{"actor" => "reader"}
    assert Access.scope(policy, valid) == {:ok, "alpha"}
    assert Access.scope(policy, %{"actor" => "other"}) == :denied
    assert Access.scope(nil, valid) == :denied
    assert Access.scope(fn _ -> {:ok, ""} end, valid) == :denied
    assert Access.scope(fn _ -> {:ok, 123} end, valid) == :denied
    assert Access.scope(fn _ -> raise "unavailable" end, valid) == :denied
    assert Access.scope(fn _ -> exit(:unavailable) end, valid) == :denied
    assert Access.scope(fn _ -> throw(:unavailable) end, valid) == :denied
  end

  test "requires a nonempty binary actor before consulting policy" do
    parent = self()

    policy = fn session ->
      send(parent, {:policy_called, session})
      {:ok, "alpha"}
    end

    assert Access.scope(policy, %{}) == :denied
    assert Access.scope(policy, %{"actor" => ""}) == :denied
    assert Access.scope(policy, %{"actor" => 123}) == :denied
    assert Access.scope(policy, %{"actor" => nil}) == :denied
    refute_receive {:policy_called, _}

    assert Access.scope(policy, %{"actor" => "reader", "namespace" => "beta"}) == {:ok, "alpha"}
    assert_receive {:policy_called, %{"actor" => "reader"} = passed}
    assert map_size(passed) == 1
  end

  test "missing, empty and nonbinary actors redirect with zero policy or reader calls" do
    parent = self()

    Application.put_env(:flowkit_live, :policy, fn session ->
      send(parent, {:policy_called, session})
      {:ok, "alpha"}
    end)

    Application.put_env(:flowkit_live, :read, fn namespace ->
      send(parent, {:read, namespace})
      []
    end)

    for session <- [%{}, %{"actor" => ""}, %{"actor" => 123}] do
      conn = build_conn() |> Plug.Test.init_test_session(session) |> get("/flowkit")
      assert redirected_to(conn) == "/forbidden"
    end

    refute_receive {:policy_called, _}
    refute_receive {:read, _}
  end

  test "valid actor receives the permissive policy decision and read" do
    parent = self()

    Application.put_env(:flowkit_live, :policy, fn session ->
      send(parent, {:policy_called, session})
      {:ok, "alpha"}
    end)

    Application.put_env(:flowkit_live, :read, fn namespace ->
      send(parent, {:read, namespace})
      []
    end)

    conn =
      build_conn()
      |> Plug.Test.init_test_session(%{"actor" => "reader", "namespace" => "beta"})
      |> get("/flowkit?namespace=beta")

    assert html_response(conn, 200) =~ "FlowKit Inspector"

    for _ <- 1..2 do
      assert_receive {:policy_called, %{"actor" => "reader"} = passed}
      assert map_size(passed) == 1
      assert_receive {:read, "alpha"}
    end

    refute_receive {:policy_called, _}
    refute_receive {:read, _}
  end

  test "revocation after HTTP prevents a connected read" do
    FlowkitLive.TestPolicy.grant("reader", self())
    conn = build_conn() |> Plug.Test.init_test_session(%{"actor" => "reader"}) |> get("/flowkit")
    assert html_response(conn, 200) =~ "FlowKit Inspector"

    assert_reads("alpha", 2)

    FlowkitLive.TestPolicy.revoke("reader")
    assert {:error, {:redirect, %{to: "/forbidden"}}} = live(conn)
    refute_receive {:read, _}
  end

  test "authorized HTTP and connected reads ignore a forged namespace" do
    FlowkitLive.TestPolicy.grant("reader", self())

    conn =
      build_conn()
      |> Plug.Test.init_test_session(%{"actor" => "reader", "namespace" => "beta"})
      |> get("/flowkit?namespace=beta")

    assert html_response(conn, 200) =~ "FlowKit Inspector"
    assert_reads("alpha", 2)

    assert {:ok, view, html} = live(conn)
    assert html =~ "FlowKit Inspector"
    assert view.module == FlowkitLive.Inspector
    assert_reads("alpha", 2)
    refute_receive {:read, _}
  end

  test "missing actor redirects with zero reads" do
    conn =
      build_conn()
      |> Plug.Test.init_test_session(%{"namespace" => "beta"})
      |> get("/flowkit")

    assert redirected_to(conn) == "/forbidden"
    refute_receive {:read, _}
  end

  test "missing policy denies with zero reads" do
    FlowkitLive.TestPolicy.grant("reader", self())
    Application.delete_env(:flowkit_live, :policy)

    conn = build_conn() |> Plug.Test.init_test_session(%{"actor" => "reader"}) |> get("/flowkit")
    assert redirected_to(conn) == "/forbidden"
    refute_receive {:read, _}
  end

  test "policy exceptions deny with zero reads" do
    for policy <- [
          fn _session -> raise "unavailable" end,
          fn _session -> exit(:unavailable) end
        ] do
      FlowkitLive.TestPolicy.grant("reader", self())
      Application.put_env(:flowkit_live, :policy, policy)

      conn =
        build_conn() |> Plug.Test.init_test_session(%{"actor" => "reader"}) |> get("/flowkit")

      assert redirected_to(conn) == "/forbidden"
      refute_receive {:read, _}
    end
  end

  test "revocation and re-grant gate subsequent reads" do
    FlowkitLive.TestPolicy.grant("reader", self())

    conn = build_conn() |> Plug.Test.init_test_session(%{"actor" => "reader"}) |> get("/flowkit")
    assert html_response(conn, 200) =~ "FlowKit Inspector"
    assert_reads("alpha", 2)

    FlowkitLive.TestPolicy.revoke("reader")
    conn = build_conn() |> Plug.Test.init_test_session(%{"actor" => "reader"}) |> get("/flowkit")
    assert redirected_to(conn) == "/forbidden"
    refute_receive {:read, _}

    FlowkitLive.TestPolicy.grant("reader", self())
    conn = build_conn() |> Plug.Test.init_test_session(%{"actor" => "reader"}) |> get("/flowkit")
    assert html_response(conn, 200) =~ "FlowKit Inspector"
    assert_reads("alpha", 2)
  end

  test "granted patch navigation reads the server namespace" do
    FlowkitLive.TestPolicy.grant("reader", self())
    conn = build_conn() |> Plug.Test.init_test_session(%{"actor" => "reader"}) |> get("/flowkit")
    assert html_response(conn, 200) =~ "FlowKit Inspector"
    assert_reads("alpha", 2)

    assert {:ok, view, _html} = live(conn)
    assert_reads("alpha", 2)

    html = render_patch(view, "/flowkit?namespace=beta")
    assert html =~ "FlowKit Inspector"
    assert_reads("alpha", 1)
    refute_receive {:read, _}
  end

  test "revocation blocks patch navigation with no further reads" do
    FlowkitLive.TestPolicy.grant("reader", self())
    conn = build_conn() |> Plug.Test.init_test_session(%{"actor" => "reader"}) |> get("/flowkit")
    assert html_response(conn, 200) =~ "FlowKit Inspector"
    assert_reads("alpha", 2)

    assert {:ok, view, _html} = live(conn)
    assert_reads("alpha", 2)

    FlowkitLive.TestPolicy.revoke("reader")
    trigger_redirect(fn -> render_patch(view, "/flowkit?namespace=beta") end)
    assert_redirect(view, "/forbidden")
    refute_receive {:read, _}
  end

  test "authorized refresh reads and revocation blocks refresh with no further reads" do
    FlowkitLive.TestPolicy.grant("reader", self())
    conn = build_conn() |> Plug.Test.init_test_session(%{"actor" => "reader"}) |> get("/flowkit")
    assert html_response(conn, 200) =~ "FlowKit Inspector"
    assert_reads("alpha", 2)

    assert {:ok, view, _html} = live(conn)
    assert_reads("alpha", 2)

    html = render_click(view, "refresh")
    assert html =~ "FlowKit Inspector"
    assert_reads("alpha", 1)

    FlowkitLive.TestPolicy.revoke("reader")
    trigger_redirect(fn -> render_click(view, "refresh") end)
    assert_redirect(view, "/forbidden")
    refute_receive {:read, _}
  end

  test "refusal clears prior run data before redirecting" do
    FlowkitLive.TestPolicy.grant("reader", self())

    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, actor: "reader", data: [:prior]},
      private: %{live_temp: %{}}
    }

    FlowkitLive.TestPolicy.revoke("reader")

    assert {:noreply, refused} = FlowkitLive.Inspector.handle_event("refresh", %{}, socket)
    assert refused.assigns.data == nil
    assert refused.redirected == {:redirect, %{to: "/forbidden", status: 302}}
    refute_receive {:read, _}
  end

  defp assert_reads(namespace, count) do
    for _ <- 1..count do
      assert_receive {:read, ^namespace}
    end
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
