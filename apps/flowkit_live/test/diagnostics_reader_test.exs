defmodule FlowkitLive.DiagnosticsReaderTest do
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

  test "parked task is visible with queue, handler, attempt and availability", %{db: db} do
    assert {:ok, diagnostics} = Reader.diagnostics(db, "alpha", "diagnostics-parked")

    assert Enum.sort(Map.keys(diagnostics)) == [
             :branches,
             :branches_truncated?,
             :joins,
             :joins_truncated?,
             :operations_count,
             :plans,
             :plans_truncated?,
             :tasks,
             :tasks_truncated?
           ]

    assert diagnostics.tasks_truncated? == false
    assert diagnostics.plans_truncated? == false
    assert diagnostics.branches_truncated? == false
    assert diagnostics.joins_truncated? == false
    assert is_integer(diagnostics.operations_count)
    assert diagnostics.operations_count >= 1

    assert [task] = diagnostics.tasks

    assert Enum.sort(Map.keys(task)) == [
             :attempt,
             :available_at,
             :handler,
             :lease_expires_at,
             :occurrence_id,
             :queue
           ]

    assert task.occurrence_id == "work:park:0"
    assert task.attempt == 2
    assert task.queue == "default"
    assert task.handler == "parked.v1"
    assert is_integer(task.available_at)
    assert task.available_at >= 0
    assert task.lease_expires_at == nil

    assert diagnostics.plans == []
    assert diagnostics.branches == []
    assert diagnostics.joins == []
  end

  test "reader cannot select lease tokens, inputs, operation results or branch plans", %{db: db} do
    for sql <- [
          "SELECT lease_token FROM inspector_gate.tasks LIMIT 0",
          "SELECT input FROM inspector_gate.tasks LIMIT 0",
          "SELECT result FROM inspector_gate.operations LIMIT 0",
          "SELECT plan FROM inspector_gate.branch_plans LIMIT 0"
        ] do
      assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               Postgrex.query(db, sql, [])
    end
  end

  test "diagnostics stay isolated by namespace", %{db: db} do
    assert :not_found = Reader.diagnostics(db, "beta", "diagnostics-parked")
    assert :not_found = Reader.diagnostics(db, "alpha", "private")
    assert :not_found = Reader.diagnostics(db, "missing", "approval-demo")
    assert :not_found = Reader.diagnostics(db, "alpha", "missing")
    assert {:ok, _diagnostics} = Reader.diagnostics(db, "beta", "approval-demo")
  end

  test "invalid arguments and unavailable connections are classified", %{db: db} do
    for ns <- ["", 7, nil, :alpha, String.duplicate("a", 256), <<0xFF>>, <<"alpha", 0>>] do
      assert {:error, :invalid} = Reader.diagnostics(db, ns, "diagnostics-parked")
    end

    for id <- ["", 7, nil, :run, String.duplicate("a", 256), <<0xC3>>, <<"bad", 0>>] do
      assert {:error, :invalid} = Reader.diagnostics(db, "alpha", id)
    end

    {:ok, doomed} = Postgrex.start_link(reader_opts())
    {:ok, _result} = Postgrex.query(doomed, "SELECT 1", [], timeout: 5_000)
    :ok = GenServer.stop(doomed)

    assert {:error, :unavailable} = Reader.diagnostics(doomed, "alpha", "diagnostics-parked")

    rendered = inspect(Reader.diagnostics(doomed, "alpha", "diagnostics-parked"))
    refute rendered =~ "Postgrex"
    refute rendered =~ "DBConnection"
    refute rendered =~ "ERROR"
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
