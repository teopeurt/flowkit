defmodule FlowkitStore.StoreTest do
  use ExUnit.Case, async: false

  alias FlowkitStore.{
    CommitRequest,
    CompleteTaskRequest,
    CommitResult,
    Error,
    Lease,
    Repo,
    RunKey,
    Task,
    Transport
  }

  @legacy_protocol "flowkit.native.protocol/v1"
  @native_protocol "flowkit.native.protocol/v2"
  @approval_hash "sha256:5927d5656bcaf75b783a92c0d9dedac0d9aba005c4aa65b4dfd27d29fed34076"
  @retention_ms 30 * 86_400_000

  setup context do
    schema = "flowkit_e3_" <> Integer.to_string(System.unique_integer([:positive]))
    gate = Map.get(context, :gate, :legacy_v1)
    {:ok, store} = FlowkitStore.connect(url(), schema, gate: gate)

    on_exit(fn -> FlowkitStore.drop_schema(schema) end)

    {:ok, store: store, schema: schema}
  end

  # ---------------------------------------------------------------- helpers --

  defp url, do: Application.fetch_env!(:flowkit_store, FlowkitStore.Repo)[:url]

  defp rows(sql, args \\ []) do
    Repo.query!(sql, args).rows
  end

  defp tbl(schema, name), do: "\"#{schema}\".#{name}"

  defp run_row(schema, run_id) do
    rows("SELECT revision, status FROM #{tbl(schema, "runs")} WHERE run_id=$1", [run_id])
  end

  defp task_rows(schema) do
    rows(
      "SELECT queue, protocol, lease_owner, lease_token, lease_expires_at, attempt, input FROM #{tbl(schema, "tasks")} ORDER BY occurrence_id"
    )
  end

  defp op_count(schema, run_id) do
    rows("SELECT count(*) FROM #{tbl(schema, "operations")} WHERE run_id=$1", [run_id])
    |> hd
    |> hd
  end

  defp columns(schema, table) do
    rows(
      "SELECT column_name FROM information_schema.columns WHERE table_schema=$1 AND table_name=$2 ORDER BY ordinal_position",
      [schema, table]
    )
    |> Enum.map(&hd/1)
  end

  defp snapshot(ns, run_id, overrides \\ %{}) do
    Map.merge(
      %{
        "pin" => %{
          "namespace" => ns,
          "workflow_id" => "w",
          "run_id" => run_id,
          "definition_id" => "d",
          "version" => 1,
          "definition_hash" => @approval_hash,
          "handler_registry_version" => "handlers-v1",
          "snapshot" => %{
            "format" => "flowkit.durable/v1",
            "workflow_id" => "w",
            "definition_id" => "d",
            "version" => 1,
            "initial_stage" => "prepare",
            "stages" => %{"prepare" => %{}},
            "capabilities" => []
          }
        },
        "input" => %{"request" => "purchase-42"},
        "status" => "Running",
        "stage" => "prepare",
        "operation_index" => 0,
        "revision" => 0,
        "activities" => %{},
        "history" => [],
        "projections" => %{},
        "created_at" => 1_000,
        "updated_at" => 1_000
      },
      overrides
    )
  end

  defp legacy_task(ns, run_id, overrides \\ %{}) do
    struct!(
      Task,
      Map.merge(
        %{
          namespace: ns,
          run_id: run_id,
          occurrence_id: "prepare:prepare:0",
          attempt: 1,
          queue: "default",
          external_activity_id: "#{ns}:#{run_id}:prepare:prepare:0",
          handler: "prepare.v1",
          registry_version: "handlers-v1",
          input: %{"request" => "purchase-42"},
          available_at: 1_000,
          lease: nil,
          protocol: @legacy_protocol,
          input_version: 1,
          input_template: nil
        },
        overrides
      )
    )
  end

  defp v2_task(ns, run_id, overrides \\ %{}) do
    template = %{
      "version" => 2,
      "value" => %{"request" => "native-v2", "attempt" => %{"ref" => "$.run.attemptCount"}},
      "attemptSlots" => ["/attempt"]
    }

    struct!(
      Task,
      Map.merge(
        %{
          namespace: ns,
          run_id: run_id,
          occurrence_id: "prepare:prepare:0",
          attempt: 1,
          queue: "default",
          external_activity_id: "#{ns}:#{run_id}:prepare:prepare:0",
          handler: "prepare.v1",
          registry_version: "handlers-v1",
          input: %{"request" => "native-v2", "attempt" => 0},
          available_at: 1_000,
          lease: nil,
          protocol: @native_protocol,
          input_version: 2,
          input_template: template
        },
        overrides
      )
    )
  end

  defp native_persistence do
    %{
      "inputVersion" => 2,
      "policyVersion" => 2,
      "branchVersion" => 2,
      "execution" => %{"version" => 2, "attemptBudget" => 3, "branchExecution" => false}
    }
  end

  defp commit_req(run_id, expected, op, run, tasks \\ [], result \\ nil) do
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

  defp complete_req(task, now, expected, run, op, result \\ nil) do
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

  defp seeded_run(store, ns, run_id, overrides \\ %{}) do
    assert {:ok, :ok} =
             FlowkitStore.create_run(store, snapshot(ns, run_id, overrides), "seed", "seed-fp")

    overrides
  end

  defp seeded_task(store, ns, run_id, task_overrides \\ %{}) do
    run = snapshot(ns, run_id, %{"revision" => 1})
    task = legacy_task(ns, run_id, task_overrides)

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(
               store,
               commit_req(run_id, 0, "queue", run, [task], %{"queued" => true})
             )

    task
  end

  # ------------------------------------------------------------------ tests --

  test "connect applies migrations idempotently and rejects bad identifiers", %{schema: schema} do
    assert {:ok, %FlowkitStore{schema: ^schema, gate: :legacy_v1}} =
             FlowkitStore.connect(url(), schema)

    assert {:error, %Error{kind: :storage}} = FlowkitStore.connect(url(), "bad-name")
    assert {:error, %Error{kind: :storage}} = FlowkitStore.connect(url(), "")

    assert rows("SELECT version FROM #{tbl(schema, "schema_migrations")} ORDER BY version") == [
             [1],
             [2]
           ]

    # migration coverage mirrors the Rust tables
    for table <- ["runs", "operations", "tasks", "branch_plans", "branch_tasks", "branch_joins"] do
      assert [[count]] =
               rows(
                 "SELECT count(*) FROM information_schema.tables WHERE table_schema=$1 AND table_name=$2",
                 [
                   schema,
                   table
                 ]
               )

      assert count == 1
    end
  end

  test "portable approval replay persists durable effects end to end", %{
    store: store,
    schema: schema
  } do
    # start
    assert {:ok, :ok} =
             FlowkitStore.create_run(
               store,
               snapshot("portable", "portable-run"),
               "start",
               "start-fp"
             )

    # queue prepare via commit
    run1 = snapshot("portable", "portable-run", %{"revision" => 1})

    assert {:ok, %CommitResult{replayed: false, result: %{"queued" => true}}} =
             FlowkitStore.commit(
               store,
               commit_req(
                 "portable-run",
                 0,
                 "queue-prepare",
                 run1,
                 [
                   legacy_task("portable", "portable-run")
                 ],
                 %{"queued" => true}
               )
             )

    # persisted: task row with the bare legacy physical queue, unleased
    assert [["default", @legacy_protocol, nil, nil, nil, 1, %{"request" => "purchase-42"}]] =
             task_rows(schema)

    # claim prepare (attempt 1, lease)
    assert {:ok, prepare} =
             FlowkitStore.claim_task(store, "portable", "default", "worker-a", 1_000, 50)

    assert prepare.attempt == 1
    assert prepare.queue == "default"
    assert %Lease{owner: "worker-a"} = prepare.lease
    assert prepare.lease.expires_at == 1_050

    # complete prepare -> waiting on approval
    run2 =
      snapshot("portable", "portable-run", %{
        "revision" => 2,
        "updated_at" => 1_040,
        "status" => "Waiting",
        "stage" => "await-approval",
        "wait" => %{"occurrence_id" => "prepare:approval", "deadline" => 2_000},
        "history" => [%{"kind" => "activity.completed", "occurrence_id" => "prepare:prepare:0"}]
      })

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.complete_task(
               store,
               complete_req(prepare, 1_040, 1, run2, "prepare-complete", %{
                 "prepared" => %{"request" => "purchase-42"}
               })
             )

    # persisted effects: revision 2, waiting, task row deleted, operations recorded
    assert [[2, "Waiting"]] = run_row(schema, "portable-run")
    assert [] = task_rows(schema)
    assert op_count(schema, "portable-run") == 3

    assert {:ok, stored} =
             FlowkitStore.read_run(store, %RunKey{namespace: "portable", run_id: "portable-run"})

    assert stored["status"] == "Waiting"
    assert stored["revision"] == 2

    # early approval signal buffered (run stays waiting, history appends)
    run3 =
      snapshot("portable", "portable-run", %{
        "revision" => 3,
        "updated_at" => 1_050,
        "status" => "Waiting",
        "stage" => "await-approval",
        "wait" => %{"occurrence_id" => "prepare:approval", "deadline" => 2_000},
        "history" => [
          %{"kind" => "activity.completed", "occurrence_id" => "prepare:prepare:0"},
          %{"kind" => "event.received", "occurrence_id" => "prepare:approval"}
        ]
      })

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(
               store,
               commit_req("portable-run", 2, "early-approval", run3, [], %{"signal" => "buffered"})
             )

    # duplicate identical signal replays without a new write
    assert {:ok, %CommitResult{replayed: true, result: %{"signal" => "buffered"}}} =
             FlowkitStore.commit(
               store,
               commit_req("portable-run", 2, "early-approval", run3, [], %{"signal" => "buffered"})
             )

    assert op_count(schema, "portable-run") == 4

    # conflicting fingerprint on the same operation id
    run4_conflict = snapshot("portable", "portable-run", %{"revision" => 4})

    assert {:error, %Error{kind: :duplicate_operation}} =
             FlowkitStore.commit(store, %CommitRequest{
               run_id: "portable-run",
               expected_revision: 3,
               operation_id: "early-approval",
               fingerprint: "different-input",
               run: run4_conflict,
               add_tasks: [],
               result: nil
             })

    # timer resolution -> running again with a publish task
    run4 =
      snapshot("portable", "portable-run", %{
        "revision" => 4,
        "updated_at" => 2_200,
        "status" => "Running",
        "stage" => "publish",
        "wait" => nil,
        "timer" => %{"occurrence_id" => "publish-cooldown", "deadline" => 2_000},
        "history" => [
          %{"kind" => "activity.completed", "occurrence_id" => "prepare:prepare:0"},
          %{"kind" => "event.received", "occurrence_id" => "prepare:approval"},
          %{"kind" => "timer.fired", "occurrence_id" => "publish-cooldown"}
        ]
      })

    publish_task =
      legacy_task("portable", "portable-run", %{
        occurrence_id: "publish:publish:0",
        external_activity_id: "portable:portable-run:publish:publish:0",
        handler: "publish.v1",
        available_at: 2_200
      })

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(
               store,
               commit_req("portable-run", 3, "timer-resolution", run4, [publish_task], %{
                 "resolved" => "timer"
               })
             )

    # claim publish, complete -> terminal completed
    assert {:ok, publish} =
             FlowkitStore.claim_task(store, "portable", "default", "worker-c", 2_200, 50)

    assert publish.handler == "publish.v1"

    run5 =
      snapshot("portable", "portable-run", %{
        "revision" => 5,
        "updated_at" => 2_240,
        "status" => "Completed",
        "stage" => "published",
        "wait" => nil,
        "timer" => nil,
        "terminal_output" => %{"published" => true},
        "history" => [
          %{"kind" => "activity.completed", "occurrence_id" => "prepare:prepare:0"},
          %{"kind" => "event.received", "occurrence_id" => "prepare:approval"},
          %{"kind" => "timer.fired", "occurrence_id" => "publish-cooldown"},
          %{"kind" => "activity.completed", "occurrence_id" => "publish:publish:0"}
        ]
      })

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.complete_task(
               store,
               complete_req(publish, 2_240, 4, run5, "publish-complete", %{"published" => true})
             )

    assert [[5, "Completed"]] = run_row(schema, "portable-run")
    assert [] = task_rows(schema)

    # fresh reopen sees the terminal run; no more claimable work
    assert {:ok, fresh} =
             FlowkitStore.read_run(store, %RunKey{namespace: "portable", run_id: "portable-run"})

    assert fresh["status"] == "Completed"

    assert {:ok, nil} =
             FlowkitStore.claim_task(store, "portable", "default", "late-worker", 2_300, 50)

    # replay of an old operation still answers idempotently after terminal
    assert {:ok,
            %CommitResult{replayed: true, result: %{"prepared" => %{"request" => "purchase-42"}}}} =
             FlowkitStore.commit(
               store,
               commit_req("portable-run", 1, "prepare-complete", run2, [], %{
                 "prepared" => %{"request" => "purchase-42"}
               })
             )
  end

  test "create_run replays identical fingerprints and conflicts otherwise", %{store: store} do
    run = snapshot("seed", "seed-run")

    assert {:ok, :ok} = FlowkitStore.create_run(store, run, "seed", "fp-1")
    assert {:ok, :ok} = FlowkitStore.create_run(store, run, "seed", "fp-1")

    assert {:error, %Error{kind: :duplicate_operation}} =
             FlowkitStore.create_run(store, run, "seed", "fp-2")
  end

  test "commit enforces expected revision CAS and operation replay", %{
    store: store,
    schema: schema
  } do
    seeded_run(store, "cas", "cas-run")
    run1 = snapshot("cas", "cas-run", %{"revision" => 1})

    assert {:ok, %CommitResult{replayed: false, result: %{"winner" => true}}} =
             FlowkitStore.commit(
               store,
               commit_req("cas-run", 0, "op-1", run1, [], %{"winner" => true})
             )

    assert {:ok, %CommitResult{replayed: true, result: %{"winner" => true}, run: replayed}} =
             FlowkitStore.commit(
               store,
               commit_req("cas-run", 0, "op-1", run1, [], %{"winner" => true})
             )

    assert replayed["revision"] == 1
    assert op_count(schema, "cas-run") == 2

    assert {:error, %Error{kind: :conflict, expected: 0, actual: 1}} =
             FlowkitStore.commit(
               store,
               commit_req("cas-run", 0, "op-2", snapshot("cas", "cas-run", %{"revision" => 2}))
             )

    assert {:error, %Error{kind: :conflict, expected: 2, actual: 1}} =
             FlowkitStore.commit(
               store,
               commit_req("cas-run", 1, "op-3", snapshot("cas", "cas-run", %{"revision" => 3}))
             )

    assert {:error, %Error{kind: :not_found}} =
             FlowkitStore.commit(
               store,
               commit_req("missing", 0, "op-4", snapshot("cas", "missing", %{"revision" => 1}))
             )
  end

  test "commit fences pin and history rewrites", %{store: store} do
    seeded_run(store, "fence", "fence-run")
    run1 = snapshot("fence", "fence-run", %{"revision" => 1, "history" => [%{"kind" => "a"}]})

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(store, commit_req("fence-run", 0, "op-1", run1))

    tampered_pin = Map.merge(run1["pin"], %{"definition_hash" => "sha256:deadbeef"})

    tampered =
      snapshot("fence", "fence-run", %{
        "revision" => 2,
        "history" => [%{"kind" => "a"}, %{"kind" => "b"}]
      })
      |> Map.put("pin", tampered_pin)

    assert {:error, %Error{kind: :pin_mismatch}} =
             FlowkitStore.commit(store, commit_req("fence-run", 1, "op-2", tampered))

    shrunk = snapshot("fence", "fence-run", %{"revision" => 2, "history" => []})

    assert {:error, %Error{kind: :pin_mismatch}} =
             FlowkitStore.commit(store, commit_req("fence-run", 1, "op-2", shrunk))

    diverged =
      snapshot("fence", "fence-run", %{
        "revision" => 2,
        "history" => [%{"kind" => "b"}, %{"kind" => "c"}]
      })

    assert {:error, %Error{kind: :pin_mismatch}} =
             FlowkitStore.commit(store, commit_req("fence-run", 1, "op-2", diverged))

    extended =
      snapshot("fence", "fence-run", %{
        "revision" => 2,
        "history" => [%{"kind" => "a"}, %{"kind" => "b"}]
      })

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(store, commit_req("fence-run", 1, "op-2", extended))
  end

  test "commit fences terminal runs and cross-run tasks", %{store: store, schema: schema} do
    seeded_run(store, "terminal", "terminal-run")
    seeded_task(store, "terminal", "terminal-run")

    assert {:ok, task} =
             FlowkitStore.claim_task(store, "terminal", "default", "worker-a", 1_000, 10)

    completed = snapshot("terminal", "terminal-run", %{"revision" => 2, "status" => "Completed"})

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(store, commit_req("terminal-run", 1, "finish", completed))

    # plain commits after a terminal run are fenced
    later = snapshot("terminal", "terminal-run", %{"revision" => 3, "status" => "Completed"})

    assert {:error, %Error{kind: :unsupported}} =
             FlowkitStore.commit(store, commit_req("terminal-run", 2, "more", later))

    # a completing task on a non-running run is fenced as pin mismatch
    assert {:error, %Error{kind: :pin_mismatch}} =
             FlowkitStore.complete_task(
               store,
               complete_req(
                 task,
                 1_005,
                 2,
                 snapshot("terminal", "terminal-run", %{"revision" => 3, "status" => "Completed"}),
                 "late-effect",
                 %{"effect" => "fired"}
               )
             )

    # persisted: the task row survives the fenced attempt
    assert length(task_rows(schema)) == 1

    # cross-run enqueues are rejected
    assert {:error, %Error{kind: :cross_run_enqueue}} =
             FlowkitStore.commit(
               store,
               commit_req("terminal-run", 2, "cross", completed, [
                 legacy_task("other-ns", "terminal-run")
               ])
             )

    assert {:error, %Error{kind: :cross_run_enqueue}} =
             FlowkitStore.complete_task(
               store,
               complete_req(task, 1_005, 2, snapshot("other-ns", "terminal-run"), "cross-effect")
             )
  end

  test "namespace isolation keeps same run_id and queues apart", %{store: store} do
    for {ns, request} <- [{"tenant-a", "a"}, {"tenant-b", "b"}] do
      seeded_run(store, ns, "same-run", %{"input" => %{"request" => request}})
      seeded_task(store, ns, "same-run", %{input: %{"request" => request}})
    end

    assert {:ok, task_a} =
             FlowkitStore.claim_task(store, "tenant-a", "default", "worker-a", 1_000, 50)

    assert task_a.input == %{"request" => "a"}
    assert task_a.namespace == "tenant-a"

    assert {:ok, task_b} =
             FlowkitStore.claim_task(store, "tenant-b", "default", "worker-b", 1_000, 50)

    assert task_b.input == %{"request" => "b"}
    assert task_b.namespace == "tenant-b"

    assert {:ok, run_a} =
             FlowkitStore.read_run(store, %RunKey{namespace: "tenant-a", run_id: "same-run"})

    assert run_a["pin"]["namespace"] == "tenant-a"
    assert run_a["revision"] == 1

    assert {:error, %Error{kind: :not_found}} =
             FlowkitStore.read_run(store, %RunKey{namespace: "tenant-c", run_id: "same-run"})

    assert {:ok, nil} = FlowkitStore.claim_task(store, "tenant-a", "default", "again", 1_000, 50)
  end

  test "racing claims on independent connections admit exactly one", %{store: store} do
    seeded_run(store, "race", "race-run")
    seeded_task(store, "race", "race-run")

    results =
      for i <- 1..2 do
        Elixir.Task.async(fn ->
          FlowkitStore.claim_task(store, "race", "default", "worker-#{i}", 70_000, 10)
        end)
      end
      |> Enum.map(&Elixir.Task.await(&1, 15_000))

    assert Enum.count(results, &match?({:ok, %Task{}}, &1)) == 1
    assert Enum.count(results, &match?({:ok, nil}, &1)) == 1
  end

  test "reclaim after recovery keeps effect identity and fences stale completions", %{
    store: store,
    schema: schema
  } do
    seeded_run(store, "lease", "lease-run")
    seeded_task(store, "lease", "lease-run")

    assert {:ok, first} =
             FlowkitStore.claim_task(store, "lease", "default", "worker-a", 80_000, 10)

    assert {:ok, 1} = FlowkitStore.recover_expired(store, 80_010)

    assert {:ok, reclaimed} =
             FlowkitStore.claim_task(store, "lease", "default", "worker-b", 80_010, 10)

    assert reclaimed.attempt == first.attempt + 1
    assert reclaimed.lease.token != first.lease.token
    assert reclaimed.external_activity_id == first.external_activity_id

    current = snapshot("lease", "lease-run", %{"revision" => 2})

    assert {:error, %Error{kind: :lease_lost}} =
             FlowkitStore.complete_task(
               store,
               complete_req(first, 80_010, 1, current, "stale-effect", %{
                 "effect" => "already-fired"
               })
             )

    # persisted: worker-b still owns the row; the stale attempt changed nothing
    assert [["default", @legacy_protocol, "worker-b", _token, _exp, 2, _input]] =
             task_rows(schema)
  end

  test "claim automatically reclaims expired leases", %{store: store} do
    seeded_run(store, "auto-reclaim", "auto-reclaim-run")
    seeded_task(store, "auto-reclaim", "auto-reclaim-run")

    assert {:ok, first} =
             FlowkitStore.claim_task(store, "auto-reclaim", "default", "worker-a", 90_000, 10)

    assert first.attempt == 1

    assert {:ok, nil} =
             FlowkitStore.claim_task(store, "auto-reclaim", "default", "worker-b", 90_005, 10)

    assert {:ok, reclaimed} =
             FlowkitStore.claim_task(store, "auto-reclaim", "default", "worker-b", 90_010, 10)

    assert reclaimed.attempt == first.attempt + 1
  end

  test "renew_task extends without shortening and fences stale callers", %{
    store: store,
    schema: schema
  } do
    seeded_run(store, "renew", "renew-run")
    seeded_task(store, "renew", "renew-run")

    assert {:ok, task} = FlowkitStore.claim_task(store, "renew", "default", "worker-a", 1_000, 10)
    assert task.lease.expires_at == 1_010

    assert {:ok, renewed} = FlowkitStore.renew_task(store, task, 1_005, 10)
    assert renewed.lease.expires_at == 1_015

    assert {:ok, same} = FlowkitStore.renew_task(store, renewed, 1_006, 1)
    assert same.lease.expires_at == 1_015

    forged = %Task{renewed | lease: %Lease{renewed.lease | token: "forged"}}

    assert {:error, %Error{kind: :lease_lost}} = FlowkitStore.renew_task(store, forged, 1_006, 10)

    thief = %Task{renewed | lease: %Lease{renewed.lease | owner: "thief"}}

    assert {:error, %Error{kind: :lease_lost}} = FlowkitStore.renew_task(store, thief, 1_006, 10)

    assert {:error, %Error{kind: :lease_lost}} =
             FlowkitStore.renew_task(store, %Task{renewed | lease: nil}, 1_006, 10)

    assert {:error, %Error{kind: :lease_lost}} =
             FlowkitStore.renew_task(store, renewed, 1_020, 10)

    # persisted: the lease is untouched by every failed attempt
    assert [[1_015]] = rows("SELECT lease_expires_at FROM #{tbl(schema, "tasks")}")

    assert {:error, %Error{kind: :not_found}} =
             FlowkitStore.renew_task(store, %Task{renewed | run_id: "missing"}, 1_006, 10)

    # a non-running run fences renewal
    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(
               store,
               commit_req(
                 "renew-run",
                 1,
                 "finish",
                 snapshot("renew", "renew-run", %{"revision" => 2, "status" => "Completed"})
               )
             )

    assert {:error, %Error{kind: :lease_lost}} =
             FlowkitStore.renew_task(store, renewed, 1_006, 10)
  end

  test "recover_expired clears leases and bumps attempts exactly once", %{
    store: store,
    schema: schema
  } do
    seeded_run(store, "recover", "recover-run")
    seeded_task(store, "recover", "recover-run")

    assert {:ok, task} =
             FlowkitStore.claim_task(store, "recover", "default", "worker-a", 1_000, 10)

    assert task.attempt == 1

    assert {:ok, 1} = FlowkitStore.recover_expired(store, 1_010)

    assert [[nil, nil, nil, 2]] =
             rows(
               "SELECT lease_owner, lease_token, lease_expires_at, attempt FROM #{tbl(schema, "tasks")}"
             )

    assert {:ok, 0} = FlowkitStore.recover_expired(store, 1_010)

    assert {:ok, task2} =
             FlowkitStore.claim_task(store, "recover", "default", "worker-a", 1_010, 100)

    assert task2.attempt == 2
    assert {:ok, 0} = FlowkitStore.recover_expired(store, 1_100)
  end

  test "due_work reports due activities, waits and timers sorted by deadline", %{store: store} do
    seeded_run(store, "due", "run-a")
    seeded_task(store, "due", "run-a")

    seeded_run(store, "due", "run-b", %{
      "status" => "Waiting",
      "wait" => %{"occurrence_id" => "w", "deadline" => 500},
      "timer" => %{"occurrence_id" => "t", "deadline" => 700}
    })

    # completed run with a queued task is excluded
    seeded_run(store, "due", "run-c")

    seeded_task(store, "due", "run-c", %{
      occurrence_id: "c:0",
      external_activity_id: "due:run-c:c:0"
    })

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(
               store,
               commit_req(
                 "run-c",
                 1,
                 "finish-c",
                 snapshot("due", "run-c", %{"revision" => 2, "status" => "Completed"})
               )
             )

    assert {:ok, work} = FlowkitStore.due_work(store, "due", 1_000)

    assert Enum.map(work, &{&1.kind, &1.run_id, &1.due_at}) == [
             {"wait", "run-b", 500},
             {"timer", "run-b", 700},
             {"activity", "run-a", 1_000}
           ]

    assert {:ok, []} = FlowkitStore.due_work(store, "other", 1_000)

    # claiming hides the activity until the lease expires
    assert {:ok, _} = FlowkitStore.claim_task(store, "due", "default", "w2", 1_000, 100)

    assert {:ok, hidden} = FlowkitStore.due_work(store, "due", 1_000)
    assert Enum.map(hidden, & &1.kind) == ["wait", "timer"]

    # lease expiry brings the activity back
    assert {:ok, 1} = FlowkitStore.recover_expired(store, 1_200)

    assert {:ok, visible} = FlowkitStore.due_work(store, "due", 1_200)

    assert Enum.map(visible, &{&1.kind, &1.run_id}) == [
             {"wait", "run-b"},
             {"timer", "run-b"},
             {"activity", "run-a"}
           ]
  end

  test "cleanup applies terminal retention", %{store: store, schema: schema} do
    now = 10_000_000_000

    seeded_run(store, "cleanup", "old-completed", %{
      "status" => "Completed",
      "updated_at" => now - @retention_ms - 1,
      "created_at" => now - @retention_ms - 1
    })

    seeded_run(store, "cleanup", "fresh-completed", %{
      "status" => "Completed",
      "updated_at" => now - @retention_ms + 1_000,
      "created_at" => now - @retention_ms + 1_000
    })

    seeded_run(store, "cleanup", "old-running", %{
      "updated_at" => now - @retention_ms - 1,
      "created_at" => now - @retention_ms - 1
    })

    assert {:ok, 1} = FlowkitStore.cleanup(store, now)

    assert rows("SELECT run_id FROM #{tbl(schema, "runs")} ORDER BY run_id") == [
             ["fresh-completed"],
             ["old-running"]
           ]
  end

  @tag gate: :native_v2
  test "protocol partition keeps v2 tasks on prefixed physical queues", %{
    store: store,
    schema: schema
  } do
    assert {:ok, legacy} = FlowkitStore.connect(url(), schema)

    seeded_run(legacy, "partition", "legacy-run")
    seeded_task(legacy, "partition", "legacy-run")

    assert {:ok, legacy_claimed} =
             FlowkitStore.claim_task(legacy, "partition", "default", "legacy-worker", 1_000, 10)

    assert legacy_claimed.protocol == @legacy_protocol

    v2_run = snapshot("partition", "v2-run", %{"persistence" => native_persistence()})
    assert {:ok, :ok} = FlowkitStore.create_run(store, v2_run, "seed", "seed-fp")

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(
               store,
               commit_req(
                 "v2-run",
                 0,
                 "queue-v2",
                 snapshot("partition", "v2-run", %{
                   "revision" => 1,
                   "persistence" => native_persistence()
                 }),
                 [v2_task("partition", "v2-run")]
               )
             )

    # persisted physical queue carries the protocol partition prefix
    assert [["flowkit.native.protocol/v2:default"]] =
             rows("SELECT queue FROM #{tbl(schema, "tasks")} WHERE run_id='v2-run'")

    # neither store's legacy view can claim it
    assert {:ok, nil} =
             FlowkitStore.claim_task(legacy, "partition", "default", "legacy-worker", 1_000, 10)

    assert {:ok, nil} =
             FlowkitStore.claim_task(store, "partition", "default", "legacy-probe", 1_000, 10)

    # legacy gate fails closed on an explicit native-protocol claim
    assert {:error, %Error{kind: :unsupported_capability, feature: "persistence-reader"}} =
             FlowkitStore.claim_task_protocol(
               legacy,
               "partition",
               "default",
               @native_protocol,
               "legacy-worker",
               1_000,
               10
             )

    # v2 claim returns the logical queue and the versioned template
    assert {:ok, claimed} =
             FlowkitStore.claim_task_protocol(
               store,
               "partition",
               "default",
               @native_protocol,
               "native-worker",
               1_000,
               10
             )

    assert claimed.queue == "default"
    assert claimed.protocol == @native_protocol
    assert claimed.input_version == 2
    assert claimed.input_template["version"] == 2
    assert claimed.input_template["value"]["attempt"]["ref"] == "$.run.attemptCount"
    assert claimed.input == %{"request" => "native-v2", "attempt" => 0}

    # custom logical queues stay isolated on their physical partitions
    assert {:ok, :ok} =
             FlowkitStore.create_run(
               store,
               snapshot("partition", "custom-run", %{"persistence" => native_persistence()}),
               "seed",
               "seed-fp"
             )

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(
               store,
               commit_req(
                 "custom-run",
                 0,
                 "queue-custom",
                 snapshot("partition", "custom-run", %{
                   "revision" => 1,
                   "persistence" => native_persistence()
                 }),
                 [v2_task("partition", "custom-run", %{queue: "custom"})]
               )
             )

    assert {:ok, nil} =
             FlowkitStore.claim_task_protocol(
               store,
               "partition",
               "default",
               @native_protocol,
               "native-worker",
               1_000,
               10
             )

    assert {:ok, custom} =
             FlowkitStore.claim_task_protocol(
               store,
               "partition",
               "custom",
               @native_protocol,
               "native-worker",
               1_000,
               10
             )

    assert custom.queue == "custom"
  end

  @tag gate: :native_v2
  test "writer and reader gates fail closed across stores", %{store: store, schema: schema} do
    assert {:ok, legacy} = FlowkitStore.connect(url(), schema)

    v2_snapshot = snapshot("gates", "v2-run", %{"persistence" => native_persistence()})
    assert {:ok, :ok} = FlowkitStore.create_run(store, v2_snapshot, "seed", "seed-fp")

    assert {:error,
            %Error{kind: :unsupported_capability, feature: "writer-gate", path: "persistence"}} =
             FlowkitStore.create_run(legacy, v2_snapshot, "seed", "seed-fp")

    assert {:error,
            %Error{
              kind: :unsupported_capability,
              feature: "persistence-reader",
              path: "persistence"
            }} =
             FlowkitStore.read_run(legacy, %RunKey{namespace: "gates", run_id: "v2-run"})

    assert {:ok, stored} =
             FlowkitStore.read_run(store, %RunKey{namespace: "gates", run_id: "v2-run"})

    assert stored["persistence"]["inputVersion"] == 2

    seed = snapshot("gates", "legacy-run")
    assert {:ok, :ok} = FlowkitStore.create_run(legacy, seed, "seed", "seed-fp")

    assert {:error,
            %Error{kind: :unsupported_capability, feature: "writer-gate", path: "task.protocol"}} =
             FlowkitStore.commit(
               legacy,
               commit_req(
                 "legacy-run",
                 0,
                 "queue",
                 snapshot("gates", "legacy-run", %{"revision" => 1}),
                 [v2_task("gates", "legacy-run")]
               )
             )

    # persisted: the blocked commit left the legacy run and queue untouched
    assert [[0, "Running"]] = run_row(schema, "legacy-run")
    assert {:ok, nil} = FlowkitStore.claim_task(legacy, "gates", "default", "w", 1_000, 10)

    assert {:error,
            %Error{
              kind: :unsupported_capability,
              feature: "persistence-version",
              path: "task.protocol"
            }} =
             FlowkitStore.claim_task_protocol(
               store,
               "gates",
               "default",
               "flowkit.native.protocol/v3",
               "w",
               1_000,
               10
             )
  end

  test "stores with independent schemas are fully isolated", %{store: store} do
    other_schema = "flowkit_e3_" <> Integer.to_string(System.unique_integer([:positive]))
    on_exit(fn -> FlowkitStore.drop_schema(other_schema) end)
    assert {:ok, other} = FlowkitStore.connect(url(), other_schema)

    assert {:ok, :ok} =
             FlowkitStore.create_run(other, snapshot("iso", "same-run"), "seed", "seed-fp")

    assert {:error, %Error{kind: :not_found}} =
             FlowkitStore.read_run(store, %RunKey{namespace: "iso", run_id: "same-run"})

    assert {:ok, run} =
             FlowkitStore.read_run(other, %RunKey{namespace: "iso", run_id: "same-run"})

    assert run["pin"]["run_id"] == "same-run"
  end

  test "rollback_to_legacy drops native artifacts on legacy-only state", %{
    store: store,
    schema: schema
  } do
    seeded_run(store, "rollback", "legacy-run")
    seeded_task(store, "rollback", "legacy-run")

    assert {:ok, :ok} = FlowkitStore.rollback_to_legacy(store)

    assert [[nil]] = rows("SELECT to_regclass('#{schema}.branch_plans')")
    assert [[nil]] = rows("SELECT to_regclass('#{schema}.branch_joins')")

    assert columns(schema, "tasks") == [
             "namespace",
             "run_id",
             "occurrence_id",
             "attempt",
             "queue",
             "external_activity_id",
             "handler",
             "registry_version",
             "input",
             "available_at",
             "lease_owner",
             "lease_token",
             "lease_expires_at"
           ]

    assert {:ok, run} =
             FlowkitStore.read_run(store, %RunKey{namespace: "rollback", run_id: "legacy-run"})

    assert run["revision"] == 1
  end

  @tag gate: :native_v2
  test "rollback_to_legacy refuses after native v2 writes", %{store: store, schema: schema} do
    assert {:ok, legacy} = FlowkitStore.connect(url(), schema)

    assert {:ok, :ok} =
             FlowkitStore.create_run(
               store,
               snapshot("rollback", "v2-run", %{"persistence" => native_persistence()}),
               "seed",
               "seed-fp"
             )

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(
               store,
               commit_req(
                 "v2-run",
                 0,
                 "queue-v2",
                 snapshot("rollback", "v2-run", %{
                   "revision" => 1,
                   "persistence" => native_persistence()
                 }),
                 [v2_task("rollback", "v2-run")]
               )
             )

    assert {:error,
            %Error{
              kind: :unsupported_capability,
              feature: "rollback-incompatible",
              path: "persistence"
            }} =
             FlowkitStore.rollback_to_legacy(store)

    assert {:ok, kept} =
             FlowkitStore.read_run(store, %RunKey{namespace: "rollback", run_id: "v2-run"})

    assert kept["revision"] == 1

    assert {:error, %Error{kind: :unsupported_capability, feature: "persistence-reader"}} =
             FlowkitStore.read_run(legacy, %RunKey{namespace: "rollback", run_id: "v2-run"})

    assert [[table]] = rows("SELECT to_regclass('#{schema}.branch_plans')")
    assert table != nil
  end

  # ------------------------------------------------- E4: E3 parity findings --

  test "list_running returns Running keys for the namespace only", %{store: store} do
    seeded_run(store, "listing", "running-a")
    seeded_run(store, "listing", "waiting-b", %{"status" => "Waiting"})
    seeded_run(store, "other", "running-c")

    assert {:ok, [%RunKey{namespace: "listing", run_id: "running-a"}]} =
             FlowkitStore.list_running(store, "listing")

    assert {:ok, []} = FlowkitStore.list_running(store, "missing")
  end

  @tag gate: :native_v2
  test "list_running respects the reader gate", %{store: store, schema: schema} do
    assert {:ok, legacy} = FlowkitStore.connect(url(), schema)

    seeded_run(store, "listing", "v2-run", %{"persistence" => native_persistence()})
    seeded_run(legacy, "listing", "legacy-run")

    assert {:ok, keys} = FlowkitStore.list_running(store, "listing")
    # a native-gate reader interprets every persisted run (Rust parity)
    assert %RunKey{namespace: "listing", run_id: "v2-run"} in keys
    assert %RunKey{namespace: "listing", run_id: "legacy-run"} in keys

    assert {:ok, [%RunKey{namespace: "listing", run_id: "legacy-run"}]} =
             FlowkitStore.list_running(legacy, "listing")
  end

  test "replay_operation replays matching operations and fences conflicts", %{store: store} do
    seeded_run(store, "replay", "replay-run")
    run1 = snapshot("replay", "replay-run", %{"revision" => 1})

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(
               store,
               commit_req("replay-run", 0, "op-1", run1, [], %{"step" => 1})
             )

    key = %RunKey{namespace: "replay", run_id: "replay-run"}

    assert {:ok, nil} = FlowkitStore.replay_operation(store, key, "op-2", "op-2")

    assert {:error, %Error{kind: :duplicate_operation}} =
             FlowkitStore.replay_operation(store, key, "op-1", "tampered")

    assert {:ok, %CommitResult{replayed: true, run: replayed, result: %{"step" => 1}}} =
             FlowkitStore.replay_operation(store, key, "op-1", "op-1")

    assert replayed["revision"] == 1
  end

  test "replay distinguishes stored JSON null from an absent result", %{store: store} do
    seeded_run(store, "nulls", "null-run")
    run1 = snapshot("nulls", "null-run", %{"revision" => 1})

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(store, commit_req("null-run", 0, "null-op", run1))

    assert {:ok, %CommitResult{replayed: true, result: %FlowkitStore.JsonNull{}}} =
             FlowkitStore.replay_operation(
               store,
               %RunKey{namespace: "nulls", run_id: "null-run"},
               "null-op",
               "null-op"
             )
  end

  test "create_run on a run row without its operation row conflicts", %{
    store: store,
    schema: schema
  } do
    # a run row written without its operation row (crash between the inserts)
    Repo.query!(
      "INSERT INTO #{tbl(schema, "runs")} (namespace,run_id,revision,status,snapshot,created_at,updated_at,persistence_version) VALUES ($1,$2,$3,$4,$5,$6,$7,$8)",
      [
        "orphan",
        "orphan-run",
        0,
        "Running",
        Jason.encode!(snapshot("orphan", "orphan-run")),
        1_000,
        1_000,
        1
      ]
    )

    assert {:error, %Error{kind: :duplicate_operation}} =
             FlowkitStore.create_run(store, snapshot("orphan", "orphan-run"), "start", "start-fp")
  end

  test "commit rejects revision overflow with a typed storage error", %{
    store: store,
    schema: schema
  } do
    seeded_run(store, "overflow", "overflow-run")
    max_revision = 9_223_372_036_854_775_807

    Repo.query!(
      "UPDATE #{tbl(schema, "runs")} SET revision=$1 WHERE run_id='overflow-run'",
      [max_revision]
    )

    assert {:error, %Error{kind: :storage, message: "revision overflow"}} =
             FlowkitStore.commit(
               store,
               commit_req(
                 "overflow-run",
                 max_revision,
                 "overflow-op",
                 snapshot("overflow", "overflow-run", %{"revision" => max_revision + 1})
               )
             )
  end

  describe "data/control pool split (E17)" do
    test "control work shares the data pool when the split is not configured", %{
      store: store
    } do
      assert FlowkitStore.Postgres.control_pool?()

      original_env = Application.get_env(:flowkit_store, FlowkitStore.ControlRepo)
      Application.delete_env(:flowkit_store, FlowkitStore.ControlRepo)

      try do
        refute FlowkitStore.Postgres.control_pool?()

        # The store round-trips and control operations progress through the
        # single shared pool, as before the split existed.
        seeded_run(store, "single", "single-run")

        assert {:ok, run} =
                 FlowkitStore.read_run(store, %RunKey{
                   namespace: "single",
                   run_id: "single-run"
                 })

        assert run["pin"]["run_id"] == "single-run"
        assert {:ok, 0} = FlowkitStore.recover_expired(store, 2_000)
        assert {:ok, 0} = FlowkitStore.cleanup(store, 2_000)
      after
        if original_env,
          do: Application.put_env(:flowkit_store, FlowkitStore.ControlRepo, original_env)

        assert FlowkitStore.Postgres.control_pool?()
      end
    end

    test "renew_task progresses promptly while the data pool is saturated", %{
      store: store,
      schema: schema
    } do
      seeded_run(store, "saturate", "saturate-run")
      seeded_task(store, "saturate", "saturate-run")

      assert {:ok, task} =
               FlowkitStore.claim_task(store, "saturate", "default", "worker-a", 1_000, 60_000)

      assert task.lease.expires_at == 61_000

      pool_size = Application.fetch_env!(:flowkit_store, FlowkitStore.Repo)[:pool_size]
      assert pool_size >= 2

      # Warm the pool so a free connection exists for the first hold.
      Repo.query!("SELECT 1", [])

      # Hold every data-pool connection inside an open transaction. Each hold
      # signals the test after its checkout, so saturation is a fact, not a
      # probe race.
      test_pid = self()

      holds =
        for i <- 1..pool_size do
          ref = make_ref()

          {:ok, pid} =
            Elixir.Task.start(fn ->
              Repo.transaction(fn ->
                send(test_pid, {:checked_out, i})

                receive do
                  {:release, ^ref} -> :ok
                after
                  60_000 -> :timeout
                end
              end)
            end)

          {ref, pid}
        end

      deadline = System.monotonic_time(:millisecond) + 10_000
      wait_checkouts(holds, deadline)

      try do
        # A renewal must still succeed promptly while every data connection is
        # parked: renewals/heartbeats use the bounded control pool.
        start = System.monotonic_time(:millisecond)
        assert {:ok, renewed} = FlowkitStore.renew_task(store, task, 1_005, 60_000)
        renew_ms = System.monotonic_time(:millisecond) - start

        assert renewed.lease.expires_at == 61_005
        assert renew_ms < 5_000, "renew_task took #{renew_ms}ms under data-pool saturation"

        # A data checkout waits a bounded interval and fails with a typed
        # error instead of hanging forever.
        start = System.monotonic_time(:millisecond)

        assert {:error, %Error{kind: :contention}} =
                 FlowkitStore.read_run(store, %RunKey{
                   namespace: "saturate",
                   run_id: "saturate-run"
                 })

        checkout_ms = System.monotonic_time(:millisecond) - start
        assert checkout_ms >= 1_000 and checkout_ms < 30_000

        for {ref, pid} <- holds, do: send(pid, {:release, ref})
        release_holds(holds)

        assert [[61_005]] = rows("SELECT lease_expires_at FROM #{tbl(schema, "tasks")}")
      after
        for {ref, pid} <- holds, do: send(pid, {:release, ref})
      end
    end
  end

  defp wait_checkouts(holds, deadline) do
    Enum.each(1..length(holds), fn _i ->
      received? =
        receive do
          {:checked_out, _} -> true
        after
          max(0, deadline - System.monotonic_time(:millisecond)) -> false
        end

      assert received?, "data pool holds did not all check out before the deadline"
    end)
  end

  defp release_holds(holds) do
    refs = Enum.map(holds, fn {_ref, pid} -> Process.monitor(pid) end)

    Enum.each(refs, fn ref ->
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    end)
  end

  describe "transport policy (E17)" do
    @tag :tls
    test "require TLS with trusted CA connects and the server verifies the session" do
      schema = "flowkit_e17_tls_" <> Integer.to_string(System.unique_integer([:positive]))

      with_repo(tls_url(), repo_opts(:require, tls_ca_path(), tls_url()), fn ->
        assert {:ok, store} = FlowkitStore.connect(tls_url(), schema)
        assert [[true]] = rows("SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()")

        seeded_run(store, "tls", "tls-run")

        assert {:ok, run} =
                 FlowkitStore.read_run(store, %RunKey{namespace: "tls", run_id: "tls-run"})

        assert run["pin"]["run_id"] == "tls-run"

        FlowkitStore.drop_schema(schema)
      end)
    end

    @tag :tls
    test "prefer negotiates TLS when the server supports it" do
      with_repo(tls_url(), repo_opts(:prefer, tls_ca_path(), tls_url()), fn ->
        assert [[true]] = rows("SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()")
      end)
    end

    @tag :tls
    test "prefer falls back to plaintext on a non-TLS server" do
      assert {:ok, policy} = Transport.policy(:prefer, cacertfile: tls_ca_path())
      assert {:ok, [ssl: false]} = Transport.connection_opts(policy, plain_url())

      with_repo(plain_url(), [ssl: false], fn ->
        assert [[false]] = rows("SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()")
      end)
    end

    @tag :tls
    test "require TLS refuses a non-TLS server with no downgrade" do
      assert {:ok, policy} = Transport.policy(:require, cacertfile: tls_ca_path())

      # The policy itself never downgrades a require profile: the returned
      # connection options stay authenticated TLS regardless of server support.
      assert {:ok, [ssl: tls_opts]} = Transport.connection_opts(policy, plain_url())
      assert tls_opts[:verify] == :verify_peer

      assert {:error, error} = one_shot_connect(plain_url(), ssl: tls_opts)
      assert Exception.message(error) =~ "ssl not available"
    end

    @tag :tls
    test "an untrusted CA is rejected under require and prefer without fallback" do
      for mode <- [:require, :prefer] do
        assert {:ok, policy} = Transport.policy(mode, cacertfile: tls_other_ca_path())
        assert {:ok, [ssl: tls_opts]} = Transport.connection_opts(policy, tls_url())
        assert tls_opts[:verify] == :verify_peer

        assert {:error, error} = one_shot_connect(tls_url(), ssl: tls_opts)
        assert Exception.message(error) =~ ~r/unknown CA/i
      end
    end

    @tag :tls
    test "the prefer probe closes its socket when the endpoint never answers" do
      # A silent endpoint: the probe connects and sends SSLRequest, but the
      # acceptor never answers, so the probe's recv times out — the path that
      # would otherwise leak the probe socket.
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      url = "postgresql://postgres@127.0.0.1:#{port}/postgres"
      test_pid = self()

      probe =
        Elixir.Task.async(fn ->
          with {:ok, policy} <- Transport.policy(:prefer, cacertfile: tls_ca_path()),
               opts <- Transport.connection_opts(policy, url) do
            # Park with the probe socket still owned, so a leaked socket stays
            # observable instead of being closed by process exit.
            send(test_pid, {:probe_done, opts})

            receive do
              :release -> :ok
            after
              10_000 -> :ok
            end

            :ok
          end
        end)

      assert {:ok, accepted} = :gen_tcp.accept(listener, 10_000)
      assert_receive {:probe_done, {:ok, [ssl: tls_opts]}}, 15_000
      assert tls_opts[:verify] == :verify_peer

      # While the probe task is parked (socket owner still alive), the probe
      # socket must have been closed on the failure path, not leaked: first
      # the buffered SSLRequest arrives, then the socket is closed.
      assert {:ok, _ssl_request} = :gen_tcp.recv(accepted, 0, 2_000)
      assert {:error, :closed} = :gen_tcp.recv(accepted, 0, 2_000)

      send(probe.pid, :release)

      :gen_tcp.close(listener)
    end

    @tag :tls
    test "a hostname mismatch is rejected under require and prefer without fallback" do
      # The TLS endpoint's certificate is valid for DNS:localhost only, so a
      # connection addressed by IP must fail hostname verification even though
      # the CA is trusted.
      ip_url = String.replace(tls_url(), "localhost", "127.0.0.1", global: false)
      assert ip_url != tls_url()

      for mode <- [:require, :prefer] do
        assert {:ok, policy} = Transport.policy(mode, cacertfile: tls_ca_path())
        assert {:ok, [ssl: tls_opts]} = Transport.connection_opts(policy, ip_url)

        assert {:error, error} = one_shot_connect(ip_url, ssl: tls_opts)
        assert Exception.message(error) =~ "hostname_check_failed"
      end
    end

    test "plaintext is refused for non-loopback hosts through the policy API" do
      assert {:ok, policy} = Transport.policy(:plaintext)
      remote = "postgres://postgres:e17-redaction-secret@203.0.113.5:5432/flowkit_test"

      assert {:error, %Error{} = error} = Transport.connection_opts(policy, remote)
      assert error.message =~ "local"
      refute error.message =~ "e17-redaction-secret"
      assert error.message =~ "***"

      assert {:ok, [ssl: false]} =
               Transport.connection_opts(policy, "postgresql://postgres@127.0.0.1:5432/postgres")

      assert {:ok, [ssl: false]} =
               Transport.connection_opts(policy, "postgresql://postgres@localhost:5432/postgres")

      assert {:ok, [ssl: false]} =
               Transport.connection_opts(policy, "postgresql://postgres@[::1]:5432/postgres")
    end

    test "authenticated policies require explicit CA roots and reject invalid PEM" do
      assert {:error, %Error{}} = Transport.policy(:require)
      assert {:error, %Error{}} = Transport.policy(:prefer)

      assert {:error, %Error{}} =
               Transport.policy(:require, cacertfile: "/nonexistent/e17-ca.pem")

      assert {:error, %Error{}} = Transport.policy(:require, cacerts: "not a pem")
      assert {:error, %Error{}} = Transport.policy(:require, cacerts: "")

      assert {:ok, policy} = Transport.policy(:require, cacerts: File.read!(tls_ca_path()))
      assert {:ok, [ssl: opts]} = Transport.connection_opts(policy, tls_url())
      assert opts[:verify] == :verify_peer
      assert [_ | _] = opts[:cacerts]
    end

    test "connection URLs and driver errors are redacted" do
      secret = "e17-redaction-secret"
      url = "postgres://postgres:#{secret}@127.0.0.1:1/flowkit_test"

      redacted = Transport.redact_url(url)
      assert redacted == "postgres://postgres:***@127.0.0.1:1/flowkit_test"
      assert Transport.redact_url(redacted) == redacted
      assert Transport.redact_url("no url here") == "no url here"

      assert Transport.redact_url("tcp connect (127.0.0.1:1): #{url}") =~ "***"
      refute Transport.redact_url("tcp connect (127.0.0.1:1): #{url}") =~ secret

      # A real failed connection must not leak credentials either.
      assert {:error, error} = one_shot_connect(url, ssl: false)
      refute Exception.message(error) =~ secret
    end
  end

  # ------------------------------------------------------------- TLS helpers --

  defp repo_opts(mode, ca_path, url) do
    assert {:ok, policy} = Transport.policy(mode, cacertfile: ca_path)
    assert {:ok, opts} = Transport.connection_opts(policy, url)
    opts
  end

  defp plain_url, do: Application.fetch_env!(:flowkit_store, FlowkitStore.Repo)[:url]

  defp tls_url do
    require_fixture(
      "FLOWKIT_TEST_POSTGRES_TLS_URL",
      "disposable TLS PostgreSQL 16 endpoint (server cert valid for DNS:localhost)"
    )
  end

  defp tls_ca_path do
    require_fixture(
      "FLOWKIT_TEST_POSTGRES_TLS_CA",
      "PEM file of the CA that signed the TLS endpoint server certificate"
    )
  end

  defp tls_other_ca_path do
    require_fixture(
      "FLOWKIT_TEST_POSTGRES_TLS_OTHER_CA",
      "PEM file of an unrelated CA that did not sign the TLS endpoint certificate"
    )
  end

  defp require_fixture(name, description) do
    case System.get_env(name) do
      value when is_binary(value) and value != "" ->
        value

      other ->
        flunk(
          "missing TLS fixture #{name} (#{inspect(other)}): #{description}; " <>
            "a missing fixture blocks this gate instead of implying proof"
        )
    end
  end

  # Reconfigures the shared data repo for one probe (URL and connection
  # options) and always restores the configured connection options afterwards.
  defp with_repo(url, opts, fun) do
    base = Application.fetch_env!(:flowkit_store, FlowkitStore.Repo)

    restart_repo(FlowkitStore.Repo, Keyword.merge(Keyword.merge(base, url: url), opts))

    try do
      fun.()
    after
      restart_repo(FlowkitStore.Repo, base)
    end
  end

  # The repo must outlive the test process, so it is started under an unlinked
  # holder task instead of the test process itself.
  defp restart_repo(repo, opts) do
    if Process.whereis(repo), do: Supervisor.stop(repo, :normal)

    {:ok, _holder} =
      Elixir.Task.start(fn ->
        {:ok, _} = repo.start_link(opts)
        Process.sleep(:infinity)
      end)

    deadline = System.monotonic_time(:millisecond) + 10_000
    wait_repo_started(repo, deadline)
  end

  defp wait_repo_started(repo, deadline) do
    if Process.whereis(repo) do
      :ok
    else
      assert System.monotonic_time(:millisecond) < deadline, "#{inspect(repo)} never restarted"
      Process.sleep(20)
      wait_repo_started(repo, deadline)
    end
  end

  # One-shot driver connect (`backoff_type: :stop`): a failed connect crashes
  # the connection process with the real typed error, monitored here.
  defp one_shot_connect(url, ssl_opts) do
    uri = URI.parse(url)
    Process.flag(:trap_exit, true)

    opts =
      [
        hostname: uri.host,
        port: uri.port,
        username: uri.userinfo && uri.userinfo |> String.split(":") |> hd(),
        database: String.trim_leading(uri.path || "", "/"),
        backoff_type: :stop,
        timeout: 10_000
      ] ++ ssl_opts

    started =
      try do
        DBConnection.Connection.start_link(
          Postgrex.Protocol,
          %DBConnection.SensitiveData{data: Postgrex.Utils.default_opts(opts)},
          self(),
          make_ref()
        )
      catch
        kind, thrown -> {kind, thrown}
      end

    case started do
      {:ok, pid} ->
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, _, _, reason} -> {:error, down_reason(reason)}
          {:EXIT, ^pid, reason} -> {:error, down_reason(reason)}
        after
          10_000 ->
            Process.exit(pid, :kill)
            {:ok, :connected}
        end

      {kind, thrown} ->
        {:error, down_reason({kind, thrown})}
    end
  end

  defp down_reason({:EXIT, reason}), do: down_reason(reason)
  defp down_reason({reason, _stacktrace}) when is_exception(reason), do: reason
  defp down_reason(reason) when is_exception(reason), do: reason
  defp down_reason(_reason), do: raise("unexpected one-shot exit")
end
