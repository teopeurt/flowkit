defmodule FlowkitExec.DurableKernelDriver do
  @moduledoc """
  E14 shared driver: replays a full `parity-outcomes.json` scenario through the
  durable runtime and compares the ordered observable outcomes with an
  injected oracle.

  Everything runs through the durable surfaces — `Runtime.start_kernel` /
  `Runtime.update` for command turns, `Engine.tick` for SLA expiries and, for
  orchestration phases, the durable branch engine's own worker surface
  (`Branch.claim` → `Branch.attempt_outcome` → `Branch.complete`) advanced by
  `Recovery.pump_in`. It never calls the scripted `FlowDefinition.run` pump and
  never opens a branch plan manually with `Branch.fan_out`.

  The comparison oracle is injected per call: the E14 sweep compares against
  the fixture's generated `durable` section, and the negative control passes a
  deliberately altered event stream that the comparison must detect.
  """

  alias FlowkitExec.{
    ActivityError,
    Branch,
    Engine,
    FlowDefinition,
    ManualClock,
    Recorder,
    Recovery,
    Registry,
    Runtime
  }

  alias FlowkitExec.FlowDefinition.OrderedJson

  import ExUnit.Assertions

  @worker "worker-e14"
  @drive_limit 512

  @doc "Per-scenario driver context: store, clock, fixture and scenario registry."
  def new_ctx(store, clock, vector, orders, namespace, scenario, calls \\ nil) do
    %{
      store: store,
      clock: clock,
      vector: vector,
      orders: orders,
      namespace: namespace,
      registry: kernel_registry(vector, scenario, calls)
    }
  end

  @doc "Every durable step runs against a fresh runtime re-read from the store."
  def runtime(ctx),
    do:
      Runtime.new(ctx.store,
        clock: ManualClock.clock(ctx.clock),
        registry: ctx.registry,
        native_v2: true
      )

  def start_kernel(ctx, scenario, run_id) do
    Runtime.start_kernel(
      runtime(ctx),
      scenario["definition"],
      run_id,
      scenario["subject"],
      ctx.namespace,
      orders: scenario_orders(ctx.vector, ctx.orders, scenario)
    )
  end

  @doc "Runs the scenario's recorded ops through the durable runtime."
  def run_ops(ctx, scenario, run_id) do
    Enum.each(scenario["ops"], fn
      # The durable pump materializes and dispatches the plan itself; the
      # script op only asserts the plan is live.
      %{"op" => "wait_planned"} ->
        run = FlowkitExec.TestHarness.read_run!(ctx.store, ctx.namespace, run_id)
        assert is_map(run["branches"]), "expected a dispatched branch plan for #{scenario["id"]}"

      %{"op" => "tick_orchestrations"} ->
        drive_until_quiet(ctx, run_id)

      %{"op" => "apply", "updateId" => update_id, "action" => action} = op ->
        command =
          if op["comment"],
            do: %{"action" => action, "comment" => op["comment"]},
            else: %{"action" => action}

        assert {:ok, _run} =
                 Runtime.update(runtime(ctx), ctx.namespace, run_id, update_id, "human", command)

        drive_until_quiet(ctx, run_id)

      # A signal-origin command delivery (`applySignal` on the reference).
      %{"op" => "signal", "updateId" => update_id, "action" => action} = op ->
        command =
          %{"action" => action}
          |> then(&if(op["comment"], do: Map.put(&1, "comment", op["comment"]), else: &1))
          |> then(&if(op["actorId"], do: Map.put(&1, "actorId", op["actorId"]), else: &1))

        assert {:ok, _run} =
                 Runtime.update(runtime(ctx), ctx.namespace, run_id, update_id, "signal", command)

        drive_until_quiet(ctx, run_id)

      # Driver-side consumer state (the reference's testActivities.priorResult):
      # the resolve-context registry handler realizes the mapping.
      %{"op" => "set_prior_result"} ->
        :ok

      %{"op" => "clear_prior_result"} ->
        :ok

      # The deadline-aware advance reaches the armed timer's deadline, so a
      # long deadline (the profile vector's 72h SLA) fires without a real wait.
      %{"op" => "sla_expire"} ->
        current = FlowkitExec.TestHarness.read_run!(ctx.store, ctx.namespace, run_id)
        now = ManualClock.now(ctx.clock)
        deadline = current["timer"] && current["timer"]["deadline"]

        advance =
          cond do
            deadline && deadline > now -> deadline - now + 1
            true -> 1_000
          end

        ManualClock.advance(ctx.clock, advance)

        assert {:ok, _run} = Engine.tick(runtime(ctx), ctx.namespace, run_id)
        drive_until_quiet(ctx, run_id)
    end)
  end

  @doc """
  Compares the persisted run with the injected oracle: ordered observable
  outcomes, persisted notification intents, unique stage-ready epochs and the
  orchestration summary. `flunk`s with the first divergence index.
  """
  def assert_parity(ctx, scenario, run_id, expected_events, expected_orchestration) do
    unless is_list(expected_events) do
      flunk(
        "scenario #{scenario["id"]}: the fixture has no durable oracle section " <>
          "(regenerate parity-outcomes.json with the generator's durable mode)"
      )
    end

    run = FlowkitExec.TestHarness.read_run!(ctx.store, ctx.namespace, run_id)
    events = kernel_events(run)

    {:ok, state} =
      Runtime.kernel_state(Runtime.new(ctx.store, registry: ctx.registry), ctx.namespace, run_id)

    engine = restored_engine(ctx, scenario, state)

    terminal? = Enum.any?(expected_events, &(&1["t"] in ["completed", "cancelled"]))
    final_view? = Enum.any?(expected_events, &(&1["t"] == "final_view"))

    observations =
      []
      |> maybe_observation(terminal?, %{
        "t" => if(state["completed"], do: "completed", else: "cancelled"),
        "id" => scenario["id"]
      })
      |> maybe_observation(final_view?, %{
        "t" => "final_view",
        "view" => FlowDefinition.view(engine)
      })

    full = events ++ observations

    if full != expected_events do
      first =
        Enum.find_index(Enum.zip(full, expected_events), fn {a, b} -> a != b end) ||
          min(length(full), length(expected_events))

      flunk("""
      scenario #{scenario["id"]}: durable ordered outcomes diverge from the TypeScript kernel
      first mismatch at index #{first} (durable #{length(full)} events, oracle #{length(expected_events)})
      durable: #{inspect(Enum.at(full, first), pretty: true, limit: 40)}
      oracle:  #{inspect(Enum.at(expected_events, first), pretty: true, limit: 40)}
      """)
    end

    assert full == expected_events

    # The durable contract persists every notification intent the interpreter's
    # events carry as history records (delivery stays with the consumer).
    assert history_intents(run) == kernel_intents(events)

    stage_ready_epochs =
      Enum.map(Enum.filter(events, &(&1["t"] == "stage_ready")), & &1["entryEpoch"])

    assert stage_ready_epochs == Enum.uniq(stage_ready_epochs)

    assert FlowDefinition.orchestration_summary(engine) == expected_orchestration
  end

  # --- durable branch worker loop ------------------------------------------------

  def drive_until_quiet(ctx, run_id, iterations \\ 0)

  def drive_until_quiet(_ctx, _run_id, iterations) when iterations > @drive_limit do
    flunk("branch driver exceeded #{@drive_limit} iterations")
  end

  def drive_until_quiet(ctx, run_id, iterations) do
    case drive_step(ctx, run_id) do
      :quiet ->
        :ok

      :again ->
        drive_until_quiet(ctx, run_id, iterations + 1)

      :stalled ->
        run = FlowkitExec.TestHarness.read_run!(ctx.store, ctx.namespace, run_id)

        flunk(
          "branch driver stalled for #{ctx.namespace}/#{run_id}: " <>
            "status #{run["status"]}, branches #{inspect(run["branches"] != nil)}"
        )
    end
  end

  # One worker step: claim, attempt, complete a branch task; when nothing is
  # claimable, one pump lets the join fire and the interpreter continue.
  defp drive_step(ctx, run_id) do
    rt = runtime(ctx)

    case Branch.claim(rt, ctx.namespace, run_id, @worker) do
      {:ok, nil} ->
        before = FlowkitExec.TestHarness.read_run!(ctx.store, ctx.namespace, run_id)

        case Recovery.pump_in(rt, ctx.namespace, run_id) do
          {:ok, after_pump} ->
            if after_pump == before do
              if is_map(before["branches"]) and Branch.settled?(before),
                do: :stalled,
                else: :quiet
            else
              :again
            end

          {:error, error} ->
            flunk("pump failed for #{ctx.namespace}/#{run_id}: #{inspect(error)}")
        end

      {:ok, task} ->
        {:ok, run} =
          FlowkitStore.read_run(ctx.store, %FlowkitStore.RunKey{
            namespace: ctx.namespace,
            run_id: run_id
          })

        {:ok, outcome} = Branch.attempt_outcome(rt, task, run)

        # A failing task handler returns a plain `{:error, message}`; the
        # branch outcome commit needs the ActivityError shape.
        outcome =
          case outcome do
            {:error, message} when is_binary(message) -> {:error, ActivityError.failed(message)}
            other -> other
          end

        assert {:ok, _} = Branch.complete(rt, task, outcome)
        :again

      {:error, error} ->
        flunk("claim failed for #{ctx.namespace}/#{run_id}: #{inspect(error)}")
    end
  end

  # --- parity helpers ------------------------------------------------------------

  defp kernel_intents(events) do
    Enum.flat_map(events, fn
      %{"t" => "sla_notification"} = event ->
        [
          %{
            "operationKey" => event["operationKey"],
            "template" => event["template"],
            "channels" => event["channels"]
          }
        ]

      %{"t" => "transition"} = event ->
        Enum.map(event["notifications"] || [], fn notification ->
          intent = %{
            "template" => notification["template"],
            "channels" => notification["channels"]
          }

          if notification["to"], do: Map.put(intent, "to", notification["to"]), else: intent
        end)

      _event ->
        []
    end)
  end

  defp maybe_observation(acc, false, _observation), do: acc
  defp maybe_observation(acc, true, observation), do: acc ++ [observation]

  defp restored_engine(ctx, scenario, state) do
    definition =
      FlowDefinition.Definition.decode!(
        scenario["definition"],
        scenario_orders(ctx.vector, ctx.orders, scenario)
      )

    FlowDefinition.restore(state, definition, %FlowDefinition.Handlers{})
  end

  def kernel_events(run), do: ((run["projections"] || %{})["kernelState"] || %{})["events"] || []

  def history_intents(run) do
    run["history"]
    |> Enum.filter(&(&1["kind"] == "notification_intent"))
    |> Enum.map(& &1["data"])
  end

  def scenario_orders(vector, orders, scenario) do
    index =
      Enum.find_index(vector["scenarios"], &(&1["id"] == scenario["id"]))
      |> Integer.to_string()

    OrderedJson.subtree(orders, ["scenarios", index])
  end

  # --- kernel registry -------------------------------------------------------------
  # Kernel activities are registered activities: `kernel.<role>` handler names
  # in the runtime registry build the interpreter's Handlers at restore time,
  # fenced by the registry version. The orchestration activities (plan, task,
  # synthesize) and the branch worker adapter (`kernel.branch_task`, the
  # handler the durable branch engine dispatches per planned task) follow the
  # same naming. The non-orchestration scenarios never invoke the orchestration
  # handlers, so one superset serves the whole fixture.
  #
  # The handlers mirror the reference consumer activities exactly
  # (`packages/temporal/src/testing/test-activities.ts`), including its signal
  # trust list, cross-organization actor, `inspect` system step's object output
  # and the scenario's `failTasks` subagent failures.

  defp kernel_registry(vector, scenario, calls) do
    registries = scenario["registries"] || %{}
    config = scenario["orchestrationConfig"] || %{"plan" => []}
    prior_results = prior_results(scenario)

    task_activity = fn %{task_id: task_id} ->
      if calls, do: Recorder.record(calls, task_id)

      if task_id in (config["failTasks"] || []) do
        {:error, "subagent #{task_id} failed"}
      else
        {:ok, %{"output" => "done:" <> task_id}}
      end
    end

    handlers =
      %{}
      |> Map.merge(prefixed("kernel.policy:", registries["policies"] || %{}, &policy_spec/1))
      |> Map.merge(prefixed("kernel.guard:", registries["guards"] || %{}, &guard_spec/1))
      |> Map.merge(prefixed("kernel.rule:", registries["rules"] || %{}, &rule_spec/1))
      |> Map.merge(
        prefixed("kernel.orchestrator:", registries["orchestrators"] || %{}, &orchestrator_spec/1)
      )
      |> Map.put("kernel.system_step", system_step_handler())
      |> Map.put("kernel.ai_step", fn %{ref: ref} -> {:ok, "ai:" <> ref} end)
      |> Map.put("kernel.resolve_context", resolve_context_handler(vector, prior_results))
      |> Map.put("kernel.plan", fn %{ref: _ref} -> {:ok, %{"tasks" => config["plan"] || []}} end)
      |> Map.put("kernel.task", task_activity)
      # The branch worker adapter: the durable branch engine dispatches each
      # planned task with the wire (string-keyed) task-activity input.
      |> Map.put("kernel.branch_task", fn %{input: input} ->
        task_activity.(%{
          task_id: input["taskId"],
          agent: input["agent"],
          entry_epoch: input["entryEpoch"],
          step_index: input["stepIndex"]
        })
      end)
      |> Map.put("kernel.synthesize", fn %{results: results} ->
        {:ok, %{"output" => %{"merged" => length(results)}}}
      end)

    Registry.new("kernel-handlers-v1", handlers)
  end

  @doc "The reference consumer's system-step handler (`inspect` returns an object verdict)."
  def system_step_handler do
    fn
      %{ref: "inspect"} -> {:ok, %{"verdict" => "pass"}}
      %{ref: ref} -> {:ok, "system:" <> ref}
    end
  end

  @doc """
  The reference consumer's resolve-context handler. Signal origin trusts the
  literal `trusted-signal` / `cross-org-signal` operation ids only; the trusted
  signal actor is the scheduler service, and the cross-organization signal
  resolves into the wrong tenant. `prior_results` maps an operation id to the
  recorded applied state the consumer replays for a duplicate delivery.
  """
  def resolve_context_handler(vector, prior_results \\ %{}) do
    resolve = vector["resolveActionContext"]

    fn %{origin: origin, operation_id: operation_id, command: command} ->
      trusted_signal =
        origin != "signal" or operation_id in ["trusted-signal", "cross-org-signal"]

      organization_id =
        if operation_id == "cross-org-signal" or
             command["comment"] == resolve["wrongTenantComment"] do
          resolve["wrongTenantOrganizationId"]
        else
          resolve["actorOrganizationId"]
        end

      actor =
        if trusted_signal do
          actor_id =
            cond do
              origin == "signal" ->
                "service-scheduler"

              command["comment"] == "unauthorized" or command["action"] == "approve" ->
                "manager-1"

              true ->
                "employee-1"
            end

          roles =
            if origin == "signal" do
              ["scheduler"]
            else
              resolve["actorRoles"][actor_id]
            end

          %{"id" => actor_id, "roles" => roles, "organizationId" => organization_id}
        end

      prior =
        case Map.fetch(prior_results, operation_id) do
          {:ok, state} -> %{"state" => state}
          :error -> nil
        end

      {:ok,
       %{
         "actor" => actor,
         "facts" => %{
           "commentAllowed" =>
             command["comment"] != resolve["facts"]["commentAllowedUnlessComment"]
         },
         "priorResult" => prior
       }}
    end
  end

  @doc """
  The prior-result mapping the reference driver realizes through
  `testActivities.priorResult`: every apply or signal between a
  `set_prior_result` and a `clear_prior_result` op replays the recorded applied
  state of the source update.
  """
  def prior_results(scenario) do
    views =
      scenario["events"]
      |> Enum.flat_map(fn
        %{"t" => "applied", "updateId" => id, "view" => view} -> [{id, view["state"]}]
        _ -> []
      end)
      |> Map.new()

    {mapping, _source} =
      Enum.reduce(scenario["ops"], {%{}, nil}, fn op, {mapping, source} ->
        case op do
          %{"op" => "set_prior_result", "fromUpdateId" => from} ->
            {mapping, from}

          %{"op" => "clear_prior_result"} ->
            {mapping, nil}

          %{"op" => op_kind, "updateId" => id}
          when op_kind in ["apply", "signal"] and source != nil ->
            {Map.put(mapping, id, Map.fetch!(views, source)), source}

          _ ->
            {mapping, source}
        end
      end)

    mapping
  end

  defp prefixed(prefix, specs, builder) do
    Map.new(specs, fn {name, spec} -> {prefix <> name, builder.(spec)} end)
  end

  defp policy_spec(true), do: fn _context -> true end
  defp policy_spec(false), do: fn _context -> false end

  defp policy_spec(%{"rolesInclude" => role}) do
    fn context ->
      case context["actor"] do
        %{"roles" => roles} -> role in roles
        _ -> false
      end
    end
  end

  defp guard_spec(true), do: fn _context -> true end
  defp guard_spec(false), do: fn _context -> false end

  defp guard_spec(%{"factsEquals" => [key, value]}) do
    fn context -> context["facts"][key] == value end
  end

  defp rule_spec(%{"allTasksCompleted" => true} = spec) do
    then_action = spec["then"]

    %{
      "actions" => spec["actions"],
      "run" => fn context ->
        tasks = context["tasks"] || []

        if tasks != [] and Enum.all?(tasks, &(&1["status"] == "completed")) do
          then_action
        end
      end
    }
  end

  defp rule_spec(%{"whenGatedOutput" => expected} = spec) do
    then_action = spec["then"]

    %{
      "actions" => spec["actions"],
      "run" => fn context -> if context["gatedOutput"] == expected, do: then_action end
    }
  end

  defp rule_spec(spec),
    do: %{"actions" => spec["actions"], "run" => fn _context -> spec["return"] end}

  defp orchestrator_spec(spec) do
    %{
      "agents" => spec["agents"],
      "maxTasks" => spec["maxTasks"],
      "maxConcurrency" => spec["maxConcurrency"],
      "failFast" => spec["failFast"]
    }
  end
end
