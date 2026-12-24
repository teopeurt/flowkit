defmodule FlowkitLive.TestHost do
  @moduledoc false

  @canary "INSPECTOR_PRIVATE_CANARY"

  def definitions do
    [
      %{key: "review-flow", label: "Review flow", definition: review_flow()},
      %{key: "approval-portable", label: "Portable approval", definition: portable_approval()},
      %{key: "kernel-review", label: "Kernel review (latest)", definition: kernel_review_v2()}
    ]
  end

  def reader_opts do
    [
      hostname: System.fetch_env!("INSPECTOR_READER_HOST"),
      port: System.fetch_env!("INSPECTOR_READER_PORT") |> String.to_integer(),
      username: System.fetch_env!("INSPECTOR_READER_USERNAME"),
      password: System.fetch_env!("INSPECTOR_READER_PASSWORD"),
      database: System.fetch_env!("INSPECTOR_READER_DATABASE"),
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

  def enable_follow do
    Application.put_env(:flowkit_live, :follow, true)
    Application.put_env(:flowkit_live, :pubsub, FlowkitLive.TestPubSub)
    Application.put_env(:flowkit_live, :follow_server, FlowkitLive.Follow)
    :ok
  end

  def follow_opts(db, opts \\ []) do
    Keyword.merge(
      [
        name: FlowkitLive.Follow,
        reader: db,
        pubsub: FlowkitLive.TestPubSub,
        interval_ms: 700
      ],
      opts
    )
  end

  def start_follow(db, opts \\ []) do
    enable_follow()
    FlowkitLive.Follow.start_link(follow_opts(db, opts))
  end

  defp review_flow do
    %{
      "id" => "review-flow",
      "version" => 1,
      "initialStage" => "draft",
      "input" => %{"request" => "#{@canary}_DEFINITION_INPUT"},
      "inputTemplate" => %{"body" => "#{@canary}_DEFINITION_TEMPLATE"},
      "secret" => "#{@canary}_DEFINITION_SECRET",
      "tracks" => %{
        "visibility" => %{"initial" => "private", "values" => ["private", "public"]}
      },
      "actions" => %{
        "escalate" => %{
          "kind" => "system",
          "to" => "review",
          "notify" => %{
            "template" => "#{@canary}_DEFINITION_NOTIFY",
            "channels" => ["email"]
          }
        }
      },
      "stages" => %{
        "draft" => %{
          "pendingRole" => "author",
          "entry" => [
            %{"kind" => "system", "ref" => "prepareDraft"},
            %{"kind" => "ai", "ref" => "reviewDraft", "gate" => "human"},
            %{"kind" => "orchestrate", "ref" => "fanOut", "gate" => "human"}
          ],
          "actions" => %{
            "revise" => %{"kind" => "human", "to" => "draft"},
            "submit" => %{
              "kind" => "human",
              "to" => "review",
              "policy" => "human",
              "pendingRole" => "reviewer",
              "guards" => ["hasContent"],
              "tracks" => %{"visibility" => "private"},
              "notify" => %{
                "template" => "#{@canary}_DEFINITION_ACTION_NOTIFY",
                "channels" => ["email"]
              }
            }
          }
        },
        "review" => %{
          "pendingRole" => "reviewer",
          "sla" => %{
            "after" => "72h",
            "escalate" => %{"action" => "escalate", "notify" => "supervisor"}
          },
          "actions" => %{
            "approve" => %{"kind" => "human", "to" => "done"}
          }
        },
        "done" => %{"final" => true},
        "archived" => %{"entry" => []}
      }
    }
  end

  defp portable_approval do
    "../../../../test/conformance/fixtures/portable-approval.json"
    |> Path.expand(__DIR__)
    |> File.read!()
    |> Jason.decode!()
  end

  defp kernel_review_v2 do
    %{
      "id" => "kernel-review",
      "version" => 2,
      "initialStage" => "draft",
      "stages" => %{
        "draft" => %{
          "actions" => %{
            "submit" => %{"kind" => "human", "to" => "review"},
            "revise" => %{"kind" => "human", "to" => "draft"}
          }
        },
        "review" => %{
          "actions" => %{
            "approve" => %{"kind" => "human", "to" => "done"},
            "return" => %{"kind" => "human", "to" => "draft"}
          }
        },
        "done" => %{"final" => true},
        "v2-only" => %{"entry" => []}
      }
    }
  end
end

defmodule FlowkitLive.TestErrorHTML do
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

defmodule FlowkitLive.TestLayout do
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
  .button:focus-visible, a:focus-visible, button:focus-visible {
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
  .status__dot {
    width: 0.65rem;
    height: 0.65rem;
    border-radius: 999px;
    background: var(--accent);
  }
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
  .controls {
    max-width: 48rem;
    margin: 0 auto;
    padding: clamp(1rem, 3vw, 2.5rem);
  }
  .controls form { margin: 1rem 0; }
  .controls button {
    border: 1px solid var(--border);
    border-radius: 10px;
    background: var(--panel);
    color: var(--text);
    font: inherit;
    padding: 0.6rem 1rem;
    cursor: pointer;
  }
  .controls button:hover { border-color: var(--accent); }
  .controls dl { display: grid; grid-template-columns: max-content 1fr; gap: 0.4rem 1rem; }
  .controls dt { color: var(--muted); }
  .controls dd { margin: 0; font-weight: 650; }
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

defmodule FlowkitLive.TestPageController do
  @moduledoc false

  use Phoenix.Controller, formats: [:html]

  @bootstrap_script """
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

  def index(conn, _params) do
    csrf_token = Plug.CSRFProtection.get_csrf_token()

    html = """
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content="#{csrf_token}" />
        <title>FlowKit Inspector test host</title>
        <script defer src="/inspector-assets/phoenix.min.js"></script>
        <script defer src="/inspector-assets/phoenix_live_view.min.js"></script>
        #{@bootstrap_script}
      </head>
      <body>
        <main>
          <h1>FlowKit Inspector</h1>
          <p>Local browser client bootstrap.</p>
          <nav aria-label="Test host navigation">
            <p><a href="/flowkit">Open the mounted /flowkit route</a></p>
            <p><a href="/test-controls">Open local test login and revoke controls</a></p>
          </nav>
        </main>
      </body>
    </html>
    """

    conn
    |> put_resp_content_type("text/html")
    |> send_resp(200, html)
  end
end

defmodule FlowkitLive.TestForbiddenController do
  @moduledoc false

  use Phoenix.Controller, formats: [:html]

  def index(conn, _params) do
    conn
    |> put_resp_content_type("text/html")
    |> send_resp(403, "<!DOCTYPE html><html><body><h1>Forbidden</h1></body></html>")
  end
end

defmodule FlowkitLive.TestControlsController do
  @moduledoc false

  use Phoenix.Controller, formats: [:html]

  @actor "reader"

  def index(conn, _params) do
    token = Plug.CSRFProtection.get_csrf_token()

    html = """
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content="#{escape(token)}" />
        <title>FlowKit Inspector test controls</title>
        <style>
          body { font-family: system-ui, sans-serif; margin: 0; background: #f4f6f8; color: #17202a; }
          main { max-width: 44rem; margin: 0 auto; padding: 2rem 1rem; }
          .panel { background: #fff; border: 1px solid #d6dde5; border-radius: 12px; padding: 1.25rem; }
          form { margin: 1rem 0; }
          button { font: inherit; padding: 0.6rem 1rem; border-radius: 10px; border: 1px solid #0f6b5c; background: #0f6b5c; color: #fff; cursor: pointer; }
          button.secondary { background: #fff; color: #17202a; border-color: #d6dde5; }
          dl { display: grid; grid-template-columns: max-content 1fr; gap: 0.35rem 1rem; }
          dt { color: #586574; }
          dd { margin: 0; font-weight: 650; }
          :focus-visible { outline: 3px solid #0f6b5c; outline-offset: 3px; }
        </style>
      </head>
      <body>
        <main class="controls">
          <h1>FlowKit Inspector test controls</h1>
          <p>Loopback test-only login and revocation controls. Not a production authentication endpoint.</p>
          <section class="panel" aria-labelledby="status-heading">
            <h2 id="status-heading">Observable state</h2>
            <dl>
              <dt>Read count</dt><dd id="read-count">#{FlowkitLive.TestPolicy.read_count()}</dd>
              <dt>Reader grant</dt><dd id="reader-grant">#{FlowkitLive.TestPolicy.granted?(@actor)}</dd>
            </dl>
          </section>
          <form method="post" action="/test/login">
            <input type="hidden" name="_csrf_token" value="#{escape(token)}" />
            <button id="test-login" type="submit">Login as local test reader</button>
          </form>
          <form method="post" action="/test/revoke">
            <input type="hidden" name="_csrf_token" value="#{escape(token)}" />
            <button id="test-revoke" class="secondary" type="submit">Revoke local test reader</button>
          </form>
          <p><a href="/flowkit">Open /flowkit</a> &middot; <a href="/test/status">JSON status</a> &middot; <a href="/">Host home</a></p>
          <script>
            window.setInterval(async () => {
              try {
                const response = await fetch("/test/status");
                if (!response.ok) return;
                const status = await response.json();
                document.getElementById("read-count").textContent = String(status.read_count);
                document.getElementById("reader-grant").textContent = String(status.granted);
              } catch (_error) {}
            }, 500);
          </script>
        </main>
      </body>
    </html>
    """

    conn
    |> put_resp_content_type("text/html")
    |> send_resp(200, html)
  end

  def login(conn, _params) do
    FlowkitLive.TestPolicy.grant(@actor, self())
    conn |> Plug.Conn.put_session("actor", @actor) |> redirect(to: "/flowkit")
  end

  def revoke(conn, _params) do
    FlowkitLive.TestPolicy.revoke(@actor)
    redirect(conn, to: "/test-controls")
  end

  def status(conn, _params) do
    body =
      Jason.encode!(%{
        read_count: FlowkitLive.TestPolicy.read_count(),
        granted: FlowkitLive.TestPolicy.granted?(@actor)
      })

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, body)
  end

  defp escape(value) do
    value
    |> Phoenix.HTML.html_escape()
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
  end
end

defmodule FlowkitLive.TestPolicy do
  @moduledoc false

  use Agent

  @namespace "alpha"

  def start_link(_opts \\ []) do
    Agent.start_link(fn -> %{grants: %{}, probe: nil, read_count: 0} end, name: __MODULE__)
  end

  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  def grant(actor, pid) when is_binary(actor) and is_pid(pid) do
    Agent.update(__MODULE__, fn state ->
      %{state | grants: Map.put(state.grants, actor, @namespace), probe: pid}
    end)
  end

  def revoke(actor) when is_binary(actor) do
    Agent.update(__MODULE__, fn state ->
      %{state | grants: Map.delete(state.grants, actor)}
    end)
  end

  def reset do
    Agent.update(__MODULE__, fn _state -> %{grants: %{}, probe: nil, read_count: 0} end)
  end

  def granted?(actor) when is_binary(actor) do
    Agent.get(__MODULE__, &Map.has_key?(&1.grants, actor))
  end

  def record_read do
    Agent.update(__MODULE__, fn state -> %{state | read_count: state.read_count + 1} end)
  end

  def read_count do
    Agent.get(__MODULE__, & &1.read_count)
  end

  def authorize(%{"actor" => actor}) when is_binary(actor) do
    if Agent.get(__MODULE__, &Map.has_key?(&1.grants, actor)) do
      {:ok, @namespace}
    else
      :denied
    end
  end

  def authorize(_session), do: :denied

  def read(namespace) do
    record_read()

    case Agent.get(__MODULE__, & &1.probe) do
      pid when is_pid(pid) -> send(pid, {:read, namespace})
      _ -> :ok
    end

    []
  end
end

defmodule FlowkitLive.TestRouter do
  @moduledoc false

  use Phoenix.Router

  import Phoenix.LiveView.Router, only: [live: 3]
  import FlowkitLive.Router, only: [flowkit_live: 1]

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :put_root_layout, html: {FlowkitLive.TestLayout, :app}
  end

  scope "/" do
    pipe_through :browser

    get "/", FlowkitLive.TestPageController, :index
    get "/forbidden", FlowkitLive.TestForbiddenController, :index
    get "/test-controls", FlowkitLive.TestControlsController, :index
    post "/test/login", FlowkitLive.TestControlsController, :login
    post "/test/revoke", FlowkitLive.TestControlsController, :revoke
    get "/test/status", FlowkitLive.TestControlsController, :status
    flowkit_live("/flowkit")
    flowkit_live("/ops/inspector")
  end
end

defmodule FlowkitLive.TestAssetFallback do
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

defmodule FlowkitLive.TestEndpoint do
  @moduledoc false

  use Phoenix.Endpoint, otp_app: :flowkit_live

  @session_options [
    store: :cookie,
    key: "_flowkit_live_test_session",
    signing_salt: "flowkit-live-test-session-salt"
  ]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug Plug.Session, @session_options
  plug Plug.Static, at: "/inspector-assets", from: :phoenix, only: ~w(phoenix.min.js)

  plug Plug.Static,
    at: "/inspector-assets",
    from: :phoenix_live_view,
    only: ~w(phoenix_live_view.min.js)

  plug FlowkitLive.TestAssetFallback
  plug FlowkitLive.TestRouter
end
