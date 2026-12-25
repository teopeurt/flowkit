defmodule FlowkitLive.Standalone do
  @moduledoc """
  Standalone, read-only host for the FlowKit Inspector.

  Configuration is fail-closed: a non-empty access token and complete reader
  environment are required before any listener is started. The session carries
  only an opaque actor equal to the configured token digest; policy grants
  exactly the configured namespace. No secret values are logged.
  """

  alias FlowkitLive.Follow

  @default_port 4040
  @default_bind "127.0.0.1"
  @default_namespace "alpha"

  @doc """
  Reads the standalone configuration from `env` (default `System.get_env/1`).

  `env` may also be a map of environment variable names to values.
  """
  def config(env \\ &System.get_env/1) do
    with {:ok, token} <- required(env, "FLOWKIT_INSPECTOR_TOKEN"),
         {:ok, namespace} <-
           optional_text(env, "FLOWKIT_INSPECTOR_NAMESPACE", @default_namespace),
         {:ok, host} <- required(env, "FLOWKIT_INSPECTOR_READER_HOST"),
         {:ok, reader_port} <- required_port(env, "FLOWKIT_INSPECTOR_READER_PORT"),
         {:ok, database} <- required(env, "FLOWKIT_INSPECTOR_READER_DATABASE"),
         {:ok, username} <- required(env, "FLOWKIT_INSPECTOR_READER_USERNAME"),
         {:ok, password} <- required(env, "FLOWKIT_INSPECTOR_READER_PASSWORD"),
         {:ok, port} <- optional_port(env, "FLOWKIT_INSPECTOR_PORT", @default_port),
         {:ok, bind, bind_ip} <- optional_bind(env, "FLOWKIT_INSPECTOR_BIND", @default_bind),
         {:ok, follow} <- optional_follow(env, "FLOWKIT_INSPECTOR_FOLLOW") do
      {:ok,
       %{
         token: token,
         token_digest: token_digest(token),
         namespace: namespace,
         bind: bind,
         bind_ip: bind_ip,
         port: port,
         follow: follow,
         reader: %{
           host: host,
           port: reader_port,
           database: database,
           username: username,
           password: password
         }
       }}
    end
  end

  @doc "Returns the opaque session actor for `token`."
  def token_digest(token) when is_binary(token) do
    :crypto.hash(:sha256, token) |> Base.url_encode64(padding: false)
  end

  @doc """
  Returns the Inspector authorization policy for `config`.

  Only the session actor equal to the configured token digest (compared with
  `Plug.Crypto.secure_compare/2`) is granted `config.namespace`.
  """
  def policy(%{token: token, namespace: namespace} = _config)
      when is_binary(token) and is_binary(namespace) do
    digest = token_digest(token)

    fn
      %{"actor" => actor} when is_binary(actor) ->
        if Plug.Crypto.secure_compare(actor, digest), do: {:ok, namespace}, else: :denied

      _session ->
        :denied
    end
  end

  @doc "Builds `Postgrex` connection options from a configured reader map."
  def reader_opts(%{
        reader: %{
          host: host,
          port: port,
          database: database,
          username: username,
          password: password
        }
      }) do
    [
      hostname: host,
      port: port,
      database: database,
      username: username,
      password: password,
      pool_size: 1,
      queue_target: 1_000,
      queue_interval: 1_000,
      timeout: 5_000,
      connect_timeout: 5_000,
      log: false,
      show_sensitive_data_on_connection_error: false,
      ssl: false
    ]
  end

  @doc """
  Applies the endpoint and standalone auth environment for `config`.

  `overrides` is a keyword list of endpoint settings used by tests, such as
  `server: false`.
  """
  def configure(config, overrides \\ []) do
    endpoint = endpoint_config(config, overrides)
    auth = %{token_digest: config.token_digest, namespace: config.namespace}
    Application.put_env(:flowkit_live, FlowkitLive.Standalone.Endpoint, endpoint)
    Application.put_env(:flowkit_live, :standalone_auth, auth)
    endpoint
  end

  @doc "Builds the runtime endpoint configuration for a validated standalone config."
  def endpoint_config(config, overrides \\ []) do
    port = Keyword.get(overrides, :port, config.port)
    bind = Keyword.get(overrides, :bind, config.bind)
    bind_ip = Keyword.get(overrides, :bind_ip, config.bind_ip)
    server = Keyword.get(overrides, :server, true)

    secret_key_base =
      Keyword.get(overrides, :secret_key_base, Base.encode64(:crypto.strong_rand_bytes(64)))

    session_salt =
      Keyword.get(
        overrides,
        :session_salt,
        Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      )

    live_salt =
      Keyword.get(
        overrides,
        :live_salt,
        Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      )

    session_options = [
      store: :cookie,
      key: "_flowkit_live_session",
      signing_salt: session_salt,
      http_only: true,
      same_site: "Lax",
      secure: false
    ]

    [
      server: server,
      adapter: Bandit.PhoenixAdapter,
      http: [ip: bind_ip, port: port],
      url: [host: bind, port: port],
      secret_key_base: secret_key_base,
      session_options: session_options,
      pubsub_server: Keyword.get(overrides, :pubsub_server, FlowkitLive.Standalone.PubSub),
      check_origin: origins(bind),
      live_view: [signing_salt: live_salt],
      render_errors: [formats: [html: FlowkitLive.Standalone.ErrorHTML], layout: false],
      code_reloader: false
    ]
  end

  @doc """
  Starts PubSub, the read-only reader connection, live follow and the endpoint.

  Accepts a config map returned by `config/1` or an env provider/map.
  """
  def start(config_or_env \\ &System.get_env/1) do
    with {:ok, config} <- resolve_config(config_or_env) do
      boot(config)
    end
  end

  @doc "Boots the standalone host, prints only its URL, and stops on SIGTERM/SIGHUP."
  @spec main() :: no_return()
  def main do
    case config() do
      {:ok, config} -> run(config)
      {:error, reason} -> fail(reason)
    end
  end

  @spec run(map()) :: no_return()
  defp run(config) do
    case start(config) do
      {:ok, %{supervisor: supervisor, url: url}} -> serve(supervisor, url)
      {:error, reason} -> fail(reason)
    end
  end

  @spec serve(pid(), String.t()) :: no_return()
  defp serve(supervisor, url) do
    parent = self()

    _ =
      System.trap_signal(:sigterm, :flowkit_standalone_term, fn ->
        send(parent, :shutdown)
        :ok
      end)

    _ =
      System.trap_signal(:sighup, :flowkit_standalone_hup, fn ->
        send(parent, :shutdown)
        :ok
      end)

    IO.puts(url)

    receive do
      :shutdown -> shutdown(supervisor)
    end
  end

  defp resolve_config(
         %{
           token: _,
           token_digest: _,
           namespace: _,
           reader: %{},
           port: _,
           bind: _,
           bind_ip: _,
           follow: _
         } = config
       ) do
    validate_config(config)
  end

  defp resolve_config(env) do
    config(env)
  end

  defp validate_config(config) do
    reader = config.reader

    cond do
      not present?(config.token) ->
        {:error, {:invalid, "FLOWKIT_INSPECTOR_TOKEN"}}

      not valid_text?(config.namespace) ->
        {:error, {:invalid, "FLOWKIT_INSPECTOR_NAMESPACE"}}

      not valid_port?(config.port) ->
        {:error, {:invalid, "FLOWKIT_INSPECTOR_PORT"}}

      not valid_bind?(config.bind, config.bind_ip) ->
        {:error, {:invalid, "FLOWKIT_INSPECTOR_BIND"}}

      not valid_reader?(reader) ->
        {:error, {:invalid, "FLOWKIT_INSPECTOR_READER"}}

      not is_boolean(config.follow) ->
        {:error, {:invalid, "FLOWKIT_INSPECTOR_FOLLOW"}}

      true ->
        {:ok, config}
    end
  end

  defp valid_reader?(%{
         host: host,
         port: port,
         database: database,
         username: username,
         password: password
       }) do
    present?(host) and valid_port?(port) and present?(database) and present?(username) and
      present?(password)
  end

  defp valid_reader?(_reader), do: false

  defp valid_port?(port), do: is_integer(port) and port >= 1 and port <= 65_535

  defp valid_bind?(bind, bind_ip) do
    present?(bind) and
      (match?({_, _, _, _}, bind_ip) or match?({_, _, _, _, _, _, _, _}, bind_ip))
  end

  defp boot(config) do
    configure(config, server: true)

    children = [
      %{
        id: :pubsub,
        start: {Phoenix.PubSub.Supervisor, :start_link, [[name: FlowkitLive.Standalone.PubSub]]}
      },
      %{id: :reader, start: {Postgrex, :start_link, [reader_opts(config)]}},
      %{
        id: :follow,
        start:
          {Follow, :start_link,
           [[name: FlowkitLive.Follow, pubsub: FlowkitLive.Standalone.PubSub]]}
      },
      %{id: :endpoint, start: {FlowkitLive.Standalone.Endpoint, :start_link, []}}
    ]

    case Supervisor.start_link(children, strategy: :one_for_one) do
      {:ok, supervisor} ->
        with {:ok, pubsub} <- child_pid(supervisor, :pubsub),
             {:ok, reader} <- child_pid(supervisor, :reader),
             {:ok, follow} <- child_pid(supervisor, :follow),
             {:ok, endpoint} <- child_pid(supervisor, :endpoint),
             :ok <- verify_reader(reader) do
          set_runtime_env(config, reader)

          {:ok,
           %{
             supervisor: supervisor,
             pubsub: pubsub,
             reader: reader,
             follow: follow,
             endpoint: endpoint,
             bind: config.bind,
             port: config.port,
             url: url(config)
           }}
        else
          {:error, reason} ->
            stop_supervisor(supervisor)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp child_pid(supervisor, id) do
    case List.keyfind(Supervisor.which_children(supervisor), id, 0) do
      {^id, pid, _type, _modules} when is_pid(pid) -> {:ok, pid}
      _other -> {:error, {:startup, id}}
    end
  end

  defp verify_reader(reader) do
    case Postgrex.query(reader, "SELECT 1", [], timeout: 5_000) do
      {:ok, _result} -> :ok
      _other -> {:error, {:reader, :unavailable}}
    end
  rescue
    _error -> {:error, {:reader, :unavailable}}
  catch
    _kind, _reason -> {:error, {:reader, :unavailable}}
  end

  defp set_runtime_env(config, reader) do
    Application.put_env(:flowkit_live, :policy, policy(config))
    Application.put_env(:flowkit_live, :reader, reader)
    Application.put_env(:flowkit_live, :pubsub, FlowkitLive.Standalone.PubSub)
    Application.put_env(:flowkit_live, :follow_server, FlowkitLive.Follow)
    Application.put_env(:flowkit_live, :follow, config.follow)
    :ok
  end

  defp stop_supervisor(supervisor) do
    if Process.alive?(supervisor) do
      try do
        Supervisor.stop(supervisor, :normal, 5_000)
      catch
        :exit, _reason -> :ok
      end
    end
  end

  @spec shutdown(pid()) :: no_return()
  defp shutdown(supervisor) do
    stop_supervisor(supervisor)
    System.halt(0)
  end

  @spec fail(term()) :: no_return()
  defp fail(reason) do
    IO.puts(:stderr, "flowkit standalone: #{error_message(reason)}")
    System.halt(1)
  end

  defp error_message({:missing, key}), do: "missing required environment variable #{key}"
  defp error_message({:invalid, key}), do: "invalid environment variable #{key}"
  defp error_message({:startup, id}), do: "failed to start #{id}"
  defp error_message({:reader, :unavailable}), do: "reader connection unavailable"
  defp error_message(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_message(_reason), do: "startup failed"

  defp url(config) do
    host = if String.contains?(config.bind, ":"), do: "[#{config.bind}]", else: config.bind
    "http://#{host}:#{config.port}/"
  end

  defp origins(bind) do
    base = ["//127.0.0.1", "//localhost", "//[::1]"]

    if bind in ["0.0.0.0", "::", "127.0.0.1", "::1"] do
      base
    else
      Enum.uniq(base ++ ["//" <> bind])
    end
  end

  defp required(env, key) do
    case read_env(env, key) do
      nil ->
        {:error, {:missing, key}}

      value when is_binary(value) ->
        if present?(value), do: {:ok, value}, else: {:error, {:invalid, key}}

      _other ->
        {:error, {:invalid, key}}
    end
  end

  defp required_port(env, key) do
    case read_env(env, key) do
      nil -> {:error, {:missing, key}}
      value when is_binary(value) -> parse_port_result(value, key)
      _other -> {:error, {:invalid, key}}
    end
  end

  defp optional_port(env, key, default) do
    case read_env(env, key) do
      nil -> {:ok, default}
      value when is_binary(value) -> parse_port_result(value, key)
      _other -> {:error, {:invalid, key}}
    end
  end

  defp parse_port_result(value, key) do
    case parse_port(value) do
      {:ok, port} -> {:ok, port}
      :error -> {:error, {:invalid, key}}
    end
  end

  defp parse_port(value) do
    if Regex.match?(~r/\A[0-9]{1,5}\z/, value) do
      case Integer.parse(value) do
        {port, ""} when port >= 1 and port <= 65_535 -> {:ok, port}
        _other -> :error
      end
    else
      :error
    end
  end

  defp optional_text(env, key, default) do
    case read_env(env, key) do
      nil ->
        {:ok, default}

      value when is_binary(value) ->
        if valid_text?(value), do: {:ok, value}, else: {:error, {:invalid, key}}

      _other ->
        {:error, {:invalid, key}}
    end
  end

  defp optional_bind(env, key, default) do
    value = read_env(env, key)

    cond do
      is_nil(value) -> parse_bind(default, key)
      is_binary(value) -> parse_bind(value, key)
      true -> {:error, {:invalid, key}}
    end
  end

  defp parse_bind(value, key) do
    if present?(value) do
      case :inet.parse_address(String.to_charlist(value)) do
        {:ok, ip} -> {:ok, value, ip}
        {:error, _reason} -> {:error, {:invalid, key}}
      end
    else
      {:error, {:invalid, key}}
    end
  end

  defp optional_follow(env, key) do
    case read_env(env, key) do
      nil -> {:ok, true}
      "1" -> {:ok, true}
      "0" -> {:ok, false}
      _other -> {:error, {:invalid, key}}
    end
  end

  defp read_env(env, key) when is_function(env, 1) do
    try do
      env.(key)
    rescue
      _error -> nil
    catch
      _kind, _reason -> nil
    end
  end

  defp read_env(env, key) when is_map(env), do: Map.get(env, key)
  defp read_env(_env, _key), do: nil

  defp present?(value) when is_binary(value) do
    byte_size(value) > 0 and String.valid?(value) and String.trim(value) != "" and
      :binary.match(value, <<0>>) == :nomatch
  end

  defp present?(_value), do: false

  defp valid_text?(value) when is_binary(value) do
    byte_size(value) in 1..255 and present?(value)
  end

  defp valid_text?(_value), do: false
end

defmodule FlowkitLive.Standalone.SessionPlug do
  @moduledoc false

  @behaviour Plug

  def init(opts), do: opts

  def call(conn, _opts) do
    options = FlowkitLive.Standalone.Endpoint.session_options()
    Plug.Session.call(conn, Plug.Session.init(options))
  end
end

defmodule FlowkitLive.Standalone.AssetFallback do
  @moduledoc false

  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    if String.starts_with?(conn.request_path, "/inspector-assets/") do
      conn
      |> send_resp(404, "Not Found")
      |> halt()
    else
      conn
    end
  end
end

defmodule FlowkitLive.Standalone.ErrorHTML do
  @moduledoc false

  def render(template, _assigns) do
    escaped =
      template
      |> to_string()
      |> Phoenix.HTML.html_escape()
      |> Phoenix.HTML.Safe.to_iodata()

    Phoenix.HTML.raw(["<p>Status ", escaped, "</p>"])
  end
end

defmodule FlowkitLive.Standalone.Layout do
  @moduledoc false

  @css """
  :root {
    color-scheme: light dark;
    --bg: #f4f6f8;
    --panel: #ffffff;
    --text: #17202a;
    --muted: #586574;
    --border: #d6dde5;
    --accent: #0f6b5c;
    --accent-strong: #0a5649;
    --notice: #8a4b12;
    --notice-bg: #fff4e5;
    --radius: 12px;
  }
  @media (prefers-color-scheme: dark) {
    :root {
      --bg: #0f141a;
      --panel: #161d25;
      --text: #e8edf2;
      --muted: #a4b0bd;
      --border: #2b3642;
      --accent: #49c5b1;
      --accent-strong: #7be0cf;
      --notice: #f0b67f;
      --notice-bg: #2d2216;
    }
  }
  * { box-sizing: border-box; }
  html, body { margin: 0; padding: 0; }
  body {
    font-family: system-ui, -apple-system, "Segoe UI", Roboto, sans-serif;
    background: var(--bg);
    color: var(--text);
    line-height: 1.5;
  }
  a { color: var(--accent); }
  .inspector {
    max-width: 72rem;
    margin: 0 auto;
    padding: clamp(1rem, 3vw, 2.5rem);
  }
  .inspector__header {
    display: flex;
    flex-wrap: wrap;
    gap: 1rem;
    align-items: flex-start;
    justify-content: space-between;
    margin-bottom: 1.5rem;
  }
  .inspector__eyebrow {
    margin: 0;
    text-transform: uppercase;
    letter-spacing: 0.08em;
    font-size: 0.75rem;
    font-weight: 700;
    color: var(--accent);
  }
  h1 { margin: 0.15rem 0; font-size: clamp(1.6rem, 4vw, 2.2rem); }
  h2 { margin: 0; font-size: 1.1rem; }
  .inspector__subtitle { margin: 0; color: var(--muted); max-width: 48ch; }
  .button {
    border: 1px solid var(--accent);
    border-radius: 999px;
    background: var(--accent);
    color: #ffffff;
    font: inherit;
    font-weight: 650;
    padding: 0.6rem 1.15rem;
    cursor: pointer;
  }
  .button:hover { background: var(--accent-strong); }
  .button:focus-visible, a:focus-visible, button:focus-visible, input:focus-visible {
    outline: 3px solid var(--accent);
    outline-offset: 3px;
  }
  .panel {
    background: var(--panel);
    border: 1px solid var(--border);
    border-radius: var(--radius);
    padding: clamp(1rem, 2.5vw, 1.5rem);
    margin-bottom: 1.25rem;
  }
  .panel__header {
    display: flex;
    flex-wrap: wrap;
    gap: 0.75rem;
    align-items: center;
    justify-content: space-between;
    margin-bottom: 1rem;
  }
  .panel__meta { margin: 0; color: var(--muted); font-size: 0.9rem; }
  .run-list { list-style: none; margin: 0; padding: 0; display: grid; gap: 0.75rem; }
  .run-list__item {
    display: flex;
    flex-wrap: wrap;
    gap: 0.5rem 1rem;
    align-items: center;
    justify-content: space-between;
    border: 1px solid var(--border);
    border-radius: 10px;
    padding: 0.85rem 1rem;
  }
  .run-link { font-weight: 650; text-decoration-thickness: 2px; }
  .run-meta { color: var(--muted); font-size: 0.9rem; }
  .status {
    display: inline-flex;
    align-items: center;
    gap: 0.5rem;
    margin: 0 0 1rem;
    padding: 0.3rem 0.75rem;
    border-radius: 999px;
    border: 1px solid var(--border);
    font-weight: 650;
  }
  .status__dot { width: 0.65rem; height: 0.65rem; border-radius: 999px; background: var(--accent); }
  .facts { display: grid; gap: 0.65rem; margin: 0; }
  .facts__row {
    display: grid;
    grid-template-columns: minmax(6rem, 10rem) 1fr;
    gap: 1rem;
    border-top: 1px solid var(--border);
    padding-top: 0.65rem;
  }
  .facts dt { color: var(--muted); }
  .facts dd { margin: 0; overflow-wrap: anywhere; }
  .notice {
    border: 1px solid var(--notice);
    background: var(--notice-bg);
    color: var(--notice);
    border-radius: var(--radius);
    padding: 0.9rem 1rem;
    margin: 0 0 1rem;
  }
  .empty { margin: 0; color: var(--muted); }
  .definition-list { list-style: none; margin: 0; padding: 0; display: grid; gap: 0.75rem; }
  .definition-list__item {
    border: 1px solid var(--border);
    border-radius: 10px;
    padding: 0.85rem 1rem;
    display: grid;
    gap: 0.25rem;
  }
  .definition-meta, .stage__meta { color: var(--muted); font-size: 0.9rem; }
  .badge {
    display: inline-block;
    margin-left: 0.4rem;
    padding: 0.1rem 0.45rem;
    border: 1px solid var(--border);
    border-radius: 999px;
    font-size: 0.75rem;
    font-weight: 650;
  }
  .badge--initial { border-color: var(--accent); color: var(--accent); }
  .badge--final { border-style: dashed; }
  .statechart__stages, .workflow__stages {
    list-style: none;
    margin: 0;
    padding: 0;
    display: grid;
    gap: 0.85rem;
  }
  .stage, .workflow-stage {
    border: 1px solid var(--border);
    border-radius: 10px;
    padding: 0.85rem 1rem;
  }
  .stage--current, .workflow-stage--current {
    border-color: var(--accent);
    box-shadow: 0 0 0 2px var(--accent);
  }
  .stage--visited, .workflow-stage--visited { border-left-width: 4px; }
  .stage__facts, .action__facts { display: grid; gap: 0.35rem; margin: 0.5rem 0; }
  .stage__facts > div, .action__facts > div {
    display: grid;
    grid-template-columns: minmax(5.5rem, 8rem) 1fr;
    gap: 0.75rem;
  }
  .stage__facts dt, .action__facts dt { color: var(--muted); }
  .stage__facts dd, .action__facts dd { margin: 0; overflow-wrap: anywhere; }
  .steps, .transitions, .visits { margin: 0.35rem 0; padding-left: 1.25rem; }
  .statechart-graph { width: 100%; height: auto; margin-top: 1rem; }
  .statechart-graph__node { fill: var(--panel); stroke: var(--border); stroke-width: 2; }
  .statechart-graph__node[data-initial="true"] { stroke: var(--accent); }
  .statechart-graph__node[data-final="true"] { stroke-dasharray: 4 3; }
  .statechart-graph__node[data-current="true"] {
    fill: var(--notice-bg);
    stroke: var(--accent);
    stroke-width: 4;
  }
  .statechart-graph__label { fill: var(--text); font-size: 12px; font-weight: 650; }
  .statechart-graph__edge { fill: none; stroke: var(--muted); stroke-width: 1.5; }
  .statechart-graph__edge-label { fill: var(--muted); font-size: 10px; }
  .statechart-graph__arrow { fill: var(--muted); }
  .auth {
    max-width: 32rem;
    margin: 0 auto;
    padding: clamp(1rem, 3vw, 2.5rem);
  }
  .auth label { display: block; margin-bottom: 0.35rem; font-weight: 650; }
  .auth input[type="password"] {
    width: 100%;
    padding: 0.6rem 0.75rem;
    border: 1px solid var(--border);
    border-radius: 10px;
    font: inherit;
    background: var(--panel);
    color: var(--text);
  }
  .auth form { display: grid; gap: 0.75rem; margin-top: 1rem; }
  @media (max-width: 640px) {
    .facts__row { grid-template-columns: 1fr; gap: 0.15rem; }
    .button { width: 100%; }
  }
  """

  @bootstrap """
  <script defer>
    window.addEventListener("DOMContentLoaded", () => {
      const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content");
      const liveSocket = new LiveView.LiveSocket("/live", Phoenix.Socket, {
        params: { _csrf_token: csrfToken }
      });
      window.flowkitLiveSocket = liveSocket;
      liveSocket.connect();
    });
  </script>
  """

  def app(assigns) do
    csrf =
      Plug.CSRFProtection.get_csrf_token()
      |> Phoenix.HTML.html_escape()
      |> Phoenix.HTML.Safe.to_iodata()

    inner = Phoenix.HTML.Safe.to_iodata(Map.get(assigns, :inner_content, ""))

    Phoenix.HTML.raw([
      "<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"utf-8\" />",
      "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\" />",
      "<meta name=\"csrf-token\" content=\"",
      csrf,
      "\" /><title>FlowKit Inspector</title><style>",
      @css,
      "</style><script defer src=\"/inspector-assets/phoenix.min.js\"></script>",
      "<script defer src=\"/inspector-assets/phoenix_live_view.min.js\"></script>",
      @bootstrap,
      "</head><body>",
      inner,
      "</body></html>"
    ])
  end
end

defmodule FlowkitLive.Standalone.Router do
  @moduledoc """
  Browser routes for the standalone FlowKit Inspector host.
  """

  use Phoenix.Router

  import Phoenix.LiveView.Router, only: [live: 3]
  import FlowkitLive.Router, only: [flowkit_live: 1]

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :put_root_layout, html: {FlowkitLive.Standalone.Layout, :app}
  end

  scope "/" do
    pipe_through :browser

    get "/", FlowkitLive.Standalone.Controller, :index
    get "/login", FlowkitLive.Standalone.Controller, :login
    post "/login", FlowkitLive.Standalone.Controller, :create_login
    post "/logout", FlowkitLive.Standalone.Controller, :logout
    get "/forbidden", FlowkitLive.Standalone.Controller, :forbidden
    flowkit_live("/flowkit")
  end
end

defmodule FlowkitLive.Standalone.Controller do
  @moduledoc false

  use Phoenix.Controller, formats: [:html]

  alias FlowkitLive.Standalone

  def index(conn, _params) do
    redirect(conn, to: "/flowkit")
  end

  def login(conn, _params) do
    csrf =
      Plug.CSRFProtection.get_csrf_token()
      |> Phoenix.HTML.html_escape()
      |> Phoenix.HTML.Safe.to_iodata()

    inner = """
    <main class="auth">
      <section class="panel" aria-labelledby="login-heading">
        <h1 id="login-heading">FlowKit Inspector</h1>
        <p class="inspector__subtitle">Read-only inspector access. Enter the configured access token.</p>
        <form method="post" action="/login">
          <input type="hidden" name="_csrf_token" value="#{csrf}" />
          <div>
            <label for="token">Access token</label>
            <input id="token" name="token" type="password" autocomplete="off" required />
          </div>
          <button class="button" type="submit">Sign in</button>
        </form>
      </section>
    </main>
    """

    send_page(conn, 200, inner)
  end

  def create_login(conn, params) do
    provided = Map.get(params, "token")
    auth = Application.get_env(:flowkit_live, :standalone_auth)

    case {provided, auth} do
      {token, %{token_digest: digest}} when is_binary(token) and is_binary(digest) ->
        if Plug.Crypto.secure_compare(Standalone.token_digest(token), digest) do
          conn
          |> put_session("actor", digest)
          |> redirect(to: "/flowkit")
        else
          send_page(conn, 403, invalid_token_page())
        end

      _other ->
        send_page(conn, 403, invalid_token_page())
    end
  end

  def logout(conn, _params) do
    conn
    |> delete_session("actor")
    |> redirect(to: "/login")
  end

  def forbidden(conn, _params) do
    inner = """
    <main class="auth">
      <section class="panel" aria-labelledby="forbidden-heading">
        <h1 id="forbidden-heading">Forbidden</h1>
        <p>You do not have access to this Inspector.</p>
        <p><a class="link" href="/login">Sign in</a></p>
      </section>
    </main>
    """

    send_page(conn, 403, inner)
  end

  defp invalid_token_page do
    """
    <main class="auth">
      <section class="panel" aria-labelledby="invalid-heading">
        <h1 id="invalid-heading">Forbidden</h1>
        <p>Invalid access token.</p>
        <p><a class="link" href="/login">Try again</a></p>
      </section>
    </main>
    """
  end

  defp send_page(conn, status, inner) do
    body =
      FlowkitLive.Standalone.Layout.app(%{inner_content: Phoenix.HTML.raw(inner)})
      |> Phoenix.HTML.Safe.to_iodata()
      |> IO.iodata_to_binary()

    conn
    |> put_resp_content_type("text/html")
    |> send_resp(status, body)
  end
end

defmodule FlowkitLive.Standalone.Endpoint do
  @moduledoc """
  Standalone Phoenix endpoint for the FlowKit Inspector.

  Runtime settings (secret key base, session signing salts, bind/port) are
  placed in the endpoint's application environment by
  `FlowkitLive.Standalone.configure/2` before startup.
  """

  use Phoenix.Endpoint, otp_app: :flowkit_live

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [
      connect_info: [session: {FlowkitLive.Standalone.Endpoint, :session_options, []}]
    ]

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug FlowkitLive.Standalone.SessionPlug

  plug Plug.Static, at: "/inspector-assets", from: :phoenix, only: ~w(phoenix.min.js)

  plug Plug.Static,
    at: "/inspector-assets",
    from: :phoenix_live_view,
    only: ~w(phoenix_live_view.min.js)

  plug FlowkitLive.Standalone.AssetFallback
  plug FlowkitLive.Standalone.Router

  @doc "Returns the live session cookie options from the endpoint environment."
  def session_options do
    :flowkit_live
    |> Application.fetch_env!(__MODULE__)
    |> Keyword.fetch!(:session_options)
  end
end
