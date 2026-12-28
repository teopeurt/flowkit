defmodule FlowkitExec.Runtime do
  @moduledoc """
  Durable execution runtime over a `FlowkitStore.ExecutionStore` (Rust
  `Runtime`): claims, bounded attempt budgets, lease-fenced completions,
  terminal-retention cleanup and namespace recovery.

  The persisted attempt budget fences an exhausted claim *before* any handler
  I/O: a crash the budget bounds may already have fired uncertain external
  effects, so exhaustion records `ATTEMPT_EXHAUSTED`, marks the run
  `reconciliation_required` and never invokes the handler again.
  """

  alias FlowkitExec.{ActivityError, Recovery}
  alias FlowkitStore.{CompleteTaskRequest, Error, RunKey, Task, TaskInputTemplate}

  require Logger

  defstruct [:store, :clock, :registry, :lease_ms, :native_v2, :fleet_protocol]

  @default_lease_ms 30_000
  @default_fleet_protocol :native_v2
  @max_result_bytes 1024 * 1024
  @max_commit_conflicts 16
  @default_retry_multiplier 2.0

  def new(store, opts \\ []) do
    %__MODULE__{
      store: store,
      clock: Keyword.get(opts, :clock, fn -> System.system_time(:millisecond) end),
      registry: Keyword.fetch!(opts, :registry),
      lease_ms: Keyword.get(opts, :lease_ms, @default_lease_ms),
      native_v2: Keyword.get(opts, :native_v2, false),
      fleet_protocol: Keyword.get(opts, :fleet_protocol, @default_fleet_protocol)
    }
  end

  def now_ms(%__MODULE__{clock: clock}), do: clock.()

  @doc "Whether a run is interpreted under the native v2 protocol (Rust `with_native_v2`)."
  def native_run?(%__MODULE__{native_v2: native}, _run), do: native

  @doc """
  The wire protocol this runtime's peer fleet speaks: `:native_v2` (default,
  single-engine fleet) or `:legacy_v1` (a mixed fleet whose peer engines only
  speak the legacy v1 durable wire). Mixed fleets are gated to legacy v1 for
  branch runs — see `FlowkitExec.Branch`.
  """
  def fleet_protocol(%__MODULE__{fleet_protocol: protocol}), do: protocol

  ## Start

  @doc "Starts a run from a pinned definition and pumps its first operation."
  def start(%__MODULE__{} = runtime, definition, run_id, input, namespace)
      when is_binary(run_id) and is_binary(namespace) and is_map(definition) and is_map(input) do
    now = now_ms(runtime)

    with {:ok, hash} <- FlowkitLang.Canonical.sha256_pin(definition) do
      run = initial_run(runtime, definition, hash, run_id, input, namespace, now)
      fingerprint = hash <> ":" <> FlowkitLang.Canonical.encode!(input)

      # pre-compile the first operation's bindings before the run row exists:
      # an invalid initial binding must fail the start, not strand an
      # unpumpable run (E4 review note)
      with :ok <- precompile_first_binding(runtime, run, definition),
           {:ok, :ok} <- FlowkitStore.create_run(runtime.store, run, "start", fingerprint) do
        Recovery.pump_in(runtime, namespace, run_id)
      end
    end
  end

  defp precompile_first_binding(runtime, run, definition) do
    stages = definition["stages"] || %{}
    initial = stages[definition_field(definition, "initialStage", "initial_stage")] || %{}
    first_operation = Enum.at(initial["operations"] || [], 0)

    cond do
      first_operation == nil ->
        :ok

      match?(%{"kind" => "activity"}, first_operation) ->
        precompile_activity(runtime, run, first_operation)

      match?(%{"kind" => "waitForEvent"}, first_operation) ->
        precompile_wait_correlation(runtime, run, first_operation)

      match?(%{"kind" => "sleepUntil"}, first_operation) ->
        precompile_sleep_until(runtime, run, first_operation)

      true ->
        :ok
    end
  end

  defp precompile_activity(runtime, run, operation) do
    input = operation["input"] || %{}

    if native_run?(runtime, run) do
      case Recovery.compile_native_template(input, run) do
        {:ok, _template, _materialized} -> :ok
        {:error, error} -> {:error, error}
      end
    else
      case Recovery.resolve_legacy(input, run) do
        {:ok, _resolved} -> :ok
        {:error, error} -> {:error, error}
      end
    end
  end

  defp precompile_wait_correlation(runtime, run, operation) do
    native = native_run?(runtime, run)

    case Recovery.resolve_durable(operation["correlation"]["ref"], run) do
      {:ok, value} when is_binary(value) ->
        :ok

      {:ok, _value} when not native ->
        # the legacy pump coerces a non-string correlation to ""
        :ok

      {:ok, _value} ->
        {:error, Error.invalid_binding("wait correlation must resolve to a string")}

      {:error, error} ->
        {:error, error}
    end
  end

  defp precompile_sleep_until(_runtime, run, operation) do
    case Recovery.resolve_durable(operation["until"]["ref"], run) do
      {:ok, value} when is_integer(value) ->
        :ok

      {:ok, _value} ->
        {:error, Error.invalid_binding("sleepUntil is not a millisecond timestamp")}

      {:error, error} ->
        {:error, error}
    end
  end

  # The durable wire (Rust `DurableDefinition`) publishes camelCase identity
  # keys; the executor also accepts the snake_case legacy spelling so both
  # wire forms pin identically.
  defp definition_field(definition, wire, legacy) do
    case Enum.find([wire, legacy], &Map.has_key?(definition, &1)) do
      nil -> nil
      key -> definition[key]
    end
  end

  defp initial_run(runtime, definition, hash, run_id, input, namespace, now) do
    %{
      "pin" => %{
        "namespace" => namespace,
        "workflow_id" => definition_field(definition, "workflowId", "workflow_id"),
        "run_id" => run_id,
        "definition_id" => definition_field(definition, "definitionId", "definition_id"),
        "version" => definition["version"],
        "definition_hash" => hash,
        "handler_registry_version" => runtime.registry.version,
        "snapshot" => definition
      },
      "input" => input,
      "status" => "Running",
      "stage" => definition_field(definition, "initialStage", "initial_stage"),
      "operation_index" => 0,
      "revision" => 0,
      "activities" => %{},
      "wait" => nil,
      "timer" => nil,
      "history" => [],
      "projections" => %{},
      "terminal_output" => nil,
      "reconciliation_required" => false,
      "created_at" => now,
      "updated_at" => now,
      "occurrence_counters" => %{},
      "signal_inbox" => [],
      "persistence" => persistence_metadata(runtime)
    }
  end

  defp persistence_metadata(%__MODULE__{native_v2: true}) do
    %{
      "inputVersion" => 2,
      "policyVersion" => 2,
      "branchVersion" => 2,
      "execution" => %{"version" => 2, "attemptBudget" => nil, "branchExecution" => false}
    }
  end

  defp persistence_metadata(%__MODULE__{}), do: nil

  @doc """
  Pin verification (Rust `verify_pinned_run`): the pinned definition snapshot
  must carry the native protocol, agree with the pin identity, hash to the
  pinned definition hash and carry the runtime's registry version.
  """
  def verify_pinned(%__MODULE__{registry: registry} = _runtime, run) do
    snapshot = run["pin"]["snapshot"]
    pin = run["pin"]

    cond do
      snapshot["format"] != "flowkit.durable/v1" ->
        {:error,
         Error.capability(
           "protocol-pin",
           "pin.snapshot.format",
           "Pinned execution protocol \"#{snapshot["format"]}\" does not match native runtime protocol \"flowkit.durable/v1\"."
         )}

      pin["workflow_id"] != definition_field(snapshot, "workflowId", "workflow_id") or
        pin["definition_id"] != definition_field(snapshot, "definitionId", "definition_id") or
          pin["version"] != snapshot["version"] ->
        {:error, Error.pin_mismatch()}

      pin["handler_registry_version"] != registry.version ->
        {:error, Error.handler_registry_mismatch()}

      true ->
        case FlowkitLang.Canonical.sha256_pin(snapshot) do
          {:ok, hash} ->
            if hash == pin["definition_hash"], do: :ok, else: {:error, Error.pin_mismatch()}

          {:error, error} ->
            {:error, Error.invalid_definition(inspect(error))}
        end
    end
  end

  @doc """
  Commits a run state transition with the bounded CAS-conflict retry identity:
  `commit_run` bumps revision and updated_at, fingerprints
  `{operationId, revision, run, result}` and records the operation.
  """
  def commit_run(runtime, run, operation_id, result, tasks) do
    commit_id = "#{run["pin"]["namespace"]}:#{operation_id}:#{run["revision"]}"
    fingerprint = request_fingerprint(operation_id, run, result)

    with {:ok, fingerprint} <- fingerprint do
      request = %FlowkitStore.CommitRequest{
        run_id: run["pin"]["run_id"],
        expected_revision: run["revision"],
        operation_id: commit_id,
        fingerprint: fingerprint,
        run:
          run
          |> Map.put("revision", run["revision"] + 1)
          |> Map.put("updated_at", now_ms(runtime)),
        add_tasks: tasks,
        result: result
      }

      case FlowkitStore.commit(runtime.store, request) do
        {:ok, commit_result} -> {:ok, commit_result.run}
        {:error, error} -> {:error, error}
      end
    end
  end

  @doc "Fingerprint over `{operationId, revision, run, result}` (Rust `request_fingerprint`)."
  def request_fingerprint(operation_id, run, result) do
    FlowkitLang.Canonical.sha256_pin(%{
      "operationId" => operation_id,
      "revision" => run["revision"],
      "run" => run,
      "result" => result
    })
  end

  @doc "Commits with an explicit operation id and fingerprint (Rust `commit_run_with_id`)."
  def commit_run_with_id(runtime, run, operation_id, fingerprint, result, tasks \\ []) do
    old_revision = run["revision"]

    updated =
      run
      |> Map.put("revision", old_revision + 1)
      |> Map.put("updated_at", now_ms(runtime))

    request = %FlowkitStore.CommitRequest{
      run_id: run["pin"]["run_id"],
      expected_revision: old_revision,
      operation_id: operation_id,
      fingerprint: fingerprint,
      run: updated,
      add_tasks: tasks,
      result: result
    }

    case FlowkitStore.commit(runtime.store, request) do
      {:ok, commit_result} -> {:ok, commit_result.run}
      {:error, error} -> {:error, error}
    end
  end

  @doc "Re-pumps every stranded Running run in the namespace (Rust `Runtime::recover_in`)."
  def recover_in(%__MODULE__{} = runtime, namespace),
    do: FlowkitExec.Recovery.recover_in(runtime, namespace)

  ## Full-FlowDefinition kernel runs (E12)

  @doc """
  Starts a full-profile FlowDefinition run: the interpreter state is encoded in
  the run snapshot's native fields and the durable pump drives it, one
  committed interpreter step per pump (Rust `Runtime::start_with_kernel`).
  """
  def start_kernel(%__MODULE__{} = runtime, definition, run_id, subject, namespace, opts \\ []),
    do: FlowkitExec.Recovery.start_kernel(runtime, definition, run_id, subject, namespace, opts)

  @doc """
  Applies a consumer update to a kernel run: durably accepts the command into
  the interpreter's pending commands, then pumps to quiescence (Rust
  `Runtime::update`).
  """
  def update(%__MODULE__{} = runtime, namespace, run_id, operation_id, origin, command),
    do:
      FlowkitExec.Recovery.update_kernel(
        runtime,
        namespace,
        run_id,
        operation_id,
        origin,
        command
      )

  @doc """
  Applies the private authenticated single-owner human Update to a kernel run
  with exact expected-revision CAS, content-bound replay, trusted owner scope
  and explicit `owner` wait validation (`Recovery.update_human_kernel/8`).
  """
  def update_human(
        %__MODULE__{} = runtime,
        namespace,
        run_id,
        operation_id,
        action,
        expected_revision,
        project_id,
        card_id
      ) do
    FlowkitExec.Recovery.update_human_kernel(
      runtime,
      namespace,
      run_id,
      operation_id,
      action,
      expected_revision,
      project_id,
      card_id
    )
  end

  @doc "The persisted interpreter state projection of a kernel run."
  def kernel_state(%__MODULE__{store: store}, namespace, run_id) do
    with {:ok, run} <-
           FlowkitStore.read_run(store, %RunKey{namespace: namespace, run_id: run_id}) do
      {:ok, (run["projections"] || %{})["kernelState"] || %{}}
    end
  end

  ## Cleanup

  @doc "Removes terminal runs older than the store's retention window; active work is never removed."
  def cleanup(%__MODULE__{} = runtime), do: FlowkitStore.cleanup(runtime.store, now_ms(runtime))

  ## Poll / attempt / finish

  @doc "One poll's claim, attempt and finish phases over a namespace and queue."
  def poll_and_execute_in(%__MODULE__{} = runtime, namespace, queue, worker) do
    with {:ok, claim} <- claim_for_poll(runtime, namespace, queue, worker) do
      case claim do
        nil ->
          {:ok, nil}

        %{claim_active: false, run: run} ->
          {:ok, run}

        %{task: task, run: run} ->
          with {:ok, outcome} <- attempt_outcome(runtime, run, task) do
            finish_claim(runtime, task, run, outcome)
          end
      end
    end
  end

  @doc """
  One poll's claim phase: claim one task, read its pinned run and compute
  whether the claim still fronts an active activity (Rust `claim_for_poll`).
  The managed pool splits the poll into claim, attempt and finish phases
  without changing the manual semantics.
  """
  def claim_for_poll(runtime, namespace, queue, worker) do
    now = now_ms(runtime)

    claim =
      if runtime.native_v2 do
        FlowkitStore.claim_task_protocol(
          runtime.store,
          namespace,
          queue,
          FlowkitStore.native_task_protocol(),
          worker,
          now,
          runtime.lease_ms
        )
      else
        FlowkitStore.claim_task(runtime.store, namespace, queue, worker, now, runtime.lease_ms)
      end

    case claim do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, task} ->
        with {:ok, run} <-
               FlowkitStore.read_run(runtime.store, %RunKey{
                 namespace: task.namespace,
                 run_id: task.run_id
               }),
             :ok <- verify_pinned(runtime, run) do
          {:ok, %{task: task, run: run, claim_active: claim_active?(run, task)}}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp claim_active?(run, task) do
    op = current_operation(run)
    activity = (run["activities"] || %{})[task.occurrence_id]

    run["status"] == "Running" and activity_op?(op) and
      String.starts_with?(task.occurrence_id, "#{run["stage"]}:#{op["id"]}:") and
      is_map(activity) and activity["result"] == nil
  end

  defp activity_op?(%{"kind" => "activity"}), do: true
  defp activity_op?(_), do: false

  defp current_operation(run) do
    stages = run["pin"]["snapshot"]["stages"]

    case Map.fetch(stages, run["stage"]) do
      {:ok, stage} -> Enum.at(stage["operations"] || [], run["operation_index"])
      :error -> nil
    end
  end

  defp attempt_budget(run), do: run["persistence"]["execution"]["attemptBudget"]

  @doc """
  Computes the attempt outcome: budget fence first (no handler I/O), then the
  timeout window around the handler invocation (Rust `Runtime::attempt_outcome`).
  """
  def attempt_outcome(runtime, claimed_run, task) do
    budget = attempt_budget(claimed_run)

    if is_integer(budget) and task.attempt > budget do
      {:ok,
       {:error,
        ActivityError.reconciliation_required(
          "attempt #{task.attempt} exceeds the persisted attempt budget of #{budget}"
        )}}
    else
      case Map.fetch(runtime.registry.handlers, task.handler) do
        {:ok, handler} when is_function(handler, 1) ->
          with {:ok, input} <- handler_input(task),
               {:ok, timeout_ms} <- current_timeout(claimed_run) do
            started = now_ms(runtime)
            outcome = handler.(%{external_activity_id: task.external_activity_id, input: input})

            if now_ms(runtime) >= started + timeout_ms do
              {:ok, {:error, ActivityError.timeout("attempt exceeded timeout_ms=#{timeout_ms}")}}
            else
              {:ok, outcome}
            end
          end

        {:ok, _other} ->
          {:error, Error.handler_registry_mismatch()}

        :error ->
          {:error, Error.handler_registry_mismatch()}
      end
    end
  end

  defp handler_input(task) do
    if task.protocol == FlowkitStore.native_task_protocol() do
      case task.input_template do
        nil ->
          {:error, Error.invalid_definition("native v2 task requires a persisted input template")}

        template ->
          TaskInputTemplate.materialize_for_attempt(template, task.attempt)
      end
    else
      {:ok, task.input}
    end
  end

  @doc """
  Commits a claimed task's outcome, rebuilding from the current revision and
  retrying only the write on CAS conflicts (Rust `Runtime::finish_claim`).
  """
  def finish_claim(runtime, task, claimed_run, outcome) do
    budget = attempt_budget(claimed_run)

    finish_loop(
      runtime,
      task,
      claimed_run,
      outcome,
      is_integer(budget) and task.attempt > budget,
      0
    )
  end

  defp finish_loop(runtime, task, claimed_run, outcome, budget_exceeded, conflicts) do
    with {:ok, current} <-
           FlowkitStore.read_run(runtime.store, %RunKey{
             namespace: task.namespace,
             run_id: task.run_id
           }),
         :ok <- verify_pinned(runtime, current) do
      cond do
        current["pin"] != claimed_run["pin"] ->
          {:error, Error.pin_mismatch()}

        not still_active?(current, claimed_run, task) ->
          {:ok, current}

        true ->
          case commit_outcome(runtime, current, task, outcome, budget_exceeded) do
            {:ok, :pump} ->
              Recovery.pump_in(runtime, task.namespace, task.run_id)

            {:ok, {:run, run}} ->
              {:ok, run}

            {:conflict, _error} when conflicts < @max_commit_conflicts ->
              finish_loop(runtime, task, claimed_run, outcome, budget_exceeded, conflicts + 1)

            {:conflict, error} ->
              {:error, error}

            {:error, error} ->
              {:error, error}
          end
      end
    end
  end

  defp still_active?(current, claimed_run, task) do
    activity = (current["activities"] || %{})[task.occurrence_id]

    current["status"] == "Running" and current["stage"] == claimed_run["stage"] and
      current["operation_index"] == claimed_run["operation_index"] and
      is_map(activity) and activity["result"] == nil
  end

  ## Lease-loss record (E7: lease loss is not a timeout)

  @max_lease_record_conflicts 2

  @doc """
  Best-effort durable record that a defunct claimant lost its lease: an
  `ACTIVITY_LEASE_LOST` history entry, so lease loss is never recorded as a
  timeout. The write is lease-free and result-free — a losing claimant never
  commits results, retries or task state. It is skipped when the run is
  fenced, terminal, repinned, or the occurrence already settled (recovery owns
  the reclaim), and skipped after bounded CAS conflicts. Returns
  `{:ok, :recorded}` or `{:ok, :skipped}`.
  """
  def record_lease_lost(%__MODULE__{} = runtime, task, claimed_run, cause) do
    do_record_lease_lost(runtime, task, claimed_run, cause, 0)
  end

  defp do_record_lease_lost(runtime, task, claimed_run, cause, conflicts) do
    key = %RunKey{namespace: task.namespace, run_id: task.run_id}

    case FlowkitStore.read_run(runtime.store, key) do
      {:error, _error} ->
        {:ok, :skipped}

      {:ok, current} ->
        activity = (current["activities"] || %{})[task.occurrence_id]

        cond do
          not match?(:ok, verify_pinned(runtime, current)) ->
            {:ok, :skipped}

          current["pin"] != claimed_run["pin"] or current["status"] != "Running" ->
            {:ok, :skipped}

          not (is_map(activity) and activity["result"] == nil) ->
            {:ok, :skipped}

          true ->
            updated =
              Recovery.push_history(runtime, current, "ACTIVITY_LEASE_LOST", %{
                "occurrenceId" => task.occurrence_id,
                "attempt" => task.attempt,
                "cause" => cause
              })

            op_id =
              "activity-lease-lost:#{task.occurrence_id}:#{task.attempt}:#{current["revision"]}"

            with {:ok, fingerprint} <- request_fingerprint(op_id, current, nil),
                 {:ok, _run} <- commit_run_with_id(runtime, updated, op_id, fingerprint, nil, []) do
              {:ok, :recorded}
            else
              {:error, %Error{kind: :conflict}} when conflicts < @max_lease_record_conflicts ->
                do_record_lease_lost(runtime, task, claimed_run, cause, conflicts + 1)

              {:error, _error} ->
                {:ok, :skipped}
            end
        end
    end
  end

  defp commit_outcome(runtime, current, task, outcome, budget_exceeded) do
    with {:ok, {updated, add_tasks, result_value, operation, pump}} <-
           build_outcome(runtime, current, task, outcome, budget_exceeded) do
      expected_revision = updated["revision"]
      completion_id = "#{operation}:#{task.occurrence_id}:#{task.attempt}"

      with {:ok, fingerprint} <- request_fingerprint(completion_id, updated, result_value) do
        updated =
          updated
          |> Map.put("revision", expected_revision + 1)
          |> Map.put("updated_at", now_ms(runtime))

        case FlowkitStore.complete_task(runtime.store, %CompleteTaskRequest{
               task: task,
               now: now_ms(runtime),
               expected_revision: expected_revision,
               run: updated,
               operation_id: completion_id,
               fingerprint: fingerprint,
               add_tasks: add_tasks,
               result: result_value
             }) do
          {:ok, commit} ->
            if pump, do: {:ok, :pump}, else: {:ok, {:run, commit.run}}

          {:error, %Error{kind: :conflict} = error} ->
            {:conflict, error}

          {:error, error} ->
            {:error, error}
        end
      end
    end
  end

  defp build_outcome(runtime, current, task, outcome, budget_exceeded) do
    activities = current["activities"] || %{}
    activity = Map.fetch!(activities, task.occurrence_id)

    with {:ok, next_stage} <- current_next(current) do
      case outcome do
        {:ok, value} ->
          success_outcome(current, activities, activity, task, value, next_stage)

        {:error, activity_error} ->
          failure_outcome(runtime, current, activities, activity, task, activity_error,
            budget_exceeded: budget_exceeded
          )
      end
    end
  end

  defp success_outcome(current, activities, activity, task, value, next_stage) do
    record = %{
      "activityId" => task.external_activity_id,
      "attempt" => task.attempt,
      "result" => value
    }

    case FlowkitLang.Canonical.encode(record) do
      {:ok, canonical} when byte_size(canonical) <= @max_result_bytes ->
        activity = Map.merge(activity, %{"result" => value, "attempt" => task.attempt})

        updated =
          current
          |> Map.put("activities", Map.put(activities, task.occurrence_id, activity))
          |> advance_stage(next_stage)
          |> Map.merge(%{"status" => "Running", "wait" => nil})

        {:ok, {updated, [], %{"status" => "succeeded"}, "activity-complete", true}}

      {:ok, _oversized} ->
        {:error, Error.limit_exceeded("maxResultBytes")}

      {:error, error} ->
        {:error, Error.invalid_definition(inspect(error))}
    end
  end

  defp failure_outcome(runtime, current, activities, activity, task, activity_error, opts) do
    retryable =
      activity_error.type == :timeout or
        (activity_error.type == :failed and activity_error.retryable)

    error_kind =
      cond do
        opts[:budget_exceeded] -> "ATTEMPT_EXHAUSTED"
        activity_error.type == :timeout -> "ACTIVITY_TIMEOUT"
        true -> "ACTIVITY_FAILED"
      end

    cause = "ActivityError<#{activity_error.type}>: #{activity_error.message}"

    with {:ok, policy} <- current_retry(current) do
      if retryable and task.attempt < policy["maxAttempts"] do
        delay = retry_delay(policy, task.attempt)
        activity = Map.merge(activity, %{"attempt" => task.attempt, "last_error" => cause})

        updated =
          current
          |> Map.put("activities", Map.put(activities, task.occurrence_id, activity))
          |> then(&Recovery.push_history(runtime, &1, error_kind, %{"cause" => cause}))

        retry_task = %Task{
          task
          | attempt: task.attempt + 1,
            available_at: now_ms(runtime) + delay,
            lease: nil
        }

        {:ok, {updated, [retry_task], nil, "activity-retry", false}}
      else
        updated = current

        updated =
          if activity_error.type == :reconciliation_required do
            Map.put(updated, "reconciliation_required", true)
          else
            updated
          end

        kind = if retryable, do: "RETRY_EXHAUSTED", else: error_kind

        updated =
          Recovery.push_history(runtime, updated, kind, %{
            "kind" => error_kind,
            "cause" => cause
          })

        updated = Map.put(updated, "status", "Failed")

        {:ok, {updated, [], nil, "activity-failed", false}}
      end
    end
  end

  defp retry_delay(policy, attempt) do
    multiplier = policy["multiplier"] || @default_retry_multiplier

    truncated = trunc(policy["backoffMs"] * :math.pow(multiplier, max(attempt - 1, 0)))

    min(truncated, policy["maxBackoffMs"])
  end

  defp advance_stage(updated, nil),
    do: Map.put(updated, "operation_index", updated["operation_index"] + 1)

  defp advance_stage(updated, next_stage),
    do: Map.merge(updated, %{"stage" => next_stage, "operation_index" => 0})

  defp current_next(run) do
    case current_operation(run) do
      %{"kind" => "activity"} = op -> {:ok, Map.get(op, "next")}
      %{"kind" => "sleep"} = op -> {:ok, Map.get(op, "next")}
      %{"kind" => "sleepUntil"} = op -> {:ok, Map.get(op, "next")}
      %{"kind" => "waitForEvent"} = op -> {:ok, Map.get(op, "onSuccess")}
      _ -> {:error, Error.invalid_definition("not an activity")}
    end
  end

  defp current_retry(run) do
    case current_operation(run) do
      %{"kind" => "activity", "retry" => retry} when is_map(retry) -> {:ok, retry}
      _ -> {:error, Error.invalid_definition("not an activity")}
    end
  end

  defp current_timeout(run) do
    case current_operation(run) do
      %{"kind" => "activity", "timeoutMs" => timeout} when is_integer(timeout) -> {:ok, timeout}
      _ -> {:error, Error.invalid_definition("not an activity")}
    end
  end
end
