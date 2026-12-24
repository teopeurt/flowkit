defmodule FlowkitLive.Inspector do
  @moduledoc """
  Routed FlowKit Inspector LiveView.

  Every read is authorized by a host-supplied server policy. The browser can
  never select a namespace; only the opaque session actor is retained. The host
  also owns the read-only PostgreSQL connection used for bounded run summaries.
  Only allowlisted scalar row fields are assigned and rendered.
  """

  use Phoenix.LiveView

  alias FlowkitLive.Access
  alias FlowkitLive.Reader

  @forbidden "/forbidden"
  @page_limit 50

  @impl true
  def mount(_params, session, socket) do
    identity = session_identity(session)
    socket = initial_assigns(socket, identity)

    case authorize(socket, identity, nil) do
      {:ok, socket} -> {:ok, socket}
      {:denied, socket} -> {:ok, redirect(socket, to: @forbidden)}
    end
  end

  @impl true
  def handle_params(params, uri, socket) do
    socket = assign(socket, base_path: base_path(uri))

    case authorize(socket, retained_identity(socket), selector(params)) do
      {:ok, socket} -> {:noreply, socket}
      {:denied, socket} -> {:noreply, redirect(socket, to: @forbidden)}
    end
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    selector = selector_from_assign(socket)

    case authorize(socket, retained_identity(socket), selector) do
      {:ok, socket} -> {:noreply, socket}
      {:denied, socket} -> {:noreply, redirect(socket, to: @forbidden)}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <main id="flowkit-inspector" class="inspector">
      <header class="inspector__header">
        <div>
          <p class="inspector__eyebrow">FlowKit</p>
          <h1>FlowKit Inspector</h1>
          <p class="inspector__subtitle">
            Read-only run summary for your authorized namespace.
          </p>
        </div>
        <button
          id="refresh"
          type="button"
          class="button"
          phx-click="refresh"
          aria-label="Refresh run summary"
        >
          Refresh
        </button>
      </header>

      <p :if={@error == :unavailable} id="run-unavailable" role="alert" class="notice">
        Run data is currently unavailable. No cached data is shown. Use Refresh to retry.
      </p>

      <p :if={@error == :not_found} id="run-unavailable" role="alert" class="notice">
        Run not found in your authorized scope.
      </p>

      <section :if={@row} id="run-detail" class="panel" aria-labelledby="run-detail-heading">
        <div class="panel__header">
          <h2 id="run-detail-heading">Selected run</h2>
          <a class="link" href={@base_path}>Back to runs</a>
        </div>
        <p id="run-status" role="status" class="status">
          <span class="status__dot" aria-hidden="true"></span>{@row.status}
        </p>
        <dl class="facts">
          <div class="facts__row">
            <dt>Run</dt>
            <dd id="run-id">{@row.id}</dd>
          </div>
          <div class="facts__row">
            <dt>Revision</dt>
            <dd>{@row.revision}</dd>
          </div>
          <div class="facts__row">
            <dt>Updated</dt>
            <dd>{format_time(@row.updated_at)}</dd>
          </div>
        </dl>
      </section>

      <section :if={@rows} id="run-list" class="panel" aria-labelledby="runs-heading">
        <div class="panel__header">
          <h2 id="runs-heading">Runs</h2>
          <p class="panel__meta">{length(@rows)} in scope</p>
        </div>
        <p :if={@rows == []} id="run-empty" role="status" class="empty">
          No runs in your authorized namespace.
        </p>
        <ul :if={@rows != []} class="run-list">
          <li :for={row <- @rows} id={"run-#{row.id}"} class="run-list__item">
            <a class="run-link" href={run_href(@base_path, row.id)}>{row.id}</a>
            <span class="run-meta">
              {row.status} &middot; revision {row.revision} &middot; {format_time(row.updated_at)}
            </span>
          </li>
        </ul>
      </section>
    </main>
    """
  end

  defp initial_assigns(socket, identity) do
    assign(socket,
      actor: Map.get(identity, "actor"),
      data: nil,
      rows: nil,
      row: nil,
      error: nil,
      selected_run: nil,
      base_path: "/"
    )
  end

  defp authorize(socket, identity, selector) do
    policy = Application.get_env(:flowkit_live, :policy)

    case Access.scope(policy, identity) do
      {:ok, namespace} ->
        {:ok, load(socket, namespace, selector)}

      :denied ->
        {:denied, clear(socket)}
    end
  end

  defp clear(socket) do
    assign(socket,
      data: nil,
      rows: nil,
      row: nil,
      error: nil,
      selected_run: nil,
      base_path: "/"
    )
  end

  defp load(socket, namespace, selector) do
    case reader_conn() do
      {:ok, conn} -> load_reader(socket, conn, namespace, selector)
      :error -> load_legacy(socket, namespace, selector)
    end
  end

  defp load_reader(socket, _conn, _namespace, :invalid_run) do
    assign(socket,
      data: nil,
      rows: nil,
      row: nil,
      error: :unavailable,
      selected_run: :invalid_run
    )
  end

  defp load_reader(socket, conn, namespace, {:run, run_id}) do
    observe_read()

    case safe_reader(fn -> Reader.detail(conn, namespace, run_id) end) do
      {:ok, returned} ->
        case safe_row(returned) do
          nil ->
            unavailable_detail(socket, run_id)

          row ->
            assign(socket,
              data: :ok,
              rows: nil,
              row: row,
              error: nil,
              selected_run: run_id
            )
        end

      :not_found ->
        assign(socket,
          data: nil,
          rows: nil,
          row: nil,
          error: :not_found,
          selected_run: run_id
        )

      _failure ->
        unavailable_detail(socket, run_id)
    end
  end

  defp load_reader(socket, conn, namespace, nil) do
    observe_read()

    case safe_reader(fn -> Reader.page(conn, namespace, nil, nil, @page_limit) end) do
      {:ok, returned_rows, _cursor} when is_list(returned_rows) ->
        rows =
          returned_rows
          |> Enum.map(&safe_row/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq_by(& &1.id)

        assign(socket,
          data: :ok,
          rows: rows,
          row: nil,
          error: nil,
          selected_run: nil
        )

      _failure ->
        assign(socket,
          data: nil,
          rows: nil,
          row: nil,
          error: :unavailable,
          selected_run: nil
        )
    end
  end

  defp unavailable_detail(socket, run_id) do
    assign(socket,
      data: nil,
      rows: nil,
      row: nil,
      error: :unavailable,
      selected_run: run_id
    )
  end

  defp load_legacy(socket, namespace, selector) do
    result = call_legacy_read(namespace)
    selected = selected_from_selector(selector)

    case result do
      :ok ->
        assign(socket,
          data: :ok,
          rows: nil,
          row: nil,
          error: nil,
          selected_run: selected
        )

      :error ->
        assign(socket,
          data: nil,
          rows: nil,
          row: nil,
          error: :unavailable,
          selected_run: selected
        )
    end
  end

  defp call_legacy_read(namespace) do
    case Application.get_env(:flowkit_live, :read) do
      read when is_function(read, 1) ->
        try do
          _result = read.(namespace)
          :ok
        rescue
          _ -> :error
        catch
          _kind, _reason -> :error
        end

      _ ->
        :error
    end
  end

  defp safe_reader(fun) do
    try do
      fun.()
    rescue
      _ -> {:error, :unavailable}
    catch
      _kind, _reason -> {:error, :unavailable}
    end
  end

  defp observe_read do
    case Application.get_env(:flowkit_live, :read_observer) do
      observer when is_function(observer, 0) ->
        try do
          observer.()
        rescue
          _ -> :ok
        catch
          _kind, _reason -> :ok
        end

      _ ->
        :ok
    end
  end

  defp reader_conn do
    case Application.get_env(:flowkit_live, :reader) do
      conn when is_pid(conn) -> {:ok, conn}
      _ -> :error
    end
  end

  defp safe_row(%{
         id: id,
         status: status,
         revision: revision,
         updated_at: updated_at
       })
       when is_binary(id) and is_binary(status) and is_integer(revision) and
              is_integer(updated_at) do
    %{id: id, status: status, revision: revision, updated_at: updated_at}
  end

  defp safe_row(_), do: nil

  defp selector(%{"run" => run_id}) when is_binary(run_id) and byte_size(run_id) > 0 do
    {:run, run_id}
  end

  defp selector(%{"run" => _}), do: :invalid_run
  defp selector(_), do: nil

  defp selector_from_assign(socket) do
    case Map.get(socket.assigns, :selected_run) do
      :invalid_run -> :invalid_run
      run_id when is_binary(run_id) and byte_size(run_id) > 0 -> {:run, run_id}
      _ -> nil
    end
  end

  defp selected_from_selector({:run, run_id}), do: run_id
  defp selected_from_selector(:invalid_run), do: :invalid_run
  defp selected_from_selector(_), do: nil

  defp run_href(base_path, run_id) do
    base_path <> "?run=" <> URI.encode_www_form(run_id)
  end

  defp base_path(uri) when is_binary(uri) do
    case URI.parse(uri) do
      %URI{path: path} when is_binary(path) ->
        if safe_local_path?(path), do: path, else: "/"

      _ ->
        "/"
    end
  rescue
    _ -> "/"
  end

  defp base_path(_), do: "/"

  defp safe_local_path?(path) when is_binary(path) do
    byte_size(path) in 1..2048 and String.valid?(path) and
      String.starts_with?(path, "/") and not String.starts_with?(path, "//") and
      not String.contains?(path, "\\") and
      not Regex.match?(~r/[\x00-\x20\x7f]/, path)
  end

  defp format_time(updated_at) when is_integer(updated_at) do
    case DateTime.from_unix(updated_at, :millisecond) do
      {:ok, datetime} -> Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S UTC")
      _ -> "Unavailable"
    end
  end

  defp format_time(_), do: "Unavailable"

  defp session_identity(%{"actor" => actor}) when is_binary(actor), do: %{"actor" => actor}
  defp session_identity(_session), do: %{}

  defp retained_identity(socket) do
    session_identity(%{"actor" => socket.assigns.actor})
  end
end
