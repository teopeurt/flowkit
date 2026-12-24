defmodule FlowkitExec.Branch do
  @moduledoc """
  Durable fan-out and join (E8): one validated ordered branch plan per run,
  persisted with the run advance in a single store transaction, executed as
  per-branch tasks whose identity is the versioned `flowkit.branch/v1/...`
  occurrence id and `flowkit.effect/v1/...` external effect key (attempts never
  change the effect key), admitted through a fan-out limit enforced atomically
  across hosts (`FlowkitStore.claim_branch` locks the plan row), and joined
  exactly once.

  Lifecycle:

    * `fan_out/7` — records the plan (the `persistence.branchPlan` slot plus
      the `branch_plans`/`branch_tasks` tables) and enqueues one task per
      branch in the run's commit transaction;
    * `claim/4` — admission-limited per-branch claim (in-flight ≤ limit);
    * `attempt_outcome/3` / `complete/3` — per-branch handler execution with a
      branch deadline, lease-fenced outcome commit and per-branch retry
      (attempt+1 task, same effect key);
    * the pump (`Recovery.pump_in` → `recover_run/3`) makes the join decision:
      when every branch has settled it commits the join row, the downstream
      task and the run advance in one transaction — a crash between the last
      branch completion and the join is recovered by the next pump, and the
      `branch_joins` primary key plus operation replay keep the decision and
      its downstream effect to exactly one.

  Runs must be native v2 with `persistence.execution.branchExecution` enabled
  (Rust gates branch execution the same way, as an unsupported capability).

  Mixed fleets are gated to legacy v1 for branch runs (E15): a runtime
  configured with `fleet_protocol: :legacy_v1` — peers that only speak the
  legacy v1 durable wire — refuses to open branch plans with a typed
  `:unsupported_capability` diagnostic (`branch-execution` at
  `fleet.protocol`). The proven cross-engine boundary
  (`apps/flowkit_exec/test/interop_test.exs`): a legacy v1 peer worker
  refuses branch work typed and leaves the run recoverable, so branch plans
  must only run on a single-engine native v2 fleet. Cross-engine branch
  execution is filed as a FlowKit upstream item.

  Kernel runs (E12/E13) reuse this engine for their orchestration phases: the
  interpreter's pump opens the plan via `fan_out/7` while the parent run is
  Running (it stays parked in place at phase `orchestration`, consuming no
  activity slot), each planned task runs as an ordinary branch task, and the
  pump-owned join feeds the synthesis back into the interpreter through
  `Recovery` — the branch identities and exactly-once join semantics are the
  ones documented here, unchanged.
  """

  alias FlowkitExec.{ActivityError, Recovery, Runtime}

  alias FlowkitStore.{
    Branch,
    BranchJoin,
    BranchScope,
    CommitRequest,
    CompleteTaskRequest,
    Error,
    RunKey,
    Task
  }

  @epoch_counter "flowkit.branch-epoch"
  @revision_counter "flowkit.branch-plan-revision"
  @default_timeout_ms 5_000
  @default_queue "default"
  @default_retry %{"maxAttempts" => 1, "backoffMs" => 0, "multiplier" => 2.0, "maxBackoffMs" => 0}
  @max_commit_conflicts 16
  # Terminal branch-outcome statuses: a fail-fast cancellation settles a
  # branch without executing it, alongside the succeeded/failed outcomes.
  @terminal_statuses ["Succeeded", "Failed", "Cancelled"]

  # Fingerprint helper over canonical JSON (same hashing as
  # `Runtime.request_fingerprint`, but over operation identities that stay
  # stable across re-reads: no clock values, no volatile snapshots).
  defp sha256_pin(value) do
    case FlowkitLang.Canonical.sha256_pin(value) do
      {:ok, fingerprint} -> {:ok, fingerprint}
      {:error, error} -> {:error, Error.invalid_definition(inspect(error))}
    end
  end

  defp plan_fingerprint(operation_id, plan, tasks, limit, queue, handler) do
    sha256_pin(%{
      "operationId" => operation_id,
      "plan" => Branch.plan_to_map(plan),
      "tasks" =>
        Enum.map(tasks, fn task ->
          %{
            "occurrenceId" => task.occurrence_id,
            "externalActivityId" => task.external_activity_id,
            "input" => task.input
          }
        end),
      "limit" => limit,
      "queue" => queue,
      "handler" => handler
    })
  end

  defp join_fingerprint(operation_id, branches, outcome) do
    sha256_pin(%{
      "operationId" => operation_id,
      "planRevision" => branches["plan_revision"],
      "joinKey" => branches["join_key"],
      "joinHandler" => branches["join_handler"],
      "outcome" => outcome
    })
  end

  ## Fan-out

  @doc """
  Records a validated branch plan and enqueues one task per branch, atomically
  with the run advance. `opts`:

    * `:handler` (required) — the branch handler, registered in the runtime;
    * `:entry_epoch` / `:plan_revision` — explicit scope identity (default:
      per-run counters bumped on every fan-out);
    * `:limit` — maximum branches in flight (default: one per branch);
    * `:queue` — schedulable queue for the branch tasks (default `"default"`);
    * `:retry` — per-branch retry policy (default: no retries);
    * `:timeout_ms` — per-branch handler deadline (default 5s);
    * `:input_builder` — `(task_id, position) -> input` (default identity map);
    * `:overlay` — optional `(run) -> run` launch overlay (kernel runs fold the
      interpreter state into this commit); applied to the run before
      validation and re-applied to every CAS retry's fresh re-read, so the
      whole launch stays one commit under a concurrent run advance. The
      overlay may refuse an apply with `{:error, error}` — fan-out aborts
      with that error instead of overwriting what the fresh re-read carries;
    * `:join_handler` / `:join_queue` — the downstream task enqueued by the
      join decision, carrying the join outcome as its input.
  """
  def fan_out(runtime, run, step, phase, join_key, ordered_task_ids, opts \\ []) do
    fan_out_loop(runtime, run, step, phase, join_key, ordered_task_ids, opts, 0)
  end

  defp fan_out_loop(runtime, run, step, phase, join_key, ordered_task_ids, opts, conflicts) do
    with {:ok, run} <- launch_overlay(opts, run),
         :ok <- validate_fan_out(runtime, run, step, phase, join_key, ordered_task_ids, opts),
         {:ok, %{run: run, plan: plan}} <-
           commit_fan_out(runtime, run, step, phase, join_key, ordered_task_ids, opts) do
      {:ok, %{run: run, plan: plan}}
    else
      {:error, %Error{kind: :conflict}} when conflicts < @max_commit_conflicts ->
        case FlowkitStore.read_run(runtime.store, %RunKey{
               namespace: run["pin"]["namespace"],
               run_id: run["pin"]["run_id"]
             }) do
          {:ok, fresh} ->
            fan_out_loop(
              runtime,
              fresh,
              step,
              phase,
              join_key,
              ordered_task_ids,
              opts,
              conflicts + 1
            )

          {:error, error} ->
            {:error, error}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  # An optional launch overlay (kernel runs fold the interpreter state into
  # the fan-out commit): applied before validation and re-applied to every
  # CAS retry's fresh re-read, so a concurrent run advance between the read
  # and the commit cannot strand the plan behind a stale interpreter
  # snapshot or push the state through a second, unretried commit. The
  # overlay may also refuse an apply with `{:error, error}` — the kernel
  # launch overlay refuses when a concurrent kernel writer advanced the
  # committed kernel state past the state the launch was planned on, and
  # fan-out then aborts with that error instead of overwriting the advance
  # (the kernel pump re-parks from the fresh snapshot and re-runs the plan).
  defp launch_overlay(opts, run) do
    case opts[:overlay] do
      overlay when is_function(overlay, 1) ->
        case overlay.(run) do
          %{} = run -> {:ok, run}
          {:error, _error} = error -> error
        end

      _other ->
        {:ok, run}
    end
  end

  defp commit_fan_out(runtime, run, step, phase, join_key, ordered_task_ids, opts) do
    pin = run["pin"]
    epoch = opts[:entry_epoch] || bumped_counter(run, @epoch_counter)
    revision = opts[:plan_revision] || bumped_counter(run, @revision_counter)
    queue = opts[:queue] || @default_queue
    limit = opts[:limit] || length(ordered_task_ids)
    handler = opts[:handler]
    now = Runtime.now_ms(runtime)

    scope = %BranchScope{
      namespace: pin["namespace"],
      run_id: pin["run_id"],
      entry_epoch: epoch,
      step: step,
      phase: phase
    }

    with {:ok, plan} <- Branch.try_new(scope, revision, join_key, ordered_task_ids, queue) do
      input_builder =
        opts[:input_builder] ||
          fn task_id, position -> %{"taskId" => task_id, "position" => position} end

      tasks =
        Enum.map(plan.tasks, fn task ->
          %Task{
            namespace: pin["namespace"],
            run_id: pin["run_id"],
            queue: queue,
            occurrence_id: task.branch_id,
            external_activity_id: task.external_effect_key,
            handler: handler,
            registry_version: pin["handler_registry_version"],
            input: input_builder.(task.task_id, task.position),
            attempt: 1,
            available_at: now,
            lease: nil,
            protocol: FlowkitStore.legacy_task_protocol(),
            input_version: FlowkitStore.legacy_input_template_version(),
            input_template: nil
          }
        end)

      updated =
        run
        |> Map.put("revision", run["revision"] + 1)
        |> Map.put("updated_at", now)
        |> Map.put("occurrence_counters", bumped_counters(run, epoch, revision))
        |> put_in(["persistence", "branchPlan"], Branch.plan_to_map(plan))
        |> Map.put("branches", branches_state(run, plan, opts, limit, queue, handler))
        |> then(
          &Recovery.push_history(runtime, &1, "BRANCH_PLAN_RECORDED", %{
            "joinKey" => join_key,
            "revision" => revision,
            "entryEpoch" => epoch,
            "branches" => length(ordered_task_ids),
            "limit" => limit
          })
        )

      operation_id =
        Branch.scoped_operation_id("flowkit.branch-plan/v1", scope, join_key, revision)

      with {:ok, fingerprint} <-
             plan_fingerprint(operation_id, plan, tasks, limit, queue, handler) do
        request = %CommitRequest{
          run_id: pin["run_id"],
          expected_revision: run["revision"],
          operation_id: operation_id,
          fingerprint: fingerprint,
          run: updated,
          add_tasks: tasks,
          result: nil,
          branch_plan: plan
        }

        case FlowkitStore.commit(runtime.store, request) do
          {:ok, commit} -> {:ok, %{run: commit.run, plan: plan}}
          {:error, error} -> {:error, error}
        end
      end
    end
  end

  defp validate_fan_out(runtime, run, step, phase, join_key, ordered_task_ids, opts) do
    cond do
      not Runtime.native_run?(runtime, run) or not branch_execution_enabled?(run) ->
        {:error, branch_execution_capability()}

      Runtime.fleet_protocol(runtime) == :legacy_v1 ->
        {:error, mixed_fleet_branch_gate()}

      run["status"] != "Running" ->
        {:error, Error.pin_mismatch()}

      is_map(run["branches"]) ->
        {:error, Error.invalid_definition("a branch plan is already active for this run")}

      not is_binary(opts[:handler]) ->
        {:error, Error.invalid_definition("branch fan-out requires a handler")}

      not Map.has_key?(runtime.registry.handlers, opts[:handler]) ->
        {:error, Error.handler_registry_mismatch()}

      ordered_task_ids == [] or not is_list(ordered_task_ids) ->
        {:error, Error.invalid_definition("branch fan-out requires ordered task ids")}

      not valid_limit?(opts[:limit]) ->
        {:error, Error.invalid_definition("branch fan-out limit must be a positive integer")}

      true ->
        epoch = opts[:entry_epoch] || bumped_counter(run, @epoch_counter)

        with :ok <- explicit_epoch(opts[:entry_epoch]),
             :ok <- explicit_revision(opts[:plan_revision]),
             :ok <-
               Branch.validate_scope(%BranchScope{
                 namespace: run["pin"]["namespace"],
                 run_id: run["pin"]["run_id"],
                 entry_epoch: epoch,
                 step: step,
                 phase: phase
               }) do
          valid_join_key(join_key)
        end
    end
  end

  defp branch_execution_capability,
    do:
      Error.capability(
        "branch-execution",
        "persistence.execution.branchExecution",
        "Branch execution requires a native v2 run with branch execution enabled."
      )

  # E15: mixed fleets stay on the legacy v1 wire for branch runs — the peer
  # engine cannot claim or execute branch plans, so a runtime configured for a
  # legacy v1 peer fleet must never open one (proven boundary:
  # `apps/flowkit_exec/test/interop_test.exs`).
  defp mixed_fleet_branch_gate,
    do:
      Error.capability(
        "branch-execution",
        "fleet.protocol",
        "Mixed fleets stay on the legacy v1 wire for branch runs: the legacy v1 " <>
          "peer engine cannot claim or execute branch plans. Open branch plans " <>
          "only on a single-engine native v2 fleet."
      )

  defp branch_execution_enabled?(run),
    do: get_in(run, ["persistence", "execution", "branchExecution"]) == true

  defp valid_limit?(nil), do: true
  defp valid_limit?(limit) when is_integer(limit) and limit >= 1, do: true
  defp valid_limit?(_), do: false

  defp explicit_epoch(nil), do: :ok
  defp explicit_epoch(epoch) when is_integer(epoch) and epoch >= 0, do: :ok

  defp explicit_epoch(_),
    do: {:error, Error.invalid_definition("branch entry epoch must be a non-negative integer")}

  defp explicit_revision(nil), do: :ok
  defp explicit_revision(revision) when is_integer(revision) and revision >= 1, do: :ok

  defp explicit_revision(_),
    do: {:error, Error.invalid_definition("branch plan revision must be a positive integer")}

  defp valid_join_key(join_key) do
    if Branch.valid_stable_id(join_key),
      do: :ok,
      else: {:error, Error.invalid_definition("invalid branch join key")}
  end

  defp bumped_counter(run, counter),
    do: ((run["occurrence_counters"] || %{})[counter] || 0) + 1

  defp bumped_counters(run, epoch, revision) do
    run
    |> Map.get("occurrence_counters", %{})
    |> Map.put(@epoch_counter, epoch)
    |> Map.put(@revision_counter, revision)
  end

  defp branches_state(_run, plan, opts, limit, queue, handler) do
    outcomes =
      Map.new(plan.tasks, fn task ->
        {task.branch_id,
         %{
           "task_id" => task.task_id,
           "position" => task.position,
           "attempt" => 0,
           "result" => nil,
           "last_error" => nil,
           "status" => "Pending"
         }}
      end)

    %{
      "scope" => Branch.scope_to_map(plan.scope),
      "join_key" => plan.join_key,
      "plan_revision" => plan.revision,
      "limit" => limit,
      "queue" => queue,
      "handler" => handler,
      "timeout_ms" => opts[:timeout_ms] || @default_timeout_ms,
      "retry" => opts[:retry] || @default_retry,
      # workflow.ts:317 — when the orchestrator registration carries failFast,
      # the first failed branch cancels the remaining unsettled branches.
      "fail_fast" => opts[:fail_fast] == true,
      "join_handler" => opts[:join_handler],
      "join_queue" => opts[:join_queue] || @default_queue,
      "outcomes" => outcomes
    }
  end

  ## Per-branch claim

  @doc """
  Claims the next runnable branch of the run's active plan under the fan-out
  limit; `{:ok, nil}` when the limit is reached or nothing is runnable.
  """
  def claim(runtime, namespace, run_id, owner) do
    with {:ok, run} <-
           FlowkitStore.read_run(runtime.store, %RunKey{namespace: namespace, run_id: run_id}),
         {:ok, branches} <- active_plan(run) do
      case branches do
        nil ->
          {:ok, nil}

        branches ->
          with {:ok, scope} <- scope_from_state(branches),
               {:ok, task} <-
                 FlowkitStore.claim_branch(
                   runtime.store,
                   scope,
                   branches["plan_revision"],
                   owner,
                   Runtime.now_ms(runtime),
                   runtime.lease_ms,
                   branches["limit"]
                 ) do
            claimed_branch(runtime, run, branches, task)
          end
      end
    end
  end

  defp claimed_branch(_runtime, _run, _branches, nil), do: {:ok, nil}

  defp claimed_branch(runtime, run, branches, task) do
    case branches["outcomes"][task.occurrence_id] do
      %{"status" => "Cancelled"} ->
        # The branch was cancelled by fail-fast after its task row was queued:
        # the claim is consumed (the row is deleted in the same transaction
        # that advances the run) without executing the handler.
        consume_cancelled(runtime, run, task, 0)

      _outcome ->
        {:ok, task}
    end
  end

  # Consumes a cancelled branch's queued task row: the claimer holds the
  # lease, so a `complete_task` whose run snapshot keeps the outcomes intact
  # removes the row and advances the run atomically. The operation id and
  # fingerprint are stable, so a re-call after an ambiguous crash replays.
  defp consume_cancelled(runtime, run, task, conflicts) do
    updated =
      run
      |> Map.put("revision", run["revision"] + 1)
      |> Map.put("updated_at", Runtime.now_ms(runtime))

    operation_id = "flowkit.branch-cancel/v1/#{task.occurrence_id}/#{task.attempt}"

    with {:ok, fingerprint} <-
           sha256_pin(%{
             "operationId" => operation_id,
             "branch" => %{
               "occurrenceId" => task.occurrence_id,
               "attempt" => task.attempt,
               "externalActivityId" => task.external_activity_id
             },
             "outcome" => %{"status" => "Cancelled"}
           }) do
      request = %CompleteTaskRequest{
        task: task,
        now: Runtime.now_ms(runtime),
        expected_revision: run["revision"],
        run: updated,
        operation_id: operation_id,
        fingerprint: fingerprint,
        add_tasks: [],
        result: nil
      }

      case FlowkitStore.complete_task(runtime.store, request) do
        {:ok, _commit} ->
          {:ok, nil}

        {:error, %Error{kind: :conflict}} when conflicts < @max_commit_conflicts ->
          key = %RunKey{namespace: task.namespace, run_id: task.run_id}

          with {:ok, fresh} <- FlowkitStore.read_run(runtime.store, key) do
            if is_nil(fresh["branches"]) do
              # The plan joined while the claim was held: the lease expires
              # and the joined plan is no longer claimable.
              {:error, Error.pin_mismatch()}
            else
              consume_cancelled(runtime, fresh, task, conflicts + 1)
            end
          end

        {:error, error} ->
          {:error, error}
      end
    end
  end

  defp active_plan(run), do: {:ok, run["branches"]}

  defp scope_from_state(branches) do
    scope = %BranchScope{
      namespace: branches["scope"]["namespace"],
      run_id: branches["scope"]["run_id"],
      entry_epoch: branches["scope"]["entry_epoch"],
      step: branches["scope"]["step"],
      phase: branches["scope"]["phase"]
    }

    case Branch.validate_scope(scope) do
      :ok -> {:ok, scope}
      {:error, error} -> {:error, error}
    end
  end

  ## Per-branch attempt and completion

  @doc """
  Computes the branch outcome: the handler invocation inside the branch's
  deadline (Rust `Runtime::attempt_outcome`, scoped to the plan's deadline).
  """
  def attempt_outcome(runtime, task, run) do
    timeout_ms = run["branches"]["timeout_ms"]

    case Map.fetch(runtime.registry.handlers, task.handler) do
      {:ok, handler} when is_function(handler, 1) ->
        started = Runtime.now_ms(runtime)
        outcome = handler.(%{external_activity_id: task.external_activity_id, input: task.input})

        if Runtime.now_ms(runtime) >= started + timeout_ms do
          {:ok,
           {:error,
            ActivityError.timeout("attempt exceeded the branch deadline of #{timeout_ms}ms")}}
        else
          {:ok, outcome}
        end

      {:ok, _other} ->
        {:error, Error.handler_registry_mismatch()}

      :error ->
        {:error, Error.handler_registry_mismatch()}
    end
  end

  @doc """
  Commits a claimed branch's outcome, lease-fenced through the store: success
  records the result, retryable failures schedule an attempt+1 task with the
  *same* occurrence and effect identity, exhausted failures settle the branch.
  The join decision is deliberately NOT made here — the pump owns it, so a
  crash after this commit is recovered without duplicating anything.

  Returns `{:ok, %{run: run, replayed: boolean, result: result}}`. The
  fingerprint covers the stable request identity (operation id, branch
  identity, outcome shape) — never the volatile post-bump snapshot — so a
  re-call after an ambiguous crash replays the recorded operation with the
  identical result instead of failing `duplicate_operation`.
  """
  def complete(runtime, task, outcome), do: complete_loop(runtime, task, outcome, 0)

  defp complete_loop(runtime, task, outcome, conflicts) do
    key = %RunKey{namespace: task.namespace, run_id: task.run_id}

    with {:ok, current} <- FlowkitStore.read_run(runtime.store, key),
         :ok <- Runtime.verify_pinned(runtime, current) do
      cond do
        settled_with_outcome?(current, task, outcome) ->
          replay_outcome(runtime, current, task, outcome)

        true ->
          with {:ok, request} <- build_outcome_commit(runtime, current, task, outcome) do
            case FlowkitStore.complete_task(runtime.store, request) do
              {:ok, commit} ->
                {:ok, %{run: commit.run, replayed: commit.replayed, result: commit.result}}

              {:error, %Error{kind: :conflict}} when conflicts < @max_commit_conflicts ->
                complete_loop(runtime, task, outcome, conflicts + 1)

              {:error, error} ->
                {:error, error}
            end
          end
      end
    end
  end

  # The branch record shows this exact attempt's outcome is already durable:
  # re-issue the recorded operation against the committed snapshot so the
  # store's replay dedupe answers (the fingerprint is identical by
  # construction; the lease fence never runs on the replay path).
  defp settled_with_outcome?(current, task, outcome) do
    case get_in(current, ["branches", "outcomes", task.occurrence_id]) do
      nil ->
        false

      record when is_map(record) ->
        record["attempt"] == task.attempt and
          case outcome do
            {:ok, value} ->
              record["status"] == "Succeeded" and record["result"] == value

            {:error, activity_error} ->
              record["status"] in ["Retrying", "Failed"] and
                record["last_error"] == cause(activity_error)
          end

      _ ->
        false
    end
  end

  defp replay_outcome(runtime, current, task, outcome) do
    retry = current["branches"]["retry"]
    {status, result_value, last_error, next_attempt} = outcome_shape(task, outcome, retry)
    operation_id = outcome_operation_id(task)

    with {:ok, fingerprint} <-
           outcome_fingerprint(operation_id, task, status, result_value, last_error, next_attempt) do
      request = %CompleteTaskRequest{
        task: task,
        now: Runtime.now_ms(runtime),
        expected_revision: current["revision"] - 1,
        run: current,
        operation_id: operation_id,
        fingerprint: fingerprint,
        add_tasks: [],
        result: result_value
      }

      case FlowkitStore.complete_task(runtime.store, request) do
        {:ok, commit} ->
          {:ok, %{run: commit.run, replayed: commit.replayed, result: commit.result}}

        {:error, error} ->
          {:error, error}
      end
    end
  end

  defp build_outcome_commit(runtime, current, task, outcome) do
    branches = current["branches"]
    branch = branches && branches["outcomes"][task.occurrence_id]

    if is_nil(branch) do
      {:error, Error.pin_mismatch()}
    else
      if branch["status"] == "Cancelled" do
        # A fail-fast cancellation settles the branch without executing it; a
        # late completion (a worker that raced the cancellation) is fenced off
        # and its lease expires.
        {:error,
         Error.invalid_definition(
           "branch was cancelled by fail-fast; its outcome can no longer commit"
         )}
      else
        retry = branches["retry"]

        {status, result_value, last_error, next_attempt} =
          outcome_shape(task, outcome, retry)

        add_tasks = retry_tasks(runtime, task, next_attempt, retry)

        updated_branch =
          branch
          |> Map.merge(%{"attempt" => task.attempt, "status" => status})
          |> Map.put("last_error", last_error)
          |> then(fn record ->
            case outcome do
              {:ok, value} -> Map.put(record, "result", value)
              {:error, _} -> record
            end
          end)

        outcomes =
          Map.put(branches["outcomes"], task.occurrence_id, updated_branch)
          |> cancel_on_fail_fast(branches, task, status)

        updated =
          current
          |> Map.put("revision", current["revision"] + 1)
          |> Map.put("updated_at", Runtime.now_ms(runtime))
          |> put_in(["branches", "outcomes"], outcomes)

        operation_id = outcome_operation_id(task)

        with {:ok, fingerprint} <-
               outcome_fingerprint(
                 operation_id,
                 task,
                 status,
                 result_value,
                 last_error,
                 next_attempt
               ) do
          {:ok,
           %CompleteTaskRequest{
             task: task,
             now: Runtime.now_ms(runtime),
             expected_revision: current["revision"],
             run: updated,
             operation_id: operation_id,
             fingerprint: fingerprint,
             add_tasks: add_tasks,
             result: result_value
           }}
        end
      end
    end
  end

  # workflow.ts:317 — the first failed branch of a fail-fast plan cancels the
  # remaining unsettled branches in the same transaction that settles the
  # failure, so no further branch is ever claimed or executed.
  defp cancel_on_fail_fast(outcomes, branches, settling_task, status) do
    if status == "Failed" and branches["fail_fast"] == true do
      Enum.map(outcomes, fn
        {branch_id, record} ->
          cancel =
            branch_id != settling_task.occurrence_id and
              record["status"] in ["Pending", "Retrying"]

          if cancel do
            {branch_id, Map.put(record, "status", "Cancelled")}
          else
            {branch_id, record}
          end
      end)
      |> Map.new()
    else
      outcomes
    end
  end

  defp outcome_operation_id(task),
    do: "flowkit.branch-outcome/v1/#{task.occurrence_id}/#{task.attempt}"

  @doc """
  The stable fingerprint of a branch-outcome request: operation id, branch
  identity and the outcome shape (status, result, cause, scheduled retry) —
  no clock values or revisions, so a retry after an ambiguous crash hashes
  identically and replays.
  """
  def outcome_fingerprint(operation_id, task, status, result_value, last_error, next_attempt) do
    sha256_pin(%{
      "operationId" => operation_id,
      "branch" => %{
        "occurrenceId" => task.occurrence_id,
        "attempt" => task.attempt,
        "externalActivityId" => task.external_activity_id
      },
      "outcome" => %{
        "status" => status,
        "result" => result_value,
        "lastError" => last_error,
        "nextAttempt" => next_attempt
      }
    })
  end

  defp outcome_shape(task, outcome, retry) do
    case outcome do
      {:ok, _value} ->
        {"Succeeded", %{"status" => "succeeded"}, nil, nil}

      {:error, activity_error} ->
        branch_failure_shape(task, activity_error, retry)
    end
  end

  defp branch_failure_shape(task, activity_error, retry) do
    retryable =
      (activity_error.type == :timeout or
         (activity_error.type == :failed and activity_error.retryable)) and
        task.attempt < retry["maxAttempts"]

    cond do
      retryable ->
        {"Retrying", nil, cause(activity_error), task.attempt + 1}

      true ->
        {"Failed", nil, cause(activity_error), nil}
    end
  end

  defp retry_tasks(_runtime, _task, nil, _retry), do: []

  defp retry_tasks(runtime, task, next_attempt, retry) do
    delay = retry_delay(retry, task.attempt)

    [
      %Task{
        task
        | attempt: next_attempt,
          available_at: Runtime.now_ms(runtime) + delay,
          lease: nil
      }
    ]
  end

  defp cause(activity_error),
    do: "ActivityError<#{activity_error.type}>: #{activity_error.message}"

  defp retry_delay(retry, attempt) do
    multiplier = retry["multiplier"] || 2.0

    truncated =
      trunc(retry["backoffMs"] * :math.pow(multiplier, max(attempt - 1, 0)))

    min(truncated, retry["maxBackoffMs"])
  end

  ## The join decision (pump-owned)

  @doc """
  Recovery entry: reads the run and reports `:skipped` (terminal run),
  `:idle` (no active plan), `:pending` (branches still running) or performs the
  join (`:joined`).
  """
  def recover(runtime, namespace, run_id) do
    with {:ok, run} <-
           FlowkitStore.read_run(runtime.store, %RunKey{namespace: namespace, run_id: run_id}) do
      cond do
        run["status"] != "Running" ->
          {:ok, :skipped}

        is_nil(run["branches"]) ->
          {:ok, :idle}

        not all_settled?(run) ->
          {:ok, :pending}

        true ->
          with {:ok, _run} <- maybe_join(runtime, run) do
            {:ok, :joined}
          end
      end
    end
  end

  @doc "Pump hook: advances a Running run's active plan to its join when settled."
  def recover_run(runtime, _namespace, run) do
    cond do
      is_nil(run["branches"]) ->
        {:ok, run}

      not all_settled?(run) ->
        {:ok, run}

      true ->
        maybe_join(runtime, run)
    end
  end

  @doc """
  The join decision: when every branch has settled, commits the join row, the
  downstream task and the run advance in one transaction. If a join row
  already exists (recorded out-of-band), the run-side advance is committed
  without re-recording the join — the recoverable equivalent.
  """
  def maybe_join(runtime, run), do: maybe_join(runtime, run, 0)

  defp maybe_join(runtime, run, conflicts) do
    branches = run["branches"]

    with {:ok, scope} <- scope_from_state(branches) do
      case FlowkitStore.read_branch_join(runtime.store, scope, branches["join_key"]) do
        {:ok, nil} ->
          commit_join(runtime, run, true, conflicts)

        {:ok, %BranchJoin{}} ->
          commit_join(runtime, run, false, conflicts)

        {:error, error} ->
          {:error, error}
      end
    end
  end

  defp commit_join(runtime, run, record_join?, conflicts) do
    branches = run["branches"]
    pin = run["pin"]
    now = Runtime.now_ms(runtime)
    outcome = join_outcome(branches)
    epoch = branches["scope"]["entry_epoch"]

    downstream =
      if branches["join_handler"] do
        [
          %Task{
            namespace: pin["namespace"],
            run_id: pin["run_id"],
            queue: branches["join_queue"],
            occurrence_id: "joined:#{epoch}:#{branches["join_key"]}",
            external_activity_id:
              "#{pin["namespace"]}:#{pin["run_id"]}:joined:#{epoch}:#{branches["join_key"]}",
            handler: branches["join_handler"],
            registry_version: pin["handler_registry_version"],
            input: outcome,
            attempt: 1,
            available_at: now,
            lease: nil,
            protocol: FlowkitStore.legacy_task_protocol(),
            input_version: FlowkitStore.legacy_input_template_version(),
            input_template: nil
          }
        ]
      else
        []
      end

    updated =
      run
      |> Map.put("revision", run["revision"] + 1)
      |> Map.put("updated_at", now)
      |> Map.put("branches", nil)
      |> Map.put("persistence", Map.delete(run["persistence"] || %{}, "branchPlan"))
      |> then(
        &Recovery.push_history(runtime, &1, "BRANCH_JOINED", %{
          "joinKey" => branches["join_key"],
          "planRevision" => branches["plan_revision"],
          "revision" => run["revision"] + 1,
          "outcome" => outcome
        })
      )

    join = %BranchJoin{
      scope: %BranchScope{
        namespace: branches["scope"]["namespace"],
        run_id: branches["scope"]["run_id"],
        entry_epoch: epoch,
        step: branches["scope"]["step"],
        phase: branches["scope"]["phase"]
      },
      join_key: branches["join_key"],
      plan_revision: branches["plan_revision"],
      revision: run["revision"] + 1,
      outcome: outcome
    }

    operation_id =
      scoped_join_operation_id(branches, record_join?, run["revision"])

    with {:ok, fingerprint} <- join_fingerprint(operation_id, branches, outcome) do
      request = %CommitRequest{
        run_id: pin["run_id"],
        expected_revision: run["revision"],
        operation_id: operation_id,
        fingerprint: fingerprint,
        run: updated,
        add_tasks: downstream,
        result: nil,
        branch_join: if(record_join?, do: join, else: nil)
      }

      case FlowkitStore.commit(runtime.store, request) do
        {:ok, commit} ->
          {:ok, commit.run}

        {:error, %Error{kind: :conflict}} when conflicts < @max_commit_conflicts ->
          rejoin(runtime, pin, conflicts)

        {:error, error} ->
          {:error, error}
      end
    end
  end

  # The join applies at the run's current revision; the operation id carries
  # that revision length-prefixed with every scope component.
  defp scoped_join_operation_id(branches, record_join?, applied_revision) do
    prefix = if record_join?, do: "flowkit.branch-join/v1", else: "flowkit.branch-join-advance/v1"

    Branch.scoped_operation_id(
      prefix,
      %BranchScope{
        namespace: branches["scope"]["namespace"],
        run_id: branches["scope"]["run_id"],
        entry_epoch: branches["scope"]["entry_epoch"],
        step: branches["scope"]["step"],
        phase: branches["scope"]["phase"]
      },
      branches["join_key"],
      applied_revision
    )
  end

  defp rejoin(runtime, pin, conflicts) do
    case FlowkitStore.read_run(runtime.store, %RunKey{
           namespace: pin["namespace"],
           run_id: pin["run_id"]
         }) do
      {:ok, fresh} ->
        case fresh["branches"] do
          nil -> {:ok, fresh}
          _branches -> maybe_join(runtime, fresh, conflicts + 1)
        end

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Whether the run's active branch plan has settled (every branch Succeeded or
  Failed): the pump's join decision precondition.
  """
  def settled?(run) when is_map(run),
    do: is_map(run["branches"]) and all_settled?(run)

  def settled?(_), do: false

  defp all_settled?(run) do
    run["branches"]["outcomes"]
    |> Map.values()
    |> Enum.all?(&(&1["status"] in @terminal_statuses))
  end

  defp join_outcome(branches) do
    # A fail-fast cancellation carries no result and no error: the join
    # outcome omits it, so the interpreter's join feeding records the task as
    # `cancelled` (the TS cancelled-scope outcome) rather than failed.
    by_task =
      branches["outcomes"]
      |> Enum.reject(fn {_branch_id, outcome} -> outcome["status"] == "Cancelled" end)
      |> Map.new(fn {_branch_id, outcome} ->
        value =
          if outcome["status"] == "Succeeded" do
            outcome["result"]
          else
            %{"error" => outcome["last_error"]}
          end

        {outcome["task_id"], value}
      end)

    %{"status" => "joined", "branches" => by_task}
  end
end
