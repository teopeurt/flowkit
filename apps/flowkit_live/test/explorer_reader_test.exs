defmodule FlowkitLive.ExplorerReaderTest do
  use ExUnit.Case, async: false

  alias FlowkitLive.Reader

  setup do
    {:ok, db} = Postgrex.start_link(reader_opts())

    case Postgrex.query(db, "SELECT 1", [], timeout: 5_000) do
      {:ok, _result} -> :ok
      _ -> raise "reader connection is unavailable"
    end

    on_exit(fn ->
      if Process.alive?(db) do
        try do
          GenServer.stop(db, :normal, 5_000)
        catch
          :exit, _reason -> :ok
        end
      end
    end)

    %{db: db}
  end

  test "overview filters by status and exposes stage and wait fields", %{db: db} do
    assert {:ok, [completed], nil} = Reader.overview(db, "alpha", "Completed", nil, 50)

    assert Enum.sort(Map.keys(completed)) == [
             :id,
             :revision,
             :stage,
             :status,
             :timer_deadline,
             :timer_occurrence,
             :updated_at,
             :wait_deadline,
             :wait_event_type
           ]

    assert completed.id == "approval-demo"
    assert completed.status == "Completed"
    assert completed.stage == "publish"
    assert is_integer(completed.revision)
    assert is_integer(completed.updated_at)
    assert completed.wait_event_type == nil
    assert completed.wait_deadline == nil
    assert completed.timer_occurrence == nil
    assert completed.timer_deadline == nil

    assert {:ok, waiting, nil} = Reader.overview(db, "alpha", "Waiting", nil, 50)

    assert MapSet.new(Enum.map(waiting, & &1.id)) ==
             MapSet.new(["second", "kernel-review"])

    kernel_review = Enum.find(waiting, &(&1.id == "kernel-review"))
    second = Enum.find(waiting, &(&1.id == "second"))
    assert second.wait_event_type == "approval.received"
    assert is_integer(second.wait_deadline)
    assert kernel_review.stage == "review"
    assert kernel_review.wait_event_type == nil
    assert kernel_review.wait_deadline == nil

    assert {:ok, [], nil} = Reader.overview(db, "alpha", "Failed", nil, 50)
  end

  test "overview isolates beta runs with the same IDs", %{db: db} do
    assert {:ok, beta_rows, nil} = Reader.overview(db, "beta", nil, nil, 50)

    assert MapSet.new(Enum.map(beta_rows, & &1.id)) ==
             MapSet.new(["approval-demo", "private"])

    beta_approval = Enum.find(beta_rows, &(&1.id == "approval-demo"))
    assert beta_approval.status == "Waiting"

    assert {:ok, alpha_rows, nil} = Reader.overview(db, "alpha", nil, nil, 50)
    refute Enum.any?(alpha_rows, &(&1.id == "private"))

    assert MapSet.new(Enum.map(alpha_rows, & &1.id)) ==
             MapSet.new(["approval-demo", "second", "kernel-review", "diagnostics-parked"])

    assert {:ok, [alpha_approval], nil} = Reader.overview(db, "alpha", "Completed", nil, 50)
    assert alpha_approval.id == "approval-demo"
    assert {:ok, [], nil} = Reader.overview(db, "missing", nil, nil, 50)
  end

  test "overview paging with cursor returns no duplicates and terminates", %{db: db} do
    {ids, pages} = collect_overview(db, "alpha", "Waiting", 1)

    assert pages == 2
    assert Enum.uniq(ids) == ids
    assert MapSet.new(ids) == MapSet.new(["second", "kernel-review"])

    {all_ids, all_pages} = collect_overview(db, "alpha", nil, 1)

    assert all_pages == 4
    assert Enum.uniq(all_ids) == all_ids

    assert MapSet.new(all_ids) ==
             MapSet.new(["approval-demo", "second", "kernel-review", "diagnostics-parked"])

    assert {:ok, final_rows, nil} = Reader.overview(db, "alpha", nil, nil, 50)
    assert length(final_rows) == 4
  end

  test "trace exposes ordered durable history with exact keys", %{db: db} do
    assert {:ok, trace} = Reader.trace(db, "alpha", "approval-demo")

    assert Enum.sort(Map.keys(trace)) == [
             :history,
             :history_truncated?,
             :kernel_events,
             :kernel_truncated?
           ]

    assert trace.history != []
    assert trace.history_truncated? == false
    assert trace.kernel_truncated? == false

    for entry <- trace.history do
      assert Enum.sort(Map.keys(entry)) == [:at, :kind, :seq]
      assert is_integer(entry.seq)
      assert is_integer(entry.at)
      assert is_binary(entry.kind)
    end

    seqs = Enum.map(trace.history, & &1.seq)
    assert seqs == Enum.sort(seqs)

    refute String.contains?(inspect(trace), "INSPECTOR_PRIVATE_CANARY")
  end

  test "trace exposes one kernel transition for kernel-review", %{db: db} do
    assert {:ok, trace} = Reader.trace(db, "alpha", "kernel-review")

    assert [%{seq: 1, action: "submit", from: "draft", to: "review"}] = trace.kernel_events
    assert trace.history == []
    assert trace.history_truncated? == false
    assert trace.kernel_truncated? == false

    refute String.contains?(inspect(trace), "INSPECTOR_PRIVATE_CANARY")
  end

  test "trace stays isolated by namespace and rejects unknown runs", %{db: db} do
    assert {:ok, _trace} = Reader.trace(db, "beta", "private")
    assert :not_found = Reader.trace(db, "alpha", "private")
    assert :not_found = Reader.trace(db, "missing", "approval-demo")
    assert :not_found = Reader.trace(db, "alpha", "missing")
  end

  test "reader cannot select snapshot, history or kernel_definition from base tables", %{db: db} do
    for sql <- [
          "SELECT snapshot FROM inspector_gate.runs LIMIT 0",
          "SELECT snapshot -> 'history' FROM inspector_gate.runs LIMIT 0",
          "SELECT snapshot #> '{history}' FROM inspector_gate.runs LIMIT 0",
          "SELECT snapshot -> 'kernel_definition' FROM inspector_gate.runs LIMIT 0",
          "SELECT snapshot #> '{kernel_definition}' FROM inspector_gate.runs LIMIT 0",
          "SELECT * FROM inspector_gate.runs LIMIT 0"
        ] do
      assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               Postgrex.query(db, sql, [])
    end

    assert {:error, %Postgrex.Error{postgres: %{code: :undefined_column}}} =
             Postgrex.query(db, "SELECT kernel_definition FROM inspector_gate.runs LIMIT 0", [])
  end

  test "invalid arguments are rejected", %{db: db} do
    for ns <- ["", 7, nil, :alpha, String.duplicate("a", 256), <<0xFF>>, <<"a", 0>>] do
      assert {:error, :invalid} = Reader.overview(db, ns, nil, nil, 10)
      assert {:error, :invalid} = Reader.trace(db, ns, "approval-demo")
    end

    for status <- ["", 7, :Completed, %{}] do
      assert {:error, :invalid} = Reader.overview(db, "alpha", status, nil, 10)
    end

    for limit <- [0, -1, 51, 1.0, "10", nil, true] do
      assert {:error, :invalid} = Reader.overview(db, "alpha", nil, nil, limit)
    end

    for cursor <- [
          [],
          %{},
          "cursor",
          {1},
          {1, "approval-demo", :extra},
          {"1", "approval-demo"},
          {1, 2},
          {1, nil},
          {nil, "approval-demo"},
          {1.0, "approval-demo"},
          {1, ""},
          {-1, "approval-demo"},
          {1, String.duplicate("a", 256)}
        ] do
      assert {:error, :invalid} = Reader.overview(db, "alpha", nil, cursor, 10)
    end

    for id <- ["", 7, nil, :approval, String.duplicate("a", 256), <<0xC3>>, <<"bad", 0>>] do
      assert {:error, :invalid} = Reader.trace(db, "alpha", id)
    end
  end

  test "database failures are unavailable without driver details", %{db: db} do
    {:ok, doomed} = Postgrex.start_link(reader_opts())
    {:ok, _result} = Postgrex.query(doomed, "SELECT 1", [], timeout: 5_000)
    :ok = GenServer.stop(doomed)

    results = [
      Reader.overview(doomed, "alpha", nil, nil, 10),
      Reader.trace(doomed, "alpha", "approval-demo")
    ]

    assert results == [{:error, :unavailable}, {:error, :unavailable}]

    for result <- results do
      rendered = inspect(result)
      refute rendered =~ "Postgrex"
      refute rendered =~ "DBConnection"
      refute rendered =~ "ERROR"
    end

    assert {:ok, %{history: history}} = Reader.trace(db, "alpha", "approval-demo")
    assert is_list(history)
  end

  defp collect_overview(db, ns, status, limit) do
    do_collect_overview(db, ns, status, nil, limit, [], 0)
  end

  defp do_collect_overview(db, ns, status, cursor, limit, acc, pages) do
    case Reader.overview(db, ns, status, cursor, limit) do
      {:ok, rows, nil} ->
        {Enum.reverse(Enum.map(rows, & &1.id) ++ acc), pages + 1}

      {:ok, rows, next_cursor} ->
        do_collect_overview(
          db,
          ns,
          status,
          next_cursor,
          limit,
          Enum.map(rows, & &1.id) ++ acc,
          pages + 1
        )
    end
  end

  defp reader_opts do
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
end
