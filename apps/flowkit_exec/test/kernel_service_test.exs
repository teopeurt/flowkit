defmodule FlowkitExec.KernelServiceTest do
  @moduledoc """
  The kernel service-boundary regression: `Executor.StartKernel` and
  `Executor.Work` expose the full-FlowDefinition kernel surface through the
  same gRPC service contract as the portable RPCs.

  The test follows `service_test.exs` (fresh schema, disposable PostgreSQL,
  service under an explicit supervisor, handlers called directly with a
  `%{server: Service.server(name)}` stream) and drives the
  `orchestrate-auto` parity scenario end to end: `StartKernel` parks the run
  on a live branch plan, `Work` claims/attempts/completes branch tasks and
  pumps the join, and the run reaches `Completed` with exactly one plan row,
  one task row per branch and one join row. `Work` served for a portable run
  fails typed, and a service without a `runtime_factory` serves kernel work
  through its static runtime.
  """

  use ExUnit.Case, async: false

  alias FlowkitExec.{DurableKernelDriver, ManualClock, Recorder, Registry, Runtime, Service}
  alias FlowkitExec.FlowDefinition.OrderedJson
  alias FlowkitExec.Service.Handler
  alias FlowkitStore.Repo

  @worker "kernel-test-worker"
  @drive_budget 512

  @fixture_path Path.expand("../../../test/conformance/fixtures/parity-outcomes.json", __DIR__)
  {vector, _orders} = OrderedJson.decode!(File.read!(@fixture_path))
  @vector vector

  setup do
    schema = "flowkit_kernel_svc_" <> Integer.to_string(System.unique_integer([:positive]))
    # Kernel runs are native v2 (E13/E14): the store connects with the
    # native-v2 writer gate, like the durable parity suites.
    assert {:ok, store} = FlowkitStore.connect(repo_url(), schema, gate: :native_v2)
    on_exit(fn -> FlowkitStore.drop_schema(schema) end)

    socket_path =
      Path.join(System.tmp_dir!(), "flowkit_kernel_#{System.unique_integer([:positive])}.sock")

    on_exit(fn -> File.rm(socket_path) end)

    {:ok, store: store, schema: schema, socket_path: socket_path}
  end

  test "StartKernel parks an orchestrate run on a live plan and Work drives it to completion", %{
    store: store,
    schema: schema,
    socket_path: socket_path
  } do
    scenario = scenario_by_id!("orchestrate-auto")
    namespace = "kernel-svc"
    run_id = "kernel-1"
    {:ok, clock} = start_supervised({ManualClock, 1_000})
    calls = recorder!(:kernel_svc_calls)
    registry = DurableKernelDriver.kernel_registry(@vector, scenario, calls)

    runtime_factory = fn _context ->
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry: registry,
        native_v2: true
      )
    end

    name = :"kernel_service_#{System.unique_integer([:positive])}"
    sup = start_service!(socket_path, base_runtime(store, clock, registry), runtime_factory, name)
    stream = stub(name)

    started =
      Handler.start_kernel(stream, %FlowkitExecutor.StartRunRequest{
        namespace: namespace,
        run_id: run_id,
        definition_json: Jason.encode!(scenario["definition"]),
        input_json: Jason.encode!(scenario["subject"])
      })

    started_run = Jason.decode!(started.run_json)
    assert started_run["status"] == "Running", "the started run is Running"
    assert is_map(started_run["branches"]), "the response snapshot carries a live branches plan"
    assert started_run["projections"]["kernelState"]["phase"] == "orchestration"

    # The plan is durable: one plan row already committed with the run advance.
    assert [[1]] = rows(schema, "SELECT count(*) FROM #{tbl(schema, "branch_plans")}")

    worked = work_once(stream, namespace, run_id)
    assert worked.worked == true, "the first work unit executes a branch task"

    final = work_until_terminal(stream, namespace, run_id)
    assert final["status"] == "Completed"
    assert final["branches"] == nil

    # No double dispatch: exactly one plan row, one task row per planned
    # branch, exactly one join — and each branch task executed exactly once.
    assert [[1]] = rows(schema, "SELECT count(*) FROM #{tbl(schema, "branch_plans")}")
    assert [[2]] = rows(schema, "SELECT count(*) FROM #{tbl(schema, "branch_tasks")}")
    assert [[1]] = rows(schema, "SELECT count(*) FROM #{tbl(schema, "branch_joins")}")
    assert Recorder.calls(calls) == ["t1", "t2"]

    Supervisor.stop(sup, :normal, 5_000)
  end

  test "Work served for a portable run fails with the typed precondition error", %{
    store: store,
    socket_path: socket_path
  } do
    publishes = :ets.new(:kernel_svc_publishes, [:public, :bag])

    handlers = %{
      "prepare.v1" => fn _call -> {:ok, %{"prepared" => true}} end,
      "publish.v1" => fn call ->
        :ets.insert(publishes, {make_ref(), call.input})
        {:ok, %{"published" => call.input["prepared"]}}
      end
    }

    runtime =
      Runtime.new(store,
        clock: fn -> System.system_time(:millisecond) end,
        registry: Registry.new("handlers-v1", handlers)
      )

    name = :"kernel_service_portable_#{System.unique_integer([:positive])}"
    sup = start_service!(socket_path, runtime, nil, name)
    stream = stub(name)

    _ =
      Handler.start_run(stream, %FlowkitExecutor.StartRunRequest{
        namespace: "kernel-svc-portable",
        run_id: "portable-1",
        definition_json: Jason.encode!(FlowkitLang.Fixtures.load!("portable-approval.json")),
        input_json: Jason.encode!(%{"request" => "purchase-42"})
      })

    error =
      assert_raise GRPC.RPCError, fn ->
        Handler.work(stream, %FlowkitExecutor.WorkRequest{
          namespace: "kernel-svc-portable",
          run_id: "portable-1",
          worker: @worker
        })
      end

    assert error.status == GRPC.Status.failed_precondition()

    Supervisor.stop(sup, :normal, 5_000)
  end

  test "kernel system-step ActivityError fails the run with a canonical string history message",
       %{
         store: store
       } do
    scenario = scenario_by_id!("entry-rule-release")
    base = DurableKernelDriver.kernel_registry(@vector, scenario, nil)

    registry = %{
      base
      | handlers:
          Map.put(base.handlers, "kernel.system_step", fn _input ->
            {:error,
             FlowkitExec.ActivityError.failed(
               "triage returned invalid JSON: (empty reply)",
               false
             )}
          end)
    }

    {:ok, clock} = start_supervised({ManualClock, 1_000})
    runtime = base_runtime(store, clock, registry)

    {:ok, run} =
      Runtime.start_kernel(
        runtime,
        scenario["definition"],
        "kernel-error-1",
        scenario["subject"],
        "kernel-error"
      )

    assert run["status"] == "Failed"
    [failed] = Enum.filter(run["history"], &(&1["kind"] == "kernel_failed"))
    assert failed["data"]["message"] == "triage returned invalid JSON: (empty reply)"
  end

  test "a service without a runtime_factory serves kernel work through its static runtime", %{
    store: store,
    socket_path: socket_path
  } do
    scenario = scenario_by_id!("orchestrate-auto")
    namespace = "kernel-svc-static"
    run_id = "kernel-static-1"
    {:ok, clock} = start_supervised({ManualClock, 1_000})
    registry = DurableKernelDriver.kernel_registry(@vector, scenario, nil)
    runtime = base_runtime(store, clock, registry)

    # Configuration is validated first: the factory must be a 1-arity function.
    assert_raise ArgumentError, ~r/runtime_factory must be a 1-arity function/, fn ->
      Service.start_link(
        Keyword.merge(service_opts(socket_path, runtime, :kernel_service_cfg),
          runtime_factory: :oops
        )
      )
    end

    name = :"kernel_service_static_#{System.unique_integer([:positive])}"
    sup = start_service!(socket_path, runtime, nil, name)
    stream = stub(name)

    _ =
      Handler.start_kernel(stream, %FlowkitExecutor.StartRunRequest{
        namespace: namespace,
        run_id: run_id,
        definition_json: Jason.encode!(scenario["definition"]),
        input_json: Jason.encode!(scenario["subject"])
      })

    final = work_until_terminal(stream, namespace, run_id)
    assert final["status"] == "Completed"

    Supervisor.stop(sup, :normal, 5_000)
  end

  # --- the Work driver ----------------------------------------------------------

  # One work unit per call, exactly as the Deepkode driver loop drives a run:
  # `Work` while it makes progress, `Tick` for a due SLA when nothing was
  # claimable, bounded fail-closed.
  defp work_until_terminal(stream, namespace, run_id, budget \\ @drive_budget)

  defp work_until_terminal(_stream, _namespace, _run_id, budget) when budget <= 0 do
    flunk("kernel work driver exceeded #{@drive_budget} units without reaching a terminal status")
  end

  defp work_until_terminal(stream, namespace, run_id, budget) do
    response = work_once(stream, namespace, run_id)
    run = Jason.decode!(response.run_json)

    cond do
      response.worked ->
        work_until_terminal(stream, namespace, run_id, budget - 1)

      run["status"] == "Running" ->
        _ =
          Handler.tick(stream, %FlowkitExecutor.TickRequest{
            namespace: namespace,
            run_id: run_id
          })

        work_until_terminal(stream, namespace, run_id, budget - 1)

      true ->
        run
    end
  end

  defp work_once(stream, namespace, run_id) do
    Handler.work(stream, %FlowkitExecutor.WorkRequest{
      namespace: namespace,
      run_id: run_id,
      worker: @worker
    })
  end

  # --- plumbing -------------------------------------------------------------------

  defp repo_url, do: Application.fetch_env!(:flowkit_store, FlowkitStore.Repo)[:url]

  defp base_runtime(store, clock, registry) do
    Runtime.new(store,
      clock: ManualClock.clock(clock),
      registry: registry,
      native_v2: true
    )
  end

  defp service_opts(socket_path, runtime, name) do
    [
      socket_path: socket_path,
      runtime: runtime,
      name: name,
      stream_poll_ms: 10,
      stream_timeout_ms: 15_000,
      stream_max_events: 1_000
    ]
  end

  defp start_service!(socket_path, runtime, runtime_factory, name) do
    opts =
      if runtime_factory do
        Keyword.put(service_opts(socket_path, runtime, name), :runtime_factory, runtime_factory)
      else
        service_opts(socket_path, runtime, name)
      end

    {:ok, sup} = Supervisor.start_link([{Service, opts}], strategy: :one_for_one)

    assert File.exists?(socket_path), "socket file materialized"

    sup
  end

  defp stub(name), do: %{server: Service.server(name)}

  defp scenario_by_id!(id) do
    Enum.find(@vector["scenarios"], &(&1["id"] == id)) || flunk("missing fixture scenario #{id}")
  end

  defp recorder!(id), do: start_supervised!(Supervisor.child_spec({Recorder, []}, id: id))

  defp tbl(schema, name), do: "\"#{schema}\".#{name}"

  defp rows(_schema, sql, args \\ []), do: Repo.query!(sql, args).rows
end
