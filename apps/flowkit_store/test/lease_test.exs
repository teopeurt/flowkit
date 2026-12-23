defmodule FlowkitStore.LeaseTest do
  @moduledoc """
  Port of the Rust `run_lease_fencing` harness store legs
  (`crates/flowkit-runtime/tests/shared/sql_contract.rs`): transactional
  renewal against the authoritative stored expiry, claim eligibility and
  fence typing, and the two-handle race at exact expiry.
  """

  use ExUnit.Case, async: false

  alias FlowkitStore.{
    CompleteTaskRequest,
    CommitResult,
    Error,
    Lease,
    LeaseHarness,
    Task
  }

  import FlowkitStore.LeaseHarness

  @native_protocol FlowkitStore.native_task_protocol()

  setup do
    schema = "flowkit_e4_" <> Integer.to_string(System.unique_integer([:positive]))
    {:ok, store} = FlowkitStore.connect(url(), schema, gate: :native_v2)

    on_exit(fn -> FlowkitStore.drop_schema(schema) end)

    {:ok, store: store, schema: schema}
  end

  defp url, do: LeaseHarness.repo_url()

  defp tbl(schema, name), do: "\"#{schema}\".#{name}"

  defp rows(sql, args \\ []) do
    FlowkitStore.Repo.query!(sql, args).rows
  end

  # --- Transactional renewal against the authoritative stored expiry --------

  test "renewal extends without shortening, rotating or trusting callers", %{
    store: store,
    schema: schema
  } do
    seed_lease_fixture(store, "fencing-renew", "renew-run", 3)

    assert {:ok, claimed} =
             FlowkitStore.claim_task_protocol(
               store,
               "fencing-renew",
               "default",
               @native_protocol,
               "worker-a",
               1_000,
               10
             )

    assert claimed.attempt == 1
    lease = claimed.lease
    assert lease.expires_at == 1_010

    assert {:ok, renewed} = FlowkitStore.renew_task(store, claimed, 1_005, 10)
    assert renewed.lease.token == lease.token, "renewal never rotates the token"
    assert renewed.lease.owner == lease.owner
    assert renewed.lease.expires_at == 1_015
    assert renewed.attempt == 1, "renewal never consumes the attempt budget"
    assert renewed.occurrence_id == claimed.occurrence_id
    assert renewed.run_id == claimed.run_id

    assert {:ok, shrunk} = FlowkitStore.renew_task(store, renewed, 1_006, 1)

    assert shrunk.lease.expires_at == 1_015,
           "renewal never shortens the authoritative stored expiry"

    assert shrunk.lease.token == lease.token

    assert {:error, %Error{kind: :lease_lost}} =
             FlowkitStore.renew_task(store, renewed, 1_015, 10),
           "renewal at exact expiry (equality with now) must lose"

    # persisted: every failed attempt left the lease untouched
    assert [[1_015]] = rows("SELECT lease_expires_at FROM #{tbl(schema, "tasks")}")

    # A changed expiry alone must not reject the valid owner: the pre-renewal
    # snapshot carries the old expires_at but the live token.
    current = fresh_revision(store, "fencing-renew", "renew-run")

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.complete_task(
               store,
               completion_request(claimed, current, "renew-owner-complete", 1_006)
             )

    assert {:ok, nil} =
             FlowkitStore.claim_task_protocol(
               store,
               "fencing-renew",
               "default",
               @native_protocol,
               "post-complete",
               1_006,
               10
             ),
           "completed work is no longer claimable"
  end

  test "caller timestamps never prove ownership", %{store: store} do
    seed_lease_fixture(store, "fencing-renew", "clock-run", 3)

    assert {:ok, clock_claim} =
             FlowkitStore.claim_task_protocol(
               store,
               "fencing-renew",
               "default",
               @native_protocol,
               "worker-clock",
               2_000,
               10
             )

    assert clock_claim.lease.expires_at == 2_010

    # a forward-forged caller expiry cannot keep an expired lease alive
    forged_future = %Task{clock_claim | lease: %Lease{clock_claim.lease | expires_at: 2_000_000}}
    current = fresh_revision(store, "fencing-renew", "clock-run")

    assert {:error, %Error{kind: :lease_lost}} =
             FlowkitStore.complete_task(
               store,
               completion_request(forged_future, current, "forged-clock-complete", 2_011)
             )

    # completion at the exact stored expiry is expired
    current = fresh_revision(store, "fencing-renew", "clock-run")

    assert {:error, %Error{kind: :lease_lost}} =
             FlowkitStore.complete_task(
               store,
               completion_request(clock_claim, current, "equality-clock-complete", 2_010)
             )
  end

  # --- Claim eligibility by run status and not-Running fence typing ----------

  test "Waiting and Cancelling runs hold no claimable work", %{store: store} do
    waiting_task = seed_status_run(store, "fencing-eligibility", "waiting-run", "Waiting")

    assert {:ok, nil} =
             FlowkitStore.claim_task_protocol(
               store,
               "fencing-eligibility",
               "default",
               @native_protocol,
               "waiting-worker",
               2_600,
               10
             ),
           "Waiting runs must not be claimable"

    seed_status_run(store, "fencing-eligibility", "cancelling-run", "Cancelling")

    assert {:ok, nil} =
             FlowkitStore.claim_task_protocol(
               store,
               "fencing-eligibility",
               "default",
               @native_protocol,
               "cancelling-worker",
               2_600,
               10
             ),
           "Cancelling runs must not be claimable"

    assert {:ok, []} = FlowkitStore.due_work(store, "fencing-eligibility", 2_600),
           "Waiting/Cancelling work must not be due"

    # Positive control: un-parking the run makes its work claimable again.
    current = fresh_revision(store, "fencing-eligibility", "waiting-run")

    running =
      current |> Map.put("status", "Running") |> Map.put("revision", current["revision"] + 1)

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(
               store,
               commit_req("waiting-run", current["revision"], "unpark-running", running, [], %{
                 "running" => true
               })
             )

    assert {:ok, claimed_eligible} =
             FlowkitStore.claim_task_protocol(
               store,
               "fencing-eligibility",
               "default",
               @native_protocol,
               "eligibility-worker",
               2_600,
               10
             )

    assert claimed_eligible.occurrence_id == waiting_task.occurrence_id
  end

  test "not-Running completions fence as PinMismatch like genuine pin mismatches", %{store: store} do
    # A live claim on a run parked to Waiting loses its completion with the
    # same typed fence; a genuine pin mismatch on a Running run stays its own
    # distinct scenario.
    seed_lease_fixture(store, "fencing-fence", "fence-run", 3)

    assert {:ok, parked_claim} =
             FlowkitStore.claim_task_protocol(
               store,
               "fencing-fence",
               "default",
               @native_protocol,
               "fence-worker",
               2_500,
               10_000
             )

    current = fresh_revision(store, "fencing-fence", "fence-run")

    parked =
      current |> Map.put("status", "Waiting") |> Map.put("revision", current["revision"] + 1)

    assert {:ok, %CommitResult{replayed: false}} =
             FlowkitStore.commit(
               store,
               commit_req("fence-run", current["revision"], "park-waiting", parked, [], %{
                 "parked" => true
               })
             )

    current = fresh_revision(store, "fencing-fence", "fence-run")

    assert {:error, %Error{kind: :pin_mismatch}} =
             FlowkitStore.complete_task(
               store,
               completion_request(parked_claim, current, "waiting-fence-complete", 2_500)
             ),
           "not-Running completion fence must be typed PinMismatch"

    # Genuine pin mismatch control: a Running run with a tampered pin.
    seed_lease_fixture(store, "fencing-fence", "pin-run", 3)

    assert {:ok, pin_claim} =
             FlowkitStore.claim_task_protocol(
               store,
               "fencing-fence",
               "default",
               @native_protocol,
               "pin-worker",
               2_500,
               10_000
             )

    current = fresh_revision(store, "fencing-fence", "pin-run")

    tampered =
      current
      |> Map.update!("pin", &Map.put(&1, "definition_hash", "sha256:tampered"))
      |> Map.put("revision", current["revision"] + 1)

    assert {:error, %Error{kind: :pin_mismatch}} =
             FlowkitStore.complete_task(store, %CompleteTaskRequest{
               task: pin_claim,
               now: 2_500,
               expected_revision: current["revision"],
               run: tampered,
               operation_id: "tampered-pin-complete",
               fingerprint: "tampered-pin-complete",
               add_tasks: [],
               result: %{"completed" => true}
             }),
           "genuine pin mismatch must stay PinMismatch"
  end

  # --- Race two independent handles at exact expiry and after renewals --------

  test "two independent handles race at exact expiry and after renewal", %{store: store} do
    seed_lease_fixture(store, "fencing-race", "race-run", 3)

    assert {:ok, first} =
             FlowkitStore.claim_task_protocol(
               store,
               "fencing-race",
               "default",
               @native_protocol,
               "worker-a",
               3_000,
               10
             )

    assert {:ok, renewed} = FlowkitStore.renew_task(store, first, 3_005, 10)
    assert renewed.lease.expires_at == 3_015

    assert {:ok, nil} =
             FlowkitStore.claim_task_protocol(
               store,
               "fencing-race",
               "default",
               @native_protocol,
               "worker-b",
               3_010,
               10
             ),
           "a renewed live lease keeps competitors out before expiry"

    results =
      for i <- 1..2 do
        Elixir.Task.async(fn ->
          FlowkitStore.claim_task_protocol(
            store,
            "fencing-race",
            "default",
            @native_protocol,
            "racer-#{i}",
            3_015,
            10
          )
        end)
      end
      |> Enum.map(&Elixir.Task.await(&1, 15_000))

    winners = Enum.filter(results, &match?({:ok, %Task{}}, &1))
    assert length(winners) == 1, "exactly one racer may win at exact expiry"
    assert {:ok, winner} = hd(winners)
    assert winner.attempt == 2, "the expired attempt is consumed before the reclaim"

    assert winner.lease.token != first.lease.token,
           "takeover must rotate the token for a new claim"

    # The original claim loses after the takeover, for completion and renewal.
    current = fresh_revision(store, "fencing-race", "race-run")

    assert {:error, %Error{kind: :lease_lost}} =
             FlowkitStore.complete_task(
               store,
               completion_request(renewed, current, "stale-takeover-complete", 3_016)
             )

    assert {:error, %Error{kind: :lease_lost}} =
             FlowkitStore.renew_task(store, renewed, 3_016, 10)

    # Forged tokens and owners lose with typed LeaseLost.
    forged_token = %Task{winner | lease: %Lease{winner.lease | token: "forged:token"}}
    current = fresh_revision(store, "fencing-race", "race-run")

    assert {:error, %Error{kind: :lease_lost}} =
             FlowkitStore.complete_task(
               store,
               completion_request(forged_token, current, "forged-token-complete", 3_016)
             )

    assert {:error, %Error{kind: :lease_lost}} =
             FlowkitStore.renew_task(store, forged_token, 3_016, 10)

    forged_owner = %Task{winner | lease: %Lease{winner.lease | owner: "impostor"}}
    current = fresh_revision(store, "fencing-race", "race-run")

    assert {:error, %Error{kind: :lease_lost}} =
             FlowkitStore.complete_task(
               store,
               completion_request(forged_owner, current, "forged-owner-complete", 3_016)
             )

    # An absent run is NotFound, not a lease failure.
    absent = %Task{winner | run_id: "absent-run"}

    absent_run =
      current
      |> Map.update!("pin", &Map.put(&1, "run_id", "absent-run"))
      |> Map.put("revision", current["revision"] + 1)

    assert {:error, %Error{kind: :not_found}} =
             FlowkitStore.complete_task(store, %CompleteTaskRequest{
               task: absent,
               now: 3_016,
               expected_revision: current["revision"],
               run: absent_run,
               operation_id: "absent-run-complete",
               fingerprint: "absent-run-complete",
               add_tasks: [],
               result: %{"completed" => true}
             })

    assert {:error, %Error{kind: :not_found}} = FlowkitStore.renew_task(store, absent, 3_016, 10)
  end
end
