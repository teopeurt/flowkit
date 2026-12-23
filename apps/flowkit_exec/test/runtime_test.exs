defmodule FlowkitExec.RuntimeTest do
  @moduledoc """
  Runtime legs of the Rust `run_lease_fencing` harness: bounded attempt budget
  enforced before handler I/O, `Runtime.cleanup` terminal retention and
  `Runtime.recover_in` re-pumping of stranded Running runs.
  """

  use ExUnit.Case, async: false

  alias FlowkitExec.{ManualClock, Recorder, Runtime, TestHarness}
  alias FlowkitStore.Repo

  import FlowkitExec.TestHarness

  setup context do
    schema = fresh_schema()
    store = connect_store(schema, Map.get(context, :gate, :legacy_v1))

    on_exit(fn -> FlowkitStore.drop_schema(schema) end)

    {:ok, store: store, schema: schema}
  end

  defp tbl(schema, name), do: "\"#{schema}\".#{name}"

  defp rows(sql, args \\ []), do: Repo.query!(sql, args).rows

  defp recorder!(id), do: start_supervised!(Supervisor.child_spec({Recorder, []}, id: id))

  # --- Attempt budget enforced before handler I/O ----------------------------

  @tag gate: :native_v2
  test "budget 1: a bounded crash attempt is fenced with no second handler invocation", %{
    store: store,
    schema: schema
  } do
    {:ok, clock} = start_supervised({ManualClock, 4_000})
    prepare_pid = recorder!(:prepare)
    sink_pid = recorder!(:sink)

    seed_lease_fixture(store, "fencing-budget", "budget-crash-run", 1)

    assert {:ok, crashed} =
             FlowkitStore.claim_task_protocol(
               store,
               "fencing-budget",
               "default",
               native_protocol(),
               "crashed-worker",
               4_000,
               10
             )

    # the crashed attempt already fired its uncertain external effect
    Recorder.add_unique(sink_pid, crashed.external_activity_id)

    assert {:ok, 1} = FlowkitStore.recover_expired(store, 4_010)

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry: registry(prepare_pid, recorder!(:publish)),
        native_v2: true
      )

    assert {:ok, fenced} =
             Runtime.poll_and_execute_in(runtime, "fencing-budget", "default", "recovery-worker")

    assert fenced["status"] == "Failed"

    assert fenced["reconciliation_required"] == true,
           "uncertain crash effects must require reconciliation"

    assert Enum.any?(fenced["history"], &(&1["kind"] == "ATTEMPT_EXHAUSTED")),
           "exhaustion must record its cause: #{inspect(fenced)}"

    assert [] = Recorder.calls(prepare_pid),
           "exhausted budget forbids another handler invocation"

    assert {:ok, nil} =
             FlowkitStore.claim_task_protocol(
               store,
               "fencing-budget",
               "default",
               native_protocol(),
               "post-fence",
               4_010,
               10
             ),
           "exhaustion forbids another invocation"

    assert [_id] = Recorder.calls(sink_pid)

    assert Recorder.calls(sink_pid) |> length() == 1,
           "dedupe-sink control: no second external effect after the fence"

    # persisted: the fenced run is Failed in the store
    assert [[_revision, "Failed"]] =
             rows(
               "SELECT revision, status FROM #{tbl(schema, "runs")} WHERE run_id='budget-crash-run'"
             )
  end

  @tag gate: :native_v2
  test "budget 2: one recovery attempt is allowed and materializes its one-based attempt", %{
    store: store,
    schema: schema
  } do
    {:ok, clock} = start_supervised({ManualClock, 5_000})
    prepare_pid = start_supervised!(Recorder)

    seed_lease_fixture(store, "fencing-budget", "budget-recover-run", 2)

    assert {:ok, held} =
             FlowkitStore.claim_task_protocol(
               store,
               "fencing-budget",
               "default",
               native_protocol(),
               "held-worker",
               5_000,
               10
             )

    assert held.attempt == 1
    assert {:ok, 1} = FlowkitStore.recover_expired(store, 5_010)

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry: registry(prepare_pid, recorder!(:publish)),
        native_v2: true
      )

    assert {:ok, recovered} =
             Runtime.poll_and_execute_in(
               runtime,
               "fencing-budget",
               "default",
               "recovery-worker-2"
             )

    assert recovered["status"] != "Failed",
           "budget 2 must allow one recovery attempt: #{inspect(recovered)}"

    assert recovered["reconciliation_required"] == false

    calls = Recorder.calls(prepare_pid)
    assert length(calls) == 1, "one recovery handler invocation"

    assert [%{"request" => "native-v2", "attempt" => 2}] = calls,
           "the recovery attempt materializes its one-based attempt"

    # persisted: prepare completed and the run advanced past the activity
    assert [[_revision, status]] =
             rows(
               "SELECT revision, status FROM #{tbl(schema, "runs")} WHERE run_id='budget-recover-run'"
             )

    assert status in ["Running", "Waiting"]
  end

  # --- Runtime::cleanup over the store and terminal retention -----------------

  test "cleanup removes only terminal runs past retention and keeps active work", %{
    store: store,
    schema: schema
  } do
    {:ok, clock} = start_supervised({ManualClock, 1_000})
    ManualClock.advance(clock, 100 * 86_400_000)
    prepare_pid = recorder!(:prepare)
    publish_pid = recorder!(:publish)

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry: registry(prepare_pid, publish_pid)
      )

    for run_id <- ["cleanup-active", "cleanup-old", "cleanup-fresh"] do
      assert {:ok, _run} =
               Runtime.start(
                 runtime,
                 definition(),
                 run_id,
                 %{"request" => run_id},
                 "fencing-cleanup"
               )
    end

    # an old Failed terminal run outside the started set
    now = ManualClock.now(clock)

    failed =
      TestHarness.snapshot("fencing-cleanup", "cleanup-old-failed")
      |> Map.delete("persistence")

    failed =
      failed
      |> Map.put("status", "Failed")
      |> Map.put("updated_at", now - 31 * 86_400_000)
      |> Map.put("created_at", now - 31 * 86_400_000)

    assert {:ok, :ok} =
             FlowkitStore.create_run(store, failed, "failed-start", "failed-start-fp")

    for {run_id, operation, age_days} <- [
          {"cleanup-old", "force-complete-old", 31},
          {"cleanup-fresh", "force-complete-fresh", 0}
        ] do
      current = read_run!(store, "fencing-cleanup", run_id)

      terminal =
        current
        |> Map.put("status", "Completed")
        |> Map.put("terminal_output", %{"run" => run_id})
        |> Map.put("revision", current["revision"] + 1)
        |> Map.put("updated_at", now - age_days * 86_400_000)

      assert {:ok, %FlowkitStore.CommitResult{replayed: false}} =
               FlowkitStore.commit(
                 store,
                 commit_req(run_id, current["revision"], operation, terminal, [], %{
                   "terminal" => true
                 })
               )
    end

    # Two terminal runs sit past retention: cleanup-old and the old Failed run.
    # Everything else is active or fresh and must survive.
    assert {:ok, 2} = Runtime.cleanup(runtime)

    assert rows("SELECT run_id FROM #{tbl(schema, "runs")} ORDER BY run_id") == [
             ["cleanup-active"],
             ["cleanup-fresh"]
           ]

    assert {:ok, active} =
             FlowkitStore.read_run(store, %FlowkitStore.RunKey{
               namespace: "fencing-cleanup",
               run_id: "cleanup-active"
             })

    assert active["status"] == "Running"

    assert {:ok, %FlowkitStore.Task{}} =
             FlowkitStore.claim_task(
               store,
               "fencing-cleanup",
               "default",
               "post-cleanup-worker",
               ManualClock.now(clock),
               10
             ),
           "cleanup never removes active work"
  end

  # --- Runtime.recover_in: stranded Running runs at committed boundaries ------

  test "recover_in re-pumps stranded Running runs after a committed completion was discarded", %{
    store: store,
    schema: schema
  } do
    {:ok, clock} = start_supervised({ManualClock, 1_000})
    prepare_pid = recorder!(:prepare)
    publish_pid = recorder!(:publish)

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry: registry(prepare_pid, publish_pid)
      )

    assert {:ok, _run} =
             Runtime.start(
               runtime,
               definition(),
               "recover-run",
               %{"request" => "purchase-42"},
               "fencing-recover"
             )

    # claim + complete prepare, advancing the run to the publish activity, but
    # discard the follow-up pump (crash between commit and pump)
    assert {:ok, prepare} =
             FlowkitStore.claim_task(store, "fencing-recover", "default", "worker-a", 1_000, 50)

    current = read_run!(store, "fencing-recover", "recover-run")

    advanced =
      current
      |> put_in(["activities", "prepare:prepare:0", "result"], %{
        "prepared" => %{"request" => "purchase-42"}
      })
      |> put_in(["activities", "prepare:prepare:0", "attempt"], 1)
      |> Map.put("stage", "publish")
      |> Map.put("operation_index", 0)
      |> Map.put("revision", current["revision"] + 1)
      |> Map.put("updated_at", 1_040)
      |> Map.put(
        "history",
        current["history"] ++
          [
            %{
              "sequence" => length(current["history"]),
              "at" => 1_040,
              "kind" => "activity.completed",
              "data" => %{"occurrenceId" => "prepare:prepare:0"}
            }
          ]
      )

    assert {:ok, %FlowkitStore.CommitResult{replayed: false}} =
             FlowkitStore.complete_task(
               store,
               complete_req(prepare, 1_040, current["revision"], advanced, "prepare-complete", %{
                 "prepared" => %{"request" => "purchase-42"}
               })
             )

    # persisted: the run is stranded — Running, at the publish boundary, with
    # no queued work
    assert [] = rows("SELECT 1 FROM #{tbl(schema, "tasks")}")
    stranded = read_run!(store, "fencing-recover", "recover-run")
    assert stranded["status"] == "Running"
    assert stranded["stage"] == "publish"

    assert {:ok, 1} = Runtime.recover_in(runtime, "fencing-recover")

    # the pump enqueued the publish task; persisted and claimable again
    assert {:ok, publish} =
             FlowkitStore.claim_task(store, "fencing-recover", "default", "worker-b", 1_060, 50)

    assert publish.handler == "publish.v1"

    # other namespaces hold nothing to inspect
    assert {:ok, 0} = Runtime.recover_in(runtime, "other-namespace")

    # terminal runs are not re-pumped
    current = read_run!(store, "fencing-recover", "recover-run")

    terminal =
      current
      |> Map.put("status", "Completed")
      |> Map.put("terminal_output", %{"published" => true})
      |> Map.put("revision", current["revision"] + 1)
      |> Map.put("updated_at", 1_070)

    assert {:ok, %FlowkitStore.CommitResult{replayed: false}} =
             FlowkitStore.complete_task(
               store,
               complete_req(publish, 1_070, current["revision"], terminal, "publish-complete", %{
                 "published" => true
               })
             )

    assert {:ok, 0} = Runtime.recover_in(runtime, "fencing-recover")
  end
end
