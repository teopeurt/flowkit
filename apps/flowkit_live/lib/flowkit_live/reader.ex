defmodule FlowkitLive.Reader do
  @moduledoc """
  Bounded, read-only queries for the disposable inspector fixture schema.

  Only the allowlisted scalar run columns are selected; namespaces and run
  identifiers are always bound as query parameters.
  """

  @page_sql """
  SELECT run_id, status, revision, updated_at FROM inspector_gate.runs
  WHERE namespace = $1 AND ($2::text IS NULL OR status = $2)
    AND ($3::bigint IS NULL OR (updated_at, run_id) < ($3, $4::text))
  ORDER BY updated_at DESC, run_id DESC LIMIT $5
  """

  @detail_sql """
  SELECT run_id, status, revision, updated_at FROM inspector_gate.runs
  WHERE namespace = $1 AND run_id = $2
  """

  @definition_sql """
  SELECT workflow_id, definition_id, version, definition_hash, stage, entry_epoch,
         kernel_definition, durable_snapshot, stage_visits
  FROM inspector_gate.run_definitions
  WHERE namespace = $1 AND run_id = $2
  """

  @overview_sql """
  SELECT run_id, status, revision, updated_at, stage, wait_event_type, wait_deadline,
         timer_occurrence, timer_deadline
  FROM inspector_gate.run_overview
  WHERE namespace = $1 AND ($2::text IS NULL OR status = $2)
    AND ($3::bigint IS NULL OR (updated_at, run_id) < ($3, $4::text))
  ORDER BY updated_at DESC, run_id DESC LIMIT $5
  """

  @trace_sql """
  SELECT history, kernel_events FROM inspector_gate.run_trace
  WHERE namespace = $1 AND run_id = $2
  """

  @query_timeout 5_000
  @max_limit 50
  @max_trace_entries 200
  @max_bigint 9_223_372_036_854_775_807

  def page(conn, ns, status, cursor, limit) do
    with :ok <- validate_namespace(ns),
         :ok <- validate_status(status),
         {:ok, cursor_updated_at, cursor_id} <- validate_cursor(cursor),
         :ok <- validate_limit(limit),
         {:ok, rows} <-
           query(conn, @page_sql, [ns, status, cursor_updated_at, cursor_id, limit + 1]) do
      {visible, extra} = Enum.split(rows, limit)
      next_cursor = if extra == [], do: nil, else: last_cursor(visible)

      {:ok, Enum.map(visible, &to_row/1), next_cursor}
    end
  end

  def detail(conn, ns, id) do
    with :ok <- validate_namespace(ns),
         :ok <- validate_run_id(id),
         {:ok, rows} <- query(conn, @detail_sql, [ns, id]) do
      case rows do
        [row] -> {:ok, to_row(row)}
        [] -> :not_found
        _ -> {:error, :unavailable}
      end
    end
  end

  def overview(conn, ns, status, cursor, limit) do
    with :ok <- validate_namespace(ns),
         :ok <- validate_status(status),
         {:ok, cursor_updated_at, cursor_id} <- validate_cursor(cursor),
         :ok <- validate_limit(limit),
         {:ok, rows} <-
           query(conn, @overview_sql, [ns, status, cursor_updated_at, cursor_id, limit + 1]) do
      {visible, extra} = Enum.split(rows, limit)
      next_cursor = if extra == [], do: nil, else: last_overview_cursor(visible)

      with {:ok, parsed} <- parse_overview_rows(visible, []) do
        {:ok, parsed, next_cursor}
      end
    end
  end

  def trace(conn, ns, run_id) do
    with :ok <- validate_namespace(ns),
         :ok <- validate_run_id(run_id),
         {:ok, rows} <- query(conn, @trace_sql, [ns, run_id]) do
      case rows do
        [[history, kernel_events]] -> parse_trace(history, kernel_events)
        [] -> :not_found
        _ -> {:error, :unavailable}
      end
    end
  end

  def definition(conn, ns, run_id) do
    with :ok <- validate_namespace(ns),
         :ok <- validate_run_id(run_id),
         {:ok, rows} <- query(conn, @definition_sql, [ns, run_id]) do
      case rows do
        [row] -> parse_definition_row(row, ns, run_id)
        [] -> :not_found
        _ -> {:error, :unavailable}
      end
    end
  end

  defp query(conn, sql, params) do
    case Postgrex.query(conn, sql, params, timeout: @query_timeout) do
      {:ok, %Postgrex.Result{rows: rows}} when is_list(rows) -> {:ok, rows}
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
    :throw, _ -> {:error, :unavailable}
  end

  defp to_row([run_id, status, revision, updated_at]) do
    %{id: run_id, status: status, revision: revision, updated_at: updated_at}
  end

  defp parse_overview_rows([], acc), do: {:ok, Enum.reverse(acc)}

  defp parse_overview_rows([row | rest], acc) do
    case parse_overview_row(row) do
      {:ok, parsed} -> parse_overview_rows(rest, [parsed | acc])
      :error -> {:error, :unavailable}
    end
  end

  defp parse_overview_row([
         run_id,
         status,
         revision,
         updated_at,
         stage,
         wait_event_type,
         wait_deadline,
         timer_occurrence,
         timer_deadline
       ]) do
    with true <- valid_text?(run_id) and valid_text?(status),
         true <- valid_bigint?(revision) and valid_bigint?(updated_at),
         {:ok, wait_deadline} <- optional_bigint(wait_deadline),
         {:ok, timer_deadline} <- optional_bigint(timer_deadline),
         true <-
           optional_text?(stage) and optional_text?(wait_event_type) and
             optional_text?(timer_occurrence) do
      {:ok,
       %{
         id: run_id,
         status: status,
         revision: revision,
         updated_at: updated_at,
         stage: stage,
         wait_event_type: wait_event_type,
         wait_deadline: wait_deadline,
         timer_occurrence: timer_occurrence,
         timer_deadline: timer_deadline
       }}
    else
      _ -> :error
    end
  end

  defp parse_overview_row(_row), do: :error

  defp parse_trace(history_json, kernel_json) do
    with {:ok, raw_history} <- decode_json(history_json),
         {:ok, raw_kernel} <- decode_json(kernel_json),
         true <- is_list(raw_history) and is_list(raw_kernel) do
      {history, history_truncated?} = normalize_trace(raw_history, &to_history_entry/1)
      {kernel_events, kernel_truncated?} = normalize_trace(raw_kernel, &to_kernel_entry/1)

      {:ok,
       %{
         history: history,
         kernel_events: kernel_events,
         history_truncated?: history_truncated?,
         kernel_truncated?: kernel_truncated?
       }}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp decode_json(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> {:ok, decoded}
      _ -> {:error, :unavailable}
    end
  end

  defp decode_json(value) when is_list(value), do: {:ok, value}
  defp decode_json(_value), do: {:error, :unavailable}

  defp normalize_trace(raw_entries, loader) do
    entries =
      raw_entries
      |> Enum.reduce([], fn raw, acc ->
        case loader.(raw) do
          {:ok, entry} -> [entry | acc]
          :drop -> acc
        end
      end)
      |> Enum.sort_by(& &1.seq)

    count = length(entries)

    if count > @max_trace_entries do
      {Enum.drop(entries, count - @max_trace_entries), true}
    else
      {entries, false}
    end
  end

  defp to_history_entry(%{"seq" => seq, "at" => at, "kind" => kind}) do
    with {:ok, seq} <- parse_seq(seq),
         {:ok, kind} <- optional_text(kind),
         true <- is_binary(kind),
         {:ok, at} <- parse_optional_ms(at) do
      {:ok, %{seq: seq, at: at, kind: kind}}
    else
      _ -> :drop
    end
  end

  defp to_history_entry(_entry), do: :drop

  defp to_kernel_entry(%{
         "seq" => seq,
         "action" => action,
         "from" => from,
         "to" => to,
         "status" => status
       }) do
    with {:ok, seq} <- parse_seq(seq),
         {:ok, action} <- optional_text(action),
         {:ok, from} <- optional_text(from),
         {:ok, to} <- optional_text(to),
         {:ok, status} <- optional_text(status) do
      {:ok, %{seq: seq, action: action, from: from, to: to, status: status}}
    else
      _ -> :drop
    end
  end

  defp to_kernel_entry(_entry), do: :drop

  defp parse_seq(value) when is_binary(value) do
    if Regex.match?(~r/\A(0|[1-9][0-9]{0,18})\z/, value) do
      case Integer.parse(value) do
        {seq, ""} when seq >= 0 and seq <= @max_bigint -> {:ok, seq}
        _ -> :error
      end
    else
      :error
    end
  end

  defp parse_seq(value) when is_integer(value) do
    if valid_bigint?(value), do: {:ok, value}, else: :error
  end

  defp parse_seq(_value), do: :error

  defp parse_optional_ms(value) when is_binary(value) do
    case parse_seq(value) do
      {:ok, ms} -> {:ok, ms}
      :error -> {:ok, nil}
    end
  end

  defp parse_optional_ms(value) when is_integer(value), do: parse_seq(value) |> wrap_optional()
  defp parse_optional_ms(_value), do: {:ok, nil}

  defp wrap_optional({:ok, value}), do: {:ok, value}
  defp wrap_optional(:error), do: {:ok, nil}

  defp optional_text(nil), do: {:ok, nil}

  defp optional_text(value) when is_binary(value) do
    if valid_text?(value), do: {:ok, value}, else: :error
  end

  defp optional_text(_value), do: :error

  defp optional_text?(nil), do: true
  defp optional_text?(value), do: valid_text?(value)

  defp optional_bigint(nil), do: {:ok, nil}

  defp optional_bigint(value) do
    if valid_bigint?(value), do: {:ok, value}, else: :error
  end

  defp valid_bigint?(value) when is_integer(value), do: value >= 0 and value <= @max_bigint
  defp valid_bigint?(_value), do: false

  defp parse_definition_row(
         [
           workflow_id,
           definition_id,
           version,
           definition_hash,
           stage,
           entry_epoch,
           kernel_definition,
           durable_snapshot,
           visits
         ],
         ns,
         run_id
       ) do
    with {:ok, pin} <- validate_pin(workflow_id, definition_id, version, definition_hash),
         {:ok, stage} <- validate_optional_stage(stage),
         {:ok, entry_epoch} <- parse_entry_epoch(entry_epoch),
         {:ok, visits} <- validate_visits(visits),
         {:ok, definition} <- select_definition(kernel_definition, durable_snapshot) do
      row = %{
        namespace: ns,
        run_id: run_id,
        workflow_id: pin.workflow_id,
        definition_id: pin.definition_id,
        version: pin.version,
        definition_hash: pin.definition_hash,
        stage: stage,
        entry_epoch: entry_epoch,
        visits: visits
      }

      {:ok,
       %{
         row: row,
         pin: pin,
         stage: stage,
         entry_epoch: entry_epoch,
         visits: visits,
         definition: definition
       }}
    end
  end

  defp parse_definition_row(_row, _ns, _run_id), do: {:error, :unavailable}

  defp validate_pin(workflow_id, definition_id, version, definition_hash) do
    if valid_text?(workflow_id) and valid_text?(definition_id) and valid_text?(version) and
         valid_text?(definition_hash) do
      {:ok,
       %{
         workflow_id: workflow_id,
         definition_id: definition_id,
         version: version,
         definition_hash: definition_hash
       }}
    else
      {:error, :unavailable}
    end
  end

  defp validate_optional_stage(nil), do: {:ok, nil}

  defp validate_optional_stage(stage) do
    if valid_text?(stage), do: {:ok, stage}, else: {:error, :unavailable}
  end

  defp parse_entry_epoch(nil), do: {:ok, nil}

  defp parse_entry_epoch(value) when is_binary(value) do
    if Regex.match?(~r/\A(0|[1-9][0-9]{0,18})\z/, value) do
      case Integer.parse(value) do
        {epoch, ""} when epoch >= 0 and epoch <= @max_bigint -> {:ok, epoch}
        _ -> {:error, :unavailable}
      end
    else
      {:error, :unavailable}
    end
  end

  defp parse_entry_epoch(_value), do: {:error, :unavailable}

  defp validate_visits(visits) when is_list(visits) do
    visits
    |> Enum.reduce_while({:ok, []}, fn visit, {:ok, acc} ->
      case to_visit(visit) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        :error -> {:halt, {:error, :unavailable}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp validate_visits(_visits), do: {:error, :unavailable}

  defp to_visit(%{"seq" => seq, "stage" => stage} = visit) do
    if map_size(visit) == 2 and is_integer(seq) and seq >= 0 and seq <= @max_bigint and
         valid_text?(stage) do
      {:ok, %{seq: seq, stage: stage}}
    else
      :error
    end
  end

  defp to_visit(_visit), do: :error

  defp select_definition(kernel_definition, _durable_snapshot)
       when is_map(kernel_definition),
       do: {:ok, kernel_definition}

  defp select_definition(nil, durable_snapshot) when is_map(durable_snapshot),
    do: {:ok, durable_snapshot}

  defp select_definition(nil, nil), do: {:ok, nil}
  defp select_definition(_kernel_definition, _durable_snapshot), do: {:error, :unavailable}

  defp last_cursor(visible) do
    case List.last(visible) do
      [run_id, _status, _revision, updated_at] -> {updated_at, run_id}
      nil -> nil
    end
  end

  defp last_overview_cursor(visible) do
    case List.last(visible) do
      [run_id, _status, _revision, updated_at | _rest] -> {updated_at, run_id}
      nil -> nil
    end
  end

  defp validate_namespace(ns) do
    if valid_text?(ns), do: :ok, else: {:error, :invalid}
  end

  defp validate_status(nil), do: :ok

  defp validate_status(status) do
    if valid_text?(status), do: :ok, else: {:error, :invalid}
  end

  defp validate_run_id(id) do
    if valid_text?(id), do: :ok, else: {:error, :invalid}
  end

  defp validate_cursor(nil), do: {:ok, nil, nil}

  defp validate_cursor({updated_at, id})
       when is_integer(updated_at) and updated_at >= 0 and updated_at <= @max_bigint do
    if valid_text?(id), do: {:ok, updated_at, id}, else: {:error, :invalid}
  end

  defp validate_cursor(_), do: {:error, :invalid}

  defp valid_text?(value) when is_binary(value) do
    byte_size(value) in 1..255 and String.valid?(value) and
      :binary.match(value, <<0>>) == :nomatch
  end

  defp valid_text?(_), do: false

  defp validate_limit(limit) when is_integer(limit) and limit in 1..@max_limit, do: :ok
  defp validate_limit(_), do: {:error, :invalid}
end
