defmodule FlowkitExec.BranchTest do
  @moduledoc """
  E8: durable fan-out and join — persisted ordered plans, per-branch
  claim/retry/deadline/cancel with fan-out limits enforced atomically, and an
  exactly-once join decision recovered after a crash between the last branch
  completion and the join (Rust reference `crates/flowkit-runtime/src/lib.rs`
  `BranchScope`/`BranchPlan`/`BranchJoin` and
  `crates/flowkit-postgres/src/lib.rs` `persist_branch_plan`/`record_branch_join`,
  plus `crates/flowkit-runtime/tests/shared/sql_contract.rs` branch scenarios).
  """

  use ExUnit.Case, async: false

  alias FlowkitExec.{Branch, Cancellation, ManualClock, Recorder, Recovery, Registry, Runtime}
  alias FlowkitExec.ActivityError
  alias FlowkitStore.{BranchJoin, BranchPlan, BranchScope, CompleteTaskRequest, Error, Repo}
  alias FlowkitExec.TestHarness

  import FlowkitExec.TestHarness

  setup context do
    schema = fresh_schema()
    store = connect_store(schema, Map.get(context, :gate, :native_v2))

    on_exit(fn -> FlowkitStore.drop_schema(schema) end)

    {:ok, store: store, schema: schema}
  end

  # --- Shared helpers ---------------------------------------------------------

  defp tbl(schema, name), do: "\"#{schema}\".#{name}"

  defp rows(_schema, sql, args \\ []),
    do: Repo.query!(sql, args).rows

  defp scalar(schema, sql, args \\ []) do
    [[value]] = rows(schema, sql, args)
    value
  end

  defp recorder!(id), do: start_supervised!(Supervisor.child_spec({Recorder, []}, id: id))

  defp branch_run(namespace, run_id) do
    TestHarness.snapshot(namespace, run_id)
    |> put_in(["persistence", "execution", "branchExecution"], true)
  end

  defp seed_run(store, namespace, run_id) do
    assert {:ok, :ok} =
             FlowkitStore.create_run(
               store,
               branch_run(namespace, run_id),
               "#{run_id}-start",
               "branch-seed"
             )

    read_run!(store, namespace, run_id)
  end

  defp new_runtime(store, clock, handlers) do
    Runtime.new(store,
      clock: ManualClock.clock(clock),
      registry: Registry.new("handlers-v1", Map.new(handlers)),
      native_v2: true,
      lease_ms: 5_000
    )
  end

  defp scope_of(namespace, run_id) do
    %BranchScope{
      namespace: namespace,
      run_id: run_id,
      entry_epoch: 1,
      step: "orchestrate",
      phase: "entry"
    }
  end

  defp fan_out_default(runtime, run, task_ids, opts) do
    Branch.fan_out(runtime, run, "orchestrate", "entry", "join-1", task_ids, opts)
  end

  defp outcome_of(run, branch_id),
    do: get_in(run, ["branches", "outcomes", branch_id])

  defp terminal?(outcome), do: outcome["status"] in ["Succeeded", "Failed"]

  defp branch_outcome(run, plan, task_id),
    do: outcome_of(run, FlowkitStore.Branch.scope_branch_id(plan.scope, task_id))

  # Runs the branch attempt in a worker process so a blocking handler cannot
  # deadlock the test process; the worker replies {:branch_outcome, outcome}.
  defp attempt_async(runtime, task, run, reply_to) do
    spawn_link(fn ->
      send(reply_to, {:branch_outcome, Branch.attempt_outcome(runtime, task, run)})
    end)
  end

  # --- Test 1: fan-out persists the ordered plan in the run transaction -------

  test "fan-out persists plan rows, branch tasks and run state in one commit", %{
    store: store,
    schema: schema
  } do
    {:ok, clock} = start_supervised({ManualClock, 4_000})

    runtime = new_runtime(store, clock, %{"branch.v1" => fn _call -> {:ok, %{"did" => true}} end})

    run = seed_run(store, "fanout", "plan-run")

    assert {:ok, %{run: run, plan: plan}} =
             fan_out_default(runtime, run, ["second", "first"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1,
               limit: 2
             )

    assert plan.revision == 1
    assert plan.join_key == "join-1"
    assert [%{task_id: "second", position: 0}, %{task_id: "first", position: 1}] = plan.tasks

    assert FlowkitStore.Branch.scope_branch_id(plan.scope, "second") ==
             "flowkit.branch/v1/6:fanout/8:plan-run/1/11:orchestrate/5:entry/6:second"

    # Plan and branch task rows persisted with the versioned identities.
    assert [[plan_json]] = rows(schema, "SELECT plan FROM #{tbl(schema, "branch_plans")}")
    assert plan_json == FlowkitStore.Branch.plan_to_map(plan)

    assert rows(schema, """
           SELECT branch_id, task_id, position, external_effect_key, queue
           FROM #{tbl(schema, "branch_tasks")} ORDER BY position
           """) == [
             [
               FlowkitStore.Branch.scope_branch_id(plan.scope, "second"),
               "second",
               0,
               FlowkitStore.Branch.scope_effect_key(plan.scope, "second"),
               "default"
             ],
             [
               FlowkitStore.Branch.scope_branch_id(plan.scope, "first"),
               "first",
               1,
               FlowkitStore.Branch.scope_effect_key(plan.scope, "first"),
               "default"
             ]
           ]

    # One schedulable task per branch: occurrence = branch id, effect key as
    # external identity, attempt 1.
    task_rows =
      rows(schema, """
      SELECT occurrence_id, external_activity_id, attempt, queue, protocol
      FROM #{tbl(schema, "tasks")} ORDER BY occurrence_id
      """)

    assert length(task_rows) == 2

    assert Enum.all?(task_rows, fn [occ, effect, attempt, queue, protocol] ->
             String.starts_with?(occ, "flowkit.branch/v1/") and
               String.starts_with?(effect, "flowkit.effect/v1/") and
               attempt == 1 and queue == "default" and
               protocol == FlowkitStore.legacy_task_protocol()
           end)

    # Run snapshot carries the plan (the Rust `persistence.branchPlan` slot)
    # and per-branch state; the commit bumped the revision and recorded history.
    assert run["persistence"]["branchPlan"] == FlowkitStore.Branch.plan_to_map(plan)
    assert map_size(run["branches"]["outcomes"]) == 2

    assert Enum.all?(run["branches"]["outcomes"], fn {_, outcome} ->
             outcome["status"] == "Pending" and outcome["result"] == nil
           end)

    assert run["branches"]["join_key"] == "join-1"
    assert run["branches"]["limit"] == 2
    assert run["revision"] == 1

    assert Enum.any?(run["history"], fn entry ->
             entry["kind"] == "BRANCH_PLAN_RECORDED" and entry["data"]["joinKey"] == "join-1"
           end)

    # Store-level duplicates fail closed: same revision and same join key.
    assert {:error, %Error{kind: :duplicate_operation}} =
             FlowkitStore.persist_branch_plan(store, plan)

    assert {:ok, dup_join} = FlowkitStore.Branch.try_new(plan.scope, 2, "join-1", ["only"])

    assert {:error, %Error{kind: :duplicate_operation}} =
             FlowkitStore.persist_branch_plan(store, dup_join)

    # A second fan-out while a plan is active is rejected.
    assert {:error, %Error{kind: :invalid_definition}} =
             fan_out_default(runtime, read_run!(store, "fanout", "plan-run"), ["x"],
               handler: "branch.v1"
             )
  end

  # --- Test 2: versioned, colon-collision-safe identities ----------------------

  test "branch and effect ids are length-prefixed and colon-collision safe", %{store: store} do
    a = %BranchScope{
      namespace: "tenant:a",
      run_id: "run",
      entry_epoch: 1,
      step: "step",
      phase: "phase"
    }

    b = %BranchScope{
      namespace: "tenant",
      run_id: "a:run",
      entry_epoch: 1,
      step: "step",
      phase: "phase"
    }

    assert FlowkitStore.Branch.scope_branch_id(a, "task") !=
             FlowkitStore.Branch.scope_branch_id(b, "task")

    assert FlowkitStore.Branch.scope_effect_key(a, "task") !=
             FlowkitStore.Branch.scope_effect_key(b, "task")

    assert FlowkitStore.Branch.scope_branch_id(a, "task") ==
             "flowkit.branch/v1/8:tenant:a/3:run/1/4:step/5:phase/4:task"

    c = %BranchScope{namespace: "tenant", run_id: "run", entry_epoch: 1, step: "a:b", phase: "c"}
    d = %BranchScope{namespace: "tenant", run_id: "run", entry_epoch: 1, step: "a", phase: "b:c"}

    assert FlowkitStore.Branch.scope_branch_id(c, "task") !=
             FlowkitStore.Branch.scope_branch_id(d, "task")

    assert FlowkitStore.Branch.scope_effect_key(c, "task") !=
             FlowkitStore.Branch.scope_effect_key(d, "task")

    e = %BranchScope{
      namespace: "tenant",
      run_id: "run",
      entry_epoch: 1,
      step: "step",
      phase: "phase"
    }

    assert FlowkitStore.Branch.scope_branch_id(e, "a:b") !=
             FlowkitStore.Branch.scope_branch_id(e, "a:b:extra")

    # Validation controls for every scoped component.
    assert {:error, %Error{kind: :invalid_definition}} =
             FlowkitStore.Branch.try_new(%{a | step: "a/b"}, 1, "join", ["task"])

    assert {:error, %Error{kind: :invalid_definition}} =
             FlowkitStore.Branch.try_new(%{a | step: ""}, 1, "join", ["task"])

    assert {:error, %Error{kind: :invalid_definition}} =
             FlowkitStore.Branch.try_new(a, 0, "join", ["task"])

    assert {:error, %Error{kind: :invalid_definition}} =
             FlowkitStore.Branch.try_new(a, 1, "bad join", ["task"])

    assert {:error, %Error{kind: :invalid_definition}} =
             FlowkitStore.Branch.try_new(a, 1, "join", ["same", "same"])

    assert {:error, %Error{kind: :invalid_definition}} =
             FlowkitStore.Branch.try_new(a, 1, "join", ["a b"])

    hand_built = %BranchPlan{
      scope: a,
      revision: 1,
      join_key: "join",
      tasks: [
        %FlowkitStore.BranchTaskPlan{
          branch_id: "flowkit.branch/v1/wrong",
          task_id: "task",
          position: 0,
          external_effect_key: FlowkitStore.Branch.scope_effect_key(a, "task"),
          queue: nil
        }
      ]
    }

    assert {:error, %Error{kind: :invalid_definition}} =
             FlowkitStore.Branch.validate_plan(hand_built)

    assert :ok =
             FlowkitStore.Branch.validate_plan(
               FlowkitStore.Branch.try_new!(a, 1, "join", ["task"])
             )

    # Real persistence with colon-bearing components: one plan on a run whose
    # namespace carries colons, with colon-bearing task ids, keeps distinct
    # branch identities.
    {:ok, clock} = start_supervised({ManualClock, 4_000})

    runtime = new_runtime(store, clock, %{"branch.v1" => fn _call -> {:ok, %{"did" => true}} end})

    run = seed_run(store, "tenant:a", "collision-run")

    assert {:ok, %{plan: plan}} =
             Branch.fan_out(runtime, run, "step", "phase", "join-1", ["a:b", "a:b:extra"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1
             )

    ids = Enum.map(plan.tasks, & &1.branch_id)
    effects = Enum.map(plan.tasks, & &1.external_effect_key)
    assert ids == Enum.uniq(ids)
    assert effects == Enum.uniq(effects)
  end

  # --- Test 3: fan-out limit is atomic across concurrent claimers --------------

  test "per-branch claims respect the fan-out limit across concurrent claimers", %{store: store} do
    {:ok, clock} = start_supervised({ManualClock, 4_000})

    runtime =
      new_runtime(store, clock, %{"branch.v1" => fn _call -> {:ok, %{"did" => true}} end})

    run = seed_run(store, "fanout", "limit-run")

    assert {:ok, %{run: _run, plan: plan}} =
             fan_out_default(runtime, run, ["one", "two", "three"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1,
               limit: 2
             )

    assert {:ok, first} = Branch.claim(runtime, "fanout", "limit-run", "w1")
    assert first.attempt == 1

    assert first.external_activity_id ==
             "flowkit.effect/v1/6:fanout/9:limit-run/1/11:orchestrate/5:entry/3:one"

    assert {:ok, _second} = Branch.claim(runtime, "fanout", "limit-run", "w2")
    assert {:ok, nil} = Branch.claim(runtime, "fanout", "limit-run", "w3")

    # Concurrent claimers race the same plan: both slots are taken, so every
    # racer is refused (total admitted stays at the limit).
    race =
      1..8
      |> Task.async_stream(fn i ->
        FlowkitStore.claim_branch(store, plan.scope, 1, "racer-#{i}", 4_000, 5_000, 2)
      end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.all?(race, &match?({:ok, nil}, &1))

    # Completing one branch frees its slot for the next claim.
    assert {:ok, %{run: _run}} = Branch.complete(runtime, first, {:ok, %{"ok" => 1}})

    assert {:ok, third} = Branch.claim(runtime, "fanout", "limit-run", "w4")
    assert third.occurrence_id != first.occurrence_id
    assert {:ok, nil} = Branch.claim(runtime, "fanout", "limit-run", "w5")

    # A fresh plan with limit 1 admits exactly one claimer out of many.
    solo_run = seed_run(store, "fanout", "solo-run")

    assert {:ok, %{plan: solo_plan}} =
             Branch.fan_out(
               runtime,
               solo_run,
               "solo",
               "entry",
               "join-2",
               ["only"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1,
               limit: 1
             )

    solo =
      1..6
      |> Task.async_stream(fn i ->
        FlowkitStore.claim_branch(store, solo_plan.scope, 1, "solo-#{i}", 4_000, 5_000, 1)
      end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(solo, &match?({:ok, %FlowkitStore.Task{}}, &1)) == 1

    # Unknown plan revisions are not found.
    assert {:error, %Error{kind: :not_found}} =
             FlowkitStore.claim_branch(store, solo_plan.scope, 9, "w", 4_000, 5_000, 1)
  end

  # --- Test 4: retries keep the effect key and per-branch independence --------

  test "per-branch retry bumps attempts without changing the external effect key", %{
    store: store,
    schema: schema
  } do
    {:ok, clock} = start_supervised({ManualClock, 4_000})
    calls = recorder!(:calls)

    handler = fn call ->
      tid = call.input["taskId"]
      prior = Recorder.calls(calls) |> Enum.count(&match?({^tid, _}, &1))
      Recorder.record(calls, {tid, call.input["position"]})

      if tid == "alpha" and prior == 0 do
        {:error, ActivityError.failed("boom", true)}
      else
        {:ok, %{"did" => tid}}
      end
    end

    runtime = new_runtime(store, clock, %{"branch.v1" => handler})
    run = seed_run(store, "fanout", "retry-run")

    assert {:ok, %{run: run, plan: plan}} =
             fan_out_default(runtime, run, ["alpha", "beta"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1,
               limit: 3,
               retry: %{
                 "maxAttempts" => 2,
                 "backoffMs" => 0,
                 "multiplier" => 2.0,
                 "maxBackoffMs" => 0
               }
             )

    alpha_id = FlowkitStore.Branch.scope_branch_id(plan.scope, "alpha")
    alpha_effect = FlowkitStore.Branch.scope_effect_key(plan.scope, "alpha")

    assert {:ok, task1} = Branch.claim(runtime, "fanout", "retry-run", "w1")
    assert task1.occurrence_id == alpha_id
    assert task1.external_activity_id == alpha_effect

    assert {:ok, {:error, %ActivityError{type: :failed, retryable: true}}} =
             Branch.attempt_outcome(runtime, task1, run)

    assert {:ok, %{run: run}} =
             Branch.complete(runtime, task1, {:error, ActivityError.failed("boom", true)})

    outcome = outcome_of(run, alpha_id)
    assert outcome["status"] == "Retrying"
    assert outcome["last_error"] =~ "boom"
    assert branch_outcome(run, plan, "beta")["status"] == "Pending"

    # The retry task carries attempt 2 with the *same* effect key (the
    # completed attempt-1 row was committed away by complete_task, like any
    # activity completion; the identity is asserted on the claimed tasks).
    assert rows(
             schema,
             """
             SELECT attempt, external_activity_id FROM #{tbl(schema, "tasks")}
             WHERE occurrence_id = $1 ORDER BY attempt
             """,
             [alpha_id]
           ) == [[2, alpha_effect]]

    assert {:ok, task2} = Branch.claim(runtime, "fanout", "retry-run", "w2")
    assert task2.attempt == 2
    assert task2.external_activity_id == alpha_effect

    assert {:ok, {:ok, %{"did" => "alpha"}}} = Branch.attempt_outcome(runtime, task2, run)
    assert {:ok, %{run: run}} = Branch.complete(runtime, task2, {:ok, %{"did" => "alpha"}})
    assert branch_outcome(run, plan, "alpha")["status"] == "Succeeded"
    assert branch_outcome(run, plan, "alpha")["result"] == %{"did" => "alpha"}
    assert branch_outcome(run, plan, "beta")["status"] == "Pending"

    # Exactly two handler invocations (one failed attempt + one retry).
    assert Recorder.calls(calls) == [{"alpha", 0}, {"alpha", 0}]

    # The join waits for every branch.
    assert scalar(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}") == 0
  end

  # --- Test 5: per-branch deadline --------------------------------------------

  test "a branch deadline yields a timeout outcome for that branch only", %{
    store: store,
    schema: schema
  } do
    {:ok, clock} = start_supervised({ManualClock, 4_000})
    gate = self()
    calls = recorder!(:deadline_calls)

    handler = fn call ->
      tid = call.input["taskId"]
      prior = Recorder.calls(calls) |> Enum.count(&(&1 == tid))
      Recorder.record(calls, tid)

      if tid == "slow" and prior == 0 do
        send(gate, {:entered, tid})

        receive do
          :release -> {:ok, %{"did" => true}}
        after
          1_000 -> {:ok, %{"late" => true}}
        end
      else
        {:ok, %{"did" => tid}}
      end
    end

    runtime = new_runtime(store, clock, %{"branch.v1" => handler})
    run = seed_run(store, "fanout", "deadline-run")

    assert {:ok, %{run: run, plan: plan}} =
             fan_out_default(runtime, run, ["slow", "quick"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1,
               limit: 2,
               timeout_ms: 100,
               retry: %{
                 "maxAttempts" => 2,
                 "backoffMs" => 0,
                 "multiplier" => 2.0,
                 "maxBackoffMs" => 0
               }
             )

    assert {:ok, slow} = Branch.claim(runtime, "fanout", "deadline-run", "w1")
    slow_id = FlowkitStore.Branch.scope_branch_id(plan.scope, "slow")
    assert {:ok, quick} = Branch.claim(runtime, "fanout", "deadline-run", "w2")

    worker = attempt_async(runtime, slow, run, self())
    assert_receive {:entered, "slow"}

    # The untouched branch completes normally while slow is blocked.
    assert {:ok, {:ok, %{"did" => "quick"}}} = Branch.attempt_outcome(runtime, quick, run)

    assert {:ok, %{run: run}} = Branch.complete(runtime, quick, {:ok, %{"did" => "quick"}})
    assert branch_outcome(run, plan, "quick")["status"] == "Succeeded"

    ManualClock.advance(clock, 200)
    send(worker, :release)

    assert_receive {:branch_outcome, {:ok, {:error, %ActivityError{type: :timeout}}}}, 2_000

    assert {:ok, %{run: run}} =
             Branch.complete(runtime, slow, {:error, ActivityError.timeout("deadline")})

    outcome = outcome_of(run, slow_id)
    assert outcome["status"] == "Retrying"
    assert outcome["last_error"] =~ "timeout"

    # No join while a branch is still retrying.
    assert scalar(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}") == 0

    # The retry attempt succeeds within the deadline, with the same effect key.
    assert {:ok, retry} = Branch.claim(runtime, "fanout", "deadline-run", "w3")
    assert retry.attempt == 2
    assert retry.external_activity_id == slow.external_activity_id

    assert {:ok, {:ok, %{"did" => "slow"}}} = Branch.attempt_outcome(runtime, retry, run)
    assert {:ok, %{run: run}} = Branch.complete(runtime, retry, {:ok, %{"did" => "slow"}})
    assert branch_outcome(run, plan, "slow")["status"] == "Succeeded"
  end

  # --- Test 6: cancel fences in-flight branches --------------------------------

  test "cancelling the run fences in-flight branches and blocks the join", %{
    store: store,
    schema: schema
  } do
    {:ok, clock} = start_supervised({ManualClock, 4_000})

    runtime = new_runtime(store, clock, %{"branch.v1" => fn _call -> {:ok, %{"did" => true}} end})
    run = seed_run(store, "fanout", "cancel-run")

    assert {:ok, %{run: _run}} =
             fan_out_default(runtime, run, ["one", "two"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1,
               limit: 2
             )

    assert {:ok, claimed} = Branch.claim(runtime, "fanout", "cancel-run", "w1")
    assert {:ok, cancelled} = Cancellation.cancel(runtime, "fanout", "cancel-run")
    assert cancelled["status"] == "Cancelled"

    assert {:error, %Error{kind: :pin_mismatch}} =
             Branch.complete(runtime, claimed, {:ok, %{"late" => true}})

    # The fenced occurrence rows survive (never committed away) and no join.
    assert scalar(schema, "SELECT count(*) FROM #{tbl(schema, "tasks")}") == 2
    assert scalar(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}") == 0

    # Recovery never joins a cancelled run.
    assert {:ok, :skipped} = Branch.recover(runtime, "fanout", "cancel-run")
  end

  # --- Test 7: exactly-one join with one downstream effect ----------------------

  test "the join commits exactly once with a single downstream effect", %{
    store: store,
    schema: schema
  } do
    {:ok, clock} = start_supervised({ManualClock, 4_000})

    runtime =
      new_runtime(store, clock, %{
        "branch.v1" => fn call -> {:ok, %{"did" => call.input["taskId"]}} end,
        "join.v1" => fn _call -> {:ok, %{"joined" => true}} end
      })

    run = seed_run(store, "fanout", "join-run")

    assert {:ok, %{run: _run, plan: plan}} =
             fan_out_default(runtime, run, ["left", "right"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1,
               limit: 2,
               join_handler: "join.v1",
               join_queue: "joinq"
             )

    assert {:ok, t1} = Branch.claim(runtime, "fanout", "join-run", "w1")
    assert {:ok, t2} = Branch.claim(runtime, "fanout", "join-run", "w2")
    assert {:ok, %{run: run}} = Branch.complete(runtime, t1, {:ok, %{"r" => "left"}})
    assert branch_outcome(run, plan, "left")["status"] == "Succeeded"
    assert scalar(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}") == 0

    assert {:ok, %{run: run}} = Branch.complete(runtime, t2, {:ok, %{"r" => "right"}})
    assert terminal?(branch_outcome(run, plan, "right"))

    # The pump (not the completion) makes the join decision.
    assert {:ok, run} = Recovery.pump_in(runtime, "fanout", "join-run")

    assert [[join_outcome]] = rows(schema, "SELECT outcome FROM #{tbl(schema, "branch_joins")}")

    assert join_outcome == %{
             "status" => "joined",
             "branches" => %{"left" => %{"r" => "left"}, "right" => %{"r" => "right"}}
           }

    assert [[1, 4]] =
             rows(schema, "SELECT plan_revision, revision FROM #{tbl(schema, "branch_joins")}")

    # The run advanced: branch state cleared, history recorded, downstream task.
    assert run["branches"] == nil
    assert run["persistence"]["branchPlan"] == nil
    assert run["revision"] == 4

    assert Enum.any?(run["history"], fn entry ->
             entry["kind"] == "BRANCH_JOINED" and entry["data"]["joinKey"] == "join-1"
           end)

    assert rows(schema, """
           SELECT occurrence_id, external_activity_id, handler, input, queue
           FROM #{tbl(schema, "tasks")}
           """) == [
             [
               "joined:1:join-1",
               "fanout:join-run:joined:1:join-1",
               "join.v1",
               join_outcome,
               "joinq"
             ]
           ]

    # Exactly one join row; a second decision is rejected by the store.
    assert {:error, %Error{kind: :duplicate_operation}} =
             FlowkitStore.record_branch_join(store, %BranchJoin{
               scope: plan.scope,
               join_key: "join-1",
               plan_revision: 1,
               revision: 5,
               outcome: %{"again" => true}
             })

    assert {:ok, nil} = FlowkitStore.read_branch_plan(store, plan.scope, 9)

    assert {:ok, read_back} = FlowkitStore.read_branch_join(store, plan.scope, "join-1")
    assert read_back.outcome == join_outcome

    # Recovery after the join is a no-op.
    assert {:ok, :idle} = Branch.recover(runtime, "fanout", "join-run")
    assert scalar(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}") == 1
  end

  # --- Test 8: crash window between last completion and join -------------------

  test "a crash after the last branch completion recovers to exactly one join", %{
    store: store,
    schema: schema
  } do
    {:ok, clock} = start_supervised({ManualClock, 4_000})

    handlers = %{
      "branch.v1" => fn call -> {:ok, %{"did" => call.input["taskId"]}} end,
      "join.v1" => fn _call -> {:ok, %{"joined" => true}} end
    }

    runtime = new_runtime(store, clock, handlers)
    run = seed_run(store, "fanout", "crash-run")

    assert {:ok, %{run: _run, plan: plan}} =
             fan_out_default(runtime, run, ["a", "b", "c"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1,
               limit: 2,
               join_handler: "join.v1"
             )

    for task_id <- ["a", "b"] do
      assert {:ok, t} = Branch.claim(runtime, "fanout", "crash-run", "w-" <> task_id)
      assert {:ok, %{run: _run}} = Branch.complete(runtime, t, {:ok, %{"did" => task_id}})
    end

    # Crash: the runtime is discarded before the last branch completes; a
    # fresh runtime on the same schema finishes the branch (outcome commit)
    # and then is discarded again before any join runs.
    fresh1 = new_runtime(store, clock, handlers)
    assert {:ok, t3} = Branch.claim(fresh1, "fanout", "crash-run", "w-c")
    assert {:ok, %{run: run}} = Branch.complete(fresh1, t3, {:ok, %{"did" => "c"}})

    assert terminal?(branch_outcome(run, plan, "c"))
    assert scalar(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}") == 0

    # Recovery from persisted state: exactly one join, one downstream effect.
    fresh2 = new_runtime(store, clock, handlers)
    assert {:ok, :joined} = Branch.recover(fresh2, "fanout", "crash-run")

    assert scalar(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}") == 1

    assert scalar(
             schema,
             "SELECT count(*) FROM #{tbl(schema, "tasks")} WHERE handler='join.v1'"
           ) == 1

    # Repeated recovery and racing recoveries never duplicate the decision.
    assert {:ok, :idle} = Branch.recover(fresh2, "fanout", "crash-run")

    1..4
    |> Task.async_stream(fn _ -> Recovery.pump_in(fresh2, "fanout", "crash-run") end)
    |> Enum.each(fn {:ok, result} -> assert match?({:ok, _}, result) end)

    assert scalar(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}") == 1

    assert scalar(
             schema,
             "SELECT count(*) FROM #{tbl(schema, "tasks")} WHERE handler='join.v1'"
           ) == 1
  end

  # --- Test 9: duplicate branch completion is idempotent -----------------------

  test "duplicate branch completion is idempotent", %{store: store, schema: schema} do
    {:ok, clock} = start_supervised({ManualClock, 4_000})

    runtime = new_runtime(store, clock, %{"branch.v1" => fn _call -> {:ok, %{"did" => true}} end})
    run = seed_run(store, "fanout", "dup-run")

    assert {:ok, %{run: _run, plan: plan}} =
             fan_out_default(runtime, run, ["one"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1,
               limit: 1
             )

    one_id = FlowkitStore.Branch.scope_branch_id(plan.scope, "one")
    assert {:ok, task} = Branch.claim(runtime, "fanout", "dup-run", "w1")
    assert {:ok, %{run: run}} = Branch.complete(runtime, task, {:ok, %{"did" => true}})
    assert run["revision"] == 2

    # Same operation id, fingerprint and run: a replay, not a second record.
    # The stored operations snapshot is the Rust-readable wire form; decode it
    # the way every store read path does before replaying it through the API.
    [[fingerprint, result, wire_run]] =
      rows(
        schema,
        """
        SELECT fingerprint, result, snapshot FROM #{tbl(schema, "operations")}
        WHERE operation_id = $1
        """,
        ["flowkit.branch-outcome/v1/#{one_id}/1"]
      )

    committed_run = FlowkitStore.RunWire.decode(wire_run)

    assert {:ok, %FlowkitStore.CommitResult{replayed: true}} =
             FlowkitStore.complete_task(store, %CompleteTaskRequest{
               task: task,
               now: ManualClock.now(clock),
               expected_revision: 1,
               run: committed_run,
               operation_id: "flowkit.branch-outcome/v1/#{one_id}/1",
               fingerprint: fingerprint,
               add_tasks: [],
               result: result
             })

    assert read_run!(store, "fanout", "dup-run")["revision"] == 2

    # A different operation id on the settled branch loses its lease.
    assert {:error, %Error{kind: :lease_lost}} =
             FlowkitStore.complete_task(store, %CompleteTaskRequest{
               task: task,
               now: ManualClock.now(clock),
               expected_revision: 2,
               run: Map.put(run, "revision", 3),
               operation_id: "other-op",
               fingerprint: "other-fp",
               add_tasks: [],
               result: nil
             })

    # The outcome was recorded exactly once.
    assert branch_outcome(run, plan, "one")["status"] == "Succeeded"
    assert scalar(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}") == 0
  end

  # --- Test 10: gates fail closed ----------------------------------------------

  @tag gate: :legacy_v1
  test "legacy gates refuse branch reads, writes and claims", %{store: store} do
    scope = scope_of("ns", "run")
    plan = FlowkitStore.Branch.try_new!(scope, 1, "join", ["task"])

    assert {:error, %Error{feature: "writer-gate", path: "persistence.branch_plan"}} =
             FlowkitStore.persist_branch_plan(store, plan)

    assert {:error, %Error{feature: "persistence-reader", path: "persistence.branch_plan"}} =
             FlowkitStore.read_branch_plan(store, scope, 1)

    assert {:error, %Error{feature: "writer-gate", path: "persistence.branch_join"}} =
             FlowkitStore.record_branch_join(store, %BranchJoin{
               scope: scope,
               join_key: "join",
               plan_revision: 1,
               revision: 1,
               outcome: %{}
             })

    assert {:error, %Error{feature: "persistence-reader", path: "persistence.branch_join"}} =
             FlowkitStore.read_branch_join(store, scope, "join")

    assert {:error, %Error{feature: "persistence-reader"}} =
             FlowkitStore.claim_branch(store, scope, 1, "w", 1_000, 5_000, 1)
  end

  @tag gate: :native_v2
  test "rollback refuses after native branch writes", %{store: store} do
    {:ok, clock} = start_supervised({ManualClock, 4_000})

    runtime = new_runtime(store, clock, %{"branch.v1" => fn _call -> {:ok, %{"did" => true}} end})
    run = seed_run(store, "fanout", "rollback-run")

    assert {:ok, _} =
             fan_out_default(runtime, run, ["one"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1,
               limit: 1
             )

    assert {:error, %Error{feature: "rollback-incompatible"}} =
             FlowkitStore.rollback_to_legacy(store)
  end

  # --- Test 11: persisted plan validation fails closed -------------------------

  @tag gate: :native_v2
  test "corrupt persisted branch plans and joins are rejected", %{store: store} do
    base = branch_run("fanout", "corrupt-run")

    valid =
      FlowkitStore.Branch.try_new!(scope_of("fanout", "corrupt-run"), 1, "join-1", ["one", "two"])

    valid_map = FlowkitStore.Branch.plan_to_map(valid)

    assert {:ok, :ok} =
             FlowkitStore.create_run(
               store,
               put_in(base, ["persistence", "branchPlan"], valid_map),
               "corrupt-run-start",
               "fp"
             )

    corrupts = [
      Map.put(valid_map, "revision", 0),
      Map.put(valid_map, "tasks", :not_a_list),
      put_in(
        valid_map,
        ["tasks", Access.at(1), "external_effect_key"],
        "flowkit.effect/v1/wrong"
      ),
      Map.update!(valid_map, "tasks", fn tasks -> tasks ++ [Enum.at(tasks, 0)] end)
    ]

    for corrupt <- corrupts do
      assert {:error, %Error{kind: :invalid_definition}} =
               FlowkitStore.create_run(
                 store,
                 put_in(base, ["persistence", "branchPlan"], corrupt),
                 "corrupt-run-bad",
                 "fp2"
               )
    end

    assert {:error, %Error{kind: :invalid_definition}} =
             FlowkitStore.record_branch_join(store, %BranchJoin{
               scope: scope_of("fanout", "corrupt-run"),
               join_key: "join-1",
               plan_revision: 1,
               revision: 0,
               outcome: %{}
             })

    assert {:error, %Error{kind: :invalid_definition}} =
             FlowkitStore.record_branch_join(store, %BranchJoin{
               scope: scope_of("fanout", "corrupt-run"),
               join_key: "join-1",
               plan_revision: 2,
               revision: 1,
               outcome: %{}
             })
  end

  # --- Test 12: fingerprint-stable duplicate completion (review fix 1) ---------

  @tag gate: :native_v2
  test "a retried Branch.complete after a discarded runtime replays the identical result", %{
    store: store,
    schema: schema
  } do
    {:ok, clock} = start_supervised({ManualClock, 4_000})

    handlers = %{
      "branch.v1" => fn call -> {:ok, %{"did" => call.input["taskId"]}} end,
      "join.v1" => fn _call -> {:ok, %{"joined" => true}} end
    }

    runtime = new_runtime(store, clock, handlers)
    run = seed_run(store, "fanout", "replay-run")

    assert {:ok, %{run: _seeded, plan: _plan}} =
             fan_out_default(runtime, run, ["only"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1,
               limit: 1,
               join_handler: "join.v1"
             )

    assert {:ok, task} = Branch.claim(runtime, "fanout", "replay-run", "w1")

    # The first completion lands, but the runtime is discarded before the
    # caller learns the answer (ambiguous crash).
    assert {:ok, %{run: run1, replayed: false, result: first_result}} =
             Branch.complete(runtime, task, {:ok, %{"did" => "only"}})

    assert first_result == %{"status" => "succeeded"}

    # A fresh runtime re-calls complete with the same task and outcome: the
    # recorded operation replays with the identical result and no second
    # effect (no revision bump, no duplicate downstream work later).
    fresh = new_runtime(store, clock, handlers)

    assert {:ok, %{run: run2, replayed: true, result: %{"status" => "succeeded"}}} =
             Branch.complete(fresh, task, {:ok, %{"did" => "only"}})

    assert run2 == run1

    # The stored operation's result is the one returned by the replay.
    {:ok, identity_fingerprint} =
      FlowkitExec.Branch.outcome_fingerprint(
        "flowkit.branch-outcome/v1/#{task.occurrence_id}/1",
        task,
        "Succeeded",
        %{"status" => "succeeded"},
        nil,
        nil
      )

    assert {:ok, %FlowkitStore.CommitResult{replayed: true, result: %{"status" => "succeeded"}}} =
             FlowkitStore.replay_operation(
               store,
               %FlowkitStore.RunKey{namespace: "fanout", run_id: "replay-run"},
               "flowkit.branch-outcome/v1/#{task.occurrence_id}/1",
               identity_fingerprint
             )

    # Recovery still joins exactly once with one downstream effect.
    assert {:ok, :joined} = Branch.recover(fresh, "fanout", "replay-run")
    assert scalar(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}") == 1

    assert scalar(
             schema,
             "SELECT count(*) FROM #{tbl(schema, "tasks")} WHERE handler='join.v1'"
           ) == 1
  end

  # --- Test 13: collision-safe fan-out operation ids (review fix 2) ------------

  @tag gate: :native_v2
  test "branch operation ids are versioned and colon-collision safe", %{
    store: store,
    schema: schema
  } do
    ab_c = %{scope_of("fanout", "opid-run") | step: "a:b", phase: "c"}
    a_bc = %{scope_of("fanout", "opid-run") | step: "a", phase: "b:c"}

    id_ab_c =
      FlowkitStore.Branch.scoped_operation_id("flowkit.branch-plan/v1", ab_c, "join-1", 1)

    id_a_bc =
      FlowkitStore.Branch.scoped_operation_id("flowkit.branch-plan/v1", a_bc, "join-1", 1)

    # Length-prefixed components keep "a:b"+"c" distinct from "a"+"b:c".
    assert id_ab_c != id_a_bc
    assert id_ab_c == "flowkit.branch-plan/v1/6:fanout/8:opid-run/1/3:a:b/1:c/6:join-1/1"
    assert id_a_bc == "flowkit.branch-plan/v1/6:fanout/8:opid-run/1/1:a/3:b:c/6:join-1/1"

    # The persisted operation rows carry the encoded identities.
    {:ok, clock} = start_supervised({ManualClock, 4_000})

    runtime = new_runtime(store, clock, %{"branch.v1" => fn _call -> {:ok, %{"did" => true}} end})

    run = seed_run(store, "fanout", "opid-run")

    assert {:ok, %{run: branched, plan: plan_a}} =
             Branch.fan_out(runtime, run, "a:b", "c", "join-1", ["one"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1,
               limit: 1,
               join_handler: "join.v1"
             )

    assert {:ok, t} = Branch.claim(runtime, "fanout", "opid-run", "w1")
    assert {:ok, %{run: completed}} = Branch.complete(runtime, t, {:ok, %{"did" => true}})
    assert {:ok, joined} = Recovery.pump_in(runtime, "fanout", "opid-run")

    assert {:ok, %{run: _rebranched, plan: plan_b}} =
             Branch.fan_out(runtime, joined, "a", "b:c", "join-1", ["two"],
               handler: "branch.v1",
               entry_epoch: 2,
               plan_revision: 2,
               limit: 1,
               join_handler: "join.v1"
             )

    assert branched["revision"] == 1
    assert completed["revision"] == 2
    assert joined["revision"] == 3

    assert {:ok, t2} = Branch.claim(runtime, "fanout", "opid-run", "w2")
    assert {:ok, %{run: _run}} = Branch.complete(runtime, t2, {:ok, %{"did" => true}})

    plan_ids =
      rows(schema, """
      SELECT operation_id FROM #{tbl(schema, "operations")}
      WHERE operation_id LIKE 'flowkit.branch-plan/v1%' ORDER BY operation_id
      """)
      |> Enum.map(&List.first/1)

    assert plan_ids == [
             FlowkitStore.Branch.scoped_operation_id(
               "flowkit.branch-plan/v1",
               plan_a.scope,
               "join-1",
               1
             ),
             FlowkitStore.Branch.scoped_operation_id(
               "flowkit.branch-plan/v1",
               plan_b.scope,
               "join-1",
               2
             )
           ]

    join_ids =
      rows(schema, """
      SELECT operation_id FROM #{tbl(schema, "operations")}
      WHERE operation_id LIKE 'flowkit.branch-join/v1%'
      """)
      |> Enum.map(&List.first/1)

    assert join_ids == [
             FlowkitStore.Branch.scoped_operation_id(
               "flowkit.branch-join/v1",
               plan_a.scope,
               "join-1",
               2
             )
           ]

    # The outcome operation id is versioned around the branch id.
    assert rows(schema, """
           SELECT operation_id FROM #{tbl(schema, "operations")}
           WHERE operation_id LIKE 'flowkit.branch-outcome/v1%'
           """) == [
             [
               "flowkit.branch-outcome/v1/#{plan_a.tasks |> List.first() |> Map.get(:branch_id)}/1"
             ],
             [
               "flowkit.branch-outcome/v1/#{plan_b.tasks |> List.first() |> Map.get(:branch_id)}/1"
             ]
           ]
  end

  # --- Test 14: strict branch decoding (review fix 3) ---------------------------

  @tag gate: :native_v2
  test "unknown plan fields are rejected with a path (mixed-fleet safety)", %{
    store: store,
    schema: schema
  } do
    base = branch_run("fanout", "strict-run")
    valid = FlowkitStore.Branch.try_new!(scope_of("fanout", "strict-run"), 1, "join-1", ["one"])

    # An extra plan field would be denied by Rust's serde, so the Elixir side
    # must reject it too (mixed fleet: writing it would strand Rust readers).
    assert {:error, %Error{kind: :invalid_definition, message: message}} =
             FlowkitStore.create_run(
               store,
               put_in(
                 base,
                 ["persistence", "branchPlan"],
                 Map.put(FlowkitStore.Branch.plan_to_map(valid), "fanoutLimit", 2)
               ),
               "strict-run-start",
               "fp"
             )

    assert message =~ "branchPlan" and message =~ "fanoutLimit"

    # Unknown task-plan fields.
    task_map =
      FlowkitStore.Branch.plan_to_map(valid)
      |> update_in(["tasks", Access.at(0)], &Map.put(&1, "priority", 1))

    assert {:error, %Error{kind: :invalid_definition, message: message}} =
             FlowkitStore.create_run(
               store,
               put_in(base, ["persistence", "branchPlan"], task_map),
               "strict-run-start",
               "fp"
             )

    assert message =~ "branchPlan.tasks" and message =~ "priority"

    # Unknown scope fields.
    scope_map =
      FlowkitStore.Branch.plan_to_map(valid)
      |> update_in(["scope"], &Map.put(&1, "tenant", "x"))

    assert {:error, %Error{kind: :invalid_definition, message: message}} =
             FlowkitStore.create_run(
               store,
               put_in(base, ["persistence", "branchPlan"], scope_map),
               "strict-run-start",
               "fp"
             )

    assert message =~ "branchPlan.scope" and message =~ "tenant"

    # The read boundary fails closed too: mutate a persisted plan row.
    {:ok, clock} = start_supervised({ManualClock, 4_000})

    runtime = new_runtime(store, clock, %{"branch.v1" => fn _call -> {:ok, %{"did" => true}} end})

    run = seed_run(store, "fanout", "strict-run")

    assert {:ok, %{plan: plan}} =
             Branch.fan_out(runtime, run, "orchestrate", "entry", "join-1", ["one"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1
             )

    Repo.query!(
      "UPDATE #{tbl(schema, "branch_plans")} SET plan = plan || '{\"hacked\":true}'",
      []
    )

    assert {:error, %Error{kind: :invalid_definition, message: message}} =
             FlowkitStore.read_branch_plan(store, plan.scope, 1)

    assert message =~ "branchPlan" and message =~ "hacked"
  end

  # --- E16 review recheck: the late-completion fence ---------------------------
  #
  # The durable parity driver can never reach this state (its claim loop
  # consumes a cancelled branch's queued row before any completion), so the
  # fence is constructed directly at the store/API level: two workers hold
  # claims before the fail-fast commit lands, the failing branch settles, and
  # the racing worker — still holding its valid lease — completes late.

  test "a late completion of a fail-fast-cancelled branch is refused typed and changes nothing",
       %{
         store: store,
         schema: schema
       } do
    {:ok, clock} = start_supervised({ManualClock, 4_000})

    runtime =
      new_runtime(store, clock, %{
        "branch.v1" => fn call -> {:ok, %{"did" => call.input["taskId"]}} end,
        "join.v1" => fn _call -> {:ok, %{"joined" => true}} end
      })

    run = seed_run(store, "failfast", "late-completion-run")

    assert {:ok, %{run: _run, plan: plan}} =
             fan_out_default(runtime, run, ["first", "second"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1,
               limit: 2,
               fail_fast: true,
               join_handler: "join.v1",
               join_queue: "joinq"
             )

    first_id = FlowkitStore.Branch.scope_branch_id(plan.scope, "first")
    second_id = FlowkitStore.Branch.scope_branch_id(plan.scope, "second")

    # Both claims are held before the cancellation lands.
    assert {:ok, failing_task} = Branch.claim(runtime, "failfast", "late-completion-run", "w1")
    assert failing_task.occurrence_id == first_id

    assert {:ok, late_task} = Branch.claim(runtime, "failfast", "late-completion-run", "w2")
    assert late_task.occurrence_id == second_id

    # The fail-fast commit: the first branch settles Failed and cancels the
    # second in the same transaction. The second's task row keeps its lease.
    assert {:ok, %{run: run}} =
             Branch.complete(runtime, failing_task, {:error, ActivityError.failed("boom")})

    assert branch_outcome(run, plan, "first")["status"] == "Failed"
    assert branch_outcome(run, plan, "second")["status"] == "Cancelled"

    # The racing worker finishes after the cancellation, lease still valid:
    # the completion is refused typed and must commit nothing.
    before = read_run!(store, "failfast", "late-completion-run")

    assert {:error, %Error{kind: :invalid_definition} = error} =
             Branch.complete(runtime, late_task, {:ok, %{"late" => true}})

    assert error.message == "branch was cancelled by fail-fast; its outcome can no longer commit"

    assert read_run!(store, "failfast", "late-completion-run") == before,
           "the refused completion must not alter the run snapshot"

    # The cancelled branch's queued row is untouched (still leased, never
    # deleted by the refusal).
    assert rows(
             schema,
             "SELECT occurrence_id, lease_owner FROM #{tbl(schema, "tasks")} WHERE occurrence_id = $1",
             [second_id]
           ) == [[second_id, "w2"]]

    # No join decision and no downstream effect has happened.
    assert scalar(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}") == 0

    assert rows(
             schema,
             "SELECT count(*) FROM #{tbl(schema, "tasks")} WHERE occurrence_id LIKE 'joined:%'"
           ) == [
             [0]
           ]

    # Recovery still joins exactly once, with the cancelled branch omitted
    # from the join outcome (the interpreter records it cancelled, not failed).
    assert {:ok, joined} = Recovery.pump_in(runtime, "failfast", "late-completion-run")
    assert joined["branches"] == nil

    assert [[join_outcome]] = rows(schema, "SELECT outcome FROM #{tbl(schema, "branch_joins")}")

    # The failed branch carries its error; the cancelled branch is omitted
    # entirely (the interpreter records it cancelled, not failed).
    assert join_outcome == %{
             "status" => "joined",
             "branches" => %{"first" => %{"error" => "ActivityError<failed>: boom"}}
           }

    assert rows(schema, """
           SELECT occurrence_id, input, queue FROM #{tbl(schema, "tasks")}
           WHERE occurrence_id LIKE 'joined:%'
           """) == [
             ["joined:1:join-1", join_outcome, "joinq"]
           ]

    # A second pump makes no second join decision and the late completion
    # cannot resurrect anything (the idle re-pump may advance the revision,
    # but the join row count and the downstream effect stay fixed).
    assert {:ok, reread} = Recovery.pump_in(runtime, "failfast", "late-completion-run")
    assert reread["branches"] == nil

    assert scalar(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}") == 1

    assert rows(
             schema,
             "SELECT count(*) FROM #{tbl(schema, "tasks")} WHERE occurrence_id LIKE 'joined:%'"
           ) == [
             [1]
           ]
  end
end
