defmodule FlowkitExec.RemoteActivityTest do
  @moduledoc """
  The FlowKit → Deepkode remote activity bridge: one newline-delimited JSON
  request (`v`/`token`/`context`/`handler`/`input`) over a Unix socket per
  activity invocation, bounded by the 1 MiB line cap and the caller's timeout,
  plus the bound `deepkode-v1` handler registry the service's runtime factory
  builds for a run context.
  """

  use ExUnit.Case, async: false

  alias FlowkitExec.{ActivityError, DeepkodeHandlers, RemoteActivity}

  @token "test-activity-token"
  @timeout 1_000

  setup do
    socket_path =
      Path.join(System.tmp_dir!(), "flowkit_bridge_#{System.unique_integer([:positive])}.sock")

    on_exit(fn -> File.rm(socket_path) end)

    {:ok, socket_path: socket_path}
  end

  test "a happy call sends the v/token/context/handler/input envelope and returns the output", %{
    socket_path: socket_path
  } do
    start_fake_node!(socket_path, fn request ->
      assert request["v"] == 1, "the bridge protocol version is sent"
      assert request["token"] == @token, "the shared callback token is sent"
      assert request["context"]["namespace"] == "deepkode", "the context namespace is bound"
      assert request["context"]["runId"] == "run-1", "the context run id is bound"
      assert request["handler"] == "kernel.system_step", "the handler name is sent"
      assert request["input"]["ref"] == "triage", "the activity input is sent"

      %{"ok" => true, "output" => %{"triage" => %{"route" => "proceed"}}}
    end)

    assert {:ok, %{"triage" => %{"route" => "proceed"}}} =
             RemoteActivity.call(
               socket_path,
               @token,
               %{"namespace" => "deepkode", "runId" => "run-1"},
               "kernel.system_step",
               %{"ref" => "triage"},
               @timeout
             )
  end

  test "an error response keeps its declared retryability in the typed activity error", %{
    socket_path: socket_path
  } do
    start_fake_node!(socket_path, fn _request -> %{"ok" => false, "error" => "boom"} end)
    retryable_path = unique_socket_path()

    start_fake_node!(retryable_path, fn _request ->
      %{"ok" => false, "error" => "down", "retryable" => true}
    end)

    assert {:error, %ActivityError{type: :failed, message: "boom", retryable: false}} =
             RemoteActivity.call(socket_path, @token, %{}, "kernel.plan", %{}, @timeout)

    assert {:error, %ActivityError{type: :failed, message: "down", retryable: true}} =
             RemoteActivity.call(retryable_path, @token, %{}, "kernel.plan", %{}, @timeout)
  end

  test "a multi-kilobyte UTF-8 reply arrives as one complete frame", %{socket_path: socket_path} do
    output = %{"summary" => String.duplicate("│ directory\n", 800)}
    start_fake_node!(socket_path, fn _request -> %{"ok" => true, "output" => output} end)

    assert {:ok, ^output} =
             RemoteActivity.call(socket_path, @token, %{}, "kernel.branch_task", %{}, @timeout)
  end

  test "a malformed response fails typed", %{socket_path: socket_path} do
    start_fake_node!(socket_path, fn _request -> %{"nope" => true} end)

    assert {:error, %ActivityError{message: "invalid activity response from Deepkode"}} =
             RemoteActivity.call(socket_path, @token, %{}, "kernel.ai_step", %{}, @timeout)
  end

  test "a transport failure is a retryable activity error", %{socket_path: socket_path} do
    # Nothing listens on the socket: connect fails fast with enoent.
    assert {:error, %ActivityError{type: :failed, retryable: true}} =
             RemoteActivity.call(socket_path, @token, %{}, "kernel.plan", %{}, @timeout)
  end

  test "a socket timeout fails within the deadline", %{socket_path: socket_path} do
    start_fake_node!(socket_path, fn _request -> Process.sleep(5_000) end)
    started = System.monotonic_time(:millisecond)

    assert {:error, _reason} =
             RemoteActivity.call(socket_path, @token, %{}, "kernel.system_step", %{}, 150)

    assert System.monotonic_time(:millisecond) - started < 2_000,
           "the call failed within the deadline instead of hanging"
  end

  test "registry/4 binds the deepkode-v1 handlers for a run context", %{socket_path: socket_path} do
    registry =
      DeepkodeHandlers.registry(
        %{"namespace" => "deepkode", "runId" => "run-1", "subject" => %{}},
        socket_path,
        @token,
        @timeout
      )

    assert registry.version == "deepkode-v1"

    assert MapSet.new(Map.keys(registry.handlers)) ==
             MapSet.new([
               "kernel.system_step",
               "kernel.ai_step",
               "kernel.plan",
               "kernel.branch_task",
               "kernel.synthesize",
               "kernel.orchestrator:engineering",
               "kernel.rule:routeTriage",
               "kernel.rule:routeAssess",
               "kernel.rule:allTasksCompleted",
               "kernel.rule:routeInvestigate",
               "kernel.rule:routeProposeChange",
               "kernel.rule:routeApplyChange",
               "kernel.rule:routeVerifyChange",
               "kernel.rule:routeRepairChange",
               "kernel.rule:routeCoordPlan",
               "kernel.rule:routeCoordStep",
               "kernel.rule:routeCoordSynth",
               "kernel.resolve_context"
             ])

    # The engineering registration (Spec §4): bounded agents and limits; local
    # mode serializes file-writing branch tasks at one in flight.
    registration = registry.handlers["kernel.orchestrator:engineering"]
    assert registration["agents"] == ["coder", "tester"]
    assert registration["maxTasks"] == 8
    assert registration["maxConcurrency"] == 2
    assert registration["failFast"] == false
    assert registration["timeoutMs"] == @timeout

    local_registry =
      DeepkodeHandlers.registry(
        %{"namespace" => "deepkode", "runId" => "run-1", "subject" => %{"localMode" => true}},
        socket_path,
        @token,
        @timeout
      )

    assert local_registry.handlers["kernel.orchestrator:engineering"]["maxConcurrency"] == 1
  end

  test "the branch_task handler forwards the unwrapped task-activity input", %{
    socket_path: socket_path
  } do
    start_fake_node!(socket_path, fn request ->
      assert request["handler"] == "kernel.branch_task"
      assert request["input"]["taskId"] == "t1", "the %{input: input} envelope is unwrapped"

      assert request["input"]["input"]["goal"] == "fix",
             "the planned task input rides with the branch identity"

      %{"ok" => true, "output" => %{"taskId" => "t1"}}
    end)

    registry =
      DeepkodeHandlers.registry(
        %{"namespace" => "deepkode", "runId" => "run-1", "subject" => %{}},
        socket_path,
        @token,
        @timeout
      )

    handler = registry.handlers["kernel.branch_task"]

    assert {:ok, %{"taskId" => "t1"}} =
             handler.(%{
               external_activity_id: "deepkode:run-1:t1",
               input: %{
                 "taskId" => "t1",
                 "agent" => "coder",
                 "entryEpoch" => 0,
                 "stepIndex" => 1,
                 "input" => %{"goal" => "fix"}
               }
             })
  end

  test "retryable non-branch kernel activities retry on the registration backoff schedule", %{
    socket_path: socket_path
  } do
    sleeps = start_supervised!({Agent, fn -> [] end})

    start_fake_node!(socket_path, fn _request ->
      %{"ok" => false, "error" => "down", "retryable" => true}
    end)

    registry =
      DeepkodeHandlers.registry(
        %{"namespace" => "deepkode", "runId" => "run-1", "subject" => %{}},
        socket_path,
        @token,
        @timeout,
        sleep: fn ms -> Agent.update(sleeps, &(&1 ++ [ms])) end
      )

    for handler <- [
          "kernel.system_step",
          "kernel.ai_step",
          "kernel.plan",
          "kernel.synthesize"
        ] do
      Agent.update(sleeps, fn _ -> [] end)

      assert {:error, %ActivityError{type: :failed, message: "down", retryable: true}} =
               registry.handlers[handler].(%{"ref" => "step"})

      assert Agent.get(sleeps, & &1) == [2_000, 4_000, 8_000, 10_000]
    end
  end

  test "branch_task does not retry a retryable activity error", %{socket_path: socket_path} do
    calls = start_supervised!({Agent, fn -> 0 end})

    start_fake_node!(socket_path, fn _request ->
      Agent.update(calls, &(&1 + 1))
      %{"ok" => false, "error" => "down", "retryable" => true}
    end)

    registry =
      DeepkodeHandlers.registry(
        %{"namespace" => "deepkode", "runId" => "run-1", "subject" => %{}},
        socket_path,
        @token,
        @timeout,
        sleep: fn _ms -> flunk("branch_task must not sleep between attempts") end
      )

    handler = registry.handlers["kernel.branch_task"]

    assert {:error, %ActivityError{message: "down", retryable: true}} =
             handler.(%{external_activity_id: "deepkode:run-1:t1", input: %{"taskId" => "t1"}})

    assert Agent.get(calls, & &1) == 1
  end

  test "rule handlers return the mapped action for a fact-driven response", %{
    socket_path: socket_path
  } do
    start_fake_node!(socket_path, fn request ->
      assert request["handler"] == "kernel.rule", "rules forward as the kernel.rule handler"
      assert request["input"]["rule"] == "routeTriage", "the rule name is bound into the input"

      assert request["input"]["facts"]["triage"]["route"] == "proceed",
             "the bounded fact projection is forwarded"

      %{"ok" => true, "output" => %{"action" => "proceed"}}
    end)

    run = rule_run!(socket_path, "kernel.rule:routeTriage")

    assert run.(%{"facts" => %{"triage" => %{"route" => "proceed"}}}) == "proceed"
  end

  test "rule handlers fail closed to nil", %{socket_path: socket_path} do
    # A scripted outcome per socket path: a null action, an unknown action and
    # an error response each leave the gate unanswered (nil) instead of
    # inventing one.
    null_path = unique_socket_path()
    unknown_path = unique_socket_path()

    start_fake_node!(socket_path, fn _request -> %{"ok" => false, "error" => "boom"} end)

    start_fake_node!(null_path, fn _request ->
      %{"ok" => true, "output" => %{"action" => nil}}
    end)

    start_fake_node!(unknown_path, fn _request ->
      %{"ok" => true, "output" => %{"action" => "explode"}}
    end)

    error_run = rule_run!(socket_path, "kernel.rule:allTasksCompleted")
    null_run = rule_run!(null_path, "kernel.rule:allTasksCompleted")
    unknown_run = rule_run!(unknown_path, "kernel.rule:allTasksCompleted")

    assert null_run.(%{"facts" => %{}, "tasks" => []}) == nil, "a null action stays unanswered"

    assert unknown_run.(%{"facts" => %{}, "tasks" => []}) == nil,
           "an action outside the declared set is rejected"

    assert error_run.(%{"facts" => %{}, "tasks" => []}) == nil,
           "an activity error fails closed"
  end

  test "rule handlers accept a returned action inside the declared set", %{
    socket_path: socket_path
  } do
    start_fake_node!(socket_path, fn _request ->
      %{"ok" => true, "output" => %{"action" => "complete"}}
    end)

    run = rule_run!(socket_path, "kernel.rule:allTasksCompleted")

    assert run.(%{"facts" => %{}, "tasks" => [%{"id" => "t1", "status" => "completed"}]}) ==
             "complete"
  end

  # --- the bound rule handler ---------------------------------------------------

  defp unique_socket_path do
    socket_path =
      Path.join(System.tmp_dir!(), "flowkit_bridge_#{System.unique_integer([:positive])}.sock")

    on_exit(fn -> File.rm(socket_path) end)
    socket_path
  end

  defp rule_run!(socket_path, key) do
    registry =
      DeepkodeHandlers.registry(
        %{"namespace" => "deepkode", "runId" => "run-1", "subject" => %{}},
        socket_path,
        @token,
        @timeout
      )

    rule = registry.handlers[key]
    assert is_map(rule), "the rule #{key} is registered"
    assert is_function(rule["run"], 1), "the rule exposes its run closure"
    rule["run"]
  end

  # --- the fake Deepkode activity server ------------------------------------------

  defp start_fake_node!(socket_path, responder) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        ifaddr: {:local, socket_path},
        packet: :line,
        active: false,
        backlog: 8
      ])

    Task.start_link(fn -> accept_loop(listener, responder) end)
    :ok
  end

  defp accept_loop(listener, responder) do
    {:ok, sock} = :gen_tcp.accept(listener)
    Task.start_link(fn -> serve(sock, responder) end)
    accept_loop(listener, responder)
  end

  defp serve(sock, responder) do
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
