defmodule FlowkitLive.AssetsTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Phoenix.ConnTest

  @endpoint FlowkitLive.TestEndpoint

  setup do
    {:ok, _pubsub} = start_supervised({Phoenix.PubSub, name: FlowkitLive.TestPubSub})
    {:ok, _endpoint} = start_supervised(FlowkitLive.TestEndpoint)
    :ok
  end

  test "serves the installed browser clients locally" do
    for {app, file} <- [phoenix: "phoenix.min.js", phoenix_live_view: "phoenix_live_view.min.js"] do
      conn = get(build_conn(), "/inspector-assets/#{file}")
      assert conn.status == 200
      assert conn.resp_body == File.read!(Application.app_dir(app, "priv/static/#{file}"))
      assert byte_size(conn.resp_body) > 0
    end
  end

  test "test host serves a local bootstrap page with CSRF token and LiveSocket" do
    conn = get(build_conn(), "/")
    body = html_response(conn, 200)

    assert body =~ "FlowKit Inspector"
    assert body =~ ~s(src="/inspector-assets/phoenix.min.js")
    assert body =~ ~s(src="/inspector-assets/phoenix_live_view.min.js")
    refute body =~ ~r{https?://[^"']*\.js}
    assert body =~ ~r{<meta name="csrf-token" content="[^"]+"}
    assert body =~ ~s{new LiveView.LiveSocket("/live", Phoenix.Socket}
    assert body =~ "liveSocket.connect()"
  end

  test "inspector route is denied until hosted authorization is implemented" do
    conn = get(build_conn(), "/flowkit") |> fetch_query_params()
    assert conn.status == 302
    assert redirected_to(conn) == "/forbidden"
  end
end
