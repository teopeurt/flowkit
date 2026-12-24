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

  @query_timeout 5_000
  @max_limit 50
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
