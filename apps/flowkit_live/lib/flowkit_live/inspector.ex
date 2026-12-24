defmodule FlowkitLive.Inspector do
  @moduledoc """
  Routed FlowKit Inspector LiveView.

  Every read is authorized by a host-supplied server policy. The browser can
  never select a namespace; only the opaque session actor is retained. The host
  also owns the read-only PostgreSQL connection used for bounded run summaries
  and pinned run definitions. Only allowlisted scalar and projected fields are
  assigned and rendered.
  """

  use Phoenix.LiveView

  alias FlowkitLive.Access
  alias FlowkitLive.Definitions
  alias FlowkitLive.Follow
  alias FlowkitLive.Reader

  @forbidden "/forbidden"
  @page_limit 50
  @statuses ["Running", "Waiting", "Completed", "Failed", "Cancelled"]
  @terminal_statuses ["Completed", "Failed", "Cancelled"]
  @max_limit 50
  @max_bigint 9_223_372_036_854_775_807
  @content_assigns [
    :page,
    :data,
    :rows,
    :row,
    :error,
    :selected_run,
    :selected_view,
    :selected_definition,
    :selected_status,
    :selected_cursor,
    :selected_limit,
    :next_cursor,
    :base_path,
    :definitions,
    :definition_detail,
    :definition_error,
    :overlay_detail,
    :overlay_error,
    :trace_detail,
    :trace_error,
    :diagnostics_detail,
    :diagnostics_error
  ]

  @inspector_css """
  .inspector__nav {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 0.75rem 1rem;
    margin-bottom: 0.75rem;
  }
  .inspector__nav .link {
    white-space: nowrap;
  }
  .inspector .filters {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 0.5rem 0.6rem;
    margin: 0 0 1rem;
    padding: 0;
  }
  .inspector .filters .filter {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    flex: 0 0 auto;
    width: auto;
    max-width: 100%;
    margin: 0;
    padding: 0.4rem 0.85rem;
    line-height: 1.2;
    border: 1px solid var(--border);
    border-radius: 999px;
    background: transparent;
    color: var(--text);
    text-decoration: none;
    overflow-wrap: anywhere;
    word-break: break-word;
  }
  .inspector .filters .filter--active {
    border-color: var(--accent);
    background: var(--accent);
    color: #ffffff;
    font-weight: 700;
  }
  .inspector .run-list {
    gap: 0.65rem;
  }
  .inspector .run-list__item {
    display: grid;
    grid-template-columns: minmax(6rem, 12rem) minmax(0, 1fr) minmax(0, 16rem);
    gap: 0.35rem 1rem;
    align-items: start;
    justify-content: initial;
  }
  .inspector .run-list__item .run-link {
    grid-column: 1;
    min-width: 0;
    overflow-wrap: anywhere;
    word-break: break-word;
  }
  .inspector .run-list__item .run-meta {
    grid-column: 2;
    min-width: 0;
    overflow-wrap: anywhere;
    word-break: break-word;
  }
  .inspector .run-list__item .run-wait {
    grid-column: 3;
    min-width: 0;
    overflow-wrap: anywhere;
    word-break: break-word;
  }
  .inspector .run-wait {
    color: var(--muted);
    font-size: 0.9rem;
  }
  .inspector .paging {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 0.5rem 1rem;
    margin-top: 1rem;
  }
  .inspector .definition-meta,
  .inspector .definition-list__item,
  .inspector .facts dd,
  .inspector .stage__name,
  .inspector .workflow-stage__name,
  .inspector .steps,
  .inspector .transitions,
  .inspector .visits,
  .inspector .panel__meta,
  .inspector h3 {
    overflow-wrap: anywhere;
    word-break: break-word;
  }
  .inspector .trace-table {
    display: table;
    width: 100%;
    max-width: 100%;
    table-layout: fixed;
    border-collapse: collapse;
    margin-top: 0.5rem;
  }
  .inspector .trace-table th,
  .inspector .trace-table td {
    text-align: left;
    vertical-align: top;
    min-width: 0;
    padding: 0.4rem 0.5rem;
    border-top: 1px solid var(--border);
    overflow-wrap: anywhere;
    word-break: break-word;
  }
  .inspector .trace-table th {
    color: var(--muted);
    font-weight: 650;
  }
  .inspector .trace-table th:first-child,
  .inspector .trace-table td:first-child {
    width: 4rem;
  }
  .inspector .diagnostics-table {
    display: table;
    width: 100%;
    max-width: 100%;
    table-layout: fixed;
    border-collapse: collapse;
    margin-top: 0.5rem;
  }
  .inspector .diagnostics-table th,
  .inspector .diagnostics-table td {
    text-align: left;
    vertical-align: top;
    min-width: 0;
    padding: 0.4rem 0.5rem;
    border-top: 1px solid var(--border);
    overflow-wrap: anywhere;
    word-break: break-word;
  }
  .inspector .diagnostics-table th {
    color: var(--muted);
    font-weight: 650;
  }
  @media (max-width: 640px) {
    .inspector .filters .filter {
      flex: 0 1 auto;
    }
    .inspector .run-list__item {
      grid-template-columns: minmax(0, 1fr);
      gap: 0.3rem;
    }
    .inspector .run-list__item .run-link,
    .inspector .run-list__item .run-meta,
    .inspector .run-list__item .run-wait {
      grid-column: 1;
    }
    .inspector .trace-table th,
    .inspector .trace-table td {
      padding: 0.35rem 0.25rem;
    }
  }
  """

  @impl true
  def mount(_params, session, socket) do
    identity = session_identity(session)
    socket = initial_assigns(socket, identity)
    page = Map.get(socket.assigns, :page, :index)
    selector = if page == :definitions, do: :definitions_mount, else: nil

    case authorize(socket, identity, selector) do
      {:ok, socket} -> {:ok, socket}
      {:denied, socket} -> {:ok, redirect(socket, to: @forbidden)}
    end
  end

  @impl true
  def handle_params(params, uri, socket) do
    page = page_from_action(Map.get(socket.assigns, :live_action, :index))
    socket = assign(socket, base_path: base_path(uri, page), page: page)

    case authorize(socket, retained_identity(socket), selector(params, page)) do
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

  def handle_event("pause", _params, socket) do
    {:noreply, pause_follow(socket)}
  end

  def handle_event("resume", _params, socket) do
    case resume_follow(socket) do
      {:ok, socket} -> {:noreply, socket}
      {:denied, socket} -> {:noreply, redirect(socket, to: @forbidden)}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:flowkit_follow, payload}, socket) do
    case payload do
      %{
        namespace: namespace,
        run_id: run_id,
        revision: revision,
        status: status,
        lease_signature: signature
      } ->
        if follow_payload_valid?(namespace, run_id, revision, status, signature) do
          {:noreply, route_follow_payload(socket, namespace, run_id, payload)}
        else
          {:noreply, socket}
        end

      _other ->
        {:noreply, socket}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp follow_payload_valid?(namespace, run_id, revision, status, signature) do
    valid_follow_text?(namespace) and valid_follow_text?(run_id) and
      is_integer(revision) and revision >= 0 and
      valid_follow_text?(status) and valid_follow_text?(signature)
  end

  defp valid_follow_text?(value) when is_binary(value) do
    byte_size(value) in 1..255 and String.valid?(value) and
      :binary.match(value, <<0>>) == :nomatch
  end

  defp valid_follow_text?(_value), do: false

  defp route_follow_payload(socket, namespace, run_id, payload) do
    follow = Map.get(socket.assigns, :follow)

    cond do
      follow == nil ->
        socket

      follow.namespace != namespace or follow.run_id != run_id ->
        socket

      Map.get(socket.assigns, :follow_paused, false) ->
        socket

      Map.get(socket.assigns, :follow_terminal, false) ->
        socket

      true ->
        handle_follow_message(socket, follow, payload)
    end
  end

  @impl true
  def terminate(_reason, socket) do
    _ = stop_follow(socket)
    :ok
  end

  @impl true
  def render(assigns) do
    ~H"""
    <main id="flowkit-inspector" class="inspector">
      {inspector_css()}
      <header class="inspector__header">
        <div>
          <p class="inspector__eyebrow">FlowKit</p>
          <h1>FlowKit Inspector</h1>
          <p class="inspector__subtitle">
            Read-only projections of your authorized runs and definitions.
          </p>
        </div>
        <div>
          <nav aria-label="Inspector navigation" class="inspector__nav">
            <a class="link" href={@base_path}>Runs</a>
            <a class="link" href={definitions_href(@base_path)}>Definitions</a>
          </nav>
          <button
            id="refresh"
            type="button"
            class="button"
            phx-click="refresh"
            aria-label="Refresh inspector"
          >
            Refresh
          </button>
        </div>
      </header>

      <div :if={@follow != nil and not @follow_terminal} id="follow-controls" class="panel__meta">
        <button
          :if={not @follow_paused and not @follow_unavailable}
          id="follow-pause"
          type="button"
          class="button"
          phx-click="pause"
          aria-label="Pause live follow"
        >
          Pause follow
        </button>
        <button
          :if={@follow_paused or @follow_unavailable}
          id="follow-resume"
          type="button"
          class="button"
          phx-click="resume"
          aria-label="Resume live follow"
        >
          Resume follow
        </button>
      </div>

      <p
        :if={@page == :index and @overlay_error == :unavailable}
        id="overlay-unavailable"
        role="alert"
        class="notice"
      >
        Run definition data is currently unavailable. No cached data is shown. Use Refresh to retry.
      </p>

      <p
        :if={@page == :index and @overlay_error == :not_found}
        id="overlay-not-found"
        role="alert"
        class="notice"
      >
        Run not found in your authorized scope.
      </p>

      <p
        :if={@page == :index and @overlay_error == :invalid_view}
        id="overlay-invalid-view"
        role="status"
        class="notice"
      >
        Run view is not available. Choose a statechart, workflow, trace, or diagnostics view.
      </p>

      <p
        :if={@page == :index and @diagnostics_error != nil}
        id="diagnostics-unavailable"
        role="alert"
        class="notice"
      >
        {diagnostics_error_message(@diagnostics_error)}
      </p>

      <p
        :if={@page == :index and @trace_error != nil}
        id="trace-unavailable"
        role="alert"
        class="notice"
      >
        {trace_error_message(@trace_error)}
      </p>

      <p
        :if={
          @page == :index and @overlay_error == nil and @overlay_detail == nil and
            @error == :unavailable
        }
        id="run-unavailable"
        role="alert"
        class="notice"
      >
        Run data is currently unavailable. No cached data is shown. Use Refresh to retry.
      </p>

      <p
        :if={
          @page == :index and @overlay_error == nil and @overlay_detail == nil and
            @error == :not_found
        }
        id="run-unavailable"
        role="alert"
        class="notice"
      >
        Run not found in your authorized scope.
      </p>

      <p
        :if={@stale}
        id="follow-stale"
        role="alert"
        class="notice"
      >
        Live follow reload failed — showing stale data as of {format_datetime(@last_loaded_at)} (last attempt {format_datetime(@stale_at)}).
      </p>

      <p
        :if={@follow_paused}
        id="follow-paused"
        role="status"
        class="notice"
      >
        Paused — showing data as of {format_datetime(@last_loaded_at)}.
      </p>

      <p
        :if={@follow_unavailable}
        id="follow-unavailable"
        role="status"
        class="notice"
      >
        Live follow is unavailable — showing data as of {format_datetime(@last_loaded_at)}. Use Resume to retry.
      </p>

      <p
        :if={@follow_terminal}
        id="follow-terminal"
        role="status"
        class="notice"
      >
        Run finished — follow stopped.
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
        <p class="panel__meta">
          <a class="link" href={overlay_href(@base_path, @row.id, "statechart")}>
            Statechart overlay
          </a>
          &middot;
          <a class="link" href={overlay_href(@base_path, @row.id, "workflow")}>
            Workflow overlay
          </a>
          &middot;
          <a class="link" href={overlay_href(@base_path, @row.id, "trace")}>
            Trace view
          </a>
          &middot;
          <a class="link" href={overlay_href(@base_path, @row.id, "diagnostics")}>
            Diagnostics view
          </a>
        </p>
      </section>

      <section :if={@rows} id="run-list" class="panel" aria-labelledby="runs-heading">
        <div class="panel__header">
          <h2 id="runs-heading">Runs</h2>
          <p class="panel__meta">{length(@rows)} in scope</p>
        </div>
        <nav id="run-filters" aria-label="Filter runs by status" class="filters">
          <a
            id="filter-all"
            class={filter_class(@selected_status, nil)}
            aria-current={filter_current(@selected_status, nil)}
            href={list_href(@base_path, nil, nil, @selected_limit)}
          >
            All
          </a>
          <a
            id="filter-running"
            class={filter_class(@selected_status, "Running")}
            aria-current={filter_current(@selected_status, "Running")}
            href={list_href(@base_path, "Running", nil, @selected_limit)}
          >
            Running
          </a>
          <a
            id="filter-waiting"
            class={filter_class(@selected_status, "Waiting")}
            aria-current={filter_current(@selected_status, "Waiting")}
            href={list_href(@base_path, "Waiting", nil, @selected_limit)}
          >
            Waiting
          </a>
          <a
            id="filter-completed"
            class={filter_class(@selected_status, "Completed")}
            aria-current={filter_current(@selected_status, "Completed")}
            href={list_href(@base_path, "Completed", nil, @selected_limit)}
          >
            Completed
          </a>
          <a
            id="filter-failed"
            class={filter_class(@selected_status, "Failed")}
            aria-current={filter_current(@selected_status, "Failed")}
            href={list_href(@base_path, "Failed", nil, @selected_limit)}
          >
            Failed
          </a>
          <a
            id="filter-cancelled"
            class={filter_class(@selected_status, "Cancelled")}
            aria-current={filter_current(@selected_status, "Cancelled")}
            href={list_href(@base_path, "Cancelled", nil, @selected_limit)}
          >
            Cancelled
          </a>
        </nav>
        <p :if={@rows == []} id="run-empty" role="status" class="empty">
          No runs in your authorized namespace.
        </p>
        <ul :if={@rows != []} class="run-list">
          <li :for={row <- @rows} id={"run-#{row.id}"} class="run-list__item">
            <a class="run-link" href={run_href(@base_path, row.id)}>{row.id}</a>
            <span class="run-meta">
              {row.status} &middot; stage {row.stage || "—"} &middot; revision {row.revision} &middot; {format_time(row.updated_at)}
            </span>
            <span
              :if={wait_summary(row) != nil}
              id={"run-wait-#{row.id}"}
              class="run-wait"
            >
              {wait_summary(row)}
            </span>
          </li>
        </ul>
        <nav
          :if={@next_cursor != nil or @selected_cursor != nil}
          id="run-paging"
          aria-label="Run list pages"
          class="paging"
        >
          <a
            :if={@next_cursor != nil}
            id="next-page"
            class="link"
            href={list_href(@base_path, @selected_status, @next_cursor, @selected_limit)}
          >
            Next page
          </a>
          <a
            id="page-reset"
            class="link"
            href={list_href(@base_path, @selected_status, nil, @selected_limit)}
          >
            Page one
          </a>
        </nav>
      </section>

      <section
        :if={@page == :definitions and is_list(@definitions) and is_nil(@definition_error)}
        id="definitions-list"
        class="panel"
        aria-labelledby="definitions-heading"
      >
        <div class="panel__header">
          <h2 id="definitions-heading">Definitions</h2>
          <p class="panel__meta">{length(@definitions)} available</p>
        </div>
        <p :if={@definitions == []} id="definitions-empty" role="status" class="empty">
          No definitions are configured.
        </p>
        <ul :if={@definitions != []} class="definition-list">
          <li
            :for={entry <- @definitions}
            id={"definition-" <> entry.key}
            class="definition-list__item"
          >
            <a class="run-link" href={definition_href(@base_path, entry.key)}>{entry.label}</a>
            <span class="definition-meta">
              key {entry.key} &middot; id {entry.definition_id || "—"} &middot; version {entry.version || "—"} &middot; format {entry.format || "—"}
            </span>
          </li>
        </ul>
      </section>

      <section
        :if={@page == :definitions and @definition_error}
        id="definition-unavailable"
        class="panel"
        aria-live="polite"
      >
        <p :if={@definition_error == :not_found} role="status" class="notice">
          Definition not available.
        </p>
        <p :if={@definition_error == :invalid_view} role="status" class="notice">
          Definition not available for the requested view.
        </p>
      </section>

      <section
        :if={@definition_detail}
        id="definition-detail"
        class="panel"
        aria-labelledby="definition-heading"
      >
        <div class="panel__header">
          <h2 id="definition-heading">{@definition_detail.label}</h2>
          <a class="link" href={definitions_href(@base_path)}>Back to definitions</a>
        </div>
        <dl class="facts">
          <div class="facts__row">
            <dt>Key</dt>
            <dd id="definition-key">{@definition_detail.key}</dd>
          </div>
          <div class="facts__row">
            <dt>Label</dt>
            <dd>{@definition_detail.label}</dd>
          </div>
          <div class="facts__row">
            <dt>Definition</dt>
            <dd id="definition-id">{@definition_detail.definition_id || "—"}</dd>
          </div>
          <div class="facts__row">
            <dt>Version</dt>
            <dd id="definition-version">{@definition_detail.version || "—"}</dd>
          </div>
          <div class="facts__row">
            <dt>Format</dt>
            <dd id="definition-format">{@definition_detail.format || "—"}</dd>
          </div>
        </dl>
        <p class="panel__meta">
          Payloads, inputs, secrets and notification bodies are never shown.
        </p>

        <section
          id="definition-statechart"
          class="panel"
          aria-labelledby="statechart-heading"
        >
          <h3 id="statechart-heading">Statechart</h3>
          <p
            :if={@definition_detail.statechart_unsupported}
            id="statechart-unsupported"
            role="status"
            class="notice"
          >
            Statechart is not available for this definition format.
          </p>
          <.statechart_panel
            :if={@definition_detail.statechart}
            model={@definition_detail.statechart}
            marks={no_marks()}
          />
        </section>

        <section
          id="definition-workflow"
          class="panel"
          aria-labelledby="workflow-heading"
        >
          <h3 id="workflow-heading">Workflow</h3>
          <p
            :if={@definition_detail.workflow_unsupported}
            id="workflow-unsupported"
            role="status"
            class="notice"
          >
            Workflow is not available for this definition format.
          </p>
          <.workflow_panel
            :if={@definition_detail.workflow}
            model={@definition_detail.workflow}
            marks={no_marks()}
          />
        </section>
      </section>

      <section
        :if={@overlay_detail}
        id="run-overlay"
        class="panel"
        aria-labelledby="overlay-heading"
      >
        <div class="panel__header">
          <h2 id="overlay-heading">Run overlay</h2>
          <a class="link" href={run_href(@base_path, @overlay_detail.run_id)}>Back to run</a>
        </div>
        <dl class="facts">
          <div class="facts__row">
            <dt>Run</dt>
            <dd id="overlay-run-id">{@overlay_detail.run_id}</dd>
          </div>
          <div class="facts__row">
            <dt>Definition</dt>
            <dd id="overlay-definition-id">{@overlay_detail.pin.definition_id}</dd>
          </div>
          <div class="facts__row">
            <dt>Workflow</dt>
            <dd id="overlay-workflow-id">{@overlay_detail.pin.workflow_id}</dd>
          </div>
          <div class="facts__row">
            <dt>Version</dt>
            <dd id="overlay-version">{@overlay_detail.pin.version}</dd>
          </div>
          <div class="facts__row">
            <dt>Definition hash</dt>
            <dd id="overlay-definition-hash">{@overlay_detail.pin.definition_hash}</dd>
          </div>
          <div class="facts__row">
            <dt>Stage</dt>
            <dd id="overlay-stage">{@overlay_detail.stage || "—"}</dd>
          </div>
          <div class="facts__row">
            <dt>Entry epoch</dt>
            <dd id="overlay-entry-epoch">{format_epoch(@overlay_detail.entry_epoch)}</dd>
          </div>
        </dl>
        <p class="panel__meta">
          <a class="link" href={overlay_href(@base_path, @overlay_detail.run_id, "statechart")}>
            Statechart view
          </a>
          &middot;
          <a class="link" href={overlay_href(@base_path, @overlay_detail.run_id, "workflow")}>
            Workflow view
          </a>
        </p>

        <section id="overlay-visits-section" aria-labelledby="overlay-visits-heading">
          <h3 id="overlay-visits-heading">Visited stages</h3>
          <p :if={@overlay_detail.visits == []} class="empty">
            No recorded stage transitions.
          </p>
          <ol :if={@overlay_detail.visits != []} id="overlay-visits" class="visits">
            <li :for={visit <- @overlay_detail.visits}>{visit.seq}: {visit.stage}</li>
          </ol>
        </section>

        <section
          :if={@overlay_detail.view == "statechart"}
          id="overlay-statechart"
          class="panel"
          aria-labelledby="overlay-statechart-heading"
        >
          <h3 id="overlay-statechart-heading">Statechart</h3>
          <p
            :if={@overlay_detail.unsupported}
            id="overlay-statechart-unsupported"
            role="status"
            class="notice"
          >
            Statechart is not available for this definition format.
          </p>
          <.statechart_panel
            :if={@overlay_detail.model}
            model={@overlay_detail.model}
            marks={@overlay_detail.marks}
          />
        </section>

        <section
          :if={@overlay_detail.view == "workflow"}
          id="overlay-workflow"
          class="panel"
          aria-labelledby="overlay-workflow-heading"
        >
          <h3 id="overlay-workflow-heading">Workflow</h3>
          <p
            :if={@overlay_detail.unsupported}
            id="overlay-workflow-unsupported"
            role="status"
            class="notice"
          >
            Workflow is not available for this definition format.
          </p>
          <.workflow_panel
            :if={@overlay_detail.model}
            model={@overlay_detail.model}
            marks={@overlay_detail.marks}
          />
        </section>
      </section>

      <section
        :if={@trace_detail}
        id="run-trace"
        class="panel"
        aria-labelledby="trace-heading"
      >
        <div class="panel__header">
          <h2 id="trace-heading">Run trace</h2>
          <a class="link" href={run_href(@base_path, @trace_detail.run_id)}>Back to run</a>
        </div>
        <p class="panel__meta">
          Durable history and interpreter transitions are separate sequences and are never merged.
        </p>
        <dl class="facts">
          <div class="facts__row">
            <dt>Run</dt>
            <dd id="trace-run-id">{@trace_detail.run_id}</dd>
          </div>
          <div class="facts__row">
            <dt>Definition</dt>
            <dd id="trace-definition-id">{@trace_detail.pin.definition_id}</dd>
          </div>
          <div class="facts__row">
            <dt>Workflow</dt>
            <dd id="trace-workflow-id">{@trace_detail.pin.workflow_id}</dd>
          </div>
          <div class="facts__row">
            <dt>Version</dt>
            <dd id="trace-version">{@trace_detail.pin.version}</dd>
          </div>
          <div class="facts__row">
            <dt>Definition hash</dt>
            <dd id="trace-definition-hash">{@trace_detail.pin.definition_hash}</dd>
          </div>
          <div class="facts__row">
            <dt>Stage</dt>
            <dd id="trace-stage">{@trace_detail.stage || "—"}</dd>
          </div>
          <div class="facts__row">
            <dt>Entry epoch</dt>
            <dd id="trace-entry-epoch">{format_epoch(@trace_detail.entry_epoch)}</dd>
          </div>
        </dl>
        <p id="trace-note" class="panel__meta">
          Trace note: durations and retry attempts are shown only when recorded and are not recorded for this run.
        </p>

        <section id="trace-history" aria-labelledby="trace-history-heading">
          <h3 id="trace-history-heading">Durable history (history sequence)</h3>
          <p :if={@trace_detail.trace.history_truncated?} id="trace-history-truncated" role="status" class="notice">
            Durable history was truncated to the latest 200 entries.
          </p>
          <p
            :if={@trace_detail.trace.history == []}
            id="trace-history-empty"
            role="status"
            class="empty"
          >
            No durable history recorded.
          </p>
          <table
            :if={@trace_detail.trace.history != []}
            id="trace-history-table"
            class="trace-table"
          >
            <thead>
              <tr>
                <th scope="col">seq</th>
                <th scope="col">Recorded at (UTC)</th>
                <th scope="col">kind</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={entry <- @trace_detail.trace.history} id={"history-#{entry.seq}"}>
                <td>{entry.seq}</td>
                <td>{format_trace_time(entry.at)}</td>
                <td>{entry.kind}</td>
              </tr>
            </tbody>
          </table>
        </section>

        <section id="trace-kernel" aria-labelledby="trace-kernel-heading">
          <h3 id="trace-kernel-heading">Interpreter transitions (kernel event order)</h3>
          <p :if={@trace_detail.trace.kernel_truncated?} id="trace-kernel-truncated" role="status" class="notice">
            Interpreter transitions were truncated to the latest 200 entries.
          </p>
          <p
            :if={@trace_detail.trace.kernel_events == []}
            id="trace-kernel-empty"
            role="status"
            class="empty"
          >
            No interpreter transitions recorded.
          </p>
          <table
            :if={@trace_detail.trace.kernel_events != []}
            id="trace-kernel-table"
            class="trace-table"
          >
            <thead>
              <tr>
                <th scope="col">seq</th>
                <th scope="col">action</th>
                <th scope="col">from → to</th>
                <th scope="col">status</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={event <- @trace_detail.trace.kernel_events} id={"kernel-event-#{event.seq}"}>
                <td>{event.seq}</td>
                <td>{event.action || "—"}</td>
                <td>{trace_transition(event)}</td>
                <td>{event.status || "—"}</td>
              </tr>
            </tbody>
          </table>
        </section>
      </section>

      <section
        :if={@diagnostics_detail}
        id="run-diagnostics"
        class="panel"
        aria-labelledby="diagnostics-heading"
      >
        <div class="panel__header">
          <h2 id="diagnostics-heading">Run diagnostics</h2>
          <a class="link" href={run_href(@base_path, @diagnostics_detail.run_id)}>Back to run</a>
        </div>
        <p id="diagnostics-lease-note" class="panel__meta">
          Lease expiry is recorded metadata only; worker health is not observed. Lease tokens, owners, inputs and payloads are never shown.
        </p>
        <dl class="facts">
          <div class="facts__row">
            <dt>Run</dt>
            <dd id="diagnostics-run-id">{@diagnostics_detail.run_id}</dd>
          </div>
          <div class="facts__row">
            <dt>Definition</dt>
            <dd id="diagnostics-definition-id">{@diagnostics_detail.pin.definition_id}</dd>
          </div>
          <div class="facts__row">
            <dt>Workflow</dt>
            <dd id="diagnostics-workflow-id">{@diagnostics_detail.pin.workflow_id}</dd>
          </div>
          <div class="facts__row">
            <dt>Version</dt>
            <dd id="diagnostics-version">{@diagnostics_detail.pin.version}</dd>
          </div>
          <div class="facts__row">
            <dt>Definition hash</dt>
            <dd id="diagnostics-definition-hash">{@diagnostics_detail.pin.definition_hash}</dd>
          </div>
          <div class="facts__row">
            <dt>Stage</dt>
            <dd id="diagnostics-stage">{@diagnostics_detail.stage || "—"}</dd>
          </div>
          <div class="facts__row">
            <dt>Entry epoch</dt>
            <dd id="diagnostics-entry-epoch">{format_epoch(@diagnostics_detail.entry_epoch)}</dd>
          </div>
        </dl>

        <section id="diagnostics-tasks" aria-labelledby="diagnostics-tasks-heading">
          <h3 id="diagnostics-tasks-heading">Tasks</h3>
          <p
            :if={@diagnostics_detail.diagnostics.tasks_truncated?}
            id="diagnostics-tasks-truncated"
            role="status"
            class="notice"
          >
            Tasks were truncated to the first 200 entries.
          </p>
          <p
            :if={@diagnostics_detail.diagnostics.tasks == []}
            id="diagnostics-tasks-empty"
            role="status"
            class="empty"
          >
            No tasks recorded.
          </p>
          <table
            :if={@diagnostics_detail.diagnostics.tasks != []}
            id="diagnostics-tasks-table"
            class="diagnostics-table"
          >
            <thead>
              <tr>
                <th scope="col">Occurrence</th>
                <th scope="col">Attempt</th>
                <th scope="col">Queue</th>
                <th scope="col">Handler</th>
                <th scope="col">Available at (UTC)</th>
                <th scope="col">Lease expires (UTC)</th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={{task, index} <- Enum.with_index(@diagnostics_detail.diagnostics.tasks)}
                id={"diagnostics-task-#{index}"}
              >
                <td>{task.occurrence_id}</td>
                <td>{task.attempt}</td>
                <td>{task.queue}</td>
                <td>{task.handler}</td>
                <td>{format_trace_time(task.available_at)}</td>
                <td>{format_lease_expires(task.lease_expires_at)}</td>
              </tr>
            </tbody>
          </table>
        </section>

        <section id="diagnostics-plans" aria-labelledby="diagnostics-plans-heading">
          <h3 id="diagnostics-plans-heading">Branch plans</h3>
          <p
            :if={@diagnostics_detail.diagnostics.plans_truncated?}
            id="diagnostics-plans-truncated"
            role="status"
            class="notice"
          >
            Branch plans were truncated to the first 200 entries.
          </p>
          <p
            :if={@diagnostics_detail.diagnostics.plans == []}
            id="diagnostics-plans-empty"
            role="status"
            class="empty"
          >
            No branch plans recorded.
          </p>
          <table
            :if={@diagnostics_detail.diagnostics.plans != []}
            id="diagnostics-plans-table"
            class="diagnostics-table"
          >
            <thead>
              <tr>
                <th scope="col">Entry epoch</th>
                <th scope="col">Step</th>
                <th scope="col">Phase</th>
                <th scope="col">Join key</th>
                <th scope="col">Revision</th>
                <th scope="col">Created at (UTC)</th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={{plan, index} <- Enum.with_index(@diagnostics_detail.diagnostics.plans)}
                id={"diagnostics-plan-#{index}"}
              >
                <td>{plan.entry_epoch}</td>
                <td>{plan.step}</td>
                <td>{plan.phase}</td>
                <td>{plan.join_key}</td>
                <td>{plan.revision}</td>
                <td>{format_trace_time(plan.created_at)}</td>
              </tr>
            </tbody>
          </table>
        </section>

        <section id="diagnostics-branches" aria-labelledby="diagnostics-branches-heading">
          <h3 id="diagnostics-branches-heading">Branches</h3>
          <p
            :if={@diagnostics_detail.diagnostics.branches_truncated?}
            id="diagnostics-branches-truncated"
            role="status"
            class="notice"
          >
            Branches were truncated to the first 200 entries.
          </p>
          <p
            :if={@diagnostics_detail.diagnostics.branches == []}
            id="diagnostics-branches-empty"
            role="status"
            class="empty"
          >
            No branches recorded.
          </p>
          <table
            :if={@diagnostics_detail.diagnostics.branches != []}
            id="diagnostics-branches-table"
            class="diagnostics-table"
          >
            <thead>
              <tr>
                <th scope="col">Entry epoch</th>
                <th scope="col">Step</th>
                <th scope="col">Phase</th>
                <th scope="col">Revision</th>
                <th scope="col">Branch id</th>
                <th scope="col">Task id</th>
                <th scope="col">Position</th>
                <th scope="col">Queue</th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={{branch, index} <- Enum.with_index(@diagnostics_detail.diagnostics.branches)}
                id={"diagnostics-branch-#{index}"}
              >
                <td>{branch.entry_epoch}</td>
                <td>{branch.step}</td>
                <td>{branch.phase}</td>
                <td>{branch.revision}</td>
                <td>{branch.branch_id}</td>
                <td>{branch.task_id}</td>
                <td>{branch.position}</td>
                <td>{branch.queue || "—"}</td>
              </tr>
            </tbody>
          </table>
        </section>

        <section id="diagnostics-joins" aria-labelledby="diagnostics-joins-heading">
          <h3 id="diagnostics-joins-heading">Joins</h3>
          <p
            :if={@diagnostics_detail.diagnostics.joins_truncated?}
            id="diagnostics-joins-truncated"
            role="status"
            class="notice"
          >
            Joins were truncated to the first 200 entries.
          </p>
          <p
            :if={@diagnostics_detail.diagnostics.joins == []}
            id="diagnostics-joins-empty"
            role="status"
            class="empty"
          >
            No joins recorded.
          </p>
          <table
            :if={@diagnostics_detail.diagnostics.joins != []}
            id="diagnostics-joins-table"
            class="diagnostics-table"
          >
            <thead>
              <tr>
                <th scope="col">Entry epoch</th>
                <th scope="col">Step</th>
                <th scope="col">Phase</th>
                <th scope="col">Join key</th>
                <th scope="col">Plan revision</th>
                <th scope="col">Revision</th>
                <th scope="col">Created at (UTC)</th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={{join, index} <- Enum.with_index(@diagnostics_detail.diagnostics.joins)}
                id={"diagnostics-join-#{index}"}
              >
                <td>{join.entry_epoch}</td>
                <td>{join.step}</td>
                <td>{join.phase}</td>
                <td>{join.join_key}</td>
                <td>{join.plan_revision}</td>
                <td>{join.revision}</td>
                <td>{format_trace_time(join.created_at)}</td>
              </tr>
            </tbody>
          </table>
        </section>

        <section id="diagnostics-operations" aria-labelledby="diagnostics-operations-heading">
          <h3 id="diagnostics-operations-heading">Operations</h3>
          <p class="panel__meta">
            Operations count: <span id="diagnostics-operations-count">{@diagnostics_detail.diagnostics.operations_count}</span>
          </p>
        </section>
      </section>
    </main>
    """
  end

  def action_item(assigns) do
    ~H"""
    <li class="action">
      <span class="action__label">{transition_label(@action)}</span>
      <dl class="action__facts">
        <div :if={@action.kind}><dt>Kind</dt><dd>{@action.kind}</dd></div>
        <div :if={@action.status}><dt>Status</dt><dd>{@action.status}</dd></div>
        <div :if={@action.policy}><dt>Policy</dt><dd>{@action.policy}</dd></div>
        <div :if={@action.pending_role}>
          <dt>Pending role</dt>
          <dd>{@action.pending_role}</dd>
        </div>
        <div :if={@action.guards != []}>
          <dt>Guards</dt>
          <dd>{Enum.join(@action.guards, ", ")}</dd>
        </div>
        <div :if={map_size(@action.tracks) > 0}>
          <dt>Tracks</dt>
          <dd>{tracks_label(@action.tracks)}</dd>
        </div>
      </dl>
    </li>
    """
  end

  def statechart_panel(assigns) do
    ~H"""
    <div class="statechart">
      <ol class="statechart__stages">
        <li
          :for={stage <- @model.stages}
          id={"stage-" <> stage.id}
          class={stage_class(stage, @marks)}
          data-stage={stage.id}
          data-initial={to_string(stage.initial?)}
          data-final={to_string(stage.final?)}
          data-current={to_string(current_stage?(stage.id, @marks))}
          data-visited={to_string(visited_stage?(stage.id, @marks))}
          aria-current={aria_current(stage.id, @marks)}
        >
          <h4 class="stage__name">
            {stage.id}
            <span :if={stage.initial?} class="badge badge--initial">Initial</span>
            <span :if={stage.final?} class="badge badge--final">Final</span>
          </h4>
          <dl class="stage__facts">
            <div :if={stage.pending_role}>
              <dt>Pending role</dt>
              <dd>{stage.pending_role}</dd>
            </div>
            <div :if={stage.steady?}><dt>Steady</dt><dd>yes</dd></div>
            <div :if={stage.entry != []}>
              <dt>Entry</dt>
              <dd>
                <ul class="steps">
                  <li :for={step <- stage.entry}>{entry_label(step)}</li>
                </ul>
              </dd>
            </div>
            <div :if={stage.sla}>
              <dt>SLA</dt>
              <dd>{sla_label(stage.sla)}</dd>
            </div>
          </dl>
          <h5>Transitions</h5>
          <p :if={stage.actions == []} class="empty">No transitions.</p>
          <ul :if={stage.actions != []} class="transitions">
            <.action_item :for={action <- stage.actions} action={action} />
          </ul>
        </li>
      </ol>
      <section
        :if={@model.global_actions != []}
        class="statechart__global"
        aria-label="Global actions"
      >
        <h4>Global actions</h4>
        <ul class="transitions">
          <.action_item :for={action <- @model.global_actions} action={action} />
        </ul>
      </section>
      <section :if={@model.tracks != []} class="statechart__tracks" aria-label="Tracks">
        <h4>Tracks</h4>
        <dl class="facts">
          <div :for={track <- @model.tracks}>
            <dt>{track.name}</dt>
            <dd>
              initial {track.initial || "—"} &middot; values {Enum.join(track.values, ", ")}
            </dd>
          </div>
        </dl>
      </section>
      <.statechart_graph model={@model} marks={@marks} />
    </div>
    """
  end

  def workflow_panel(assigns) do
    ~H"""
    <div class="workflow">
      <ol class="workflow__stages">
        <li
          :for={stage <- @model.stages}
          id={"workflow-stage-" <> stage.id}
          class={workflow_stage_class(stage, @marks)}
          data-stage={stage.id}
          data-initial={to_string(stage.initial?)}
          data-terminal={to_string(stage.terminal?)}
          data-current={to_string(current_stage?(stage.id, @marks))}
          data-visited={to_string(visited_stage?(stage.id, @marks))}
          aria-current={aria_current(stage.id, @marks)}
        >
          <h4 class="workflow-stage__name">
            {stage.id}
            <span :if={stage.initial?} class="badge badge--initial">Initial</span>
            <span :if={stage.terminal?} class="badge badge--final">Terminal</span>
          </h4>
          <p :if={stage.steps == []} class="empty">No steps.</p>
          <ol :if={stage.steps != []} class="workflow__steps steps">
            <li :for={step <- stage.steps}>{workflow_step_label(step)}</li>
          </ol>
          <dl class="stage__facts">
            <div :if={stage.sla}>
              <dt>SLA</dt>
              <dd>{sla_label(stage.sla)}</dd>
            </div>
            <div :if={stage.actions != []}>
              <dt>Actions</dt>
              <dd>
                <ul class="transitions">
                  <.action_item :for={action <- stage.actions} action={action} />
                </ul>
              </dd>
            </div>
          </dl>
        </li>
      </ol>
      <section
        :if={@model.global_actions != []}
        class="workflow__global"
        aria-label="Global actions"
      >
        <h4>Global actions</h4>
        <ul class="transitions">
          <.action_item :for={action <- @model.global_actions} action={action} />
        </ul>
      </section>
      <section :if={@model.tracks != []} class="workflow__tracks" aria-label="Tracks">
        <h4>Tracks</h4>
        <dl class="facts">
          <div :for={track <- @model.tracks}>
            <dt>{track.name}</dt>
            <dd>
              initial {track.initial || "—"} &middot; values {Enum.join(track.values, ", ")}
            </dd>
          </div>
        </dl>
      </section>
    </div>
    """
  end

  def statechart_graph(assigns) do
    stages = assigns.model.stages
    edges = graph_edges(stages)

    assigns =
      assigns
      |> assign(:stages, stages)
      |> assign(:edges, edges)
      |> assign(:graph_width, max(length(stages), 1) * 170 + 40)
      |> assign(:graph_height, 150)

    ~H"""
    <svg
      class="statechart-graph"
      viewBox={"0 0 #{@graph_width} #{@graph_height}"}
      role="img"
      aria-labelledby="statechart-graph-title"
      xmlns="http://www.w3.org/2000/svg"
    >
      <title id="statechart-graph-title">Statechart stages and transitions</title>
      <defs>
        <marker
          id="statechart-arrow"
          markerWidth="6"
          markerHeight="6"
          refX="5"
          refY="3"
          orient="auto"
        >
          <path d="M0,0 L6,3 L0,6 Z" class="statechart-graph__arrow" />
        </marker>
      </defs>
      <g :for={{stage, index} <- Enum.with_index(@stages)}>
        <rect
          x={node_left(index)}
          y="30"
          width="140"
          height="44"
          rx="8"
          class="statechart-graph__node"
          data-initial={to_string(stage.initial?)}
          data-final={to_string(stage.final?)}
          data-current={to_string(current_stage?(stage.id, @marks))}
          data-visited={to_string(visited_stage?(stage.id, @marks))}
        />
        <text x={node_center(index)} y="57" text-anchor="middle" class="statechart-graph__label">
          {stage.id}
        </text>
      </g>
      <g :for={edge <- @edges}>
        <path
          d={edge_path(edge)}
          class="statechart-graph__edge"
          marker-end="url(#statechart-arrow)"
        />
        <text
          x={edge_label_x(edge)}
          y={edge_label_y(edge)}
          text-anchor="middle"
          class="statechart-graph__edge-label"
        >
          {edge.label}
        </text>
      </g>
    </svg>
    """
  end

  defp initial_assigns(socket, identity) do
    assign(socket,
      actor: Map.get(identity, "actor"),
      page: page_from_action(Map.get(socket.assigns, :live_action, :index)),
      data: nil,
      rows: nil,
      row: nil,
      error: nil,
      selected_run: nil,
      selected_view: nil,
      selected_definition: nil,
      selected_status: nil,
      selected_cursor: nil,
      selected_limit: @page_limit,
      next_cursor: nil,
      base_path: "/",
      definitions: nil,
      definition_detail: nil,
      definition_error: nil,
      overlay_detail: nil,
      overlay_error: nil,
      trace_detail: nil,
      trace_error: nil,
      diagnostics_detail: nil,
      diagnostics_error: nil,
      follow: nil,
      follow_subscribed: false,
      follow_paused: false,
      follow_terminal: false,
      follow_unavailable: false,
      follow_seen: nil,
      stale: false,
      stale_at: nil,
      last_loaded_at: nil
    )
  end

  defp page_from_action(:definitions), do: :definitions
  defp page_from_action(_action), do: :index

  defp authorize(socket, identity, selector) do
    policy = Application.get_env(:flowkit_live, :policy)

    case Access.scope(policy, identity) do
      {:ok, namespace} ->
        socket =
          socket
          |> load(namespace, selector)
          |> mark_loaded(selector)
          |> configure_follow(namespace, selector)

        {:ok, socket}

      :denied ->
        {:denied, clear(socket)}
    end
  end

  defp clear(socket) do
    socket
    |> stop_follow()
    |> reset_content()
    |> assign(
      base_path: "/",
      follow: nil,
      follow_subscribed: false,
      follow_paused: false,
      follow_terminal: false,
      follow_unavailable: false,
      follow_seen: nil,
      stale: false,
      stale_at: nil,
      last_loaded_at: nil
    )
  end

  defp reset_content(socket) do
    assign(socket,
      page: :index,
      data: nil,
      rows: nil,
      row: nil,
      error: nil,
      selected_run: nil,
      selected_view: nil,
      selected_definition: nil,
      selected_status: nil,
      selected_cursor: nil,
      selected_limit: @page_limit,
      next_cursor: nil,
      definitions: nil,
      definition_detail: nil,
      definition_error: nil,
      overlay_detail: nil,
      overlay_error: nil,
      trace_detail: nil,
      trace_error: nil,
      diagnostics_detail: nil,
      diagnostics_error: nil
    )
  end

  defp mark_loaded(socket, selector) do
    if run_view_selector?(selector) and run_page_loaded?(socket.assigns, selector) do
      socket
      |> assign(stale: false, stale_at: nil, last_loaded_at: DateTime.utc_now())
      |> remember_detail_baseline(selector)
    else
      socket
    end
  end

  defp remember_detail_baseline(socket, {:run, _run_id}) do
    row = Map.get(socket.assigns, :row)
    seen = Map.get(socket.assigns, :follow_seen)
    lease_signature = if is_map(seen), do: Map.get(seen, :lease_signature), else: nil

    if is_map(row) and is_binary(Map.get(row, :id)) and is_binary(Map.get(row, :status)) and
         is_integer(Map.get(row, :revision)) do
      assign(socket,
        follow_seen: %{
          revision: row.revision,
          status: row.status,
          lease_signature: lease_signature
        }
      )
    else
      socket
    end
  end

  defp remember_detail_baseline(socket, _selector), do: socket

  defp run_view_selector?({:run, run_id}) when is_binary(run_id), do: true
  defp run_view_selector?({:overlay, run_id, _view}) when is_binary(run_id), do: true
  defp run_view_selector?({:trace, run_id}) when is_binary(run_id), do: true
  defp run_view_selector?({:diagnostics, run_id}) when is_binary(run_id), do: true
  defp run_view_selector?(_selector), do: false

  defp run_page_loaded?(assigns, {:run, _run_id}),
    do: assigns[:row] != nil and assigns[:error] == nil

  defp run_page_loaded?(assigns, {:overlay, _run_id, _view}) do
    assigns[:overlay_detail] != nil and assigns[:overlay_error] == nil
  end

  defp run_page_loaded?(assigns, {:trace, _run_id}) do
    assigns[:trace_detail] != nil and assigns[:trace_error] == nil
  end

  defp run_page_loaded?(assigns, {:diagnostics, _run_id}) do
    assigns[:diagnostics_detail] != nil and assigns[:diagnostics_error] == nil
  end

  defp run_page_loaded?(_assigns, _selector), do: false

  defp configure_follow(socket, namespace, selector) do
    case follow_run_id(selector) do
      nil ->
        deactivate_follow(socket)

      run_id ->
        case follow_settings() do
          nil -> deactivate_follow(socket)
          settings -> activate_follow(socket, namespace, run_id, settings)
        end
    end
  end

  defp follow_run_id({:run, run_id}) when is_binary(run_id), do: run_id
  defp follow_run_id({:overlay, run_id, _view}) when is_binary(run_id), do: run_id
  defp follow_run_id({:trace, run_id}) when is_binary(run_id), do: run_id
  defp follow_run_id({:diagnostics, run_id}) when is_binary(run_id), do: run_id
  defp follow_run_id(_selector), do: nil

  defp deactivate_follow(socket) do
    socket
    |> stop_follow()
    |> assign(
      follow: nil,
      follow_subscribed: false,
      follow_paused: false,
      follow_terminal: false,
      follow_unavailable: false,
      follow_seen: nil,
      stale: false,
      stale_at: nil,
      last_loaded_at: nil
    )
  end

  defp activate_follow(socket, namespace, run_id, settings) do
    previous = Map.get(socket.assigns, :follow)

    same_run? =
      previous != nil and Map.get(previous, :namespace) == namespace and
        Map.get(previous, :run_id) == run_id

    socket = if same_run?, do: socket, else: reset_follow_for_run(socket)

    follow = %{
      namespace: namespace,
      run_id: run_id,
      topic: Follow.topic(namespace, run_id),
      server: settings.server,
      pubsub: settings.pubsub
    }

    socket = assign(socket, follow: follow)

    if Map.get(socket.assigns, :follow_paused, false) or
         Map.get(socket.assigns, :follow_terminal, false) do
      stop_follow(socket)
    else
      case ensure_follow_active(socket) do
        {:ok, socket} -> assign(socket, follow_unavailable: false)
        {:error, socket} -> stop_follow(socket) |> assign(follow_unavailable: true)
      end
    end
  end

  defp reset_follow_for_run(socket) do
    socket
    |> stop_follow()
    |> assign(
      follow_paused: false,
      follow_terminal: false,
      follow_unavailable: false,
      follow_seen: nil,
      stale: false,
      stale_at: nil
    )
  end

  defp follow_settings do
    case Application.get_env(:flowkit_live, :follow) do
      true -> build_follow_settings([])
      opts when is_list(opts) -> build_follow_settings(opts)
      opts when is_map(opts) -> build_follow_settings(Map.to_list(opts))
      _other -> nil
    end
  end

  defp build_follow_settings(opts) do
    pubsub =
      Keyword.get(opts, :pubsub) ||
        Application.get_env(:flowkit_live, :pubsub, FlowkitLive.TestPubSub)

    server =
      Keyword.get(opts, :server) ||
        Application.get_env(:flowkit_live, :follow_server, FlowkitLive.Follow)

    %{pubsub: pubsub, server: server}
  end

  defp follow_runtime_alive?(follow) do
    process_alive?(follow.server) and process_alive?(follow.pubsub)
  end

  defp process_alive?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp process_alive?(name) when is_atom(name), do: Process.whereis(name) != nil
  defp process_alive?(_other), do: false

  defp ensure_follow_active(socket) do
    follow = Map.get(socket.assigns, :follow)

    cond do
      follow == nil ->
        {:ok, socket}

      not follow_runtime_alive?(follow) ->
        {:error, socket}

      not Phoenix.LiveView.connected?(socket) ->
        {:ok, socket}

      Map.get(socket.assigns, :follow_subscribed, false) ->
        {:ok, socket}

      true ->
        activate_follow_subscription(socket, follow)
    end
  end

  defp activate_follow_subscription(socket, follow) do
    case safe_pubsub_subscribe(follow.pubsub, follow.topic) do
      :ok ->
        case safe_follow_watch(follow.server, follow.namespace, follow.run_id, self()) do
          :ok ->
            {:ok, assign(socket, follow_subscribed: true)}

          _error ->
            _ = safe_pubsub_unsubscribe(follow.pubsub, follow.topic)
            {:error, socket}
        end

      _error ->
        {:error, socket}
    end
  end

  defp stop_follow(socket) do
    case Map.get(socket.assigns, :follow) do
      nil ->
        socket

      follow ->
        if Map.get(socket.assigns, :follow_subscribed, false) do
          _ = safe_pubsub_unsubscribe(follow.pubsub, follow.topic)
          _ = safe_follow_unwatch(follow.server, follow.namespace, follow.run_id, self())
        end

        assign(socket, follow_subscribed: false)
    end
  end

  defp safe_pubsub_subscribe(pubsub, topic) do
    case Phoenix.PubSub.subscribe(pubsub, topic) do
      :ok -> :ok
      _other -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _kind, _reason -> {:error, :unavailable}
  end

  defp safe_pubsub_unsubscribe(pubsub, topic) do
    Phoenix.PubSub.unsubscribe(pubsub, topic)
  rescue
    _ -> :error
  catch
    _kind, _reason -> :error
  end

  defp safe_follow_watch(server, namespace, run_id, watcher_pid) do
    case Follow.watch(server, namespace, run_id, watcher_pid) do
      :ok -> :ok
      _other -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _kind, _reason -> {:error, :unavailable}
  end

  defp safe_follow_unwatch(server, namespace, run_id, watcher_pid) do
    Follow.unwatch(server, namespace, run_id, watcher_pid)
  rescue
    _ -> {:error, :unavailable}
  catch
    _kind, _reason -> {:error, :unavailable}
  end

  defp pause_follow(socket) do
    follow = Map.get(socket.assigns, :follow)
    paused? = Map.get(socket.assigns, :follow_paused, false)
    terminal? = Map.get(socket.assigns, :follow_terminal, false)

    if follow == nil or paused? or terminal? do
      socket
    else
      loaded_at = Map.get(socket.assigns, :last_loaded_at) || DateTime.utc_now()

      socket
      |> stop_follow()
      |> assign(
        follow_paused: true,
        follow_unavailable: false,
        last_loaded_at: loaded_at
      )
    end
  end

  defp resume_follow(socket) do
    follow = Map.get(socket.assigns, :follow)
    paused? = Map.get(socket.assigns, :follow_paused, false)
    unavailable? = Map.get(socket.assigns, :follow_unavailable, false)
    terminal? = Map.get(socket.assigns, :follow_terminal, false)

    if follow == nil or (not paused? and not unavailable?) or terminal? do
      {:ok, socket}
    else
      authorize_resume(socket, follow)
    end
  end

  defp authorize_resume(socket, follow) do
    policy = Application.get_env(:flowkit_live, :policy)

    case Access.scope(policy, retained_identity(socket)) do
      {:ok, namespace} -> resume_namespace(socket, namespace, follow)
      :denied -> {:denied, clear(socket)}
    end
  end

  defp resume_namespace(socket, namespace, follow) when namespace == follow.namespace do
    case ensure_follow_active(socket) do
      {:ok, socket} ->
        socket = assign(socket, follow_paused: false, follow_unavailable: false)
        {:ok, reload_for_follow(socket, namespace, Map.get(socket.assigns, :follow_seen))}

      {:error, socket} ->
        socket = assign(socket, follow_unavailable: true)
        {:ok, reload_for_follow(socket, namespace, Map.get(socket.assigns, :follow_seen))}
    end
  end

  defp resume_namespace(socket, _namespace, _follow), do: {:denied, clear(socket)}

  defp handle_follow_message(socket, follow, payload) do
    policy = Application.get_env(:flowkit_live, :policy)

    case Access.scope(policy, retained_identity(socket)) do
      {:ok, namespace} when namespace == follow.namespace ->
        process_follow_payload(socket, payload)

      {:ok, _other_namespace} ->
        redirect(clear(socket), to: @forbidden)

      :denied ->
        redirect(clear(socket), to: @forbidden)
    end
  end

  defp process_follow_payload(socket, payload) do
    follow = Map.get(socket.assigns, :follow)
    kind = page_kind(socket)
    seen = Map.get(socket.assigns, :follow_seen)

    new_seen = %{
      revision: payload.revision,
      status: payload.status,
      lease_signature: payload.lease_signature
    }

    changed_run? =
      seen == nil or seen.revision != new_seen.revision or seen.status != new_seen.status

    changed_lease? = seen == nil or seen.lease_signature != new_seen.lease_signature
    terminal? = new_seen.status in @terminal_statuses
    relevant? = terminal? or follow_relevant?(kind, changed_run?, changed_lease?)

    socket =
      if relevant? do
        reload_for_follow(socket, follow.namespace, new_seen)
      else
        assign(socket, follow_seen: new_seen)
      end

    if terminal? do
      socket
      |> stop_follow()
      |> assign(follow_terminal: true, follow_paused: false, follow_seen: new_seen)
    else
      socket
    end
  end

  defp page_kind(socket) do
    case {Map.get(socket.assigns, :selected_run), Map.get(socket.assigns, :selected_view)} do
      {run_id, nil} when is_binary(run_id) -> :detail
      {run_id, view} when is_binary(run_id) and view in ["statechart", "workflow"] -> :overlay
      {run_id, "trace"} when is_binary(run_id) -> :trace
      {run_id, "diagnostics"} when is_binary(run_id) -> :diagnostics
      _other -> :other
    end
  end

  defp follow_relevant?(:diagnostics, changed_run?, changed_lease?),
    do: changed_run? or changed_lease?

  defp follow_relevant?(:detail, changed_run?, _changed_lease?), do: changed_run?
  defp follow_relevant?(:overlay, changed_run?, _changed_lease?), do: changed_run?
  defp follow_relevant?(:trace, changed_run?, _changed_lease?), do: changed_run?
  defp follow_relevant?(_kind, changed_run?, _changed_lease?), do: changed_run?

  defp reload_for_follow(socket, namespace, new_seen) do
    snapshot = Map.take(socket.assigns, @content_assigns)
    selector = selector_from_assign(socket)
    kind = page_kind(socket)
    updated = load(socket, namespace, selector)

    case reload_outcome(updated.assigns, kind) do
      :ok ->
        assign(updated,
          stale: false,
          stale_at: nil,
          last_loaded_at: DateTime.utc_now(),
          follow_seen: new_seen
        )

      :not_found ->
        assign(updated, stale: false, stale_at: nil, follow_seen: new_seen)

      :unavailable ->
        updated
        |> assign(snapshot)
        |> assign(stale: true, stale_at: DateTime.utc_now(), follow_seen: new_seen)
    end
  end

  defp reload_outcome(assigns, :detail), do: page_outcome(assigns[:row], assigns[:error])

  defp reload_outcome(assigns, :overlay),
    do: page_outcome(assigns[:overlay_detail], assigns[:overlay_error])

  defp reload_outcome(assigns, :trace),
    do: page_outcome(assigns[:trace_detail], assigns[:trace_error])

  defp reload_outcome(assigns, :diagnostics),
    do: page_outcome(assigns[:diagnostics_detail], assigns[:diagnostics_error])

  defp reload_outcome(_assigns, _kind), do: :unavailable

  defp page_outcome(detail, nil) when detail != nil, do: :ok
  defp page_outcome(_detail, :not_found), do: :not_found
  defp page_outcome(_detail, _error), do: :unavailable

  defp load(socket, _namespace, :definitions_mount) do
    socket
    |> reset_content()
    |> assign(page: :definitions)
  end

  defp load(socket, _namespace, :definitions) do
    entries =
      Definitions.catalogue()
      |> Enum.map(&catalogue_summary/1)
      |> Enum.reject(&is_nil/1)

    socket
    |> reset_content()
    |> assign(page: :definitions, definitions: entries, definition_error: nil)
  end

  defp load(socket, _namespace, {:definition, key}) do
    case Definitions.fetch(key) do
      {:ok, entry} ->
        socket
        |> reset_content()
        |> assign(
          page: :definitions,
          selected_definition: key,
          definition_detail: definition_detail(entry),
          definition_error: nil
        )

      :error ->
        definition_unavailable(socket, key, :not_found)
    end
  end

  defp load(socket, _namespace, :definition_invalid) do
    definition_unavailable(socket, :invalid, :not_found)
  end

  defp load(socket, _namespace, :definition_invalid_view) do
    definition_unavailable(socket, :invalid, :invalid_view)
  end

  defp load(socket, _namespace, {:invalid_view, run_id}) do
    overlay_error(socket, run_id, :invalid, :invalid_view)
  end

  defp load(socket, namespace, {:overlay, run_id, view}) do
    case reader_conn() do
      {:ok, conn} -> load_reader(socket, conn, namespace, {:overlay, run_id, view})
      :error -> overlay_error(socket, run_id, view, :unavailable)
    end
  end

  defp load(socket, namespace, {:trace, run_id}) do
    case reader_conn() do
      {:ok, conn} -> load_reader(socket, conn, namespace, {:trace, run_id})
      :error -> trace_error(socket, run_id, :unavailable)
    end
  end

  defp load(socket, namespace, {:diagnostics, run_id}) do
    case reader_conn() do
      {:ok, conn} -> load_reader(socket, conn, namespace, {:diagnostics, run_id})
      :error -> diagnostics_error(socket, run_id, :unavailable)
    end
  end

  defp load(socket, namespace, selector) do
    case reader_conn() do
      {:ok, conn} -> load_reader(socket, conn, namespace, selector)
      :error -> load_legacy(socket, namespace, selector)
    end
  end

  defp definition_unavailable(socket, selected, error) do
    socket
    |> reset_content()
    |> assign(
      page: :definitions,
      selected_definition: selected,
      definition_error: error
    )
  end

  defp load_reader(socket, _conn, _namespace, :invalid_run) do
    socket
    |> reset_content()
    |> assign(
      data: nil,
      rows: nil,
      row: nil,
      error: :unavailable,
      selected_run: :invalid_run
    )
  end

  defp load_reader(socket, conn, namespace, {:overlay, run_id, view}) do
    observe_read()

    case safe_reader(fn -> Reader.definition(conn, namespace, run_id) end) do
      {:ok, result} ->
        assign_overlay(socket, run_id, view, result)

      :not_found ->
        overlay_error(socket, run_id, view, :not_found)

      _failure ->
        overlay_error(socket, run_id, view, :unavailable)
    end
  end

  defp load_reader(socket, conn, namespace, {:trace, run_id}) do
    observe_read()

    case safe_reader(fn -> Reader.definition(conn, namespace, run_id) end) do
      {:ok, result} ->
        case validate_overlay(result) do
          {:ok, pin, stage, entry_epoch, _visits, _definition} ->
            load_trace_reader(socket, conn, namespace, run_id, pin, stage, entry_epoch)

          :error ->
            trace_error(socket, run_id, :unavailable)
        end

      :not_found ->
        trace_error(socket, run_id, :not_found)

      _failure ->
        trace_error(socket, run_id, :unavailable)
    end
  end

  defp load_reader(socket, conn, namespace, {:diagnostics, run_id}) do
    observe_read()

    case safe_reader(fn -> Reader.definition(conn, namespace, run_id) end) do
      {:ok, result} ->
        case validate_overlay(result) do
          {:ok, pin, stage, entry_epoch, _visits, _definition} ->
            load_diagnostics_reader(socket, conn, namespace, run_id, pin, stage, entry_epoch)

          :error ->
            diagnostics_error(socket, run_id, :unavailable)
        end

      :not_found ->
        diagnostics_error(socket, run_id, :not_found)

      _failure ->
        diagnostics_error(socket, run_id, :unavailable)
    end
  end

  defp load_reader(socket, conn, namespace, {:run, run_id}) do
    observe_read()

    case safe_reader(fn -> Reader.detail(conn, namespace, run_id) end) do
      {:ok, returned} ->
        case safe_row(returned) do
          nil ->
            unavailable_detail(socket, run_id)

          row ->
            socket
            |> reset_content()
            |> assign(
              data: :ok,
              rows: nil,
              row: row,
              error: nil,
              selected_run: run_id
            )
        end

      :not_found ->
        socket
        |> reset_content()
        |> assign(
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
    load_reader(socket, conn, namespace, {:list, nil, nil, @page_limit})
  end

  defp load_reader(socket, conn, namespace, {:list, status, cursor, limit}) do
    observe_read()

    case safe_reader(fn -> Reader.overview(conn, namespace, status, cursor, limit) end) do
      {:ok, returned_rows, next_cursor} when is_list(returned_rows) ->
        rows =
          returned_rows
          |> Enum.map(&safe_overview_row/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq_by(& &1.id)

        socket
        |> reset_content()
        |> assign(
          data: :ok,
          rows: rows,
          row: nil,
          error: nil,
          selected_run: nil,
          selected_status: status,
          selected_cursor: cursor,
          selected_limit: limit,
          next_cursor: safe_next_cursor(next_cursor)
        )

      _failure ->
        socket
        |> reset_content()
        |> assign(
          data: nil,
          rows: nil,
          row: nil,
          error: :unavailable,
          selected_run: nil,
          selected_status: status,
          selected_cursor: cursor,
          selected_limit: limit,
          next_cursor: nil
        )
    end
  end

  defp load_trace_reader(socket, conn, namespace, run_id, pin, stage, entry_epoch) do
    observe_read()

    case safe_reader(fn -> Reader.trace(conn, namespace, run_id) end) do
      {:ok, trace} ->
        case validate_trace(trace) do
          {:ok, validated} ->
            socket
            |> reset_content()
            |> assign(
              page: :index,
              selected_run: run_id,
              selected_view: "trace",
              trace_detail: %{
                run_id: run_id,
                pin: pin,
                stage: stage,
                entry_epoch: entry_epoch,
                trace: validated
              },
              trace_error: nil
            )

          :error ->
            trace_error(socket, run_id, :unavailable)
        end

      :not_found ->
        trace_error(socket, run_id, :not_found)

      _failure ->
        trace_error(socket, run_id, :unavailable)
    end
  end

  defp unavailable_detail(socket, run_id) do
    socket
    |> reset_content()
    |> assign(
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
        socket
        |> reset_content()
        |> assign(data: :ok, rows: nil, row: nil, error: nil, selected_run: selected)

      :error ->
        socket
        |> reset_content()
        |> assign(data: nil, rows: nil, row: nil, error: :unavailable, selected_run: selected)
    end
  end

  defp assign_overlay(socket, run_id, view, result) do
    case validate_overlay(result) do
      {:ok, pin, stage, entry_epoch, visits, definition} ->
        {model, unsupported} = project_view(definition, view)

        detail = %{
          run_id: run_id,
          view: view,
          pin: pin,
          stage: stage,
          entry_epoch: entry_epoch,
          visits: visits,
          model: model,
          unsupported: unsupported,
          marks: marks(stage, visits)
        }

        socket
        |> reset_content()
        |> assign(
          page: :index,
          selected_run: run_id,
          selected_view: view,
          overlay_detail: detail,
          overlay_error: nil
        )

      :error ->
        overlay_error(socket, run_id, view, :unavailable)
    end
  end

  defp overlay_error(socket, run_id, view, error) do
    socket
    |> reset_content()
    |> assign(
      page: :index,
      selected_run: run_id,
      selected_view: view,
      overlay_error: error
    )
  end

  defp trace_error(socket, run_id, error) do
    socket
    |> reset_content()
    |> assign(
      page: :index,
      selected_run: run_id,
      selected_view: "trace",
      trace_error: error
    )
  end

  defp load_diagnostics_reader(socket, conn, namespace, run_id, pin, stage, entry_epoch) do
    observe_read()

    case safe_reader(fn -> Reader.diagnostics(conn, namespace, run_id) end) do
      {:ok, diagnostics} ->
        case validate_diagnostics(diagnostics) do
          {:ok, validated} ->
            socket
            |> reset_content()
            |> assign(
              page: :index,
              selected_run: run_id,
              selected_view: "diagnostics",
              diagnostics_detail: %{
                run_id: run_id,
                pin: pin,
                stage: stage,
                entry_epoch: entry_epoch,
                diagnostics: validated
              },
              diagnostics_error: nil
            )

          :error ->
            diagnostics_error(socket, run_id, :unavailable)
        end

      :not_found ->
        diagnostics_error(socket, run_id, :not_found)

      _failure ->
        diagnostics_error(socket, run_id, :unavailable)
    end
  end

  defp diagnostics_error(socket, run_id, error) do
    socket
    |> reset_content()
    |> assign(
      page: :index,
      selected_run: run_id,
      selected_view: "diagnostics",
      diagnostics_error: error
    )
  end

  defp validate_overlay(%{
         pin: %{
           workflow_id: workflow_id,
           definition_id: definition_id,
           version: version,
           definition_hash: definition_hash
         },
         stage: stage,
         entry_epoch: entry_epoch,
         visits: visits,
         definition: definition
       }) do
    if valid_identity_text?(workflow_id) and valid_identity_text?(definition_id) and
         valid_identity_text?(version) and valid_identity_text?(definition_hash) and
         valid_optional_text?(stage) and valid_optional_epoch?(entry_epoch) and
         valid_visits?(visits) and valid_definition?(definition) do
      {:ok,
       %{
         workflow_id: workflow_id,
         definition_id: definition_id,
         version: version,
         definition_hash: definition_hash
       }, stage, entry_epoch, visits, definition}
    else
      :error
    end
  end

  defp validate_overlay(_result), do: :error

  defp validate_trace(%{
         history: history,
         kernel_events: kernel_events,
         history_truncated?: history_truncated?,
         kernel_truncated?: kernel_truncated?
       })
       when is_list(history) and is_list(kernel_events) and is_boolean(history_truncated?) and
              is_boolean(kernel_truncated?) do
    if Enum.all?(history, &valid_history_entry?/1) and
         Enum.all?(kernel_events, &valid_kernel_entry?/1) do
      {:ok,
       %{
         history:
           history
           |> Enum.map(&Map.take(&1, [:seq, :at, :kind]))
           |> Enum.sort_by(& &1.seq),
         kernel_events:
           kernel_events
           |> Enum.map(&Map.take(&1, [:seq, :action, :from, :to, :status]))
           |> Enum.sort_by(& &1.seq),
         history_truncated?: history_truncated?,
         kernel_truncated?: kernel_truncated?
       }}
    else
      :error
    end
  end

  defp validate_trace(_trace), do: :error

  defp validate_diagnostics(%{
         tasks: tasks,
         plans: plans,
         branches: branches,
         joins: joins,
         operations_count: operations_count,
         tasks_truncated?: tasks_truncated?,
         plans_truncated?: plans_truncated?,
         branches_truncated?: branches_truncated?,
         joins_truncated?: joins_truncated?
       }) do
    if valid_diagnostics_envelope?(
         tasks,
         plans,
         branches,
         joins,
         operations_count,
         [tasks_truncated?, plans_truncated?, branches_truncated?, joins_truncated?]
       ) and valid_diagnostics_entries?(tasks, plans, branches, joins) do
      {:ok,
       %{
         tasks:
           Enum.map(
             tasks,
             &Map.take(&1, [
               :occurrence_id,
               :attempt,
               :queue,
               :handler,
               :available_at,
               :lease_expires_at
             ])
           ),
         plans:
           Enum.map(
             plans,
             &Map.take(&1, [:entry_epoch, :step, :phase, :join_key, :revision, :created_at])
           ),
         branches:
           Enum.map(
             branches,
             &Map.take(&1, [
               :entry_epoch,
               :step,
               :phase,
               :revision,
               :branch_id,
               :task_id,
               :position,
               :queue
             ])
           ),
         joins:
           Enum.map(
             joins,
             &Map.take(&1, [
               :entry_epoch,
               :step,
               :phase,
               :join_key,
               :plan_revision,
               :revision,
               :created_at
             ])
           ),
         operations_count: operations_count,
         tasks_truncated?: tasks_truncated?,
         plans_truncated?: plans_truncated?,
         branches_truncated?: branches_truncated?,
         joins_truncated?: joins_truncated?
       }}
    else
      :error
    end
  end

  defp validate_diagnostics(_diagnostics), do: :error

  defp valid_diagnostics_envelope?(tasks, plans, branches, joins, operations_count, truncated) do
    Enum.all?([tasks, plans, branches, joins], &is_list/1) and
      Enum.all?(truncated, &is_boolean/1) and nonneg_integer?(operations_count)
  end

  defp valid_diagnostics_entries?(tasks, plans, branches, joins) do
    Enum.all?(tasks, &valid_diagnostic_task?/1) and
      Enum.all?(plans, &valid_diagnostic_plan?/1) and
      Enum.all?(branches, &valid_diagnostic_branch?/1) and
      Enum.all?(joins, &valid_diagnostic_join?/1)
  end

  defp valid_diagnostic_task?(
         %{
           occurrence_id: occurrence_id,
           attempt: attempt,
           queue: queue,
           handler: handler,
           available_at: available_at,
           lease_expires_at: lease_expires_at
         } = task
       )
       when map_size(task) == 6 do
    nonempty_texts?([occurrence_id, queue, handler]) and
      nonneg_integers?([attempt, available_at]) and optional_nonneg_integer?(lease_expires_at)
  end

  defp valid_diagnostic_task?(_task), do: false

  defp valid_diagnostic_plan?(
         %{
           entry_epoch: entry_epoch,
           step: step,
           phase: phase,
           join_key: join_key,
           revision: revision,
           created_at: created_at
         } = plan
       )
       when map_size(plan) == 6 do
    nonempty_texts?([step, phase, join_key]) and
      nonneg_integers?([entry_epoch, created_at]) and positive_integers?([revision])
  end

  defp valid_diagnostic_plan?(_plan), do: false

  defp valid_diagnostic_branch?(
         %{
           entry_epoch: entry_epoch,
           step: step,
           phase: phase,
           revision: revision,
           branch_id: branch_id,
           task_id: task_id,
           position: position,
           queue: queue
         } = branch
       )
       when map_size(branch) == 8 do
    nonempty_texts?([step, phase, branch_id, task_id]) and
      nonneg_integers?([entry_epoch, position]) and positive_integers?([revision]) and
      optional_nonempty_text?(queue)
  end

  defp valid_diagnostic_branch?(_branch), do: false

  defp valid_diagnostic_join?(
         %{
           entry_epoch: entry_epoch,
           step: step,
           phase: phase,
           join_key: join_key,
           plan_revision: plan_revision,
           revision: revision,
           created_at: created_at
         } = join
       )
       when map_size(join) == 7 do
    nonempty_texts?([step, phase, join_key]) and
      nonneg_integers?([entry_epoch, created_at]) and positive_integers?([plan_revision]) and
      positive_integers?([revision]) and revision >= plan_revision
  end

  defp valid_diagnostic_join?(_join), do: false

  defp nonneg_integer?(value), do: is_integer(value) and value >= 0

  defp positive_integers?(values),
    do: Enum.all?(values, &is_integer/1) and Enum.all?(values, &(&1 >= 1))

  defp nonneg_integers?(values), do: Enum.all?(values, &nonneg_integer?/1)
  defp nonempty_text?(value), do: is_binary(value) and byte_size(value) > 0
  defp nonempty_texts?(values), do: Enum.all?(values, &nonempty_text?/1)
  defp optional_nonneg_integer?(nil), do: true
  defp optional_nonneg_integer?(value), do: nonneg_integer?(value)
  defp optional_nonempty_text?(nil), do: true
  defp optional_nonempty_text?(value), do: nonempty_text?(value)

  defp valid_history_entry?(%{seq: seq, at: at, kind: kind} = entry)
       when map_size(entry) == 3 and is_integer(seq) and seq >= 0 and is_binary(kind) and
              byte_size(kind) > 0 do
    at == nil or (is_integer(at) and at >= 0)
  end

  defp valid_history_entry?(_entry), do: false

  defp valid_kernel_entry?(
         %{
           seq: seq,
           action: action,
           from: from,
           to: to,
           status: status
         } = entry
       )
       when map_size(entry) == 5 and is_integer(seq) and seq >= 0 do
    valid_optional_trace_text?(action) and valid_optional_trace_text?(from) and
      valid_optional_trace_text?(to) and valid_optional_trace_text?(status)
  end

  defp valid_kernel_entry?(_entry), do: false

  defp valid_optional_trace_text?(nil), do: true
  defp valid_optional_trace_text?(value), do: is_binary(value) and byte_size(value) > 0

  defp valid_identity_text?(value), do: is_binary(value) and byte_size(value) > 0
  defp valid_optional_text?(nil), do: true
  defp valid_optional_text?(value), do: is_binary(value) and byte_size(value) > 0
  defp valid_optional_epoch?(nil), do: true
  defp valid_optional_epoch?(value), do: is_integer(value) and value >= 0
  defp valid_definition?(nil), do: true
  defp valid_definition?(definition), do: is_map(definition)

  defp valid_visits?(visits) when is_list(visits) do
    Enum.all?(visits, fn
      %{seq: seq, stage: stage} when is_integer(seq) and seq >= 0 and is_binary(stage) ->
        byte_size(stage) > 0

      _visit ->
        false
    end)
  end

  defp valid_visits?(_visits), do: false

  defp catalogue_summary(%{key: key, label: label, definition: definition})
       when is_binary(key) and is_binary(label) and is_map(definition) do
    %{
      key: key,
      label: label,
      definition_id: definition_id(definition),
      version: version_text(definition["version"]),
      format: definition_format(definition)
    }
  end

  defp catalogue_summary(_entry), do: nil

  defp definition_detail(%{key: key, label: label, definition: definition}) do
    {statechart, statechart_unsupported} = project_statechart(definition)
    {workflow, workflow_unsupported} = project_workflow(definition)

    %{
      key: key,
      label: label,
      definition_id: definition_id(definition),
      version: version_text(definition["version"]),
      format: definition_format(definition),
      statechart: statechart,
      statechart_unsupported: statechart_unsupported,
      workflow: workflow,
      workflow_unsupported: workflow_unsupported
    }
  end

  defp definition_id(%{"id" => id}) when is_binary(id) and byte_size(id) > 0, do: id

  defp definition_id(%{"definitionId" => id}) when is_binary(id) and byte_size(id) > 0,
    do: id

  defp definition_id(_definition), do: nil

  defp version_text(value) when is_integer(value), do: Integer.to_string(value)
  defp version_text(value) when is_binary(value), do: value
  defp version_text(_value), do: nil

  defp definition_format(%{"format" => format}) when is_binary(format) and byte_size(format) > 0,
    do: format

  defp definition_format(%{"stages" => stages} = definition) when is_map(stages) do
    if Map.has_key?(definition, "initialStage") or Map.has_key?(definition, "initial_stage") do
      "kernel"
    else
      nil
    end
  end

  defp definition_format(_definition), do: nil

  defp project_view(definition, "statechart"), do: project_statechart(definition)
  defp project_view(definition, "workflow"), do: project_workflow(definition)
  defp project_view(_definition, _view), do: {nil, true}

  defp project_statechart(definition) do
    case safely(fn -> Definitions.statechart(definition) end) do
      {:ok, model} when is_map(model) -> {model, false}
      _failure -> {nil, true}
    end
  end

  defp project_workflow(definition) do
    case safely(fn -> Definitions.workflow(definition) end) do
      {:ok, model} when is_map(model) -> {model, false}
      _failure -> {nil, true}
    end
  end

  defp marks(stage, visits) do
    visited =
      visits
      |> Enum.map(& &1.stage)
      |> MapSet.new()

    %{marked?: true, current: stage, visited: visited}
  end

  defp no_marks do
    %{marked?: false, current: nil, visited: MapSet.new()}
  end

  defp current_stage?(stage_id, %{current: stage_id}) when is_binary(stage_id), do: true
  defp current_stage?(_stage_id, _marks), do: false

  defp visited_stage?(stage_id, %{visited: visited}) when is_binary(stage_id) do
    MapSet.member?(visited, stage_id)
  end

  defp visited_stage?(_stage_id, _marks), do: false

  defp aria_current(stage_id, marks) do
    if marks.marked? and current_stage?(stage_id, marks), do: "step", else: nil
  end

  defp stage_class(stage, marks) do
    "stage" <>
      if(stage.initial?, do: " stage--initial", else: "") <>
      if(stage.final?, do: " stage--final", else: "") <>
      if(marks.marked? and current_stage?(stage.id, marks), do: " stage--current", else: "") <>
      if(marks.marked? and visited_stage?(stage.id, marks), do: " stage--visited", else: "")
  end

  defp workflow_stage_class(stage, marks) do
    "workflow-stage" <>
      if(stage.initial?, do: " workflow-stage--initial", else: "") <>
      if(stage.terminal?, do: " workflow-stage--terminal", else: "") <>
      if(marks.marked? and current_stage?(stage.id, marks),
        do: " workflow-stage--current",
        else: ""
      ) <>
      if(marks.marked? and visited_stage?(stage.id, marks),
        do: " workflow-stage--visited",
        else: ""
      )
  end

  defp transition_label(action) do
    if action.self_loop do
      "#{action.name} ↺ self"
    else
      "#{action.name} → #{action.to}"
    end
  end

  defp entry_label(%{kind: kind, ref: ref, gate: gate}) do
    base = "#{kind}: #{ref || "(no ref)"}"
    if gate, do: base <> " (gate: #{gate})", else: base
  end

  defp sla_label(%{after: after_value, action: action, notify: notify}) do
    "after #{after_value} · action #{text_or_none(action)} · notify #{text_or_none(notify)}"
  end

  defp text_or_none(nil), do: "none"
  defp text_or_none(value) when is_binary(value), do: value

  defp tracks_label(tracks) do
    tracks
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.map_join(", ", fn {key, value} -> "#{key}: #{value}" end)
  end

  defp workflow_step_label(%{kind: "action"} = step) do
    kind_text = if step.action_kind, do: " (#{step.action_kind})", else: ""
    "action: #{step.name}#{kind_text} → #{step.to}"
  end

  defp workflow_step_label(%{kind: "activity"} = step) do
    base = "activity: #{step.id || "(no id)"}"
    base = if step.handler, do: base <> " · handler #{step.handler}", else: base
    base = if step.timeout_ms, do: base <> " · timeout #{step.timeout_ms}ms", else: base
    append_retry(base, step.retry)
  end

  defp workflow_step_label(%{kind: "waitForEvent"} = step) do
    base = "waitForEvent: #{step.id || "(no id)"}"
    base = if step.event_type, do: base <> " · event #{step.event_type}", else: base
    base = if step.deadline_ms, do: base <> " · deadline #{step.deadline_ms}ms", else: base
    base = if step.on_success, do: base <> " · on success #{step.on_success}", else: base
    if step.on_expiry, do: base <> " · on expiry #{step.on_expiry}", else: base
  end

  defp workflow_step_label(%{kind: "sleep"} = step) do
    base = "sleep: #{step.id || "(no id)"}"
    base = if step.duration_ms, do: base <> " · duration #{step.duration_ms}ms", else: base
    if step.next, do: base <> " · next #{step.next}", else: base
  end

  defp workflow_step_label(%{kind: "sleepUntil"} = step) do
    base = "sleepUntil: #{step.id || "(no id)"}"
    base = if step.deadline_ms, do: base <> " · deadline #{step.deadline_ms}ms", else: base
    if step.next, do: base <> " · next #{step.next}", else: base
  end

  defp workflow_step_label(%{kind: "unknown"}), do: "unknown operation"

  defp workflow_step_label(%{kind: kind, ref: ref, gate: gate} = step)
       when kind in ["system", "rule", "ai", "orchestrate"] do
    base = entry_label(%{kind: kind, ref: ref, gate: gate})
    if Map.get(step, :tasks) == :dynamic, do: base <> " · tasks: dynamic", else: base
  end

  defp workflow_step_label(_step), do: "unknown operation"

  defp append_retry(base, %{max_attempts: max} = retry) when is_integer(max) do
    base <>
      " · retry max #{max}" <>
      if(is_integer(retry.backoff_ms), do: " backoff #{retry.backoff_ms}ms", else: "") <>
      if(is_integer(retry.max_backoff_ms),
        do: " max backoff #{retry.max_backoff_ms}ms",
        else: ""
      )
  end

  defp append_retry(base, _retry), do: base

  defp graph_edges(stages) do
    index = stages |> Enum.with_index() |> Map.new(fn {stage, index} -> {stage.id, index} end)

    stages
    |> Enum.with_index()
    |> Enum.flat_map(fn {stage, from} -> stage_edges(stage, from, index) end)
  end

  defp stage_edges(stage, from, index) do
    Enum.flat_map(stage.actions, &action_edge(&1, from, index))
  end

  defp action_edge(action, from, index) do
    case Map.get(index, action.to) do
      nil -> []
      to -> [%{from: from, to: to, self?: action.self_loop, label: action.name}]
    end
  end

  defp node_left(index), do: 20 + index * 170
  defp node_center(index), do: node_left(index) + 70

  defp edge_path(%{self?: true, from: from}) do
    center = node_center(from)
    "M #{center - 25} 30 C #{center - 45} -5, #{center + 45} -5, #{center + 25} 30"
  end

  defp edge_path(%{from: from, to: to}) do
    source = node_center(from)
    target = node_center(to)
    middle = div(source + target, 2)
    "M #{source} 30 Q #{middle} -10 #{target} 30"
  end

  defp edge_label_x(%{self?: true, from: from}), do: node_center(from)

  defp edge_label_x(%{from: from, to: to}) do
    div(node_center(from) + node_center(to), 2)
  end

  defp edge_label_y(%{self?: true}), do: 8
  defp edge_label_y(_edge), do: 18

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

  defp safely(fun) do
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

  defp safe_overview_row(
         %{
           id: id,
           status: status,
           revision: revision,
           updated_at: updated_at
         } = row
       )
       when is_binary(id) and is_binary(status) and is_integer(revision) and
              is_integer(updated_at) do
    %{
      id: id,
      status: status,
      revision: revision,
      updated_at: updated_at,
      stage: optional_text_value(Map.get(row, :stage)),
      wait_event_type: optional_text_value(Map.get(row, :wait_event_type)),
      wait_deadline: optional_deadline(Map.get(row, :wait_deadline)),
      timer_occurrence: optional_text_value(Map.get(row, :timer_occurrence)),
      timer_deadline: optional_deadline(Map.get(row, :timer_deadline))
    }
  end

  defp safe_overview_row(_row), do: nil

  defp optional_text_value(value) when is_binary(value) and byte_size(value) > 0, do: value
  defp optional_text_value(_value), do: nil

  defp optional_deadline(value) when is_integer(value) and value >= 0, do: value
  defp optional_deadline(_value), do: nil

  defp safe_next_cursor({updated_at, id})
       when is_integer(updated_at) and updated_at >= 0 and updated_at <= @max_bigint and
              is_binary(id) and byte_size(id) > 0 do
    {updated_at, id}
  end

  defp safe_next_cursor(_cursor), do: nil

  defp selector(params, :definitions) do
    definition_selector =
      case Map.get(params, "id") do
        nil -> :definitions
        id when is_binary(id) and byte_size(id) > 0 -> {:definition, id}
        _other -> :definition_invalid
      end

    case Map.get(params, "view") do
      nil -> definition_selector
      view when view in ["statechart", "workflow"] -> definition_selector
      _other -> :definition_invalid_view
    end
  end

  defp selector(%{"run" => run_id} = params, :index)
       when is_binary(run_id) and byte_size(run_id) > 0 do
    case Map.get(params, "view") do
      nil -> {:run, run_id}
      "statechart" -> {:overlay, run_id, "statechart"}
      "workflow" -> {:overlay, run_id, "workflow"}
      "trace" -> {:trace, run_id}
      "diagnostics" -> {:diagnostics, run_id}
      _other -> {:invalid_view, run_id}
    end
  end

  defp selector(%{"run" => _}, :index), do: :invalid_run

  defp selector(params, :index) when is_map(params) do
    {:list, list_status(params), list_cursor(params), list_limit(params)}
  end

  defp selector(_params, :index), do: {:list, nil, nil, @page_limit}

  defp list_status(params) do
    case Map.get(params, "status") do
      "All" -> nil
      status when status in @statuses -> status
      _other -> nil
    end
  end

  defp list_cursor(params) do
    with cursor when is_binary(cursor) <- Map.get(params, "cursor"),
         cursor_id when is_binary(cursor_id) <- Map.get(params, "cursor_id"),
         true <- Regex.match?(~r/\A(0|[1-9][0-9]{0,18})\z/, cursor),
         {updated_at, ""} when updated_at >= 0 and updated_at <= @max_bigint <-
           Integer.parse(cursor),
         true <- valid_cursor_id?(cursor_id) do
      {updated_at, cursor_id}
    else
      _other -> nil
    end
  end

  defp valid_cursor_id?(cursor_id) do
    byte_size(cursor_id) in 1..255 and String.valid?(cursor_id) and
      :binary.match(cursor_id, <<0>>) == :nomatch
  end

  defp list_limit(params) do
    case Map.get(params, "limit") do
      limit when is_binary(limit) ->
        case Integer.parse(limit) do
          {value, ""} when value >= 1 and value <= @max_limit -> value
          _other -> @page_limit
        end

      _other ->
        @page_limit
    end
  end

  defp selector_from_assign(socket) do
    assigns = socket.assigns

    case Map.get(assigns, :page, :index) do
      :definitions -> definition_selector_from_assign(assigns)
      _page -> run_selector_from_assign(assigns)
    end
  end

  defp definition_selector_from_assign(assigns) do
    case Map.get(assigns, :selected_definition) do
      key when is_binary(key) and byte_size(key) > 0 -> {:definition, key}
      :invalid -> :definition_invalid
      _other -> :definitions
    end
  end

  defp run_selector_from_assign(assigns) do
    case Map.get(assigns, :selected_run) do
      :invalid_run ->
        :invalid_run

      run_id when is_binary(run_id) and byte_size(run_id) > 0 ->
        overlay_selector(run_id, Map.get(assigns, :selected_view))

      _other ->
        {:list, Map.get(assigns, :selected_status), Map.get(assigns, :selected_cursor),
         Map.get(assigns, :selected_limit, @page_limit)}
    end
  end

  defp overlay_selector(run_id, "statechart"), do: {:overlay, run_id, "statechart"}
  defp overlay_selector(run_id, "workflow"), do: {:overlay, run_id, "workflow"}
  defp overlay_selector(run_id, "trace"), do: {:trace, run_id}
  defp overlay_selector(run_id, "diagnostics"), do: {:diagnostics, run_id}
  defp overlay_selector(run_id, :invalid), do: {:invalid_view, run_id}
  defp overlay_selector(run_id, _view), do: {:run, run_id}

  defp selected_from_selector({:run, run_id}), do: run_id
  defp selected_from_selector(:invalid_run), do: :invalid_run
  defp selected_from_selector(_), do: nil

  defp run_href(base_path, run_id) do
    base_path <> "?run=" <> URI.encode_www_form(run_id)
  end

  defp overlay_href(base_path, run_id, view) do
    run_href(base_path, run_id) <> "&view=" <> view
  end

  defp list_href(base_path, status, cursor, limit) do
    query =
      []
      |> append_query("status", status)
      |> append_cursor(cursor)
      |> append_limit(limit)
      |> case do
        [] ->
          ""

        params ->
          "?" <>
            Enum.map_join(params, "&", fn {key, value} ->
              URI.encode_www_form(key) <> "=" <> URI.encode_www_form(value)
            end)
      end

    base_path <> query
  end

  defp append_query(params, _key, nil), do: params
  defp append_query(params, key, value), do: params ++ [{key, value}]

  defp append_cursor(params, {updated_at, id})
       when is_integer(updated_at) and is_binary(id) do
    params ++ [{"cursor", Integer.to_string(updated_at)}, {"cursor_id", id}]
  end

  defp append_cursor(params, _cursor), do: params

  defp append_limit(params, limit) when is_integer(limit) and limit != @page_limit do
    params ++ [{"limit", Integer.to_string(limit)}]
  end

  defp append_limit(params, _limit), do: params

  defp filter_class(selected, status) when selected == status,
    do: "button filter filter--active"

  defp filter_class(_selected, _status), do: "link filter"

  defp filter_current(selected, status) when selected == status, do: "page"
  defp filter_current(_selected, _status), do: nil

  defp definitions_href("/"), do: "/definitions"
  defp definitions_href(base_path), do: base_path <> "/definitions"

  defp definition_href(base_path, key) do
    definitions_href(base_path) <> "?id=" <> URI.encode_www_form(key)
  end

  defp base_path(uri, page) when is_binary(uri) do
    case URI.parse(uri) do
      %URI{path: path} when is_binary(path) -> parsed_base_path(path, page)
      _other -> "/"
    end
  rescue
    _ -> "/"
  end

  defp base_path(_uri, _page), do: "/"

  defp parsed_base_path(path, page) do
    cond do
      not safe_local_path?(path) -> "/"
      page == :definitions -> strip_definitions(path)
      true -> path
    end
  end

  defp strip_definitions(path) do
    base =
      if String.ends_with?(path, "/definitions") do
        String.replace_suffix(path, "/definitions", "")
      else
        ""
      end

    cond do
      base == "" -> "/"
      safe_local_path?(base) -> base
      true -> "/"
    end
  end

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

  defp format_datetime(%DateTime{} = datetime) do
    Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S UTC")
  end

  defp format_datetime(_other), do: "unavailable"

  defp format_trace_time(nil), do: "unavailable"

  defp format_trace_time(timestamp) when is_integer(timestamp) do
    case DateTime.from_unix(timestamp, :millisecond) do
      {:ok, datetime} -> Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S UTC")
      _ -> "unavailable"
    end
  end

  defp format_trace_time(_timestamp), do: "unavailable"

  defp trace_error_message(:not_found), do: "Run not found in your authorized scope."

  defp trace_error_message(_error) do
    "Trace data is currently unavailable. No cached data is shown. Use Refresh to retry."
  end

  defp diagnostics_error_message(:not_found), do: "Run not found in your authorized scope."

  defp diagnostics_error_message(_error) do
    "Diagnostics are currently unavailable. No cached data is shown. Use Refresh to retry."
  end

  defp format_lease_expires(nil), do: "unleased"

  defp format_lease_expires(timestamp) when is_integer(timestamp) do
    case DateTime.from_unix(timestamp, :millisecond) do
      {:ok, datetime} -> Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S UTC")
      _ -> "unavailable"
    end
  end

  defp format_lease_expires(_timestamp), do: "unavailable"

  defp trace_transition(event) do
    "#{event.from || "—"} → #{event.to || "—"}"
  end

  defp wait_summary(row) do
    []
    |> wait_summary_part(row)
    |> timer_summary_part(row)
    |> case do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end

  defp wait_summary_part(parts, %{wait_deadline: deadline} = row) when is_integer(deadline) do
    time = format_time(deadline)

    case Map.get(row, :wait_event_type) do
      event when is_binary(event) and byte_size(event) > 0 ->
        parts ++ ["waiting for #{event} until #{time}"]

      _other ->
        parts ++ ["waiting until #{time}"]
    end
  end

  defp wait_summary_part(parts, _row), do: parts

  defp timer_summary_part(parts, %{timer_deadline: deadline}) when is_integer(deadline) do
    parts ++ ["sleeping until #{format_time(deadline)}"]
  end

  defp timer_summary_part(parts, _row), do: parts

  defp format_epoch(nil), do: "—"
  defp format_epoch(value) when is_integer(value), do: Integer.to_string(value)
  defp format_epoch(_value), do: "—"

  defp session_identity(%{"actor" => actor}) when is_binary(actor), do: %{"actor" => actor}
  defp session_identity(_session), do: %{}

  defp inspector_css, do: Phoenix.HTML.raw(["<style>", @inspector_css, "</style>"])

  defp retained_identity(socket) do
    session_identity(%{"actor" => socket.assigns.actor})
  end
end
