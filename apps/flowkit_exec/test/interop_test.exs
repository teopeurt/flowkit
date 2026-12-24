defmodule FlowkitExec.InteropTest do
  @moduledoc """
  E10 mixed-fleet proof: one shared PostgreSQL schema (created by the Elixir
  `FlowkitStore.connect/3` migration) hosts runs written by BOTH engines.

  The Rust side is the pinned reference runtime driven by the harness in
  `test/interop/rust_harness/` (built out-of-tree with
  `test/interop/build_harness.sh`; `FLOWKIT_INTEROP_RUST_BIN` must point at the
  built binary). Each phase runs as a separate OS process, so the handoff is a
  real cross-process, cross-engine handoff through the wire-compatible store,
  not an in-memory exchange.

  Direction 1: the Rust worker starts the pinned durable approval run, executes
  `prepare.v1` and parks on the `approval.received` wait; the Elixir worker
  reloads the run, accepts the signal, fires the cooldown timer, executes
  `publish.v1` on its queue and completes the run.

  Direction 2: the Elixir worker starts and parks its own run; the Rust worker
  reloads it, signals, ticks and completes it.

  E15 branch boundary: a durable branch plan opened by the Elixir engine is
  refused with a typed `UnsupportedCapability` diagnostic by the legacy v1
  Rust peer (`branch-attempt` harness phase) and the run stays recoverable by
  the Elixir engine — exactly one join, no duplicated effects. A runtime
  configured for a legacy v1 peer fleet (`fleet_protocol: :legacy_v1`) is
  gated to legacy v1 for branch runs and refuses to open branch plans. No
  Rust branch support is claimed: cross-engine branch execution is a FlowKit
  upstream item (`test/conformance/fixtures/orchestrate/branch-boundary.json`).
  """

  use ExUnit.Case, async: false

  alias FlowkitExec.{Branch, Engine, Recorder, Recovery, Registry, Runtime}
  alias FlowkitExec.TestHarness
  alias FlowkitStore.{Error, Repo, RunKey}

  @moduletag :interop

  @namespace "interop-fleet"
  @fixture_path Path.expand("../../../test/conformance/fixtures/portable-approval.json", __DIR__)
  @definition Jason.decode!(File.read!(@fixture_path))
  @handler_version "handlers-v1"

  @boundary_path Path.expand(
                   "../../../test/conformance/fixtures/orchestrate/branch-boundary.json",
                   __DIR__
                 )

  @branch_boundary Jason.decode!(File.read!(@boundary_path))

  @boundary_run "branch-boundary"
  @branch_worker_lease_ms 400
  @drive_limit 256

  setup do
    url = TestHarness.repo_url()
    schema = "flowkit_e10_interop_" <> Integer.to_string(System.unique_integer([:positive]))

    assert {:ok, store} = FlowkitStore.connect(url, schema)

    on_exit(fn ->
      _ = FlowkitStore.drop_schema(schema)
    end)

    {:ok, store: store, url: url, schema: schema}
  end

  @tag :interop
  test "Rust parks a run on a wait; the Elixir worker resumes it and publishes", %{
    store: store,
    url: url,
    schema: schema
  } do
    bin = rust_bin!()
    {report, 0} = run_harness(bin, "prepare", schema, "rust-created", url)
    assert report["status"] == "Waiting"
    assert report["wait_event_type"] == "approval.received"

    # The Elixir worker reloads the Rust-created run from the shared store.
    run = read_run!(store, "rust-created")
    assert run["status"] == "Waiting"

    wait = run["wait"]
    assert wait["event_type"] == "approval.received"
    assert wait["correlation"] == "rust-created"
    assert wait["on_success"] == "sleep"

    {:ok, publish_pid} = start_supervised(Recorder)

    runtime = elixir_runtime(store, %{"publish.v1" => publish_handler(publish_pid)})

    assert {:ok, accepted} =
             Engine.signal(
               runtime,
               @namespace,
               "rust-created",
               "approval-1",
               wait["occurrence_id"],
               wait["event_type"],
               wait["correlation"],
               %{"approved" => true}
             )

    assert accepted["stage"] == "sleep"

    # the cooldown timer fires once its deadline passes
    Process.sleep(1_100)
    assert {:ok, _fired} = Engine.tick(runtime, @namespace, "rust-created")

    assert {:ok, completed} =
             Runtime.poll_and_execute_in(runtime, @namespace, "default", "elixir-worker")

    assert completed["status"] == "Completed"

    assert %{"published" => %{"prepared" => "purchase-42", "activityId" => activity_id}} =
             completed["terminal_output"]

    assert is_binary(activity_id)

    assert [%{"prepared" => %{"prepared" => "purchase-42"}}] = Recorder.calls(publish_pid)

    # the completed run is Rust-readable wire: no second publication on a reload
    assert {:ok, 0} = Runtime.recover_in(runtime, @namespace)
    assert length(Recorder.calls(publish_pid)) == 1
  end

  @tag :interop
  test "Elixir parks a run on a wait; the Rust worker reads it and completes", %{
    store: store,
    url: url,
    schema: schema
  } do
    bin = rust_bin!()
    {:ok, publish_pid} = start_supervised(Recorder)

    runtime =
      elixir_runtime(store, %{
        "prepare.v1" => fn call ->
          Recorder.record(publish_pid, {:prepare, call.input})
          {:ok, %{"prepared" => call.input["request"]}}
        end,
        "publish.v1" => publish_handler(publish_pid)
      })

    assert {:ok, _run} =
             Runtime.start(
               runtime,
               @definition,
               "elixir-created",
               %{"request" => "purchase-42"},
               @namespace
             )

    assert {:ok, waiting} =
             Runtime.poll_and_execute_in(runtime, @namespace, "default", "elixir-worker")

    assert waiting["status"] == "Waiting"
    assert waiting["wait"]["event_type"] == "approval.received"

    {report, 0} = run_harness(bin, "resume", schema, "elixir-created", url)
    assert report["status"] == "Completed"

    # the Elixir side reads back the Rust-completed run
    final = read_run!(store, "elixir-created")
    assert final["status"] == "Completed"

    assert %{"published" => %{"prepared" => "purchase-42"}} = final["terminal_output"]

    assert [{:prepare, %{"request" => "purchase-42"}}] = Recorder.calls(publish_pid)
  end

  # --- E15: the mixed-fleet legacy v1 gate for branch runs ---------------------

  @tag :interop
  test "the mixed-fleet legacy v1 gate refuses to open branch plans with a typed diagnostic", %{
    url: url,
    schema: schema
  } do
    # Branch runs are native v2, so the gate side connects with the native v2
    # store gate over the same shared schema.
    {:ok, store} = FlowkitStore.connect(url, schema, gate: :native_v2)
    expected = @branch_boundary["mixedFleetGate"]

    runtime =
      Runtime.new(store,
        clock: system_clock(),
        registry:
          Registry.new("handlers-v1", %{"branch.v1" => fn _call -> {:ok, %{"did" => true}} end}),
        native_v2: true,
        fleet_protocol: :legacy_v1
      )

    run = seed_branch_run(store, "gated-branch")

    assert {:error, %Error{kind: :unsupported_capability} = error} =
             Branch.fan_out(runtime, run, "orchestrate", "entry", "join-1", ["t1"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1
             )

    assert error.feature == expected["feature"]
    assert error.path == expected["path"]
    assert error.reason =~ expected["reasonMatches"]

    # Nothing was opened: the run snapshot is untouched and no plan, task or
    # join rows exist.
    assert read_run!(store, "gated-branch") == run

    assert [[0]] = rows(schema, "SELECT count(*) FROM #{tbl(schema, "branch_plans")}")
    assert [[0]] = rows(schema, "SELECT count(*) FROM #{tbl(schema, "branch_tasks")}")
    assert [[0]] = rows(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}")
  end

  # --- E15: the cross-engine branch boundary -----------------------------------

  @tag :interop
  test "a branch plan opened by the Elixir engine is refused typed by the legacy v1 peer and stays recoverable",
       %{
         url: url,
         schema: schema
       } do
    bin = rust_bin!()
    {:ok, store} = FlowkitStore.connect(url, schema, gate: :native_v2)

    {:ok, calls} =
      start_supervised(Supervisor.child_spec({Recorder, []}, id: :branch_boundary_calls))

    {:ok, effects} =
      start_supervised(Supervisor.child_spec({Recorder, []}, id: :branch_boundary_effects))

    runtime = boundary_runtime(store, calls, effects)

    run = seed_branch_run(store, @boundary_run)

    # The Elixir branch engine opens the durable plan: two branch tasks on the
    # legacy v1 queue partition, every branch still pending.
    assert {:ok, %{run: branched, plan: _plan}} =
             Branch.fan_out(runtime, run, "orchestrate", "entry", "join-1", ["t1", "t2"],
               handler: "branch.v1",
               entry_epoch: 1,
               plan_revision: 1,
               limit: 2,
               join_handler: "join.v1",
               join_queue: "joinq"
             )

    assert branched["status"] == "Running"

    assert Enum.all?(branched["branches"]["outcomes"], fn {_, outcome} ->
             outcome["status"] == "Pending"
           end)

    assert [[2]] = rows(schema, "SELECT count(*) FROM #{tbl(schema, "tasks")}")

    # The legacy v1 peer (the pinned Rust reference runtime) attempts the
    # branch work: claim/execute on the branch queue and the branch recovery
    # surface. Both must refuse typed — no Rust branch support is claimed.
    {report, 0} = run_harness(bin, "branch-attempt", schema, @boundary_run, url)
    assert report["status"] == "refused"

    claim = boundary_surface(report, "claim-branch-task")
    assert claim["result"] == "refused"
    assert claim["error"]["kind"] == "UnsupportedCapability"
    assert claim["error"]["engine"] == "native"
    assert claim["error"]["feature"] == "persistence-reader"
    assert claim["error"]["path"] == "persistence"
    assert claim["error"]["reason"] == "Legacy reader cannot interpret native v2 snapshot state."

    recovery = boundary_surface(report, "recover-branches")
    assert recovery["result"] == "refused"
    assert recovery["error"]["kind"] == "UnsupportedCapability"
    assert recovery["error"]["engine"] == "native"
    assert recovery["error"]["feature"] == "branch-execution"
    assert recovery["error"]["path"] == "branch.recover"
    assert recovery["error"]["reason"] != ""

    # The refused attempt left the run recoverable: still Running, plan live.
    stranded = read_run!(store, @boundary_run)
    assert stranded["status"] == "Running"
    assert is_map(stranded["branches"])

    # The peer's stranded claim lease expires before the Elixir engine resumes.
    Process.sleep(@branch_worker_lease_ms + 300)

    drive_branches(runtime, @namespace, @boundary_run)

    # Each planned branch executed exactly once — the peer ran nothing — and
    # the join fired exactly once, enqueuing its downstream task once.
    assert Recorder.calls(calls) == ["t1", "t2"]
    assert [[1]] = rows(schema, "SELECT count(*) FROM #{tbl(schema, "branch_plans")}")
    assert [[2]] = rows(schema, "SELECT count(*) FROM #{tbl(schema, "branch_tasks")}")
    assert [[1]] = rows(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}")

    assert [[join_outcome]] = rows(schema, "SELECT outcome FROM #{tbl(schema, "branch_joins")}")

    assert rows(
             schema,
             "SELECT occurrence_id, handler, queue, input FROM #{tbl(schema, "tasks")} WHERE queue = 'joinq'"
           ) ==
             [["joined:1:join-1", "join.v1", "joinq", join_outcome]]

    # Recovery after the join is a no-op: no second join, no replayed branch.
    drive_branches(runtime, @namespace, @boundary_run)
    assert Recorder.calls(calls) == ["t1", "t2"]
    assert [[1]] = rows(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}")

    # The parent run is an ordinary durable run: after the join the Elixir
    # interpreter resumes it and drives it to terminal completion — the peer's
    # refusal cost the fleet nothing but a short lease.
    assert {:ok, prepared} =
             Runtime.poll_and_execute_in(runtime, @namespace, "default", "elixir-worker")

    assert prepared["status"] == "Waiting"
    wait = prepared["wait"]
    assert wait["event_type"] == "approval.received"

    assert {:ok, accepted} =
             Engine.signal(
               runtime,
               @namespace,
               @boundary_run,
               "approval-1",
               wait["occurrence_id"],
               wait["event_type"],
               wait["correlation"],
               %{"approved" => true}
             )

    assert accepted["stage"] == "sleep"

    Process.sleep(1_100)
    assert {:ok, _fired} = Engine.tick(runtime, @namespace, @boundary_run)

    assert {:ok, completed} =
             Runtime.poll_and_execute_in(runtime, @namespace, "default", "elixir-worker")

    assert completed["status"] == "Completed"
    assert %{"published" => %{"prepared" => "native-v2"}} = completed["terminal_output"]

    assert Recorder.calls(calls) == ["t1", "t2"]
    assert Recorder.calls(effects) == [{:prepare, "native-v2"}, :publish]

    # The boundary state is untouched by the run's own progression: one join,
    # one downstream join task, no replayed branch work.
    assert [[1]] = rows(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}")

    assert rows(schema, "SELECT count(*) FROM #{tbl(schema, "tasks")}") == [[1]]

    assert read_run!(store, @boundary_run)["status"] == "Completed"
  end

  # --- helpers ---------------------------------------------------------------

  defp system_clock, do: fn -> System.system_time(:millisecond) end

  defp boundary_runtime(store, calls, effects) do
    Runtime.new(store,
      clock: system_clock(),
      registry:
        Registry.new("handlers-v1", %{
          "branch.v1" => fn call ->
            Recorder.record(calls, call.input["taskId"])
            {:ok, %{"did" => call.input["taskId"]}}
          end,
          "prepare.v1" => fn call ->
            Recorder.record(effects, {:prepare, call.input["request"]})
            {:ok, %{"prepared" => call.input["request"]}}
          end,
          "publish.v1" => fn call ->
            Recorder.record(effects, :publish)
            {:ok, %{"published" => call.input["prepared"]}}
          end
        }),
      native_v2: true,
      lease_ms: 5_000
    )
  end

  # The boundary run pins the portable approval definition (the wire-spelling
  # durable definition the mixed-fleet proof shares with the Rust engine), with
  # branch execution enabled on the native v2 persistence block.
  defp seed_branch_run(store, run_id) do
    {:ok, hash} = FlowkitLang.Canonical.sha256_pin(@definition)

    snapshot =
      TestHarness.snapshot(@namespace, run_id)
      |> put_in(["pin"], %{
        "namespace" => @namespace,
        "workflow_id" => @definition["workflowId"],
        "run_id" => run_id,
        "definition_id" => @definition["definitionId"],
        "version" => @definition["version"],
        "definition_hash" => hash,
        "handler_registry_version" => "handlers-v1",
        "snapshot" => @definition
      })
      |> put_in(["persistence", "execution", "branchExecution"], true)

    assert {:ok, :ok} =
             FlowkitStore.create_run(store, snapshot, "#{run_id}-start", "branch-gate-seed")

    read_run!(store, run_id)
  end

  defp boundary_surface(report, surface) do
    Enum.find(report["attempts"], &(&1["surface"] == surface)) ||
      flunk("the harness report has no #{surface} attempt: #{inspect(report)}")
  end

  # The E15 durable branch worker loop (mirrors the shared E14 driver, but on
  # the system clock so both engines share one wall-clock lease domain).
  defp drive_branches(runtime, namespace, run_id, iterations \\ 0)

  defp drive_branches(_runtime, _namespace, _run_id, iterations) when iterations > @drive_limit do
    flunk("branch driver exceeded #{@drive_limit} iterations")
  end

  defp drive_branches(runtime, namespace, run_id, iterations) do
    case Branch.claim(runtime, namespace, run_id, "elixir-worker") do
      {:ok, nil} ->
        before = read_run!(runtime.store, run_id)

        case Recovery.pump_in(runtime, namespace, run_id) do
          {:ok, after_pump} ->
            if after_pump == before do
              if is_map(before["branches"]) and Branch.settled?(before) do
                flunk("branch driver stalled for #{namespace}/#{run_id}")
              end
            else
              drive_branches(runtime, namespace, run_id, iterations + 1)
            end

          {:error, error} ->
            flunk("pump failed for #{namespace}/#{run_id}: #{inspect(error)}")
        end

      {:ok, task} ->
        {:ok, run} =
          FlowkitStore.read_run(runtime.store, %RunKey{namespace: namespace, run_id: run_id})

        {:ok, outcome} = Branch.attempt_outcome(runtime, task, run)
        assert {:ok, _} = Branch.complete(runtime, task, outcome)

        drive_branches(runtime, namespace, run_id, iterations + 1)

      {:error, error} ->
        flunk("claim failed for #{namespace}/#{run_id}: #{inspect(error)}")
    end
  end

  defp tbl(schema, name), do: "\"#{schema}\".#{name}"

  defp rows(_schema, sql), do: Repo.query!(sql, []).rows

  defp rust_bin! do
    case System.get_env("FLOWKIT_INTEROP_RUST_BIN") do
      nil -> flunk("FLOWKIT_INTEROP_RUST_BIN must point at the built interop harness")
      "" -> flunk("FLOWKIT_INTEROP_RUST_BIN must point at the built interop harness")
      path -> path
    end
  end

  defp run_harness(bin, phase, schema, run_id, url) do
    env = [
      {"FLOWKIT_DATABASE_URL", url},
      {"LANG", "en_US.UTF-8"},
      {"LC_ALL", "en_US.UTF-8"}
    ]

    {output, status} =
      System.cmd(bin, [phase, schema, @namespace, run_id, @fixture_path],
        env: env,
        stderr_to_stdout: true
      )

    case status do
      0 -> {Jason.decode!(output), 0}
      code -> flunk("harness #{phase} exited #{code}: #{output}")
    end
  end

  defp elixir_runtime(store, handlers) do
    Runtime.new(store,
      clock: fn -> System.system_time(:millisecond) end,
      registry: Registry.new(@handler_version, handlers)
    )
  end

  defp publish_handler(pid) do
    fn call ->
      Recorder.record(pid, call.input)
      {:ok, %{"published" => call.input["prepared"]}}
    end
  end

  defp read_run!(store, run_id) do
    assert {:ok, run} =
             FlowkitStore.read_run(store, %RunKey{namespace: @namespace, run_id: run_id})

    run
  end
end
