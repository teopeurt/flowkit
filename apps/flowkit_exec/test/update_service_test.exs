defmodule FlowkitExec.UpdateServiceTest do
  @moduledoc """
  The private human Update RPC regression: authenticated single-owner scope,
  explicit `owner` pending role, exact expected-revision CAS, durable
  idempotent replay returning the current snapshot, typed fail-closed
  rejections, cancellation fencing and competing replies.

  Tests drive the generated service dispatch through `Service.server/1` and
  assert persisted transitions, receipts and snapshots — never the transport
  response alone.
  """

  use ExUnit.Case, async: false

  alias FlowkitExec.{DeepkodeHandlers, Recovery, Registry, Runtime, Service}
  alias FlowkitExec.Service.Handler
  alias FlowkitStore.Repo

  @namespace "update-svc"
  @project "project-owner"
  @card "card-owner"
  @token "private-activity-token-update-test"
  @regulated_reason "update authorization must not appear in persisted state"

  setup do
    schema = "flowkit_update_svc_" <> Integer.to_string(System.unique_integer([:positive]))
    assert {:ok, store} = FlowkitStore.connect(repo_url(), schema, gate: :native_v2)
    on_exit(fn -> FlowkitStore.drop_schema(schema) end)

    socket_path =
      Path.join(System.tmp_dir!(), "fu#{System.unique_integer([:positive])}.sock")

    on_exit(fn -> File.rm(socket_path) end)

    {:ok, store: store, schema: schema, socket_path: socket_path}
  end

  test "Update dispatch transitions an owner wait, records the owner actor and never persists the token",
       %{store: store, schema: schema, socket_path: socket_path} do
    stack = start_stack!(store, socket_path, @token)
    on_exit(fn -> stop_stack(stack) end)

    started = start_owner_run!(stack, "owner-deny")
    assert started["status"] == "Waiting"
    assert started["stage"] == "awaiting_human"
    assert started["projections"]["kernelState"]["phase"] == "human"
    assert started["projections"]["kernelState"]["state"]["pendingRole"] == "owner"

    :ets.delete_all_objects(stack.factory_calls)

    request =
      update_request("owner-deny", "op-deny", Integer.to_string(started["revision"]), "deny")

    response = apply(stack.server, :update, [request, stack.stream])
    completed = decode(response.run_json)

    assert completed["status"] == "Completed"
    assert completed["stage"] == "denied"

    persisted = read_run(store, @namespace, "owner-deny")
    assert persisted["status"] == "Completed"
    assert persisted["stage"] == "denied"

    assert [transition] = transitions(persisted)
    assert transition["operationId"] == "op-deny"
    assert transition["origin"] == "human"
    assert transition["command"] == %{"action" => "deny", "actorId" => "owner"}
    assert transition["transition"]["action"] == "deny"
    assert transition["transition"]["nextStage"] == "denied"

    factory_calls = :ets.tab2list(stack.factory_calls)
    assert factory_calls != [], "Update must use the per-run runtime_factory"
    {_ref, context} = hd(factory_calls)
    assert context.namespace == @namespace
    assert context.run_id == "owner-deny"
    assert context.subject["projectId"] == @project
    assert context.subject["cardId"] == @card

    receipt_rows =
      rows(
        schema,
        "SELECT operation_id, fingerprint, result::text, snapshot::text FROM #{tbl(schema, "operations")} WHERE namespace=$1 AND run_id=$2 AND operation_id=$3",
        [@namespace, "owner-deny", "kernel-human-update:op-deny"]
      )

    assert [[operation_id, fingerprint, result, snapshot]] = receipt_rows
    assert operation_id == "kernel-human-update:op-deny"
    assert result =~ "accepted"
    refute String.contains?(fingerprint, @token), @regulated_reason
    refute String.contains?(snapshot, @token), @regulated_reason
    refute String.contains?(response.run_json, @token), @regulated_reason

    run_rows =
      rows(
        schema,
        "SELECT snapshot::text FROM #{tbl(schema, "runs")} WHERE namespace=$1 AND run_id=$2",
        [@namespace, "owner-deny"]
      )

    assert [[run_snapshot]] = run_rows
    refute String.contains?(run_snapshot, @token), @regulated_reason
  end

  test "replay returns the current snapshot without re-executing; changed content conflicts",
       %{store: store, schema: schema, socket_path: socket_path} do
    stack = start_stack!(store, socket_path, @token)
    on_exit(fn -> stop_stack(stack) end)

    started = start_owner_run!(stack, "owner-replay")
    original_revision = Integer.to_string(started["revision"])

    approve = update_request("owner-replay", "op-approve", original_revision, "approve")
    first = decode(apply(stack.server, :update, [approve, stack.stream]).run_json)
    assert first["status"] == "Waiting"
    assert first["stage"] == "review"

    finish =
      update_request("owner-replay", "op-finish", Integer.to_string(first["revision"]), "finish")

    completed = decode(apply(stack.server, :update, [finish, stack.stream]).run_json)
    assert completed["status"] == "Completed"
    assert completed["stage"] == "done"
    assert length(transitions(completed)) == 2

    # Restart the executor service: the replay ledger is durable in PostgreSQL.
    stop_stack(stack)
    restarted = start_stack!(store, socket_path, @token)
    on_exit(fn -> stop_stack(restarted) end)

    replayed =
      decode(apply(restarted.server, :update, [approve, restarted.stream]).run_json)

    current = read_run(store, @namespace, "owner-replay")
    assert replayed == current, "replay returns the current snapshot, not the old outcome"
    assert replayed["status"] == "Completed"
    assert replayed["stage"] == "done"
    assert replayed["revision"] == completed["revision"]
    assert length(transitions(replayed)) == 2, "replay must not apply the command again"

    assert rows(
             schema,
             "SELECT count(*) FROM #{tbl(schema, "operations")} WHERE namespace=$1 AND run_id=$2 AND operation_id=$3",
             [@namespace, "owner-replay", "kernel-human-update:op-approve"]
           ) == [[1]]

    changed_action =
      update_request("owner-replay", "op-approve", original_revision, "deny")

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(restarted.server, :update, [changed_action, restarted.stream])
      end

    assert error.status == GRPC.Status.aborted()
    assert read_run(store, @namespace, "owner-replay") == current

    changed_revision =
      update_request(
        "owner-replay",
        "op-approve",
        Integer.to_string(first["revision"]),
        "approve"
      )

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(restarted.server, :update, [changed_revision, restarted.stream])
      end

    assert error.status == GRPC.Status.aborted()
    assert read_run(store, @namespace, "owner-replay") == current
  end

  test "stale expected revision and malformed revision strings are rejected typed",
       %{store: store, schema: schema, socket_path: socket_path} do
    stack = start_stack!(store, socket_path, @token)
    on_exit(fn -> stop_stack(stack) end)

    started = start_owner_run!(stack, "owner-stale")
    stale_revision = Integer.to_string(started["revision"])

    approve = update_request("owner-stale", "op-stale-first", stale_revision, "approve")
    current = decode(apply(stack.server, :update, [approve, stack.stream]).run_json)
    assert current["status"] == "Waiting"
    assert current["stage"] == "review"

    stale =
      update_request(
        "owner-stale",
        "op-stale-second",
        stale_revision,
        "finish"
      )

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(stack.server, :update, [stale, stack.stream])
      end

    assert error.status == GRPC.Status.aborted()
    assert read_run(store, @namespace, "owner-stale") == current
    assert length(transitions(current)) == 1

    assert [[0]] =
             rows(
               schema,
               "SELECT count(*) FROM #{tbl(schema, "operations")} WHERE namespace=$1 AND run_id=$2 AND operation_id=$3",
               [@namespace, "owner-stale", "kernel-human-update:op-stale-second"]
             )

    for {index, malformed} <- Enum.with_index(["", "01", "-1", "1.0", " 1", "1 ", "abc"]) do
      request =
        update_request(
          "owner-stale",
          "op-malformed-#{index}",
          malformed,
          "finish"
        )

      error =
        assert_raise GRPC.RPCError, fn ->
          apply(stack.server, :update, [request, stack.stream])
        end

      assert error.status == GRPC.Status.invalid_argument()
    end

    assert read_run(store, @namespace, "owner-stale") == current
  end

  test "authorization is verified before run disclosure and unconfigured service rejects updates",
       %{store: store, socket_path: socket_path} do
    stack = start_stack!(store, socket_path, @token)
    on_exit(fn -> stop_stack(stack) end)

    started = start_owner_run!(stack, "owner-auth")
    original = read_run(store, @namespace, "owner-auth")

    wrong_token =
      update_request(
        "owner-auth",
        "op-auth-wrong",
        Integer.to_string(started["revision"]),
        "deny",
        authorization: "wrong-token"
      )

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(stack.server, :update, [wrong_token, stack.stream])
      end

    assert error.status == GRPC.Status.unauthenticated()

    unknown_run =
      update_request("missing-run", "op-auth-unknown", "0", "deny", authorization: "wrong-token")

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(stack.server, :update, [unknown_run, stack.stream])
      end

    assert error.status == GRPC.Status.unauthenticated(),
           "authorization fails before the unknown run is disclosed"

    missing_auth =
      update_request(
        "owner-auth",
        "op-auth-missing",
        Integer.to_string(started["revision"]),
        "deny",
        authorization: ""
      )

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(stack.server, :update, [missing_auth, stack.stream])
      end

    assert error.status == GRPC.Status.unauthenticated()
    assert read_run(store, @namespace, "owner-auth") == original

    unconfigured_socket =
      Path.join(System.tmp_dir!(), "fv#{System.unique_integer([:positive])}.sock")

    on_exit(fn -> File.rm(unconfigured_socket) end)

    unconfigured = start_stack!(store, unconfigured_socket, nil)
    on_exit(fn -> stop_stack(unconfigured) end)

    started_unconfigured = start_owner_run!(unconfigured, "owner-unconfigured")

    request =
      update_request(
        "owner-unconfigured",
        "op-unconfigured",
        Integer.to_string(started_unconfigured["revision"]),
        "deny"
      )

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(unconfigured.server, :update, [request, unconfigured.stream])
      end

    assert error.status == GRPC.Status.failed_precondition()
    assert read_run(store, @namespace, "owner-unconfigured") == started_unconfigured
  end

  test "invalid role, wrong project, card or organization and illegal actions reject without state change",
       %{store: store, schema: schema, socket_path: socket_path} do
    stack = start_stack!(store, socket_path, @token)
    on_exit(fn -> stop_stack(stack) end)

    wrong_role_run =
      start_owner_run!(stack, "owner-role", definition: owner_definition("approver"))

    wrong_role =
      update_request(
        "owner-role",
        "op-role",
        Integer.to_string(wrong_role_run["revision"]),
        "deny"
      )

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(stack.server, :update, [wrong_role, stack.stream])
      end

    assert error.status == GRPC.Status.failed_precondition()
    assert read_run(store, @namespace, "owner-role") == wrong_role_run

    run = start_owner_run!(stack, "owner-scope")
    original = read_run(store, @namespace, "owner-scope")

    wrong_project =
      update_request(
        "owner-scope",
        "op-scope-project",
        Integer.to_string(run["revision"]),
        "deny",
        project_id: "other-project"
      )

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(stack.server, :update, [wrong_project, stack.stream])
      end

    assert error.status == GRPC.Status.permission_denied()
    assert read_run(store, @namespace, "owner-scope") == original

    wrong_card =
      update_request("owner-scope", "op-scope-card", Integer.to_string(run["revision"]), "deny",
        card_id: "other-card"
      )

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(stack.server, :update, [wrong_card, stack.stream])
      end

    assert error.status == GRPC.Status.permission_denied()
    assert read_run(store, @namespace, "owner-scope") == original

    wrong_org_subject =
      owner_subject(@project, @card) |> Map.put("organizationId", "other-project")

    wrong_org_run =
      start_owner_run!(stack, "owner-wrong-org", subject: wrong_org_subject)

    wrong_org =
      update_request(
        "owner-wrong-org",
        "op-scope-org",
        Integer.to_string(wrong_org_run["revision"]),
        "deny"
      )

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(stack.server, :update, [wrong_org, stack.stream])
      end

    assert error.status == GRPC.Status.permission_denied()
    assert read_run(store, @namespace, "owner-wrong-org") == wrong_org_run

    missing_org_subject =
      owner_subject(@project, @card) |> Map.delete("organizationId")

    missing_org_run =
      start_owner_run!(stack, "owner-missing-org", subject: missing_org_subject)

    missing_org =
      update_request(
        "owner-missing-org",
        "op-scope-missing-org",
        Integer.to_string(missing_org_run["revision"]),
        "deny"
      )

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(stack.server, :update, [missing_org, stack.stream])
      end

    assert error.status == GRPC.Status.permission_denied()
    assert read_run(store, @namespace, "owner-missing-org") == missing_org_run

    illegal_action =
      update_request("owner-scope", "op-illegal", Integer.to_string(run["revision"]), "bogus")

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(stack.server, :update, [illegal_action, stack.stream])
      end

    assert error.status == GRPC.Status.invalid_argument()
    assert read_run(store, @namespace, "owner-scope") == original

    system_kind_definition =
      owner_definition()
      |> put_in(["stages", "awaiting_human", "actions", "systemize"], %{
        "to" => "denied",
        "kind" => "system"
      })

    system_run =
      start_owner_run!(stack, "owner-system-action", definition: system_kind_definition)

    system_action =
      update_request(
        "owner-system-action",
        "op-system-action",
        Integer.to_string(system_run["revision"]),
        "systemize"
      )

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(stack.server, :update, [system_action, stack.stream])
      end

    assert error.status == GRPC.Status.invalid_argument()
    assert read_run(store, @namespace, "owner-system-action") == system_run

    assert rows(
             schema,
             "SELECT count(*) FROM #{tbl(schema, "operations")} WHERE operation_id LIKE 'kernel-human-update:%'"
           ) == [[0]]

    assert rows(
             schema,
             "SELECT count(*) FROM #{tbl(schema, "runs")} WHERE namespace=$1 AND run_id LIKE 'owner-%' AND status='Completed'",
             [@namespace]
           ) == [[0]]
  end

  test "cancellation fences a waiting owner run against updates", %{
    store: store,
    schema: schema,
    socket_path: socket_path
  } do
    stack = start_stack!(store, socket_path, @token)
    on_exit(fn -> stop_stack(stack) end)

    started = start_owner_run!(stack, "owner-cancel")

    cancelled =
      Handler.cancel(stack.stream, %FlowkitExecutor.CancelRequest{
        namespace: @namespace,
        run_id: "owner-cancel"
      })

    cancelled_run = decode(cancelled.run_json)
    assert cancelled_run["status"] == "Cancelled"
    assert cancelled_run["stage"] == "awaiting_human"
    assert transitions(cancelled_run) == []

    request =
      update_request(
        "owner-cancel",
        "op-after-cancel",
        Integer.to_string(cancelled_run["revision"]),
        "deny"
      )

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(stack.server, :update, [request, stack.stream])
      end

    assert error.status == GRPC.Status.failed_precondition()
    assert read_run(store, @namespace, "owner-cancel") == cancelled_run

    stale_with_old_revision =
      update_request(
        "owner-cancel",
        "op-cancel-old",
        Integer.to_string(started["revision"]),
        "deny"
      )

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(stack.server, :update, [stale_with_old_revision, stack.stream])
      end

    assert error.status == GRPC.Status.aborted()
    assert read_run(store, @namespace, "owner-cancel") == cancelled_run

    assert rows(
             schema,
             "SELECT count(*) FROM #{tbl(schema, "operations")} WHERE namespace=$1 AND run_id=$2 AND operation_id LIKE 'kernel-human-update:%'",
             [@namespace, "owner-cancel"]
           ) == [[0]]
  end

  test "competing replies have one winner and one CAS conflict, with one persisted transition",
       %{store: store, schema: schema, socket_path: socket_path} do
    stack = start_stack!(store, socket_path, @token)
    on_exit(fn -> stop_stack(stack) end)

    started = start_owner_run!(stack, "owner-compete")
    revision = Integer.to_string(started["revision"])

    approve = update_request("owner-compete", "op-compete-approve", revision, "approve")
    deny = update_request("owner-compete", "op-compete-deny", revision, "deny")

    call = fn request ->
      Task.async(fn ->
        try do
          {:ok, decode(apply(stack.server, :update, [request, stack.stream]).run_json)}
        rescue
          error in GRPC.RPCError -> {:error, error}
        end
      end)
    end

    outcomes = [Task.await(call.(approve), 15_000), Task.await(call.(deny), 15_000)]
    winners = Enum.filter(outcomes, &match?({:ok, _}, &1))
    losers = Enum.filter(outcomes, &match?({:error, _}, &1))

    assert length(winners) == 1
    assert [{:ok, winning_run}] = winners
    assert [{:error, %GRPC.RPCError{status: status}}] = losers
    assert status == GRPC.Status.aborted()

    persisted = read_run(store, @namespace, "owner-compete")
    assert [transition] = transitions(persisted)
    assert transition["operationId"] in ["op-compete-approve", "op-compete-deny"]
    assert persisted["stage"] == winning_run["stage"]
    assert persisted["status"] == winning_run["status"]

    assert rows(
             schema,
             "SELECT count(*) FROM #{tbl(schema, "operations")} WHERE namespace=$1 AND run_id=$2 AND operation_id LIKE 'kernel-human-update:%'",
             [@namespace, "owner-compete"]
           ) == [[1]]
  end

  test "portable runs reject Update and generic Runtime.update plus Signal remain compatible",
       %{store: store, socket_path: socket_path} do
    stack = start_stack!(store, socket_path, @token)
    on_exit(fn -> stop_stack(stack) end)

    portable =
      Handler.start_run(stack.stream, %FlowkitExecutor.StartRunRequest{
        namespace: @namespace,
        run_id: "portable-owner-scope",
        definition_json: Jason.encode!(FlowkitLang.Fixtures.load!("portable-approval.json")),
        input_json: Jason.encode!(%{"request" => "purchase-42"})
      })

    portable_run = decode(portable.run_json)

    portable_update =
      update_request(
        "portable-owner-scope",
        "op-portable",
        Integer.to_string(portable_run["revision"]),
        "deny"
      )

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(stack.server, :update, [portable_update, stack.stream])
      end

    assert error.status == GRPC.Status.failed_precondition()

    signal =
      Handler.signal(stack.stream, %FlowkitExecutor.SignalRequest{
        namespace: @namespace,
        run_id: "portable-owner-scope",
        event_id: "portable-signal-1",
        occurrence_id: "unused",
        event_type: "approval.received",
        correlation: "portable-owner-scope",
        payload_json: Jason.encode!(%{"approved" => true})
      })

    assert decode(signal.run_json)["pin"]["run_id"] == "portable-owner-scope"

    generic_run_id = "generic-owner-update"
    generic_subject = %{"id" => "generic-subject", "organizationId" => @project}

    generic_registry =
      Registry.new("generic-handlers-v1", %{
        "kernel.resolve_context" => fn _ ->
          {:ok,
           %{
             "actor" => %{
               "id" => "generic-actor",
               "roles" => ["employee"],
               "organizationId" => @project
             },
             "facts" => %{}
           }}
        end
      })

    runtime =
      Runtime.new(store,
        clock: fn -> System.system_time(:millisecond) end,
        registry: generic_registry
      )

    assert {:ok, generic_started} =
             Runtime.start_kernel(
               runtime,
               owner_definition("employee"),
               generic_run_id,
               generic_subject,
               @namespace
             )

    assert generic_started["status"] == "Waiting"

    command = %{"action" => "deny", "comment" => "generic extras preserved"}

    assert {:ok, generic_applied} =
             Runtime.update(
               runtime,
               @namespace,
               generic_run_id,
               "generic-op-1",
               "human",
               command
             )

    assert generic_applied["status"] == "Completed"
    assert [generic_transition] = transitions(generic_applied)
    assert generic_transition["command"]["actorId"] == "generic-actor"

    assert {:ok, generic_replayed} =
             Runtime.update(
               runtime,
               @namespace,
               generic_run_id,
               "generic-op-1",
               "human",
               command
             )

    assert length(transitions(generic_replayed)) == 1

    assert {:error, %FlowkitStore.Error{kind: :duplicate_operation}} =
             Runtime.update(
               runtime,
               @namespace,
               generic_run_id,
               "generic-op-1",
               "human",
               %{"action" => "approve"}
             )
  end

  test "direct generic Runtime.update with DeepkodeHandlers cannot assume owner from origin or forged metadata",
       %{store: store, socket_path: socket_path} do
    run_id = "generic-forged-owner"

    registry =
      DeepkodeHandlers.registry(
        %{
          "namespace" => @namespace,
          "runId" => run_id,
          "subject" => owner_subject(@project, @card)
        },
        socket_path,
        @token,
        1_000
      )

    runtime =
      Runtime.new(store,
        clock: fn -> System.system_time(:millisecond) end,
        registry: registry,
        native_v2: true
      )

    assert {:ok, started} =
             Runtime.start_kernel(
               runtime,
               owner_definition(),
               run_id,
               owner_subject(@project, @card),
               @namespace
             )

    assert started["status"] == "Waiting"

    forged_command = %{
      "action" => "deny",
      "actorId" => "owner",
      "actor" => %{"id" => "owner", "roles" => ["owner"], "organizationId" => @project},
      "roles" => ["owner"],
      "organizationId" => @project,
      "projectId" => @project,
      "cardId" => @card,
      "provenance" => %{
        "kind" => "private-human-update",
        "projectId" => @project,
        "cardId" => @card
      }
    }

    assert {:ok, run} =
             Runtime.update(runtime, @namespace, run_id, "forged-op", "human", forged_command)

    assert run["status"] == "Waiting"
    assert run["stage"] == "awaiting_human"
    assert transitions(run) == [], "generic origin=human must never grant the trusted owner"

    assert Enum.any?(run["projections"]["kernelState"]["events"], &(&1["t"] == "rejected"))
  end

  test "DeepkodeHandlers trusted resolver requires authenticated provenance and fails closed",
       %{socket_path: socket_path} do
    registry =
      DeepkodeHandlers.registry(
        %{
          "namespace" => @namespace,
          "runId" => "resolver",
          "subject" => owner_subject(@project, @card)
        },
        socket_path,
        @token,
        1_000
      )

    resolver = registry.handlers["kernel.resolve_context"]

    assert {:error, _} = resolver.(%{origin: "human"})
    assert {:error, _} = resolver.(%{origin: "human", provenance: nil})

    assert {:error, _} =
             resolver.(%{
               origin: "human",
               provenance: %{"kind" => "forged"},
               command: %{"provenance" => "forged"}
             })

    assert {:ok, %{"actor" => nil}} = resolver.(%{origin: "signal"})
  end

  test "persisted accepted private envelope recovers through a fresh runtime exactly once",
       %{store: store, socket_path: socket_path} do
    run_id = "owner-recovery"
    subject = owner_subject(@project, @card)

    base =
      DeepkodeHandlers.registry(
        %{"namespace" => @namespace, "runId" => run_id, "subject" => subject},
        socket_path,
        @token,
        1_000
      )

    {:ok, calls} = Agent.start_link(fn -> 0 end)

    crashing_resolver = fn input ->
      call = Agent.get_and_update(calls, fn count -> {count, count + 1} end)

      if call == 0 do
        base.handlers["kernel.resolve_context"].(input)
      else
        raise "simulated crash after private acceptance commit"
      end
    end

    crashing_registry = %{
      base
      | handlers: Map.put(base.handlers, "kernel.resolve_context", crashing_resolver)
    }

    runtime =
      Runtime.new(store,
        clock: fn -> System.system_time(:millisecond) end,
        registry: crashing_registry,
        native_v2: true
      )

    assert {:ok, started} =
             Runtime.start_kernel(runtime, owner_definition(), run_id, subject, @namespace)

    assert started["status"] == "Waiting"

    assert_raise RuntimeError, ~r/simulated crash/, fn ->
      Runtime.update_human(
        runtime,
        @namespace,
        run_id,
        "op-recovery",
        "deny",
        started["revision"],
        @project,
        @card
      )
    end

    accepted = read_run(store, @namespace, run_id)
    assert accepted["status"] == "Running"
    assert accepted["stage"] == "awaiting_human"
    state = accepted["projections"]["kernelState"]

    assert [envelope] = state["commands"]
    assert envelope["operationId"] == "op-recovery"
    assert envelope["origin"] == "human"
    assert envelope["command"] == %{"action" => "deny"}
    assert is_map(envelope["provenance"])
    refute Map.has_key?(envelope["command"], "provenance")

    fresh =
      Runtime.new(store,
        clock: fn -> System.system_time(:millisecond) end,
        registry:
          DeepkodeHandlers.registry(
            %{"namespace" => @namespace, "runId" => run_id, "subject" => subject},
            socket_path,
            @token,
            1_000
          ),
        native_v2: true
      )

    assert {:ok, 1} = Recovery.recover_in(fresh, @namespace)

    recovered = read_run(store, @namespace, run_id)
    assert recovered["status"] == "Completed"
    assert recovered["stage"] == "denied"
    assert [transition] = transitions(recovered)
    assert transition["operationId"] == "op-recovery"
    assert transition["command"]["actorId"] == "owner"

    assert {:ok, 0} = Recovery.recover_in(fresh, @namespace)
    assert length(transitions(read_run(store, @namespace, run_id))) == 1
  end

  test "private human Update fails closed for an absent or denying trusted resolver",
       %{store: store} do
    for {suffix, handlers} <- [
          {"absent", %{}},
          {"denied", %{"kernel.resolve_context" => fn _ -> {:error, "denied by resolver"} end}}
        ] do
      run_id = "owner-resolver-#{suffix}"

      runtime =
        Runtime.new(store,
          clock: fn -> System.system_time(:millisecond) end,
          registry: Registry.new("deepkode-v1", handlers),
          native_v2: true
        )

      assert {:ok, started} =
               Runtime.start_kernel(
                 runtime,
                 owner_definition(),
                 run_id,
                 owner_subject(@project, @card),
                 @namespace
               )

      assert {:error, %FlowkitStore.Error{kind: :permission_denied}} =
               Runtime.update_human(
                 runtime,
                 @namespace,
                 run_id,
                 "op-resolver-#{suffix}",
                 "deny",
                 started["revision"],
                 @project,
                 @card
               )

      assert read_run(store, @namespace, run_id) == started
    end
  end

  test "private and generic update ledgers are isolated with the same operation id",
       %{store: store, schema: schema, socket_path: socket_path} do
    stack = start_stack!(store, socket_path, @token)
    on_exit(fn -> stop_stack(stack) end)

    run_id = "owner-ledger-isolation"
    started = start_owner_run!(stack, run_id)

    approve =
      update_request(
        run_id,
        "shared-op",
        Integer.to_string(started["revision"]),
        "approve"
      )

    review = decode(apply(stack.server, :update, [approve, stack.stream]).run_json)
    assert review["status"] == "Waiting"
    assert review["stage"] == "review"

    generic_registry =
      Registry.new("deepkode-v1", %{
        "kernel.resolve_context" => fn _ ->
          {:ok,
           %{
             "actor" => %{
               "id" => "generic-actor",
               "roles" => ["employee"],
               "organizationId" => @project
             },
             "facts" => %{}
           }}
        end
      })

    generic_runtime =
      Runtime.new(store,
        clock: fn -> System.system_time(:millisecond) end,
        registry: generic_registry,
        native_v2: true
      )

    assert {:ok, completed} =
             Runtime.update(
               generic_runtime,
               @namespace,
               run_id,
               "shared-op",
               "human",
               %{"action" => "finish"}
             )

    assert completed["status"] == "Completed"
    assert completed["stage"] == "done"
    assert length(transitions(completed)) == 2

    assert rows(
             schema,
             "SELECT count(*) FROM #{tbl(schema, "operations")} WHERE namespace=$1 AND run_id=$2 AND operation_id=$3",
             [@namespace, run_id, "kernel-human-update:shared-op"]
           ) == [[1]]

    assert rows(
             schema,
             "SELECT count(*) FROM #{tbl(schema, "operations")} WHERE namespace=$1 AND run_id=$2 AND operation_id=$3",
             [@namespace, run_id, "kernel-update:shared-op"]
           ) == [[1]]
  end

  test "Update carries a bounded note into the stored transition command with server-derived actor",
       %{store: store, socket_path: socket_path} do
    stack = start_stack!(store, socket_path, @token)
    on_exit(fn -> stop_stack(stack) end)

    started = start_owner_run!(stack, "owner-note")
    note = "owner note — 日本語 😀\nline two\tcol\rreturn"

    request =
      update_request(
        "owner-note",
        "op-note",
        Integer.to_string(started["revision"]),
        "deny",
        note: note
      )

    completed = decode(apply(stack.server, :update, [request, stack.stream]).run_json)
    assert completed["status"] == "Completed"
    assert completed["stage"] == "denied"

    persisted = read_run(store, @namespace, "owner-note")
    assert [transition] = transitions(persisted)

    assert transition["command"] == %{
             "action" => "deny",
             "actorId" => "owner",
             "note" => note
           }
  end

  test "a 4000-character UTF-8 note is accepted at the bound",
       %{store: store, socket_path: socket_path} do
    stack = start_stack!(store, socket_path, @token)
    on_exit(fn -> stop_stack(stack) end)

    started = start_owner_run!(stack, "owner-note-boundary")
    note = String.duplicate("😀", 4000)
    assert byte_size(note) > 4000

    request =
      update_request(
        "owner-note-boundary",
        "op-note-boundary",
        Integer.to_string(started["revision"]),
        "deny",
        note: note
      )

    completed = decode(apply(stack.server, :update, [request, stack.stream]).run_json)
    assert completed["status"] == "Completed"
    assert completed["stage"] == "denied"

    persisted = read_run(store, @namespace, "owner-note-boundary")
    assert [transition] = transitions(persisted)
    assert transition["command"]["note"] == note
  end

  test "replay requires the same note and a different note conflicts",
       %{store: store, socket_path: socket_path} do
    stack = start_stack!(store, socket_path, @token)
    on_exit(fn -> stop_stack(stack) end)

    started = start_owner_run!(stack, "owner-note-replay")
    original_revision = Integer.to_string(started["revision"])

    approve =
      update_request(
        "owner-note-replay",
        "op-approve-note",
        original_revision,
        "approve",
        note: "looks good"
      )

    first = decode(apply(stack.server, :update, [approve, stack.stream]).run_json)
    assert first["status"] == "Waiting"
    assert first["stage"] == "review"

    finish =
      update_request(
        "owner-note-replay",
        "op-finish-note",
        Integer.to_string(first["revision"]),
        "finish"
      )

    completed = decode(apply(stack.server, :update, [finish, stack.stream]).run_json)
    assert completed["status"] == "Completed"
    assert completed["stage"] == "done"
    assert length(transitions(completed)) == 2

    replayed = decode(apply(stack.server, :update, [approve, stack.stream]).run_json)
    current = read_run(store, @namespace, "owner-note-replay")
    assert replayed == current
    assert replayed["revision"] == completed["revision"]
    assert length(transitions(replayed)) == 2

    different_note =
      update_request(
        "owner-note-replay",
        "op-approve-note",
        original_revision,
        "approve",
        note: "different note"
      )

    error =
      assert_raise GRPC.RPCError, fn ->
        apply(stack.server, :update, [different_note, stack.stream])
      end

    assert error.status == GRPC.Status.aborted()
    assert read_run(store, @namespace, "owner-note-replay") == current
  end

  test "empty note is equivalent to an absent note and leaves the transition command unchanged",
       %{store: store, socket_path: socket_path} do
    stack = start_stack!(store, socket_path, @token)
    on_exit(fn -> stop_stack(stack) end)

    started = start_owner_run!(stack, "owner-note-empty")
    revision = Integer.to_string(started["revision"])

    with_empty =
      update_request("owner-note-empty", "op-empty-note", revision, "deny", note: "")

    completed = decode(apply(stack.server, :update, [with_empty, stack.stream]).run_json)
    assert completed["status"] == "Completed"
    assert completed["stage"] == "denied"

    persisted = read_run(store, @namespace, "owner-note-empty")
    assert [transition] = transitions(persisted)
    assert transition["command"] == %{"action" => "deny", "actorId" => "owner"}
    refute Map.has_key?(transition["command"], "note")

    without_note =
      update_request("owner-note-empty", "op-empty-note", revision, "deny")

    replayed = decode(apply(stack.server, :update, [without_note, stack.stream]).run_json)
    assert replayed == persisted
    assert length(transitions(replayed)) == 1
  end

  test "notes over 4000 characters, with control characters or invalid UTF-8 reject typed without state change",
       %{store: store, schema: schema, socket_path: socket_path} do
    stack = start_stack!(store, socket_path, @token)
    on_exit(fn -> stop_stack(stack) end)

    started = start_owner_run!(stack, "owner-note-invalid")
    original = read_run(store, @namespace, "owner-note-invalid")

    invalid_notes = [
      {"too-long-ascii", String.duplicate("a", 4001)},
      {"too-long-utf8", String.duplicate("é", 4001)},
      {"nul", "bad\u0000note"},
      {"bell", "bad\u0007note"},
      {"vertical-tab", "bad\u000Bnote"},
      {"form-feed", "bad\u000Cnote"},
      {"escape", "bad\u001Bnote"},
      {"delete", "bad\u007Fnote"},
      {"c1", "bad\u0085note"},
      {"invalid-utf8", <<0xFF, 0xFE>>}
    ]

    for {label, note} <- invalid_notes do
      request =
        update_request(
          "owner-note-invalid",
          "op-note-invalid-#{label}",
          Integer.to_string(started["revision"]),
          "deny",
          note: note
        )

      error =
        assert_raise GRPC.RPCError, fn ->
          apply(stack.server, :update, [request, stack.stream])
        end

      assert error.status == GRPC.Status.invalid_argument(),
             "expected invalid_argument for #{label}"
    end

    assert read_run(store, @namespace, "owner-note-invalid") == original
    assert transitions(original) == []

    assert rows(
             schema,
             "SELECT count(*) FROM #{tbl(schema, "operations")} WHERE namespace=$1 AND run_id=$2 AND operation_id LIKE 'kernel-human-update:op-note-invalid-%'",
             [@namespace, "owner-note-invalid"]
           ) == [[0]]
  end

  # --- plumbing -------------------------------------------------------------------

  defp start_stack!(store, socket_path, service_token) do
    activity_socket =
      Path.join(System.tmp_dir!(), "fa#{System.unique_integer([:positive])}.sock")

    factory_calls = :ets.new(:update_factory_calls, [:public, :bag])

    runtime_factory = fn context ->
      :ets.insert(factory_calls, {make_ref(), context})

      Runtime.new(store,
        clock: fn -> System.system_time(:millisecond) end,
        registry: DeepkodeHandlers.registry(context, activity_socket, @token, 1_000),
        native_v2: true
      )
    end

    static_runtime =
      Runtime.new(store,
        clock: fn -> System.system_time(:millisecond) end,
        registry: DeepkodeHandlers.registry(%{}, activity_socket, @token, 1_000),
        native_v2: true
      )

    name = :"update_service_#{System.unique_integer([:positive])}"

    opts =
      [
        socket_path: socket_path,
        runtime: static_runtime,
        runtime_factory: runtime_factory,
        name: name,
        stream_poll_ms: 10,
        stream_timeout_ms: 15_000,
        stream_max_events: 1_000
      ]
      |> then(fn opts ->
        if is_binary(service_token),
          do: Keyword.put(opts, :authorization_token, service_token),
          else: opts
      end)

    {:ok, sup} = Supervisor.start_link([{Service, opts}], strategy: :one_for_one)
    assert File.exists?(socket_path), "socket file materialized"
    server = Service.server(name)
    assert function_exported?(server, :update, 2), "generated service dispatch exposes Update"

    %{
      sup: sup,
      name: name,
      server: server,
      stream: %{server: server},
      factory_calls: factory_calls
    }
  end

  defp stop_stack(stack) do
    if Process.whereis(stack.name) do
      try do
        Supervisor.stop(stack.sup, :normal, 5_000)
      catch
        :exit, _reason -> :ok
      end
    end

    :ok
  end

  defp start_owner_run!(stack, run_id, opts \\ []) do
    definition = Keyword.get(opts, :definition, owner_definition())
    project_id = Keyword.get(opts, :project_id, @project)
    card_id = Keyword.get(opts, :card_id, @card)

    subject =
      Keyword.get(opts, :subject, owner_subject(project_id, card_id))

    started =
      Handler.start_kernel(stack.stream, %FlowkitExecutor.StartRunRequest{
        namespace: @namespace,
        run_id: run_id,
        definition_json: Jason.encode!(definition),
        input_json: Jason.encode!(subject)
      })

    decode(started.run_json)
  end

  defp update_request(run_id, operation_id, expected_revision, action, overrides \\ []) do
    base = %{
      namespace: @namespace,
      run_id: run_id,
      operation_id: operation_id,
      expected_revision: expected_revision,
      action: action,
      project_id: @project,
      card_id: @card,
      authorization: @token
    }

    struct(FlowkitExecutor.UpdateRequest, Map.merge(base, Map.new(overrides)))
  end

  defp owner_definition(pending_role \\ "owner") do
    %{
      "id" => "human-owner-flow",
      "version" => 1,
      "roles" => ["owner", "employee"],
      "initialStage" => "awaiting_human",
      "initialStatus" => "pending",
      "stages" => %{
        "awaiting_human" => %{
          "pendingRole" => pending_role,
          "actions" => %{
            "approve" => %{"to" => "review", "kind" => "human"},
            "deny" => %{"to" => "denied", "kind" => "human"}
          }
        },
        "review" => %{
          "pendingRole" => "owner",
          "actions" => %{
            "finish" => %{"to" => "done", "kind" => "human"},
            "deny" => %{"to" => "denied", "kind" => "human"}
          }
        },
        "done" => %{"final" => true},
        "denied" => %{"final" => true}
      }
    }
  end

  defp owner_subject(project_id, card_id) do
    %{
      "projectId" => project_id,
      "cardId" => card_id,
      "organizationId" => project_id,
      "workspace" => "/tmp/owner-workspace",
      "title" => "Owner approval",
      "description" => "Approve or deny the owner wait",
      "localMode" => false,
      "handlerRegistryVersion" => "deepkode-v1"
    }
  end

  defp read_run(store, namespace, run_id) do
    assert {:ok, run} =
             FlowkitStore.read_run(store, %FlowkitStore.RunKey{
               namespace: namespace,
               run_id: run_id
             })

    run
  end

  defp transitions(run) do
    ((run["projections"] || %{})["kernelState"] || %{})["events"]
    |> Kernel.||([])
    |> Enum.filter(&(&1["t"] == "transition"))
  end

  defp rows(_schema, sql, args \\ []), do: Repo.query!(sql, args).rows

  defp tbl(schema, name), do: "\"#{schema}\".#{name}"

  defp repo_url, do: Application.fetch_env!(:flowkit_store, FlowkitStore.Repo)[:url]

  defp decode(json), do: Jason.decode!(json)
end
