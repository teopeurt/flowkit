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
  alias FlowkitLive.Reader

  @forbidden "/forbidden"
  @page_limit 50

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
        Run view is not available. Choose a statechart or workflow view.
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
        </p>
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
      base_path: "/",
      definitions: nil,
      definition_detail: nil,
      definition_error: nil,
      overlay_detail: nil,
      overlay_error: nil
    )
  end

  defp page_from_action(:definitions), do: :definitions
  defp page_from_action(_action), do: :index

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
    socket
    |> reset_content()
    |> assign(base_path: "/")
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
      definitions: nil,
      definition_detail: nil,
      definition_error: nil,
      overlay_detail: nil,
      overlay_error: nil
    )
  end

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
    observe_read()

    case safe_reader(fn -> Reader.page(conn, namespace, nil, nil, @page_limit) end) do
      {:ok, returned_rows, _cursor} when is_list(returned_rows) ->
        rows =
          returned_rows
          |> Enum.map(&safe_row/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq_by(& &1.id)

        socket
        |> reset_content()
        |> assign(
          data: :ok,
          rows: rows,
          row: nil,
          error: nil,
          selected_run: nil
        )

      _failure ->
        socket
        |> reset_content()
        |> assign(
          data: nil,
          rows: nil,
          row: nil,
          error: :unavailable,
          selected_run: nil
        )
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
      _other -> {:invalid_view, run_id}
    end
  end

  defp selector(%{"run" => _}, :index), do: :invalid_run
  defp selector(_params, :index), do: nil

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
        nil
    end
  end

  defp overlay_selector(run_id, "statechart"), do: {:overlay, run_id, "statechart"}
  defp overlay_selector(run_id, "workflow"), do: {:overlay, run_id, "workflow"}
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

  defp format_epoch(nil), do: "—"
  defp format_epoch(value) when is_integer(value), do: Integer.to_string(value)
  defp format_epoch(_value), do: "—"

  defp session_identity(%{"actor" => actor}) when is_binary(actor), do: %{"actor" => actor}
  defp session_identity(_session), do: %{}

  defp retained_identity(socket) do
    session_identity(%{"actor" => socket.assigns.actor})
  end
end
