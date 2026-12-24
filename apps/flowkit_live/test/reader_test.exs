defmodule FlowkitLive.ReaderTest do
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

  test "same ID cannot cross tenant scope", %{db: db} do
    assert {:ok, %{status: "Completed"} = row} = Reader.detail(db, "alpha", "approval-demo")
    assert Enum.sort(Map.keys(row)) == [:id, :revision, :status, :updated_at]
    assert {:ok, %{status: "Waiting"}} = Reader.detail(db, "beta", "approval-demo")
    assert :not_found = Reader.detail(db, "alpha", "private")
    assert {:ok, [a], cursor} = Reader.page(db, "alpha", nil, nil, 1)
    assert is_tuple(cursor)
    assert {:ok, [b], cursor2} = Reader.page(db, "alpha", nil, cursor, 1)
    assert is_tuple(cursor2)
    assert {:ok, [c], cursor3} = Reader.page(db, "alpha", nil, cursor2, 1)
    assert is_tuple(cursor3)
    assert {:ok, [d], nil} = Reader.page(db, "alpha", nil, cursor3, 1)

    assert MapSet.new([a.id, b.id, c.id, d.id]) ==
             MapSet.new(["approval-demo", "second", "kernel-review", "diagnostics-parked"])

    assert {:ok, [^row], nil} = Reader.page(db, "alpha", "Completed", nil, 10)
    assert {:error, :invalid} = Reader.page(db, "alpha", nil, nil, 51)
  end

  test "reader cannot consume snapshots or mutate rows", %{db: db} do
    for sql <- [
          "SELECT snapshot FROM inspector_gate.runs LIMIT 0",
          "UPDATE inspector_gate.runs SET status = 'Completed' WHERE false"
        ] do
      assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               Postgrex.query(db, sql, [])
    end
  end

  test "fixture holds real executor runs isolated by namespace", %{db: db} do
    assert {:ok, %{id: "approval-demo", status: "Completed", revision: alpha_rev} = alpha} =
             Reader.detail(db, "alpha", "approval-demo")

    assert {:ok, %{status: "Waiting", revision: beta_rev}} =
             Reader.detail(db, "beta", "approval-demo")

    assert is_binary(alpha.id)
    assert is_integer(alpha.revision)
    assert is_integer(alpha.updated_at)
    assert alpha_rev > 0
    assert beta_rev > 0

    assert {:ok, %{status: "Waiting"}} = Reader.detail(db, "alpha", "second")
    assert {:ok, %{status: "Waiting"}} = Reader.detail(db, "beta", "private")

    assert {:ok, alpha_rows, nil} = Reader.page(db, "alpha", nil, nil, 50)

    assert MapSet.new(Enum.map(alpha_rows, & &1.id)) ==
             MapSet.new(["approval-demo", "second", "kernel-review", "diagnostics-parked"])

    assert {:ok, beta_rows, nil} = Reader.page(db, "beta", "Waiting", nil, 50)

    assert MapSet.new(Enum.map(beta_rows, & &1.id)) ==
             MapSet.new(["approval-demo", "private"])
  end

  test "ties page by updated_at then run_id without duplicates", %{db: db} do
    assert {:ok, [first], cursor} = Reader.page(db, "alpha", nil, nil, 1)
    assert first.id == "second"
    assert {updated_at, "second"} = cursor
    assert updated_at == first.updated_at

    assert {:ok, [second], cursor2} = Reader.page(db, "alpha", nil, cursor, 1)
    assert second.id == "kernel-review"
    assert second.updated_at == first.updated_at
    assert cursor2 == {updated_at, "kernel-review"}

    assert {:ok, [third], cursor3} = Reader.page(db, "alpha", nil, cursor2, 1)
    assert third.id == "diagnostics-parked"
    assert cursor3 == {updated_at, "diagnostics-parked"}

    assert {:ok, [fourth], nil} = Reader.page(db, "alpha", nil, cursor3, 1)
    assert fourth.id == "approval-demo"

    assert {:ok, [second_row, third_row, fourth_row], nil} =
             Reader.page(db, "alpha", nil, {updated_at, "second"}, 10)

    assert second_row.id == "kernel-review"
    assert third_row.id == "diagnostics-parked"
    assert fourth_row.id == "approval-demo"

    assert {:ok, [], nil} =
             Reader.page(db, "alpha", nil, {updated_at, "approval-demo"}, 10)
  end

  test "filters, limits and identifiers are validated", %{db: db} do
    assert {:ok, [], nil} = Reader.page(db, "missing", nil, nil, 10)

    assert {:ok, [%{id: "approval-demo", status: "Completed"}], nil} =
             Reader.page(db, "alpha", "Completed", nil, 10)

    assert {:ok, [%{id: "second", status: "Waiting"}, %{id: "kernel-review", status: "Waiting"}],
            nil} =
             Reader.page(db, "alpha", "Waiting", nil, 50)

    assert :not_found = Reader.detail(db, "alpha", "missing")

    for ns <- ["", 7, nil, :alpha, String.duplicate("a", 256)] do
      assert {:error, :invalid} = Reader.page(db, ns, nil, nil, 10)
      assert {:error, :invalid} = Reader.detail(db, ns, "approval-demo")
    end

    for status <- ["", 7, :Completed, %{}] do
      assert {:error, :invalid} = Reader.page(db, "alpha", status, nil, 10)
    end

    for limit <- [0, -1, 51, 1.0, "10", nil, true] do
      assert {:error, :invalid} = Reader.page(db, "alpha", nil, nil, limit)
    end

    for id <- ["", 7, nil, :approval] do
      assert {:error, :invalid} = Reader.detail(db, "alpha", id)
    end
  end

  test "malformed cursors are rejected as a whole", %{db: db} do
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
      assert {:error, :invalid} = Reader.page(db, "alpha", nil, cursor, 10)
    end

    assert {:ok, [], nil} = Reader.page(db, "alpha", nil, {1, "absent"}, 10)
  end

  test "cursor timestamps must fit nonnegative signed bigint", %{db: db} do
    max = 9_223_372_036_854_775_807
    overflow = Integer.pow(2, 63)

    assert max == overflow - 1
    assert {:ok, [], nil} = Reader.page(db, "alpha", nil, {0, "approval-demo"}, 10)
    assert {:error, :invalid} = Reader.page(db, "alpha", nil, {-1, "approval-demo"}, 10)
    assert {:ok, [_, _, _, _], nil} = Reader.page(db, "alpha", nil, {max, "zzzz"}, 10)

    assert {:error, :invalid} =
             Reader.page(db, "alpha", nil, {overflow, "approval-demo"}, 10)
  end

  test "malformed UTF-8 and NUL text are rejected consistently", %{db: db} do
    invalid_texts = [<<0xFF>>, <<0xC3>>, <<"alpha", 0>>]

    for bad <- invalid_texts do
      assert {:error, :invalid} = Reader.page(db, bad, nil, nil, 10)
      assert {:error, :invalid} = Reader.detail(db, bad, "approval-demo")
      assert {:error, :invalid} = Reader.page(db, "alpha", bad, nil, 10)
      assert {:error, :invalid} = Reader.detail(db, "alpha", bad)
      assert {:error, :invalid} = Reader.page(db, "alpha", nil, {1, bad}, 10)
    end

    assert {:ok, %{status: "Completed"}} = Reader.detail(db, "alpha", "approval-demo")
  end

  test "database failures are unavailable without driver details", %{db: db} do
    {:ok, doomed} = Postgrex.start_link(reader_opts())
    {:ok, _result} = Postgrex.query(doomed, "SELECT 1", [], timeout: 5_000)
    :ok = GenServer.stop(doomed)

    results = [
      Reader.page(doomed, "alpha", nil, nil, 10),
      Reader.detail(doomed, "alpha", "approval-demo")
    ]

    assert results == [{:error, :unavailable}, {:error, :unavailable}]

    for result <- results do
      rendered = inspect(result)
      refute rendered =~ "Postgrex"
      refute rendered =~ "DBConnection"
      refute rendered =~ "ERROR"
    end

    assert {:ok, %{status: "Completed"}} = Reader.detail(db, "alpha", "approval-demo")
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
