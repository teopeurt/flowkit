defmodule FlowkitExecutor.StartRunRequest do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.StartRunRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:namespace, 1, type: :string)
  field(:run_id, 2, type: :string, json_name: "runId")
  field(:definition_json, 3, type: :string, json_name: "definitionJson")
  field(:input_json, 4, type: :string, json_name: "inputJson")
end

defmodule FlowkitExecutor.StartRunResponse do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.StartRunResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:run_json, 1, type: :string, json_name: "runJson")
end

defmodule FlowkitExecutor.SignalRequest do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.SignalRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:namespace, 1, type: :string)
  field(:run_id, 2, type: :string, json_name: "runId")
  field(:event_id, 3, type: :string, json_name: "eventId")
  field(:occurrence_id, 4, type: :string, json_name: "occurrenceId")
  field(:event_type, 5, type: :string, json_name: "eventType")
  field(:correlation, 6, type: :string)
  field(:payload_json, 7, type: :string, json_name: "payloadJson")
end

defmodule FlowkitExecutor.SignalResponse do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.SignalResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:run_json, 1, type: :string, json_name: "runJson")
end

defmodule FlowkitExecutor.PollRequest do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.PollRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:namespace, 1, type: :string)
  field(:queue, 2, type: :string)
  field(:worker, 3, type: :string)
end

defmodule FlowkitExecutor.PollResponse do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.PollResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:run_json, 1, type: :string, json_name: "runJson")
end

defmodule FlowkitExecutor.TickRequest do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.TickRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:namespace, 1, type: :string)
  field(:run_id, 2, type: :string, json_name: "runId")
end

defmodule FlowkitExecutor.TickResponse do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.TickResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:run_json, 1, type: :string, json_name: "runJson")
end

defmodule FlowkitExecutor.CancelRequest do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.CancelRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:namespace, 1, type: :string)
  field(:run_id, 2, type: :string, json_name: "runId")
end

defmodule FlowkitExecutor.CancelResponse do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.CancelResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:run_json, 1, type: :string, json_name: "runJson")
end

defmodule FlowkitExecutor.StatusRequest do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.StatusRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:namespace, 1, type: :string)
  field(:run_id, 2, type: :string, json_name: "runId")
end

defmodule FlowkitExecutor.StatusResponse do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.StatusResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:run_json, 1, type: :string, json_name: "runJson")
  field(:kernel_state_json, 2, type: :string, json_name: "kernelStateJson")
end

defmodule FlowkitExecutor.StreamEventsRequest do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.StreamEventsRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:namespace, 1, type: :string)
  field(:run_id, 2, type: :string, json_name: "runId")
  field(:since_sequence, 3, type: :uint64, json_name: "sinceSequence")
  field(:max_events, 4, type: :uint64, json_name: "maxEvents")
  field(:timeout_ms, 5, type: :uint64, json_name: "timeoutMs")
end

defmodule FlowkitExecutor.RunEvent do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.RunEvent",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:kind, 1, type: :string)
  field(:sequence, 2, type: :uint64)
  field(:history_json, 3, type: :string, json_name: "historyJson")
  field(:run_json, 4, type: :string, json_name: "runJson")
end

defmodule FlowkitExecutor.WorkRequest do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.WorkRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:namespace, 1, type: :string)
  field(:run_id, 2, type: :string, json_name: "runId")
  field(:worker, 3, type: :string)
end

defmodule FlowkitExecutor.WorkResponse do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.WorkResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:run_json, 1, type: :string, json_name: "runJson")
  field(:worked, 2, type: :bool)
end

defmodule FlowkitExecutor.UpdateRequest do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.UpdateRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:namespace, 1, type: :string)
  field(:run_id, 2, type: :string, json_name: "runId")
  field(:operation_id, 3, type: :string, json_name: "operationId")
  field(:expected_revision, 4, type: :string, json_name: "expectedRevision")
  field(:action, 5, type: :string)
  field(:project_id, 6, type: :string, json_name: "projectId")
  field(:card_id, 7, type: :string, json_name: "cardId")
  field(:authorization, 8, type: :string)
  field(:note, 9, type: :string)
end

defmodule FlowkitExecutor.UpdateResponse do
  @moduledoc false

  use Protobuf,
    full_name: "flowkit_executor.UpdateResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:run_json, 1, type: :string, json_name: "runJson")
end

defmodule FlowkitExecutor.Executor.Service do
  @moduledoc false

  use GRPC.Service, name: "flowkit_executor.Executor", protoc_gen_elixir_version: "0.17.1"

  rpc(:StartRun, FlowkitExecutor.StartRunRequest, FlowkitExecutor.StartRunResponse)

  rpc(:Signal, FlowkitExecutor.SignalRequest, FlowkitExecutor.SignalResponse)

  rpc(:Poll, FlowkitExecutor.PollRequest, FlowkitExecutor.PollResponse)

  rpc(:Tick, FlowkitExecutor.TickRequest, FlowkitExecutor.TickResponse)

  rpc(:Cancel, FlowkitExecutor.CancelRequest, FlowkitExecutor.CancelResponse)

  rpc(:Status, FlowkitExecutor.StatusRequest, FlowkitExecutor.StatusResponse)

  rpc(:StreamEvents, FlowkitExecutor.StreamEventsRequest, stream(FlowkitExecutor.RunEvent))

  rpc(:StartKernel, FlowkitExecutor.StartRunRequest, FlowkitExecutor.StartRunResponse)

  rpc(:Work, FlowkitExecutor.WorkRequest, FlowkitExecutor.WorkResponse)

  rpc(:Update, FlowkitExecutor.UpdateRequest, FlowkitExecutor.UpdateResponse)
end

defmodule FlowkitExecutor.Executor.Stub do
  @moduledoc false

  use GRPC.Stub, service: FlowkitExecutor.Executor.Service
end
