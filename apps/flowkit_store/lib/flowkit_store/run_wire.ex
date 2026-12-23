defmodule FlowkitStore.RunWire do
  @moduledoc """
  Run-snapshot wire translation at the PostgreSQL boundary.

  The store persists the snapshot the Rust engine can read verbatim
  (`crates/flowkit-runtime` `RunSnapshot`): the pin carries the native engine
  marker and camelCase identity keys (`workflowId`, `runId`, `definitionId`),
  while the interpreter inside this codebase works on the internal snake_case
  spelling. The pinned definition snapshot and every other field pass through
  untouched, so the canonical definition hash and the observable wire shape are
  exactly what the Rust `RunPin`/`RunSnapshot` serde round-trips.

  `encode/1` maps an internal snapshot to the wire shape before any INSERT or
  UPDATE; `decode/1` maps a stored snapshot back to the internal shape after
  any SELECT. Snapshots that already carry the target spelling are returned
  unchanged, so both engines' rows survive a round trip byte-for-byte at the
  JSONB level (key order is normalized by PostgreSQL itself).
  """

  @native_engine "native"

  @spec encode(map()) :: map()
  def encode(%{} = run) do
    run =
      case run["pin"] do
        %{} = pin when not is_struct(pin) and is_map_key(pin, "workflow_id") ->
          %{run | "pin" => wire_pin(pin)}

        _ ->
          run
      end

    # The Rust wire omits a legacy persistence block entirely; a JSON null
    # fails `RunSnapshot` deserialization on the Rust side.
    case Map.get(run, "persistence") do
      nil -> Map.delete(run, "persistence")
      _persistence -> run
    end
  end

  def encode(other), do: other

  @spec decode(map()) :: map()
  def decode(%{} = run) do
    case run["pin"] do
      %{} = pin when not is_struct(pin) and is_map_key(pin, "workflowId") ->
        %{run | "pin" => internal_pin(pin)}

      _ ->
        run
    end
  end

  def decode(other), do: other

  # The Rust wire adds the engine marker and renames only the three identity
  # keys; version/definition_hash/handler_registry_version stay snake_case.
  defp wire_pin(pin) do
    %{
      "engine" => @native_engine,
      "namespace" => pin["namespace"],
      "workflowId" => pin["workflow_id"],
      "runId" => pin["run_id"],
      "definitionId" => pin["definition_id"],
      "version" => pin["version"],
      "definition_hash" => pin["definition_hash"],
      "handler_registry_version" => pin["handler_registry_version"],
      "snapshot" => pin["snapshot"]
    }
  end

  defp internal_pin(pin) do
    %{
      "namespace" => pin["namespace"],
      "workflow_id" => pin["workflowId"],
      "run_id" => pin["runId"],
      "definition_id" => pin["definitionId"],
      "version" => pin["version"],
      "definition_hash" => pin["definition_hash"],
      "handler_registry_version" => pin["handler_registry_version"],
      "snapshot" => pin["snapshot"]
    }
  end
end
