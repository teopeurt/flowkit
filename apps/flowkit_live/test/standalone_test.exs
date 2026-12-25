defmodule FlowkitLive.StandaloneTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  alias FlowkitLive.Access
  alias FlowkitLive.Standalone

  @endpoint FlowkitLive.Standalone.Endpoint
  @token "standalone-test-token"
  @reader_env %{
    "FLOWKIT_INSPECTOR_TOKEN" => @token,
    "FLOWKIT_INSPECTOR_READER_HOST" => "127.0.0.1",
    "FLOWKIT_INSPECTOR_READER_PORT" => "5432",
    "FLOWKIT_INSPECTOR_READER_DATABASE" => "flowkit_inspector",
    "FLOWKIT_INSPECTOR_READER_USERNAME" => "inspector_reader",
    "FLOWKIT_INSPECTOR_READER_PASSWORD" => "test-reader-password"
  }

  setup do
    {:ok, config} = Standalone.config(@reader_env)
    Standalone.configure(config, server: false, port: 4002)

    {:ok, _pubsub} = start_supervised({Phoenix.PubSub, name: FlowkitLive.Standalone.PubSub})
    {:ok, _endpoint} = start_supervised(FlowkitLive.Standalone.Endpoint)

    Application.put_env(:flowkit_live, :policy, Standalone.policy(config))
    Application.put_env(:flowkit_live, :read, fn _namespace -> [] end)
    Application.put_env(:flowkit_live, :follow, false)

    on_exit(fn ->
      for key <- [
            :policy,
            :read,
            :reader,
            :read_observer,
            :definitions,
            :follow,
            :pubsub,
            :follow_server,
            :standalone_auth
          ] do
        Application.delete_env(:flowkit_live, key)
      end

      Application.delete_env(:flowkit_live, FlowkitLive.Standalone.Endpoint)
    end)

    %{config: config, digest: config.token_digest}
  end

  test "config/1 accepts a valid reader environment with defaults" do
    assert {:ok, config} = Standalone.config(@reader_env)

    assert config.token == @token
    assert config.token_digest == Standalone.token_digest(@token)
    assert config.namespace == "alpha"
    assert config.bind == "127.0.0.1"
    assert config.bind_ip == {127, 0, 0, 1}
    assert config.port == 4040
    assert config.follow == true

    assert config.reader == %{
             host: "127.0.0.1",
             port: 5432,
             database: "flowkit_inspector",
             username: "inspector_reader",
             password: "test-reader-password"
           }

    opts = Standalone.reader_opts(config)
    assert opts[:hostname] == "127.0.0.1"
    assert opts[:port] == 5432
    assert opts[:database] == "flowkit_inspector"
    assert opts[:username] == "inspector_reader"
    assert opts[:password] == "test-reader-password"
    assert opts[:pool_size] == 1
    assert opts[:timeout] == 5_000
    assert opts[:connect_timeout] == 5_000
    assert opts[:log] == false
    assert opts[:show_sensitive_data_on_connection_error] == false
    assert opts[:ssl] == false

    assert {:ok, same} = Standalone.config(fn key -> Map.get(@reader_env, key) end)
    assert same.token_digest == config.token_digest
  end

  test "config/1 honours optional bind, port, namespace and follow settings" do
    env =
      Map.merge(@reader_env, %{
        "FLOWKIT_INSPECTOR_PORT" => "4050",
        "FLOWKIT_INSPECTOR_BIND" => "0.0.0.0",
        "FLOWKIT_INSPECTOR_NAMESPACE" => "beta",
        "FLOWKIT_INSPECTOR_FOLLOW" => "0"
      })

    assert {:ok, config} = Standalone.config(env)
    assert config.port == 4050
    assert config.bind == "0.0.0.0"
    assert config.bind_ip == {0, 0, 0, 0}
    assert config.namespace == "beta"
    assert config.follow == false
  end

  test "config/1 rejects missing or blank token and reader settings" do
    assert Standalone.config(Map.delete(@reader_env, "FLOWKIT_INSPECTOR_TOKEN")) ==
             {:error, {:missing, "FLOWKIT_INSPECTOR_TOKEN"}}

    for blank <- ["", "   "] do
      assert Standalone.config(Map.put(@reader_env, "FLOWKIT_INSPECTOR_TOKEN", blank)) ==
               {:error, {:invalid, "FLOWKIT_INSPECTOR_TOKEN"}}
    end

    for variable <- ~w(HOST PORT DATABASE USERNAME PASSWORD) do
      key = "FLOWKIT_INSPECTOR_READER_" <> variable

      assert Standalone.config(Map.delete(@reader_env, key)) ==
               {:error, {:missing, key}}

      assert Standalone.config(Map.put(@reader_env, key, "")) ==
               {:error, {:invalid, key}}

      assert Standalone.config(Map.put(@reader_env, key, "   ")) ==
               {:error, {:invalid, key}}
    end
  end

  test "config/1 rejects non-numeric and out-of-range ports and invalid options" do
    for port <- ["abc", "0", "65536", "-1"] do
      assert Standalone.config(Map.put(@reader_env, "FLOWKIT_INSPECTOR_READER_PORT", port)) ==
               {:error, {:invalid, "FLOWKIT_INSPECTOR_READER_PORT"}}

      assert Standalone.config(Map.put(@reader_env, "FLOWKIT_INSPECTOR_PORT", port)) ==
               {:error, {:invalid, "FLOWKIT_INSPECTOR_PORT"}}
    end

    assert Standalone.config(Map.put(@reader_env, "FLOWKIT_INSPECTOR_BIND", "not-an-ip")) ==
             {:error, {:invalid, "FLOWKIT_INSPECTOR_BIND"}}

    assert Standalone.config(Map.put(@reader_env, "FLOWKIT_INSPECTOR_FOLLOW", "yes")) ==
             {:error, {:invalid, "FLOWKIT_INSPECTOR_FOLLOW"}}

    assert Standalone.config(Map.put(@reader_env, "FLOWKIT_INSPECTOR_NAMESPACE", "")) ==
             {:error, {:invalid, "FLOWKIT_INSPECTOR_NAMESPACE"}}
  end

  test "policy grants only the configured namespace for the token digest actor" do
    env = Map.put(@reader_env, "FLOWKIT_INSPECTOR_NAMESPACE", "beta")
    assert {:ok, config} = Standalone.config(env)

    digest = Standalone.token_digest(@token)
    assert config.token_digest == digest
    assert digest == :crypto.hash(:sha256, @token) |> Base.url_encode64(padding: false)

    policy = Standalone.policy(config)
    assert policy.(%{"actor" => digest}) == {:ok, "beta"}
    assert policy.(%{"actor" => digest, "namespace" => "alpha"}) == {:ok, "beta"}
    assert Access.scope(policy, %{"actor" => digest}) == {:ok, "beta"}

    assert policy.(%{"actor" => @token}) == :denied
    assert policy.(%{"actor" => digest <> "x"}) == :denied
    assert policy.(%{"actor" => ""}) == :denied
    assert policy.(%{}) == :denied
    assert policy.(%{"actor" => 123}) == :denied
    assert policy.(nil) == :denied
  end

  test "POST /login with the correct token sets the session actor and redirects" do
    {conn, csrf} = login_form()

    authed =
      post(csrf_conn(recycle(conn)), "/login", %{"_csrf_token" => csrf, "token" => @token})

    assert redirected_to(authed) == "/flowkit"
    assert Plug.Conn.get_session(authed, "actor") == Standalone.token_digest(@token)

    rendered = authed |> recycle() |> get("/flowkit")
    assert html_response(rendered, 200) =~ "FlowKit Inspector"
  end

  test "POST /login with a wrong token returns 403 without setting a session" do
    {conn, csrf} = login_form()

    denied =
      post(csrf_conn(recycle(conn)), "/login", %{
        "_csrf_token" => csrf,
        "token" => "wrong-token"
      })

    assert denied.status == 403
    assert html_response(denied, 403) =~ "Invalid access token"
    assert Plug.Conn.get_session(denied, "actor") == nil
  end

  test "POST /login requires CSRF protection" do
    outcome =
      try do
        {:response, post(csrf_conn(build_conn()), "/login", %{"token" => @token})}
      rescue
        error in Plug.CSRFProtection.InvalidCSRFTokenError -> {:raised, error}
      end

    case outcome do
      {:raised, %Plug.CSRFProtection.InvalidCSRFTokenError{}} ->
        :ok

      {:response, conn} ->
        assert conn.status in [403, 500]
        refute redirected_to(conn) == "/flowkit"
        assert Plug.Conn.get_session(conn, "actor") == nil
    end
  end

  test "POST /logout clears the session actor" do
    {conn, csrf} = login_form()

    authed =
      post(csrf_conn(recycle(conn)), "/login", %{"_csrf_token" => csrf, "token" => @token})

    logged_out =
      post(csrf_conn(recycle(authed)), "/logout", %{"_csrf_token" => csrf})

    assert redirected_to(logged_out) == "/login"
    assert Plug.Conn.get_session(logged_out, "actor") == nil
  end

  test "GET /flowkit without a valid session redirects to /forbidden" do
    assert redirected_to(get(build_conn(), "/flowkit")) == "/forbidden"

    wrong_actor =
      build_conn()
      |> Plug.Test.init_test_session(%{"actor" => "not-the-digest"})
      |> get("/flowkit")

    assert redirected_to(wrong_actor) == "/forbidden"
    assert redirected_to(get(build_conn(), "/flowkit/definitions")) == "/forbidden"
  end

  test "authorised session renders the list and definitions with the stubbed read callback" do
    parent = self()

    Application.put_env(:flowkit_live, :read, fn namespace ->
      send(parent, {:read, namespace})
      []
    end)

    conn =
      build_conn()
      |> Plug.Test.init_test_session(%{"actor" => Standalone.token_digest(@token)})

    list = get(conn, "/flowkit")
    body = html_response(list, 200)
    assert body =~ "FlowKit Inspector"
    assert body =~ ~s(src="/inspector-assets/phoenix.min.js")
    refute body =~ ~s(id="run-unavailable")
    assert_receive {:read, "alpha"}

    definitions = get(conn, "/flowkit/definitions")
    def_body = html_response(definitions, 200)
    assert def_body =~ "FlowKit Inspector"
    assert def_body =~ "Definitions"
  end

  test "serves local inspector assets and returns 404 for an unknown asset" do
    for file <- ["phoenix.min.js", "phoenix_live_view.min.js"] do
      conn = get(build_conn(), "/inspector-assets/#{file}")
      assert conn.status == 200
      assert byte_size(conn.resp_body) > 0
    end

    missing = get(build_conn(), "/inspector-assets/missing.js")
    assert missing.status == 404
  end

  test "root redirects to the inspector route and forbidden is an explicit 403 page" do
    assert redirected_to(get(build_conn(), "/")) == "/flowkit"

    forbidden = get(build_conn(), "/forbidden")
    assert forbidden.status == 403
    assert html_response(forbidden, 403) =~ "Forbidden"
  end

  defp login_form do
    conn = get(csrf_conn(build_conn()), "/login")
    body = html_response(conn, 200)
    [_, csrf] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, body)
    {conn, csrf}
  end

  defp csrf_conn(conn) do
    Plug.Conn.put_private(conn, :plug_skip_csrf_protection, false)
  end
end
