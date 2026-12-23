defmodule FlowkitStore.LeaseHarness do
  @moduledoc """
  Helpers ported from the Rust `run_lease_fencing` harness
  (`crates/flowkit-runtime/tests/shared/sql_contract.rs`): native v2 lease
  fixtures with an explicit attempt budget, status runs for claim-eligibility
  vectors, and completion-request builders.
  """

  alias FlowkitStore.{CommitRequest, CompleteTaskRequest, CommitResult, RunKey, Task}

  require ExUnit.Assertions
  import ExUnit.Assertions

  @approval_hash "sha256:5927d5656bcaf75b783a92c0d9dedac0d9aba005c4aa65b4dfd27d29fed34076"
  @native_protocol "flowkit.native.protocol/v2"

  def repo_url, do: Application.fetch_env!(:flowkit_store, FlowkitStore.Repo)[:url]

  def approval_hash, do: @approval_hash

  def native_protocol, do: @native_protocol

  @doc "The pinned approval definition (port of the Rust `fixture()` snapshot)."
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

  def snapshot(namespace, run_id, overrides \\ %{}) do
    Map.merge(
      %{
        "pin" => %{
          "namespace" => namespace,
          "workflow_id" => "approval",
          "run_id" => run_id,
          "definition_id" => "approval-v1",
          "version" => 1,
          "definition_hash" => @approval_hash,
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

  def input_template do
    %{
      "version" => 2,
      "value" => %{"request" => "native-v2", "attempt" => %{"ref" => "$.run.attemptCount"}},
      "attemptSlots" => ["/attempt"]
    }
  end

  def v2_task(namespace, run_id, overrides \\ %{}) do
    struct!(
      Task,
      Map.merge(
        %{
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
        },
        overrides
      )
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

    task = v2_task(namespace, run_id)
    next = Map.put(snapshot, "revision", 1)

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(
               store,
               commit_req(run_id, 0, "#{run_id}-queue", next, [task], %{"queued" => true})
             )

    {snapshot, task}
  end

  @doc "Native v2 run in an explicit (possibly non-Running) status with one queued task."
  def seed_status_run(store, namespace, run_id, status) do
    snapshot =
      snapshot(namespace, run_id)
      |> Map.put("status", status)
      |> put_in(["persistence", "execution", "attemptBudget"], 3)

    assert {:ok, :ok} =
             FlowkitStore.create_run(store, snapshot, "#{run_id}-start", "lease-eligibility-seed")

    task = v2_task(namespace, run_id)
    next = Map.put(snapshot, "revision", 1)

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(
               store,
               commit_req(run_id, 0, "#{run_id}-queue", next, [task], %{"queued" => true})
             )

    task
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

  def completion_request(task, current, operation_id, now) do
    updated =
      current
      |> Map.put("revision", current["revision"] + 1)
      |> Map.put("updated_at", now)

    %CompleteTaskRequest{
      task: task,
      now: now,
      expected_revision: current["revision"],
      run: updated,
      operation_id: operation_id,
      fingerprint: operation_id,
      add_tasks: [],
      result: %{"completed" => true}
    }
  end

  def fresh_revision(store, namespace, run_id) do
    assert {:ok, run} =
             FlowkitStore.read_run(store, %RunKey{namespace: namespace, run_id: run_id})

    run
  end
end
