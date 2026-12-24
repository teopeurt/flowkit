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

  alias FlowkitExec.{
    ActivityError,
    Branch,
    DeepkodeHandlers,
    DurableKernelDriver,
    ManualClock,
    Recorder,
    Registry,
    Runtime,
    Service
  }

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

  test "configured activity timeout flows into the durable branch plan deadline", %{store: store} do
    scenario = scenario_by_id!("orchestrate-auto")
    namespace = "kernel-timeout"
    run_id = "kernel-timeout-1"
    activity_socket = activity_socket_path()

    start_fake_activity!(activity_socket, fn request ->
      case request["handler"] do
        "kernel.plan" ->
          %{
            "ok" => true,
            "output" => %{
              "tasks" => [
                %{"id" => "t1", "agent" => "coder", "input" => %{"n" => 1}},
                %{"id" => "t2", "agent" => "tester", "input" => %{"n" => 2}}
              ]
            }
          }

        _other ->
          %{"ok" => true, "output" => %{}}
      end
    end)

    {:ok, clock} = start_supervised({ManualClock, 1_000})

    registry =
      DeepkodeHandlers.registry(
        %{"namespace" => namespace, "runId" => run_id, "subject" => scenario["subject"]},
        activity_socket,
        "test-token",
        1_800_000
      )

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry: registry,
        native_v2: true
      )

    {:ok, run} =
      Runtime.start_kernel(
        runtime,
        orchestrate_definition(scenario),
        run_id,
        scenario["subject"],
        namespace
      )

    assert run["status"] == "Running"
    assert is_map(run["branches"])
    assert run["branches"]["timeout_ms"] == 1_800_000
  end

  test "a small configured activity timeout is enforced on the branch attempt", %{store: store} do
    scenario = scenario_by_id!("orchestrate-auto")
    namespace = "kernel-small-timeout"
    run_id = "kernel-small-timeout-1"
    activity_socket = activity_socket_path()

    base =
      DeepkodeHandlers.registry(
        %{"namespace" => namespace, "runId" => run_id, "subject" => scenario["subject"]},
        activity_socket,
        "test-token",
        40
      )

    handlers =
      base.handlers
      |> Map.put("kernel.plan", fn _input ->
        {:ok, %{"tasks" => [%{"id" => "t1", "agent" => "coder", "input" => %{"n" => 1}}]}}
      end)
      |> Map.put("kernel.branch_task", fn _call ->
        Process.sleep(80)
        {:ok, %{"slow" => true}}
      end)

    registry = %{base | handlers: handlers}

    runtime =
      Runtime.new(store,
        clock: fn -> System.system_time(:millisecond) end,
        registry: registry,
        native_v2: true
      )

    {:ok, run} =
      Runtime.start_kernel(
        runtime,
        orchestrate_definition(scenario),
        run_id,
        scenario["subject"],
        namespace
      )

    assert is_map(run["branches"])
    assert run["branches"]["timeout_ms"] == 40

    assert {:ok, %FlowkitStore.Task{handler: "kernel.branch_task"} = task} =
             Branch.claim(runtime, namespace, run_id, "slow-worker")

    assert {:ok, {:error, %ActivityError{type: :timeout}}} =
             Branch.attempt_outcome(runtime, task, run)
  end

  test "a retryable kernel system-step failure is retried and the run completes", %{store: store} do
    activity_socket = activity_socket_path()
    calls = start_supervised!({Agent, fn -> %{"system" => []} end})

    start_fake_activity!(activity_socket, fn request ->
      case request["handler"] do
        "kernel.system_step" ->
          count =
            Agent.get_and_update(calls, fn state ->
              requests = state["system"] ++ [request]
              {length(state["system"]), %{"system" => requests}}
            end)

          if count == 0 do
            %{"ok" => false, "error" => "down", "retryable" => true}
          else
            %{"ok" => true, "output" => %{"prepared" => true}}
          end

        "kernel.rule" ->
          %{"ok" => true, "output" => %{"action" => "proceed"}}

        _other ->
          %{"ok" => true, "output" => %{}}
      end
    end)

    {:ok, clock} = start_supervised({ManualClock, 1_000})

    registry =
      DeepkodeHandlers.registry(
        %{"namespace" => "retry", "runId" => "retry-1", "subject" => %{}},
        activity_socket,
        "test-token",
        1_000,
        sleep: fn _ms -> :ok end
      )

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry: registry,
        native_v2: true
      )

    {:ok, run} =
      Runtime.start_kernel(
        runtime,
        retry_definition(),
        "retry-1",
        %{"id" => "subject-1"},
        "retry"
      )

    assert run["status"] == "Completed"

    system_requests = Agent.get(calls, & &1["system"])
    assert length(system_requests) == 2
    assert [first, second] = system_requests
    assert first["handler"] == "kernel.system_step"
    assert first["input"] == second["input"]

    outputs =
      run["projections"]["kernelState"]["stepResults"]
      |> Map.values()
      |> Enum.map(& &1["output"])

    assert %{"prepared" => true} in outputs
  end

  test "a non-retryable kernel system-step failure fails at once", %{store: store} do
    activity_socket = activity_socket_path()
    calls = start_supervised!({Agent, fn -> [] end})

    start_fake_activity!(activity_socket, fn request ->
      Agent.update(calls, &(&1 ++ [request]))
      %{"ok" => false, "error" => "permanent", "retryable" => false}
    end)

    {:ok, clock} = start_supervised({ManualClock, 1_000})

    registry =
      DeepkodeHandlers.registry(
        %{"namespace" => "retry-permanent", "runId" => "retry-perm-1", "subject" => %{}},
        activity_socket,
        "test-token",
        1_000
      )

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry: registry,
        native_v2: true
      )

    {:ok, run} =
      Runtime.start_kernel(
        runtime,
        retry_definition(),
        "retry-perm-1",
        %{"id" => "subject-1"},
        "retry-permanent"
      )

    assert run["status"] == "Failed"
    assert length(Agent.get(calls, & &1)) == 1
    assert [failed] = Enum.filter(run["history"], &(&1["kind"] == "kernel_failed"))
    assert failed["data"]["message"] == "permanent"
  end

  test "exhausted retryable kernel system-step retries fail with the canonical string message",
       %{store: store} do
    activity_socket = activity_socket_path()
    calls = start_supervised!({Agent, fn -> [] end})

    start_fake_activity!(activity_socket, fn request ->
      Agent.update(calls, &(&1 ++ [request]))
      %{"ok" => false, "error" => "down", "retryable" => true}
    end)

    {:ok, clock} = start_supervised({ManualClock, 1_000})

    registry =
      DeepkodeHandlers.registry(
        %{"namespace" => "retry-exhausted", "runId" => "retry-exhausted-1", "subject" => %{}},
        activity_socket,
        "test-token",
        1_000,
        sleep: fn _ms -> :ok end
      )

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry: registry,
        native_v2: true
      )

    {:ok, run} =
      Runtime.start_kernel(
        runtime,
        retry_definition(),
        "retry-exhausted-1",
        %{"id" => "subject-1"},
        "retry-exhausted"
      )

    assert run["status"] == "Failed"
    assert length(Agent.get(calls, & &1)) == 5
    assert [failed] = Enum.filter(run["history"], &(&1["kind"] == "kernel_failed"))
    assert failed["data"]["message"] == "down"
  end

  test "Work renews the run lease during a branch attempt longer than the lease", %{
    store: store,
    socket_path: socket_path
  } do
    scenario = scenario_by_id!("orchestrate-auto")
    namespace = "kernel-lease"
    run_id = "kernel-lease-1"
    base = DurableKernelDriver.kernel_registry(@vector, scenario, nil)

    handlers =
      Map.put(base.handlers, "kernel.branch_task", fn %{input: input} ->
        Process.sleep(600)
        {:ok, %{"done" => input["taskId"]}}
      end)

    registry = %{base | handlers: handlers}

    runtime =
      Runtime.new(store,
        clock: fn -> System.system_time(:millisecond) end,
        registry: registry,
        lease_ms: 200,
        native_v2: true
      )

    name = :"kernel_service_lease_#{System.unique_integer([:positive])}"
    sup = start_service!(socket_path, runtime, nil, name)
    stream = stub(name)

    started =
      Handler.start_kernel(stream, %FlowkitExecutor.StartRunRequest{
        namespace: namespace,
        run_id: run_id,
        definition_json: Jason.encode!(scenario["definition"]),
        input_json: Jason.encode!(scenario["subject"])
      })

    assert is_map(Jason.decode!(started.run_json)["branches"])

    worked =
      Handler.work(stream, %FlowkitExecutor.WorkRequest{
        namespace: namespace,
        run_id: run_id,
        worker: @worker
      })

    assert worked.worked == true
    worked_run = Jason.decode!(worked.run_json)

    assert Enum.any?(worked_run["branches"]["outcomes"], fn {_branch_id, outcome} ->
             outcome["status"] == "Succeeded"
           end)

    assert heartbeat_processes() == []

    Supervisor.stop(sup, :normal, 5_000)
  end

  test "Tick advances a kernel run through the per-run runtime with its bound context", %{
    store: store,
    socket_path: socket_path
  } do
    namespace = "kernel-tick-context"
    run_id = "kernel-tick-context-1"
    activity_socket = activity_socket_path()
    requests = start_supervised!({Agent, fn -> [] end})

    start_fake_activity!(activity_socket, fn request ->
      Agent.update(requests, &(&1 ++ [request]))
      %{"ok" => true, "output" => %{"ok" => true}}
    end)

    {:ok, clock} = start_supervised({ManualClock, 1_000})
    subject = %{"id" => "subject-1"}

    static_registry =
      DeepkodeHandlers.registry(%{}, activity_socket, "test-token", 1_000)

    runtime_factory = fn %{namespace: ns, run_id: rid, subject: subj} ->
      context = %{"namespace" => ns, "runId" => rid, "subject" => subj}

      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry: DeepkodeHandlers.registry(context, activity_socket, "test-token", 1_000),
        native_v2: true
      )
    end

    static_runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry: static_registry,
        native_v2: true
      )

    name = :"kernel_service_tick_ctx_#{System.unique_integer([:positive])}"
    sup = start_service!(socket_path, static_runtime, runtime_factory, name)
    stream = stub(name)

    started =
      Handler.start_kernel(stream, %FlowkitExecutor.StartRunRequest{
        namespace: namespace,
        run_id: run_id,
        definition_json: Jason.encode!(tick_system_step_definition()),
        input_json: Jason.encode!(subject)
      })

    assert Jason.decode!(started.run_json)["status"] == "Waiting"

    ManualClock.advance(clock, 3_600_001)

    ticked =
      Handler.tick(stream, %FlowkitExecutor.TickRequest{
        namespace: namespace,
        run_id: run_id
      })

    assert Jason.decode!(ticked.run_json)["stage"] == "review"

    system_requests =
      Agent.get(requests, & &1)
      |> Enum.filter(&(&1["handler"] == "kernel.system_step"))

    assert [request] = system_requests
    assert request["input"]["ref"] == "tickStep"
    assert request["context"]["namespace"] == namespace
    assert request["context"]["runId"] == run_id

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

  defp orchestrate_definition(scenario) do
    definition = scenario["definition"]
    work = Map.fetch!(definition["stages"], "work")

    entry = [
      %{"decide" => "allClean", "gate" => "auto", "kind" => "orchestrate", "ref" => "engineering"}
    ]

    Map.put(
      definition,
      "stages",
      Map.put(definition["stages"], "work", Map.put(work, "entry", entry))
    )
  end

  defp retry_definition do
    %{
      "id" => "retry-def",
      "version" => 1,
      "initialStage" => "work",
      "roles" => ["employee"],
      "stages" => %{
        "work" => %{
          "actions" => %{"proceed" => %{"kind" => "system", "to" => "done"}},
          "entry" => [
            %{"kind" => "system", "ref" => "prepare"},
            %{"kind" => "rule", "ref" => "routeTriage"}
          ],
          "pendingRole" => "employee"
        },
        "done" => %{"final" => true}
      }
    }
  end

  defp tick_system_step_definition do
    %{
      "id" => "tick-system-step",
      "version" => 1,
      "initialStage" => "draft",
      "roles" => ["author"],
      "stages" => %{
        "draft" => %{
          "actions" => %{"escalate" => %{"kind" => "system", "to" => "review"}},
          "pendingRole" => "author",
          "sla" => %{"after" => "1h", "escalate" => %{"action" => "escalate"}}
        },
        "review" => %{
          "entry" => [%{"kind" => "system", "ref" => "tickStep"}],
          "pendingRole" => "reviewer"
        },
        "done" => %{"final" => true}
      }
    }
  end

  defp heartbeat_processes do
    Enum.filter(Process.list(), fn pid ->
      case Process.info(pid, :dictionary) do
        {:dictionary, dictionary} ->
          case List.keyfind(dictionary, :"$initial_call", 0) do
            {_, {FlowkitExec.Heartbeat, :init, 1}} -> true
            _ -> false
          end

        _other ->
          false
      end
    end)
  end

  defp activity_socket_path do
    socket_path =
      Path.join(System.tmp_dir!(), "flowkit_activity_#{System.unique_integer([:positive])}.sock")

    on_exit(fn -> File.rm(socket_path) end)
    socket_path
  end

  defp start_fake_activity!(socket_path, responder) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        ifaddr: {:local, socket_path},
        packet: :line,
        active: false,
        backlog: 8
      ])

    Task.start_link(fn -> activity_accept_loop(listener, responder) end)
    :ok
  end

  defp activity_accept_loop(listener, responder) do
    {:ok, sock} = :gen_tcp.accept(listener)
    Task.start_link(fn -> activity_serve(sock, responder) end)
    activity_accept_loop(listener, responder)
  end

  defp activity_serve(sock, responder) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, line} ->
        request = Jason.decode!(line)
        response = responder.(request)
        :gen_tcp.send(sock, [Jason.encode!(response), "\n"])
        :gen_tcp.close(sock)

      {:error, _reason} ->
        :gen_tcp.close(sock)
    end
  end
end
