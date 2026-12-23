defmodule FlowkitStore.Postgres do
  @moduledoc """
  PostgreSQL 16 implementation of `FlowkitStore.ExecutionStore`, ported from
  `crates/flowkit-postgres/src/lib.rs` (`PostgresStore`):

  - claims run in a transaction with `FOR UPDATE OF t SKIP LOCKED`, filtered by
    namespace, *physical* queue, protocol, `available_at`, unleased rows and
    `Running` runs, and auto-recover expired leases first;
  - protocol-partitioned physical queue names (`flowkit.native.protocol/v2:<queue>`
    for v2, bare for legacy) with the logical queue returned to callers;
  - optimistic run commits with operation replay, revision CAS, pin/history
    fencing and terminal fences;
  - terminal retention cleanup (30 days) and rollback-to-legacy with exclusive
    locks and native-state detection.

  All statements are schema-qualified with the store's own schema. Routine
  run/task/claim traffic executes on the shared `FlowkitStore.Repo` data pool,
  while `renew_task`, `recover_expired`, `cleanup` and rollback/maintenance run
  on the bounded `FlowkitStore.ControlRepo` control pool when the data/control
  split is configured (single shared pool otherwise); concurrent transactions
  each check out their own connection, so racing claims observe `SKIP LOCKED`
  semantics.
  """

  @behaviour FlowkitStore.ExecutionStore

  alias FlowkitStore.{
    Branch,
    BranchJoin,
    BranchPlan,
    BranchScope,
    CommitRequest,
    CommitResult,
    CompleteTaskRequest,
    DueWork,
    Error,
    Lease,
    Persistence,
    Repo,
    RunKey,
    RunWire,
    Task
  }

  @max_contention_retries 3
  @terminal_retention_ms 30 * 86_400_000
  @i32_max 2_147_483_647
  @i64_max 9_223_372_036_854_775_807
  @legacy_protocol FlowkitStore.legacy_task_protocol()
  @terminal_statuses ["Completed", "Failed", "Cancelled", "Terminated"]

  @task_columns [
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
    "lease_expires_at",
    "protocol",
    "input_version",
    "input_template"
  ]

  @task_column_list Enum.join(@task_columns, ",")

  ## create_run

  @impl true
  def create_run(store, run, operation_id, fingerprint) do
    guard(fn ->
      with :ok <- Persistence.validate_run(run),
           :ok <- Persistence.validate_run_for_write_gate(run, store.gate),
           :ok <- bigint_guard(run["revision"]),
           :ok <- bigint_guard(run["created_at"]),
           :ok <- bigint_guard(run["updated_at"]) do
        runs = table(store, "runs")
        operations = table(store, "operations")
        pin = run["pin"]

        with_retry(fn ->
          run_tx(Repo, fn ->
            inserted =
              sql!(
                Repo,
                "INSERT INTO #{runs} (namespace,run_id,revision,status,snapshot,created_at,updated_at,persistence_version) VALUES ($1,$2,$3,$4,$5,$6,$7,$8) ON CONFLICT DO NOTHING",
                [
                  pin["namespace"],
                  pin["run_id"],
                  run["revision"],
                  run["status"],
                  RunWire.encode(run),
                  run["created_at"],
                  run["updated_at"],
                  Persistence.storage_version(run)
                ]
              ).num_rows

            if inserted == 0 do
              replay_create(operations, pin, operation_id, fingerprint)
            else
              sql!(
                Repo,
                "INSERT INTO #{operations} (namespace,run_id,operation_id,fingerprint,result,snapshot,created_at) VALUES ($1,$2,$3,$4,'null'::jsonb,$5,$6)",
                [
                  pin["namespace"],
                  pin["run_id"],
                  operation_id,
                  fingerprint,
                  RunWire.encode(run),
                  run["updated_at"]
                ]
              )

              {:ok, :ok}
            end
          end)
        end)
      end
    end)
  end

  defp replay_create(operations, pin, operation_id, fingerprint) do
    rows =
      sql!(
        Repo,
        "SELECT fingerprint FROM #{operations} WHERE namespace=$1 AND run_id=$2 AND operation_id=$3",
        [pin["namespace"], pin["run_id"], operation_id]
      ).rows

    case rows do
      [[^fingerprint]] -> {:ok, :ok}
      [[_other]] -> {:error, Error.duplicate_operation()}
      [] -> {:error, Error.duplicate_operation()}
    end
  end

  ## read_run

  @impl true
  def read_run(store, %RunKey{} = key) do
    guard(fn ->
      rows =
        sql!(
          Repo,
          "SELECT snapshot FROM #{table(store, "runs")} WHERE namespace=$1 AND run_id=$2",
          [key.namespace, key.run_id]
        ).rows

      case rows do
        [[run]] ->
          run = RunWire.decode(run)

          with :ok <- Persistence.validate_run(run),
               :ok <- Persistence.validate_run_for_gate(run, store.gate) do
            {:ok, run}
          end

        [] ->
          {:error, Error.not_found()}
      end
    end)
  end

  def read_run(_store, _key), do: {:error, Error.storage("run key must be a FlowkitStore.RunKey")}

  ## commit / complete_task

  @impl true
  def commit(store, %CommitRequest{} = request) do
    commit_inner(store, request, nil, nil)
  end

  def commit(_store, _request),
    do: {:error, Error.storage("commit request must be a FlowkitStore.CommitRequest")}

  @impl true
  def complete_task(store, %CompleteTaskRequest{} = request) do
    guard(fn ->
      with :ok <- validate_task_identity(request.task, request.run),
           :ok <- Persistence.validate_task_for_gate(request.task, store.gate) do
        commit_inner(
          store,
          %CommitRequest{
            run_id: request.run["pin"]["run_id"],
            expected_revision: request.expected_revision,
            operation_id: request.operation_id,
            fingerprint: request.fingerprint,
            run: request.run,
            add_tasks: request.add_tasks,
            result: request.result
          },
          request.task,
          request.now
        )
      end
    end)
  end

  def complete_task(_store, _request),
    do: {:error, Error.storage("complete request must be a FlowkitStore.CompleteTaskRequest")}

  defp commit_inner(store, request, completing, now) do
    guard(fn ->
      with :ok <- Persistence.validate_run(request.run),
           :ok <- Persistence.validate_run_for_write_gate(request.run, store.gate),
           :ok <- validate_add_tasks(request.add_tasks, store.gate),
           :ok <- validate_completing_gate(completing, store.gate),
           :ok <- validate_cross_run(request, completing),
           :ok <- validate_branch_payloads(request, store.gate),
           :ok <- bigint_guard(request.run["updated_at"]) do
        runs = table(store, "runs")
        operations = table(store, "operations")
        tasks = table(store, "tasks")

        with_retry(fn ->
          run_tx(Repo, fn ->
            do_commit(store, request, completing, now, runs, operations, tasks)
          end)
        end)
      end
    end)
  end

  defp do_commit(store, request, completing, now, runs, operations, tasks) do
    pin = request.run["pin"]
    namespace = pin["namespace"]
    run_id = pin["run_id"]

    rows =
      sql!(
        Repo,
        "SELECT revision,snapshot,status FROM #{runs} WHERE namespace=$1 AND run_id=$2 FOR UPDATE",
        [namespace, run_id]
      ).rows

    case rows do
      [] ->
        {:error, Error.not_found()}

      [[actual_revision, old, old_status]] ->
        old = RunWire.decode(old)

        with :ok <- Persistence.validate_run(old),
             :ok <- Persistence.validate_run_for_gate(old, store.gate),
             :ok <- completing_identity(completing, old) do
          case replay_check(store, operations, namespace, run_id, request) do
            {:replayed, result} ->
              {:ok, result}

            :none ->
              with :ok <- completing_lease_check(tasks, completing, now, request),
                   :ok <- revision_check(actual_revision, request),
                   :ok <- pin_history_check(old, request.run) do
                fence_and_write(store, request, completing, old_status, runs, operations, tasks)
              end

            {:error, error} ->
              {:error, error}
          end
        end
    end
  end

  defp completing_identity(nil, _old), do: :ok

  defp completing_identity(task, old) do
    if task.namespace == old["pin"]["namespace"] and task.run_id == old["pin"]["run_id"] do
      :ok
    else
      {:error, Error.cross_run_enqueue()}
    end
  end

  defp replay_check(store, operations, namespace, run_id, request) do
    rows =
      sql!(
        Repo,
        "SELECT fingerprint,result,snapshot FROM #{operations} WHERE namespace=$1 AND run_id=$2 AND operation_id=$3",
        [namespace, run_id, request.operation_id]
      ).rows

    case rows do
      [] ->
        :none

      [[fingerprint, result, replayed_run]] when fingerprint == request.fingerprint ->
        replayed_run = RunWire.decode(replayed_run)

        with :ok <- Persistence.validate_run(replayed_run),
             :ok <- Persistence.validate_run_for_gate(replayed_run, store.gate) do
          {:replayed,
           %CommitResult{run: replayed_run, replayed: true, result: stored_result(result)}}
        end

      [[_fingerprint, _result, _snapshot]] ->
        {:error, Error.duplicate_operation()}
    end
  end

  defp completing_lease_check(__tasks, nil, _now, _request), do: :ok

  defp completing_lease_check(tasks, task, now, request) do
    lease = task.lease

    if is_nil(lease) do
      {:error, Error.lease_lost()}
    else
      rows =
        sql!(
          Repo,
          "SELECT lease_owner,lease_token,lease_expires_at FROM #{tasks} WHERE namespace=$1 AND run_id=$2 AND occurrence_id=$3 AND attempt=$4 AND protocol=$5 FOR UPDATE",
          [task.namespace, task.run_id, task.occurrence_id, task.attempt, task.protocol]
        ).rows

      case rows do
        [] ->
          {:error, Error.lease_lost()}

        [[owner, token, expires]] ->
          cutoff = now || request.run["updated_at"]

          if owner == lease.owner and token == lease.token and not is_nil(expires) and
               expires > cutoff do
            :ok
          else
            {:error, Error.lease_lost()}
          end
      end
    end
  end

  defp revision_check(actual, request) do
    cond do
      actual != request.expected_revision ->
        {:error, Error.conflict(request.expected_revision, actual)}

      actual >= @i64_max ->
        {:error, Error.storage("revision overflow")}

      request.run["revision"] != actual + 1 ->
        {:error, Error.conflict(actual + 1, actual)}

      true ->
        :ok
    end
  end

  defp pin_history_check(old, run) do
    old_history = old["history"] || []
    new_history = run["history"] || []
    old_length = length(old_history)

    cond do
      old["pin"] != run["pin"] ->
        {:error, Error.pin_mismatch()}

      length(new_history) < old_length ->
        {:error, Error.pin_mismatch()}

      Enum.take(new_history, old_length) != old_history ->
        {:error, Error.pin_mismatch()}

      true ->
        :ok
    end
  end

  defp fence_and_write(store, request, completing, old_status, runs, operations, tasks) do
    cond do
      old_status != "Running" and completing != nil ->
        {:error, Error.pin_mismatch()}

      old_status in @terminal_statuses ->
        {:error, Error.unsupported("terminal run is fenced")}

      true ->
        write_commit(store, request, completing, runs, operations, tasks)
    end
  end

  defp write_commit(store, request, completing, runs, operations, tasks) do
    pin = request.run["pin"]

    sql!(
      Repo,
      "UPDATE #{runs} SET revision=$1,status=$2,snapshot=$3,updated_at=$4,persistence_version=$5 WHERE namespace=$6 AND run_id=$7",
      [
        request.run["revision"],
        request.run["status"],
        RunWire.encode(request.run),
        request.run["updated_at"],
        Persistence.storage_version(request.run),
        pin["namespace"],
        pin["run_id"]
      ]
    )

    if completing do
      sql!(
        Repo,
        "DELETE FROM #{tasks} WHERE namespace=$1 AND run_id=$2 AND occurrence_id=$3 AND attempt=$4 AND protocol=$5",
        [
          completing.namespace,
          completing.run_id,
          completing.occurrence_id,
          completing.attempt,
          completing.protocol
        ]
      )
    end

    Enum.each(request.add_tasks, &insert_task(tasks, &1))

    if request.branch_plan, do: insert_branch_plan(store, request.branch_plan)
    if request.branch_join, do: insert_branch_join(store, request.branch_join)

    insert_operation(operations, request)

    {:ok, %CommitResult{run: request.run, replayed: false, result: request.result}}
  end

  defp insert_task(tasks, task) do
    physical_queue = FlowkitStore.protocol_queue_name(task.protocol, task.queue)

    sql!(
      Repo,
      "INSERT INTO #{tasks} (namespace,run_id,occurrence_id,attempt,queue,external_activity_id,handler,registry_version,input,available_at,lease_owner,lease_token,lease_expires_at,protocol,input_version,input_template) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,NULL,NULL,NULL,$11,$12,$13) ON CONFLICT DO NOTHING",
      [
        task.namespace,
        task.run_id,
        task.occurrence_id,
        task.attempt,
        physical_queue,
        task.external_activity_id,
        task.handler,
        task.registry_version,
        task.input,
        task.available_at,
        task.protocol,
        task.input_version,
        task.input_template
      ]
    )
  end

  defp insert_operation(operations, request) do
    pin = request.run["pin"]
    wire_run = RunWire.encode(request.run)

    case request.result do
      nil ->
        sql!(
          Repo,
          "INSERT INTO #{operations} (namespace,run_id,operation_id,fingerprint,result,snapshot,created_at) VALUES ($1,$2,$3,$4,'null'::jsonb,$5,$6)",
          [
            pin["namespace"],
            pin["run_id"],
            request.operation_id,
            request.fingerprint,
            wire_run,
            request.run["updated_at"]
          ]
        )

      result ->
        sql!(
          Repo,
          "INSERT INTO #{operations} (namespace,run_id,operation_id,fingerprint,result,snapshot,created_at) VALUES ($1,$2,$3,$4,$5,$6,$7)",
          [
            pin["namespace"],
            pin["run_id"],
            request.operation_id,
            request.fingerprint,
            result,
            wire_run,
            request.run["updated_at"]
          ]
        )
    end
  end

  ## claim_task / claim_task_protocol

  @impl true
  def claim_task(store, namespace, queue, owner, now, lease_ms) do
    claim_task_protocol(store, namespace, queue, @legacy_protocol, owner, now, lease_ms)
  end

  @impl true
  def claim_task_protocol(store, namespace, queue, protocol, owner, now, lease_ms)
      when is_binary(namespace) and is_binary(queue) and is_binary(protocol) and is_binary(owner) and
             is_integer(now) and is_integer(lease_ms) do
    guard(fn ->
      with :ok <- Persistence.validate_claim_protocol(protocol, store.gate),
           :ok <- bigint_guard(now),
           :ok <- bigint_guard(lease_ms),
           {:ok, _} <- recover_expired(store, now) do
        tasks = table(store, "tasks")
        runs = table(store, "runs")
        physical_queue = FlowkitStore.protocol_queue_name(protocol, queue)

        run_tx(Repo, fn ->
          rows =
            sql!(
              Repo,
              "SELECT #{@task_column_list} FROM #{tasks} t WHERE namespace=$1 AND queue=$2 AND protocol=$3 AND available_at <= $4 AND lease_expires_at IS NULL AND EXISTS (SELECT 1 FROM #{runs} r WHERE r.namespace=t.namespace AND r.run_id=t.run_id AND r.status='Running') ORDER BY available_at, run_id, occurrence_id, attempt FOR UPDATE OF t SKIP LOCKED LIMIT 1",
              [namespace, physical_queue, protocol, now]
            ).rows

          case rows do
            [] ->
              {:ok, nil}

            [row] ->
              claim_row(store, tasks, protocol, owner, now, lease_ms, row)
          end
        end)
      end
    end)
  end

  def claim_task_protocol(_store, _namespace, _queue, _protocol, _owner, _now, _lease_ms) do
    {:error, Error.storage("claim arguments must be strings and integers")}
  end

  defp claim_row(store, tasks, protocol, owner, now, lease_ms, row) do
    with {:ok, task} <- task_from_row(row),
         :ok <- Persistence.validate_task_for_gate(task, store.gate),
         :ok <- check_claim_protocol(task, protocol) do
      with {:ok, expires} <- checked_expires(now, lease_ms) do
        token = owner <> ":" <> unique_token()

        sql!(
          Repo,
          "UPDATE #{tasks} SET lease_owner=$1,lease_token=$2,lease_expires_at=$3 WHERE namespace=$4 AND run_id=$5 AND occurrence_id=$6 AND attempt=$7 AND protocol=$8",
          [
            owner,
            token,
            expires,
            task.namespace,
            task.run_id,
            task.occurrence_id,
            task.attempt,
            protocol
          ]
        )

        {:ok, %Task{task | lease: %Lease{owner: owner, token: token, expires_at: expires}}}
      end
    end
  end

  defp check_claim_protocol(task, protocol) do
    if task.protocol == protocol do
      :ok
    else
      {:error, Error.storage("task protocol partition mismatch")}
    end
  end

  defp unique_token,
    do: "#{:erlang.system_time(:nanosecond)}-#{:erlang.unique_integer([:positive])}"

  defp checked_expires(now, lease_ms), do: Lease.checked_expiry(now, lease_ms)

  @doc """
  Replayed operation results carry the stored `jsonb`; a decoded `nil` is a
  stored JSON null, surfaced as the unambiguous `%FlowkitStore.JsonNull{}`
  marker (Rust parity: replay always returns `Some(Value)`).
  """
  def stored_result(nil), do: %FlowkitStore.JsonNull{}
  def stored_result(result), do: result

  ## list_running

  @impl true
  def list_running(store, namespace) when is_binary(namespace) do
    guard(fn ->
      filter =
        if native_gate?(store), do: "", else: " AND persistence_version=1"

      rows =
        sql!(
          Repo,
          "SELECT namespace, run_id FROM #{table(store, "runs")} WHERE namespace=$1 AND status='Running'#{filter}",
          [namespace]
        ).rows

      {:ok, Enum.map(rows, fn [ns, run_id] -> %RunKey{namespace: ns, run_id: run_id} end)}
    end)
  end

  def list_running(_store, _namespace),
    do: {:error, Error.storage("namespace must be a string")}

  ## replay_operation

  @impl true
  def replay_operation(store, %RunKey{} = key, operation_id, fingerprint)
      when is_binary(operation_id) and is_binary(fingerprint) do
    guard(fn ->
      rows =
        sql!(
          Repo,
          "SELECT fingerprint,result,snapshot FROM #{table(store, "operations")} WHERE namespace=$1 AND run_id=$2 AND operation_id=$3",
          [key.namespace, key.run_id, operation_id]
        ).rows

      case rows do
        [] ->
          {:ok, nil}

        [[^fingerprint, result, replayed_run]] ->
          replayed_run = RunWire.decode(replayed_run)

          with :ok <- Persistence.validate_run(replayed_run),
               :ok <- Persistence.validate_run_for_gate(replayed_run, store.gate) do
            {:ok, %CommitResult{run: replayed_run, replayed: true, result: stored_result(result)}}
          end

        [[_other | _]] ->
          {:error, Error.duplicate_operation()}
      end
    end)
  end

  def replay_operation(_store, _key, _operation_id, _fingerprint),
    do: {:error, Error.storage("replay arguments must be a RunKey and strings")}

  ## renew_task

  @impl true
  def renew_task(store, %Task{} = task, now, lease_ms)
      when is_integer(now) and is_integer(lease_ms) do
    guard(fn ->
      lease = task.lease

      if is_nil(lease) do
        {:error, Error.lease_lost()}
      else
        with :ok <- Persistence.validate_task_for_gate(task, store.gate),
             :ok <- bigint_guard(now),
             :ok <- bigint_guard(lease_ms) do
          # Renewals/heartbeats ride the bounded control pool so they still
          # progress while the data pool is saturated (E17).
          control = control_repo()

          with_retry(fn ->
            run_tx(control, fn ->
              do_renew(store, control, lease, task, now, lease_ms)
            end)
          end)
        end
      end
    end)
  end

  def renew_task(_store, _task, _now, _lease_ms),
    do: {:error, Error.storage("renew task must be a FlowkitStore.Task with integer times")}

  defp do_renew(store, control, lease, task, now, lease_ms) do
    runs = table(store, "runs")

    rows =
      sql!(
        control,
        "SELECT status FROM #{runs} WHERE namespace=$1 AND run_id=$2 FOR UPDATE",
        [task.namespace, task.run_id]
      ).rows

    case rows do
      [] ->
        {:error, Error.not_found()}

      [["Running"]] ->
        renew_task_row(store, control, lease, task, now, lease_ms)

      [[_other]] ->
        {:error, Error.lease_lost()}
    end
  end

  defp renew_task_row(store, control, lease, task, now, lease_ms) do
    tasks = table(store, "tasks")

    rows =
      sql!(
        control,
        "SELECT #{@task_column_list} FROM #{tasks} WHERE namespace=$1 AND run_id=$2 AND occurrence_id=$3 AND attempt=$4 AND protocol=$5 FOR UPDATE",
        [task.namespace, task.run_id, task.occurrence_id, task.attempt, task.protocol]
      ).rows

    case rows do
      [] ->
        {:error, Error.lease_lost()}

      [[_, _, _, _, _, _, _, _, _, _, owner, token, expires | _]] ->
        cond do
          owner != lease.owner or token != lease.token ->
            {:error, Error.lease_lost()}

          is_nil(expires) or expires <= now ->
            {:error, Error.lease_lost()}

          true ->
            with {:ok, new_expiry} <- Lease.next_expiry(expires, now, lease_ms) do
              changed =
                sql!(
                  control,
                  "UPDATE #{tasks} SET lease_owner=$1, lease_token=$2, lease_expires_at=$3 WHERE namespace=$4 AND run_id=$5 AND occurrence_id=$6 AND attempt=$7 AND protocol=$8 AND lease_owner=$9 AND lease_token=$10 AND lease_expires_at=$11",
                  [
                    lease.owner,
                    lease.token,
                    new_expiry,
                    task.namespace,
                    task.run_id,
                    task.occurrence_id,
                    task.attempt,
                    task.protocol,
                    owner,
                    token,
                    expires
                  ]
                ).num_rows

              if changed != 1 do
                {:error, Error.lease_lost()}
              else
                with {:ok, renewed} <- task_from_row(Enum.at(rows, 0)) do
                  {:ok,
                   %Task{
                     renewed
                     | lease: %Lease{
                         owner: lease.owner,
                         token: lease.token,
                         expires_at: new_expiry
                       }
                   }}
                end
              end
            end
        end
    end
  end

  ## recover_expired

  @impl true
  def recover_expired(store, now) when is_integer(now) do
    guard(fn ->
      with :ok <- bigint_guard(now) do
        filter = native_gate_filter(store.gate)
        tasks = table(store, "tasks")

        result =
          sql!(
            control_repo(),
            "UPDATE #{tasks} SET lease_owner=NULL,lease_token=NULL,lease_expires_at=NULL,attempt=attempt+1 WHERE lease_expires_at IS NOT NULL AND lease_expires_at <= $1 AND attempt < $2#{filter}",
            [now, @i32_max]
          )

        {:ok, result.num_rows}
      end
    end)
  end

  def recover_expired(_store, _now), do: {:error, Error.storage("now must be an integer")}

  ## cleanup

  @impl true
  def cleanup(store, now) when is_integer(now) do
    guard(fn ->
      with :ok <- bigint_guard(now) do
        result =
          sql!(
            control_repo(),
            "DELETE FROM #{table(store, "runs")} WHERE status IN ('Completed','Failed','Cancelled','Terminated') AND $1 - updated_at >= $2",
            [now, @terminal_retention_ms]
          )

        {:ok, result.num_rows}
      end
    end)
  end

  def cleanup(_store, _now), do: {:error, Error.storage("now must be an integer")}

  ## due_work

  @impl true
  def due_work(store, namespace, now) when is_binary(namespace) and is_integer(now) do
    guard(fn ->
      with :ok <- bigint_guard(now) do
        tasks = table(store, "tasks")
        runs = table(store, "runs")
        task_filter = native_gate_filter(store.gate, "t.protocol")
        run_filter = if native_gate?(store), do: "", else: " AND persistence_version=1"

        activity_rows =
          sql!(
            Repo,
            "SELECT t.namespace,t.run_id,t.occurrence_id,t.available_at FROM #{tasks} t WHERE t.namespace=$1 AND t.available_at <= $2 AND t.lease_expires_at IS NULL AND EXISTS (SELECT 1 FROM #{runs} r WHERE r.namespace=t.namespace AND r.run_id=t.run_id AND r.status='Running')#{task_filter} ORDER BY t.available_at",
            [namespace, now]
          ).rows

        activities =
          Enum.map(activity_rows, fn [ns, run_id, occurrence_id, available_at] ->
            %DueWork{
              namespace: ns,
              run_id: run_id,
              occurrence_id: occurrence_id,
              due_at: available_at,
              kind: "activity"
            }
          end)

        run_rows =
          sql!(Repo, "SELECT snapshot FROM #{runs} WHERE namespace=$1#{run_filter}", [namespace]).rows

        case Enum.reduce_while(run_rows, {:ok, []}, fn [snapshot], {:ok, acc} ->
               case snapshot |> RunWire.decode() |> wait_timer_work(now, store) do
                 {:ok, work} -> {:cont, {:ok, acc ++ work}}
                 {:error, error} -> {:halt, {:error, error}}
               end
             end) do
          {:ok, wait_timer} ->
            {:ok, Enum.sort(activities ++ wait_timer, &(&1.due_at <= &2.due_at))}

          {:error, error} ->
            {:error, error}
        end
      end
    end)
  end

  def due_work(_store, _namespace, _now),
    do: {:error, Error.storage("namespace and now must be strings and integers")}

  defp wait_timer_work(snapshot, now, store) do
    case Persistence.validate_run_for_gate(snapshot, store.gate) do
      :ok ->
        status = snapshot["status"]
        pin = snapshot["pin"]

        work =
          if status in ["Running", "Waiting"] do
            for {key, kind} <- [{"wait", "wait"}, {"timer", "timer"}],
                part = snapshot[key],
                is_map(part),
                due = part["deadline"],
                is_integer(due),
                due <= now do
              %DueWork{
                namespace: pin["namespace"],
                run_id: pin["run_id"],
                occurrence_id: part["occurrence_id"],
                due_at: due,
                kind: kind
              }
            end
          else
            []
          end

        {:ok, work}

      {:error, error} ->
        # Rust propagates reader errors from the wait/timer scan.
        {:error, error}
    end
  end

  ## rollback_to_legacy

  @impl true
  def rollback_to_legacy(store) do
    guard(fn ->
      schema_q = qi(store.schema)
      runs = table(store, "runs")
      tasks = table(store, "tasks")
      plans = table(store, "branch_plans")
      joins = table(store, "branch_joins")
      branch_tasks = table(store, "branch_tasks")

      # Schema maintenance rides the control pool (E17).
      control = control_repo()

      with_retry(fn ->
        run_tx(control, fn ->
          sql!(control, "SET LOCAL lock_timeout = '5s'", [])
          sql!(control, "SET LOCAL statement_timeout = '10s'", [])

          lock_targets =
            [runs, tasks] ++
              Enum.filter([plans, branch_tasks, joins], fn table ->
                case sql!(control, "SELECT to_regclass($1)::text", [table]).rows do
                  [[nil]] -> false
                  [[_present]] -> true
                end
              end)

          sql!(
            control,
            "LOCK TABLE #{Enum.join(lock_targets, ", ")} IN ACCESS EXCLUSIVE MODE",
            []
          )

          [[has_native_state]] =
            sql!(
              control,
              "SELECT EXISTS(SELECT 1 FROM #{runs} WHERE persistence_version<>1) OR EXISTS(SELECT 1 FROM #{tasks} WHERE protocol<>$1 OR input_version<>1 OR input_template IS NOT NULL) OR EXISTS(SELECT 1 FROM #{plans}) OR EXISTS(SELECT 1 FROM #{joins})",
              [@legacy_protocol]
            ).rows

          if has_native_state do
            {:error,
             Error.capability(
               "rollback-incompatible",
               "persistence",
               "Native v2 state exists; rollback would reinterpret persisted data."
             )}
          else
            drop_legacy_fences(control, schema_q, runs, tasks, plans, branch_tasks, joins)
            {:ok, :ok}
          end
        end)
      end)
    end)
  end

  defp drop_legacy_fences(control, schema_q, runs, tasks, plans, branch_tasks, joins) do
    statements = [
      "DROP TABLE IF EXISTS #{joins}",
      "DROP TABLE IF EXISTS #{branch_tasks}",
      "DROP TABLE IF EXISTS #{plans}",
      "DROP INDEX IF EXISTS #{schema_q}.tasks_protocol_due_idx",
      "ALTER TABLE #{runs} DROP COLUMN IF EXISTS persistence_version",
      "ALTER TABLE #{tasks} DROP COLUMN IF EXISTS protocol",
      "ALTER TABLE #{tasks} DROP COLUMN IF EXISTS input_version",
      "ALTER TABLE #{tasks} DROP COLUMN IF EXISTS input_template",
      "DELETE FROM #{schema_q}.schema_migrations WHERE version=2"
    ]

    Enum.each(statements, &sql!(control, &1, []))
  end

  ## Branch fan-out and join (E8, Rust `persist_branch_plan` / `record_branch_join`)

  @impl true
  def persist_branch_plan(store, %BranchPlan{} = plan) do
    guard(fn ->
      with :ok <- Branch.validate_plan(plan),
           :ok <- branch_writer_gate(store.gate, "persistence.branch_plan"),
           :ok <- u64_guard(plan.scope.entry_epoch, "branch entry epoch"),
           :ok <- u64_guard(plan.revision, "branch plan revision") do
        runs = table(store, "runs")
        plans = table(store, "branch_plans")

        with_retry(fn ->
          run_tx(Repo, fn ->
            run_exists? =
              exists(runs, "namespace=$1 AND run_id=$2", [plan.scope.namespace, plan.scope.run_id])

            duplicate? =
              exists(
                plans,
                """
                namespace=$5 AND run_id=$6 AND ((revision=$1 AND entry_epoch=$2 AND step=$3 AND phase=$4)
                OR (join_key=$7 AND entry_epoch=$2 AND step=$3 AND phase=$4))
                """,
                [
                  plan.revision,
                  plan.scope.entry_epoch,
                  plan.scope.step,
                  plan.scope.phase,
                  plan.scope.namespace,
                  plan.scope.run_id,
                  plan.join_key
                ]
              )

            with :ok <- ensure(run_exists?, Error.not_found()),
                 :ok <- ensure(not duplicate?, Error.duplicate_operation()) do
              insert_branch_plan(store, plan)
            end
          end)
        end)
      end
    end)
  end

  def persist_branch_plan(_store, _plan),
    do: {:error, Error.storage("branch plan must be a FlowkitStore.BranchPlan")}

  @impl true
  def read_branch_plan(store, %BranchScope{} = scope, revision) when is_integer(revision) do
    guard(fn ->
      with :ok <- Branch.validate_scope(scope),
           :ok <- branch_reader_gate(store.gate, "persistence.branch_plan"),
           :ok <- u64_guard(revision, "branch plan revision") do
        rows =
          sql!(
            Repo,
            "SELECT plan FROM #{table(store, "branch_plans")} WHERE namespace=$1 AND run_id=$2 AND entry_epoch=$3 AND step=$4 AND phase=$5 AND revision=$6",
            [scope.namespace, scope.run_id, scope.entry_epoch, scope.step, scope.phase, revision]
          ).rows

        case rows do
          [] ->
            {:ok, nil}

          [[stored]] ->
            with {:ok, plan} <- Branch.plan_from_map(stored),
                 :ok <- branch_plan_identity_check(plan, scope, revision) do
              {:ok, plan}
            end
        end
      end
    end)
  end

  def read_branch_plan(_store, _scope, _revision),
    do: {:error, Error.storage("branch plan read needs a scope and integer revision")}

  @impl true
  def record_branch_join(store, %BranchJoin{} = join) do
    guard(fn ->
      with :ok <- Branch.validate_join(join),
           :ok <- branch_writer_gate(store.gate, "persistence.branch_join"),
           :ok <- u64_guard(join.scope.entry_epoch, "branch entry epoch"),
           :ok <- u64_guard(join.plan_revision, "branch plan revision"),
           :ok <- u64_guard(join.revision, "branch join revision") do
        plans = table(store, "branch_plans")
        joins = table(store, "branch_joins")

        with_retry(fn ->
          run_tx(Repo, fn ->
            plan_exists? =
              exists(
                plans,
                "namespace=$1 AND run_id=$2 AND entry_epoch=$3 AND step=$4 AND phase=$5 AND revision=$6 AND join_key=$7",
                [
                  join.scope.namespace,
                  join.scope.run_id,
                  join.scope.entry_epoch,
                  join.scope.step,
                  join.scope.phase,
                  join.plan_revision,
                  join.join_key
                ]
              )

            duplicate? =
              exists(
                joins,
                "namespace=$1 AND run_id=$2 AND entry_epoch=$3 AND step=$4 AND phase=$5 AND join_key=$6",
                [
                  join.scope.namespace,
                  join.scope.run_id,
                  join.scope.entry_epoch,
                  join.scope.step,
                  join.scope.phase,
                  join.join_key
                ]
              )

            with :ok <- ensure(plan_exists?, Error.not_found()),
                 :ok <- ensure(not duplicate?, Error.duplicate_operation()) do
              insert_branch_join(store, join)
            end
          end)
        end)
      end
    end)
  end

  def record_branch_join(_store, _join),
    do: {:error, Error.storage("branch join must be a FlowkitStore.BranchJoin")}

  @impl true
  def read_branch_join(store, %BranchScope{} = scope, join_key) when is_binary(join_key) do
    guard(fn ->
      with :ok <- Branch.validate_scope(scope),
           :ok <- branch_reader_gate(store.gate, "persistence.branch_join") do
        rows =
          sql!(
            Repo,
            "SELECT plan_revision,revision,outcome FROM #{table(store, "branch_joins")} WHERE namespace=$1 AND run_id=$2 AND entry_epoch=$3 AND step=$4 AND phase=$5 AND join_key=$6",
            [scope.namespace, scope.run_id, scope.entry_epoch, scope.step, scope.phase, join_key]
          ).rows

        case rows do
          [] ->
            {:ok, nil}

          [[plan_revision, revision, outcome]] ->
            join = %BranchJoin{
              scope: scope,
              join_key: join_key,
              plan_revision: plan_revision,
              revision: revision,
              outcome: outcome
            }

            with :ok <- Branch.validate_join(join) do
              {:ok, join}
            end
        end
      end
    end)
  end

  def read_branch_join(_store, _scope, _join_key),
    do: {:error, Error.storage("branch join read needs a scope and join key")}

  @impl true
  def claim_branch(store, %BranchScope{} = scope, plan_revision, owner, now, lease_ms, limit)
      when is_binary(owner) and is_integer(now) and is_integer(lease_ms) and is_integer(limit) and
             limit >= 1 do
    guard(fn ->
      with :ok <- Branch.validate_scope(scope),
           :ok <- branch_reader_gate(store.gate, "persistence.branch_plan"),
           :ok <- bigint_guard(now),
           :ok <- bigint_guard(lease_ms),
           :ok <- u64_guard(plan_revision, "branch plan revision"),
           {:ok, _} <- recover_expired(store, now) do
        with_retry(fn ->
          run_tx(Repo, fn ->
            claim_branch_tx(store, scope, plan_revision, owner, now, lease_ms, limit)
          end)
        end)
      end
    end)
  end

  def claim_branch(_store, _scope, _revision, _owner, _now, _lease_ms, _limit),
    do: {:error, Error.storage("claim_branch arguments must be strings and integers")}

  # One transaction per claim: the plan row is locked FOR UPDATE, which
  # serializes every claimer of this plan, so counting in-flight branches and
  # claiming the next one is atomic across hosts and processes (the count
  # always observes every lease committed by an earlier claimer).
  defp claim_branch_tx(store, scope, plan_revision, owner, now, lease_ms, limit) do
    plans = table(store, "branch_plans")
    tasks = table(store, "tasks")

    rows =
      sql!(
        Repo,
        "SELECT plan FROM #{plans} WHERE namespace=$1 AND run_id=$2 AND entry_epoch=$3 AND step=$4 AND phase=$5 AND revision=$6 FOR UPDATE",
        [scope.namespace, scope.run_id, scope.entry_epoch, scope.step, scope.phase, plan_revision]
      ).rows

    case rows do
      [] ->
        {:error, Error.not_found()}

      [[stored]] ->
        with {:ok, plan} <- Branch.plan_from_map(stored),
             :ok <- branch_plan_identity_check(plan, scope, plan_revision) do
          branch_ids = Enum.map(plan.tasks, & &1.branch_id)

          in_flight =
            if branch_ids == [] do
              0
            else
              sql!(
                Repo,
                "SELECT count(DISTINCT occurrence_id) FROM #{tasks} WHERE namespace=$1 AND run_id=$2 AND occurrence_id = ANY($3) AND lease_expires_at IS NOT NULL",
                [scope.namespace, scope.run_id, branch_ids]
              ).rows
              |> List.first()
              |> List.first()
            end

          run_running? =
            exists(
              "#{table(store, "runs")} r",
              "r.namespace=$1 AND r.run_id=$2 AND r.status='Running'",
              [scope.namespace, scope.run_id]
            )

          cond do
            not run_running? ->
              {:ok, nil}

            in_flight >= limit ->
              {:ok, nil}

            true ->
              claim_next_branch(store, plan, owner, now, lease_ms)
          end
        end
    end
  end

  defp claim_next_branch(store, plan, owner, now, lease_ms) do
    tasks = table(store, "tasks")

    claimed =
      Enum.find_value(plan.tasks, fn task ->
        rows =
          sql!(
            Repo,
            "SELECT #{@task_column_list} FROM #{tasks} WHERE namespace=$1 AND run_id=$2 AND occurrence_id=$3 AND lease_expires_at IS NULL AND available_at <= $4 ORDER BY attempt DESC LIMIT 1 FOR UPDATE",
            [plan.scope.namespace, plan.scope.run_id, task.branch_id, now]
          ).rows

        case rows do
          [] -> nil
          [row] -> row
        end
      end)

    case claimed do
      nil -> {:ok, nil}
      row -> claim_branch_row(store, owner, now, lease_ms, row)
    end
  end

  defp claim_branch_row(store, owner, now, lease_ms, row) do
    with {:ok, task} <- task_from_row(row),
         {:ok, expires} <- Lease.checked_expiry(now, lease_ms) do
      token = owner <> ":" <> unique_token()

      sql!(
        Repo,
        "UPDATE #{table(store, "tasks")} SET lease_owner=$1,lease_token=$2,lease_expires_at=$3 WHERE namespace=$4 AND run_id=$5 AND occurrence_id=$6 AND attempt=$7 AND protocol=$8",
        [
          owner,
          token,
          expires,
          task.namespace,
          task.run_id,
          task.occurrence_id,
          task.attempt,
          task.protocol
        ]
      )

      {:ok, %Task{task | lease: %Lease{owner: owner, token: token, expires_at: expires}}}
    end
  end

  defp insert_branch_plan(store, plan) do
    plans = table(store, "branch_plans")

    sql!(
      Repo,
      "INSERT INTO #{plans} (namespace,run_id,entry_epoch,step,phase,revision,join_key,plan,created_at) VALUES ($1,$2,$3,$4,$5,$6,$7,$8::jsonb,0)",
      [
        plan.scope.namespace,
        plan.scope.run_id,
        plan.scope.entry_epoch,
        plan.scope.step,
        plan.scope.phase,
        plan.revision,
        plan.join_key,
        Branch.plan_to_map(plan)
      ]
    )

    branch_tasks = table(store, "branch_tasks")

    Enum.reduce_while(plan.tasks, :ok, fn task, :ok ->
      case branch_position(task.position) do
        {:ok, position} ->
          sql!(
            Repo,
            "INSERT INTO #{branch_tasks} (namespace,run_id,entry_epoch,step,phase,revision,branch_id,task_id,position,external_effect_key,queue) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11)",
            [
              plan.scope.namespace,
              plan.scope.run_id,
              plan.scope.entry_epoch,
              plan.scope.step,
              plan.scope.phase,
              plan.revision,
              task.branch_id,
              task.task_id,
              position,
              task.external_effect_key,
              task.queue
            ]
          )

          {:cont, :ok}

        {:error, error} ->
          {:halt, {:error, error}}
      end
    end)
  end

  defp insert_branch_join(store, join) do
    joins = table(store, "branch_joins")

    sql!(
      Repo,
      "INSERT INTO #{joins} (namespace,run_id,entry_epoch,step,phase,join_key,plan_revision,revision,outcome,created_at) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9::jsonb,0)",
      [
        join.scope.namespace,
        join.scope.run_id,
        join.scope.entry_epoch,
        join.scope.step,
        join.scope.phase,
        join.join_key,
        join.plan_revision,
        join.revision,
        join.outcome
      ]
    )
  end

  defp branch_position(position)
       when is_integer(position) and position >= 0 and position <= @i32_max,
       do: {:ok, position}

  defp branch_position(_), do: {:error, Error.storage("branch position overflow")}

  defp branch_writer_gate(:native_v2, _path), do: :ok

  defp branch_writer_gate(_gate, path),
    do:
      {:error,
       Error.capability("writer-gate", path, "Branch writes require an enabled writer gate.")}

  defp branch_reader_gate(:native_v2, _path), do: :ok

  defp branch_reader_gate(_gate, path),
    do:
      {:error,
       Error.capability(
         "persistence-reader",
         path,
         "Legacy reader cannot interpret branch state."
       )}

  defp branch_plan_identity_check(%BranchPlan{} = plan, scope, revision) do
    if plan.scope == scope and plan.revision == revision do
      :ok
    else
      {:error, Error.storage("branch plan scope mismatch")}
    end
  end

  defp u64_guard(value, _label) when is_integer(value) and value >= 0 and value <= @i64_max,
    do: :ok

  defp u64_guard(_, label), do: {:error, Error.storage("#{label} exceeds PostgreSQL BIGINT")}

  defp ensure(true, _error), do: :ok
  defp ensure(false, error), do: {:error, error}

  defp exists(qualified, predicate, args) do
    sql!(Repo, "SELECT EXISTS(SELECT 1 FROM #{qualified} WHERE #{predicate})", args).rows
    |> List.first()
    |> List.first()
  end

  ## Shared plumbing

  defp validate_add_tasks(tasks, gate) do
    Enum.reduce_while(tasks, :ok, fn task, :ok ->
      case validate_task_row(task, gate) do
        :ok -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp validate_task_row(task, gate) do
    with :ok <- Persistence.validate_task(task),
         :ok <- Persistence.validate_task_for_write_gate(task, gate),
         :ok <- bigint_guard(task.available_at) do
      attempt_guard(task.attempt)
    end
  end

  defp attempt_guard(attempt) when is_integer(attempt) and attempt >= 0 and attempt <= @i32_max,
    do: :ok

  defp attempt_guard(_), do: {:error, Error.storage("attempt exceeds PostgreSQL INTEGER")}

  defp validate_completing_gate(nil, _gate), do: :ok
  defp validate_completing_gate(task, gate), do: Persistence.validate_task_for_gate(task, gate)

  # Branch plan/join payloads ride in the run commit transaction: native v2
  # only, validated before the transaction opens.
  defp validate_branch_payloads(%CommitRequest{branch_plan: nil, branch_join: nil}, _gate),
    do: :ok

  defp validate_branch_payloads(%CommitRequest{branch_join: nil} = request, gate) do
    with :ok <- branch_writer_gate(gate, "persistence.branch_plan") do
      Branch.validate_plan(request.branch_plan)
    end
  end

  defp validate_branch_payloads(%CommitRequest{branch_plan: nil} = request, gate) do
    with :ok <- branch_writer_gate(gate, "persistence.branch_join") do
      Branch.validate_join(request.branch_join)
    end
  end

  defp validate_branch_payloads(_request, _gate),
    do: {:error, Error.storage("a commit carries either a branch plan or a branch join")}

  defp validate_cross_run(request, completing) do
    pin = request.run["pin"]

    cross? =
      request.run_id != pin["run_id"] or
        Enum.any?(request.add_tasks, fn task ->
          task.namespace != pin["namespace"] or task.run_id != pin["run_id"]
        end) or
        (completing != nil and
           (completing.namespace != pin["namespace"] or completing.run_id != pin["run_id"]))

    if cross?, do: {:error, Error.cross_run_enqueue()}, else: :ok
  end

  defp validate_task_identity(task, run) do
    if task.namespace == run["pin"]["namespace"] and task.run_id == run["pin"]["run_id"] do
      :ok
    else
      {:error, Error.cross_run_enqueue()}
    end
  end

  defp bigint_guard(value) when is_integer(value) and value >= -@i64_max and value <= @i64_max,
    do: :ok

  defp bigint_guard(_),
    do: {:error, Error.storage("timestamp or counter exceeds PostgreSQL BIGINT")}

  defp task_from_row(row) do
    [
      namespace,
      run_id,
      occurrence_id,
      attempt,
      stored_queue,
      external_activity_id,
      handler,
      registry_version,
      input,
      available_at,
      _owner,
      _token,
      _expires,
      protocol,
      input_version,
      input_template
    ] =
      row

    case FlowkitStore.logical_queue_name(protocol, stored_queue) do
      {:ok, queue} ->
        with :ok <- unsigned_guard(available_at) do
          {:ok,
           %Task{
             namespace: namespace,
             run_id: run_id,
             occurrence_id: occurrence_id,
             attempt: attempt,
             queue: queue,
             external_activity_id: external_activity_id,
             handler: handler,
             registry_version: registry_version,
             input: input,
             available_at: available_at,
             lease: nil,
             protocol: protocol,
             input_version: input_version,
             input_template: input_template
           }}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp unsigned_guard(value) when is_integer(value) and value >= 0, do: :ok
  defp unsigned_guard(_), do: {:error, Error.storage("negative PostgreSQL BIGINT")}

  defp native_gate_filter(:native_v2), do: ""
  defp native_gate_filter(_), do: " AND protocol='#{@legacy_protocol}'"

  defp native_gate_filter(:native_v2, _column), do: ""
  defp native_gate_filter(_gate, column), do: " AND #{column}='#{@legacy_protocol}'"

  defp native_gate?(store), do: store.gate == :native_v2

  defp table(store, name), do: qi(store.schema) <> "." <> qi(name)

  defp qi(value), do: "\"" <> String.replace(value, "\"", "\"\"") <> "\""

  # Errors raised by Postgrex/DBConnection inside a transaction roll the
  # transaction back and surface here; business rejections are returned as
  # {:error, %Error{}} so `Repo.transaction` rolls back cleanly. Driver
  # messages are redacted so connection URLs never leak credentials.

  defp sql!(conn_or_repo, statement, args) do
    Ecto.Adapters.SQL.query!(conn_or_repo, statement, args)
  end

  defp run_tx(repo, fun) do
    # `Repo.transact/1` rolls back when the callback returns {:error, reason}
    # (Ecto 3.15's `Repo.transaction/1` wraps the result and always commits).
    case repo.transact(fn ->
           sql!(repo, "SET LOCAL lock_timeout = '250ms'", [])
           sql!(repo, "SET LOCAL statement_timeout = '5s'", [])
           fun.()
         end) do
      {:ok, value} -> {:ok, value}
      {:error, %Error{} = error} -> {:error, error}
    end
  end

  # The control pool serves renew_task, recover_expired, cleanup and rollback
  # so bounded control work progresses while the data pool is saturated (E17).
  # Routing follows configuration: hosts that do not configure
  # `FlowkitStore.ControlRepo` keep the original single-pool behavior.
  defp control_repo do
    if control_pool_enabled?(), do: FlowkitStore.ControlRepo, else: FlowkitStore.Repo
  end

  @doc false
  def control_pool? do
    Application.get_env(:flowkit_store, FlowkitStore.ControlRepo) != nil
  end

  defp control_pool_enabled?, do: control_pool?()

  defp with_retry(fun), do: retry(fun, 0)

  defp retry(fun, attempt) when attempt < @max_contention_retries do
    case fun.() do
      {:error, %Error{kind: :contention}} ->
        Process.sleep((attempt + 1) * 5)
        retry(fun, attempt + 1)

      result ->
        result
    end
  end

  defp retry(_fun, @max_contention_retries), do: {:error, Error.contention()}

  defp guard(fun) do
    try do
      fun.()
    rescue
      e in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, map_db(e)}
    end
  end

  defp map_db(%Postgrex.Error{} = error) do
    case error.postgres do
      %{pg_code: pg} when pg in ["55P03", "57014", "40P01"] ->
        Error.contention()

      %{code: code} when code in [:lock_not_available, :query_canceled, :deadlock_detected] ->
        Error.contention()

      %{message: message} when is_binary(message) ->
        Error.storage(FlowkitStore.Transport.redact_url(message))

      _ ->
        Error.storage(FlowkitStore.Transport.redact_url(Exception.message(error)))
    end
  end

  defp map_db(%DBConnection.ConnectionError{}), do: Error.contention()
end
