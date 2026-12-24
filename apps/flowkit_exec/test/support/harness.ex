defmodule FlowkitExec.TestHarness do
  @moduledoc """
  Runtime-harness helpers ported from the Rust `run_lease_fencing` harness:
  the pinned approval definition, native v2 lease fixtures with an explicit
  attempt budget, and the `NativeEffects` handler registry.
  """

  alias FlowkitExec.{Recorder, Registry}
  alias FlowkitStore.{CommitRequest, CompleteTaskRequest, CommitResult, Task}

  require ExUnit.Assertions
  import ExUnit.Assertions

  def definition_hash do
    {:ok, hash} = FlowkitLang.Canonical.sha256_pin(definition())
    hash
  end

  @native_protocol FlowkitStore.native_task_protocol()

  def repo_url, do: Application.fetch_env!(:flowkit_store, FlowkitStore.Repo)[:url]

  def fresh_schema, do: "flowkit_e4_" <> Integer.to_string(System.unique_integer([:positive]))

  def connect_store(schema, gate \\ :legacy_v1) do
    assert {:ok, store} = FlowkitStore.connect(repo_url(), schema, gate: gate)
    store
  end

  def native_protocol, do: @native_protocol

  @doc "The pinned approval definition (port of the Rust `fixture()`)."
  def definition do
    %{
      "format" => "flowkit.durable/v1",
      "workflow_id" => "approval",
      "definition_id" => "approval-v1",
      "version" => 1,
      "initial_stage" => "prepare",
      "capabilities" => ["durable-activities", "retries", "events", "waits", "timers", "status"],
      "stages" => %{
        "prepare" => %{
          "operations" => [
            %{
              "kind" => "activity",
              "id" => "prepare",
              "handler" => "prepare.v1",
              "input" => %{"request" => %{"ref" => "$.input.request"}},
              "retry" => %{"maxAttempts" => 2, "backoffMs" => 100, "maxBackoffMs" => 1000},
              "timeoutMs" => 5000
            },
            %{
              "kind" => "waitForEvent",
              "id" => "approval",
              "eventType" => "approval.received",
              "correlation" => %{"ref" => "$.run.runId"},
              "deadlineMs" => 60_000,
              "onSuccess" => "sleep",
              "onExpiry" => "expired"
            }
          ]
        },
        "publish" => %{
          "terminal" => true,
          "operations" => [
            %{
              "kind" => "activity",
              "id" => "publish",
              "handler" => "publish.v1",
              "input" => %{"prepared" => %{"ref" => "$.activities.prepare.result"}},
              "retry" => %{"maxAttempts" => 1, "backoffMs" => 0, "maxBackoffMs" => 0},
              "timeoutMs" => 5000
            }
          ]
        },
        "sleep" => %{
          "operations" => [
            %{"kind" => "sleep", "id" => "cooldown", "durationMs" => 1000, "next" => "publish"}
          ]
        },
        "expired" => %{"terminal" => true}
      }
    }
  end

  def input_template do
    %{
      "version" => 2,
      "value" => %{"request" => "native-v2", "attempt" => %{"ref" => "$.run.attemptCount"}},
      "attemptSlots" => ["/attempt"]
    }
  end

  def snapshot(namespace, run_id, overrides \\ %{}) do
    Map.merge(
      %{
        "pin" => %{
          "namespace" => namespace,
          "workflow_id" => "approval",
          "run_id" => run_id,
          "definition_id" => "approval-v1",
          "version" => 1,
          "definition_hash" => definition_hash(),
          "handler_registry_version" => "handlers-v1",
          "snapshot" => definition()
        },
        "input" => %{"request" => "native-v2", "literal" => "frozen"},
        "status" => "Running",
        "stage" => "prepare",
        "operation_index" => 0,
        "revision" => 0,
        "activities" => %{},
        "history" => [],
        "projections" => %{},
        "occurrence_counters" => %{},
        "signal_inbox" => [],
        "wait" => nil,
        "timer" => nil,
        "terminal_output" => nil,
        "reconciliation_required" => false,
        "created_at" => 1_000,
        "updated_at" => 1_000,
        "persistence" => %{
          "inputVersion" => 2,
          "policyVersion" => 2,
          "branchVersion" => 2,
          "execution" => %{"version" => 2, "attemptBudget" => nil, "branchExecution" => false}
        }
      },
      overrides
    )
  end

  @doc "Native v2 run + one queued prepare task with an explicit attempt budget."
  def seed_lease_fixture(store, namespace, run_id, attempt_budget) do
    snapshot =
      snapshot(namespace, run_id)
      |> put_in(["persistence", "execution", "attemptBudget"], attempt_budget)
      |> Map.put("activities", %{
        "prepare:prepare:0" => %{
          "occurrence_id" => "prepare:prepare:0",
          "handler" => "prepare.v1",
          "attempt" => 0,
          "result" => nil,
          "last_error" => nil
        }
      })

    assert {:ok, :ok} =
             FlowkitStore.create_run(store, snapshot, "#{run_id}-start", "lease-fencing-seed")

    task = %Task{
      namespace: namespace,
      run_id: run_id,
      occurrence_id: "prepare:prepare:0",
      attempt: 1,
      queue: "default",
      external_activity_id: "#{namespace}:#{run_id}:prepare:prepare:0",
      handler: "prepare.v1",
      registry_version: "handlers-v1",
      input: %{"request" => "native-v2", "attempt" => 0},
      available_at: 1_000,
      lease: nil,
      protocol: @native_protocol,
      input_version: 2,
      input_template: input_template()
    }

    next = Map.put(snapshot, "revision", 1)

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(
               store,
               commit_req(run_id, 0, "#{run_id}-queue", next, [task], %{"queued" => true})
             )

    task
  end

  @doc "The `NativeEffects` registry: prepare/publish handlers recording their inputs."
  def registry(prepare_pid, publish_pid) do
    Registry.new("handlers-v1", %{
      "prepare.v1" => fn call ->
        Recorder.record(prepare_pid, call.input)

        {:ok,
         %{
           "request" => call.input["request"],
           "attempt" => call.input["attempt"],
           "frozen" => call.input["frozen"]
         }}
      end,
      "publish.v1" => fn call ->
        Recorder.record(publish_pid, call.input)
        {:ok, %{"published" => true}}
      end
    })
  end

  def commit_req(run_id, expected, op, run, tasks \\ [], result \\ nil) do
    %CommitRequest{
      run_id: run_id,
      expected_revision: expected,
      operation_id: op,
      fingerprint: op,
      run: run,
      add_tasks: tasks,
      result: result
    }
  end

  def complete_req(task, now, expected, run, op, result \\ nil) do
    %CompleteTaskRequest{
      task: task,
      now: now,
      expected_revision: expected,
      run: run,
      operation_id: op,
      fingerprint: op,
      add_tasks: [],
      result: result
    }
  end

  def read_run!(store, namespace, run_id) do
    assert {:ok, run} =
             FlowkitStore.read_run(store, %FlowkitStore.RunKey{
               namespace: namespace,
               run_id: run_id
             })

    run
  end
end
