defmodule FlowkitLive.DefinitionReaderTest do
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

  test "same run ID is isolated by namespace", %{db: db} do
    assert {:ok, alpha} = Reader.definition(db, "alpha", "approval-demo")
    assert {:ok, beta} = Reader.definition(db, "beta", "approval-demo")

    assert alpha.row == %{
             namespace: "alpha",
             run_id: "approval-demo",
             workflow_id: "approval",
             definition_id: "approval-v1",
             version: "1",
             definition_hash: alpha.pin.definition_hash,
             stage: "publish",
             entry_epoch: nil,
             visits: []
           }

    assert alpha.pin.definition_id == "approval-v1"
    assert alpha.pin.workflow_id == "approval"
    assert alpha.stage == "publish"
    assert alpha.entry_epoch == nil
    assert alpha.visits == []

    assert beta.pin.definition_id == "approval-v1"
    assert beta.pin.workflow_id == "approval"
    assert beta.pin.definition_hash == alpha.pin.definition_hash
    assert beta.stage == "prepare"
    assert beta.entry_epoch == nil
    assert beta.visits == []

    assert :not_found = Reader.definition(db, "alpha", "private")
    assert {:ok, %{stage: "prepare"}} = Reader.definition(db, "beta", "private")
    assert {:ok, %{stage: "prepare"}} = Reader.definition(db, "alpha", "second")
    assert :not_found = Reader.definition(db, "missing", "approval-demo")
  end

  test "pinned identity and hash are returned", %{db: db} do
    assert {:ok, result} = Reader.definition(db, "alpha", "kernel-review")

    assert result.pin.workflow_id == "kernel-review"
    assert result.pin.definition_id == "kernel-review"
    assert result.pin.version == "1"

    assert Regex.match?(~r/\Asha256:[0-9a-f]{64}\z/, result.pin.definition_hash)
    assert result.row.workflow_id == "kernel-review"
    assert result.row.definition_id == "kernel-review"
    assert result.row.version == "1"
    assert result.row.definition_hash == result.pin.definition_hash
  end

  test "kernel-review exposes stage, entry epoch and recorded transition visit", %{db: db} do
    assert {:ok, result} = Reader.definition(db, "alpha", "kernel-review")

    assert result.stage == "review"
    assert result.entry_epoch == 1
    assert result.visits == [%{seq: 1, stage: "review"}]

    definition = result.definition
    assert definition["id"] == "kernel-review"
    assert definition["version"] == 1
    assert definition["initialStage"] == "draft"

    stages = definition["stages"]
    assert Map.keys(stages) |> Enum.sort() == ["done", "draft", "review"]
    assert stages["draft"]["actions"]["submit"] == %{"kind" => "human", "to" => "review"}
    assert stages["draft"]["actions"]["revise"] == %{"kind" => "human", "to" => "draft"}
    assert stages["review"]["actions"]["approve"] == %{"kind" => "human", "to" => "done"}
    assert stages["review"]["actions"]["return"] == %{"kind" => "human", "to" => "draft"}
    assert stages["done"]["final"] == true
  end

  test "durable pinned snapshot operations are exposed", %{db: db} do
    assert {:ok, result} = Reader.definition(db, "alpha", "approval-demo")
    definition = result.definition

    assert definition["format"] == "flowkit.durable/v1"
    assert definition["definitionId"] == "approval-v1"

    assert Enum.map(definition["stages"]["prepare"]["operations"], & &1["kind"]) ==
             ["activity", "waitForEvent"]

    assert Enum.map(definition["stages"]["sleep"]["operations"], & &1["kind"]) == ["sleep"]
    assert Enum.map(definition["stages"]["publish"]["operations"], & &1["kind"]) == ["activity"]
    assert definition["stages"]["publish"]["terminal"] == true
    assert definition["stages"]["expired"]["terminal"] == true
  end

  test "reader cannot select snapshot or kernel_definition directly", %{db: db} do
    for sql <- [
          "SELECT snapshot FROM inspector_gate.runs LIMIT 0",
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

  test "identifiers are validated", %{db: db} do
    for ns <- ["", 7, nil, :alpha, String.duplicate("a", 256), <<0xFF>>, "al\x00pha"] do
      assert {:error, :invalid} = Reader.definition(db, ns, "approval-demo")
    end

    for id <- ["", 7, nil, :approval, String.duplicate("a", 256), <<0xC3>>, "bad\x00id"] do
      assert {:error, :invalid} = Reader.definition(db, "alpha", id)
    end

    assert :not_found = Reader.definition(db, "alpha", "missing")
  end

  test "database failures are unavailable without driver details", %{db: db} do
    {:ok, doomed} = Postgrex.start_link(reader_opts())
    {:ok, _result} = Postgrex.query(doomed, "SELECT 1", [], timeout: 5_000)
    :ok = GenServer.stop(doomed)

    assert {:error, :unavailable} = Reader.definition(doomed, "alpha", "approval-demo")

    rendered = inspect(Reader.definition(doomed, "alpha", "approval-demo"))
    refute rendered =~ "Postgrex"
    refute rendered =~ "DBConnection"
    refute rendered =~ "ERROR"

    assert {:ok, %{stage: "publish"}} = Reader.definition(db, "alpha", "approval-demo")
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
