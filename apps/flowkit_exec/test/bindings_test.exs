defmodule FlowkitExec.BindingsTest do
  @moduledoc """
  E5 conformance and scenario legs:

  - every shared binding vector in `test/conformance/fixtures/bindings.json`
    replayed through the Elixir runtime helpers (`FlowkitExec.Bindings`,
    `FlowkitExec.Engine.validate_queue/1`, canonical pin hashing);
  - the end-to-end retry → reload → signal → cooldown → publish scenario with
    exactly one logical publication, a wrong-value negative control and queue
    isolation;
  - atomic accepted events on the direct and early-buffered signal paths and
    the stale-late-signal expiry control;
  - the E4 review note fix: `Runtime.start/5` pre-compiles the initial binding
    before `create_run`.
  """

  use ExUnit.Case, async: false

  alias FlowkitExec.{
    ActivityError,
    Bindings,
    Engine,
    ManualClock,
    Recorder,
    Registry,
    Runtime,
    TestHarness
  }

  alias FlowkitStore.{Error, Repo, RunKey, TaskInputTemplate}

  import FlowkitExec.TestHarness

  @bindings FlowkitLang.Fixtures.load!("bindings.json")

  setup context do
    schema = fresh_schema()
    store = connect_store(schema, Map.get(context, :gate, :legacy_v1))

    on_exit(fn -> FlowkitStore.drop_schema(schema) end)

    {:ok, store: store, schema: schema}
  end

  defp recorder!(id), do: start_supervised!(Supervisor.child_spec({Recorder, []}, id: id))

  defp tbl(schema, name), do: "\"#{schema}\".#{name}"

  defp rows(sql, args \\ []), do: Repo.query!(sql, args).rows

  # --- Shared resolution vectors ---------------------------------------------

  test "replays every shared resolution vector through the runtime binding resolver" do
    Enum.each(@bindings["resolutionCases"], fn vector ->
      name = vector["name"]
      expect = vector["expect"]

      case Bindings.resolve(vector["ref"], vector["context"]) do
        {:ok, resolved} ->
          assert expect["ok"],
                 "vector #{name}: expected failure, resolved #{inspect(resolved.value)}"

          if Map.has_key?(expect, "value") do
            assert resolved.value == expect["value"], "vector #{name}: value mismatch"
          end

          assert_optional_event_field(expect, "eventId", resolved.event_id, name)
          assert_optional_event_field(expect, "occurrenceId", resolved.occurrence_id, name)
          assert_optional_event_field(expect, "eventType", resolved.event_type, name)

        {:error, error} ->
          refute expect["ok"], "vector #{name}: expected ok, got #{inspect(error)}"
          assert error.kind == :invalid_binding, "vector #{name}: #{inspect(error)}"

          assert String.starts_with?(error.message, expect["code"]),
                 "vector #{name}: #{inspect(error.message)}"
      end
    end)
  end

  defp assert_optional_event_field(expect, key, got, name) do
    if Map.has_key?(expect, key) do
      assert got == expect[key], "vector #{name}: #{key} mismatch (#{inspect(got)})"
    end
  end

  test "an altered resolution expectation fails the replay control" do
    vector = Enum.find(@bindings["resolutionCases"], &(&1["name"] == "input-nested-own-path"))
    assert {:ok, resolved} = Bindings.resolve(vector["ref"], vector["context"])

    assert_raise ExUnit.AssertionError, fn ->
      assert resolved.value == "tampered-expectation"
    end
  end

  # --- Shared template vectors ------------------------------------------------

  test "replays every shared template vector" do
    Enum.each(@bindings["templateCases"], fn vector ->
      name = vector["name"]

      if Map.has_key?(vector, "expectCompile") do
        expect = vector["expectCompile"]
        assert {:error, error} = Bindings.compile_template(vector["input"], vector["context"])
        assert error.kind == :invalid_binding, "vector #{name}: #{inspect(error)}"

        assert String.starts_with?(error.message, expect["code"]),
               "vector #{name}: #{inspect(error.message)}"
      else
        template =
          if Map.has_key?(vector, "legacyInput") do
            Bindings.freeze_legacy(vector["legacyInput"])
          else
            assert {:ok, template} = Bindings.compile_template(vector["input"], vector["context"])
            template
          end

        Enum.each(vector["materializations"], fn materialization ->
          case_name = "#{name}: attempt #{materialization["attemptCount"]}"
          expect = materialization["expect"]

          case Bindings.materialize_template(template, materialization["attemptCount"]) do
            {:ok, input} ->
              assert expect["ok"], "vector #{case_name}: expected failure, got #{inspect(input)}"
              assert input == expect["input"], "vector #{case_name}: #{inspect(input)}"

            {:error, error} ->
              refute expect["ok"], "vector #{case_name}: expected ok, got #{inspect(error)}"

              assert String.starts_with?(error.message, expect["code"]),
                     "vector #{case_name}: #{inspect(error.message)}"
          end
        end)
      end
    end)
  end

  test "authored native attempt slots freeze at scheduling and dispatch one-based" do
    vector =
      Enum.find(
        @bindings["templateCases"],
        &(&1["name"] == "authored-attempt-slots-are-one-based-at-dispatch")
      )

    assert {:ok, value, slots} = Bindings.compile_native_value(vector["input"], vector["context"])
    assert Enum.sort(slots) == ["/attempt", "/nested/0"]

    template = %{"version" => 2, "value" => value, "attemptSlots" => slots}

    assert {:ok, zeroed} = TaskInputTemplate.materialized_input(template)

    assert zeroed == %{
             "request" => "deploy",
             "attempt" => 0,
             "nested" => [0, %{"constant" => true}]
           },
           "non-attempt values freeze with zeros outside dispatch"

    for {attempt, expected} <- [
          {1, %{"request" => "deploy", "attempt" => 1, "nested" => [1, %{"constant" => true}]}},
          {2, %{"request" => "deploy", "attempt" => 2, "nested" => [2, %{"constant" => true}]}}
        ] do
      assert {:ok, ^expected} = TaskInputTemplate.materialize_for_attempt(template, attempt)
    end

    assert {:error, %Error{kind: :invalid_binding, message: message}} =
             TaskInputTemplate.materialize_for_attempt(template, 0)

    assert String.starts_with?(message, "INVALID_ATTEMPT_COUNT")
  end

  test "frozen ref-shaped event payloads and activity results are never reparsed" do
    names = [
      "frozen-ref-shaped-event-payload-is-never-reparsed",
      "frozen-ref-shaped-activity-result-is-never-reparsed"
    ]

    Enum.each(names, fn name ->
      vector = Enum.find(@bindings["templateCases"], &(&1["name"] == name))
      materialization = hd(vector["materializations"])

      assert {:ok, value, slots} =
               Bindings.compile_native_value(vector["input"], vector["context"])

      template = %{"version" => 2, "value" => value, "attemptSlots" => slots}

      assert {:ok, input} =
               TaskInputTemplate.materialize_for_attempt(
                 template,
                 materialization["attemptCount"]
               )

      assert input == materialization["expect"]["input"], "vector #{name}: #{inspect(input)}"
    end)
  end

  # --- Shared persisted-template vectors --------------------------------------

  test "replays every persisted-template vector" do
    Enum.each(@bindings["persistedTemplateCases"], fn vector ->
      name = vector["name"]
      expect = vector["expect"]

      case Bindings.materialize_template(vector["template"], vector["attemptCount"]) do
        {:ok, input} ->
          assert expect["ok"], "vector #{name}: expected failure, got #{inspect(input)}"
          assert input == expect["input"], "vector #{name}: #{inspect(input)}"

        {:error, error} ->
          refute expect["ok"], "vector #{name}: expected ok, got #{inspect(error)}"
          assert error.kind == :invalid_binding, "vector #{name}: #{inspect(error)}"

          assert String.starts_with?(error.message, expect["code"]),
                 "vector #{name}: #{inspect(error.message)}"
      end
    end)
  end

  test "an altered persisted-template expectation fails the replay control" do
    vector =
      Enum.find(
        @bindings["persistedTemplateCases"],
        &(&1["name"] == "valid-persisted-literal-null")
      )

    assert_raise ExUnit.AssertionError, fn ->
      assert {:ok, %{"tampered" => true}} =
               Bindings.materialize_template(vector["template"], vector["attemptCount"])
    end
  end

  test "queue stable ids follow the Rust valid_id_chars rules" do
    for rejected <- ["", "_pool", ".x", ":x", "-x", "bad queue"] do
      refute Engine.valid_stable_id?(rejected), "expected #{inspect(rejected)} to be rejected"
    end

    for accepted <- ["pool_1", "a.b:c-d"] do
      assert Engine.valid_stable_id?(accepted), "expected #{inspect(accepted)} to be accepted"
    end

    assert Engine.valid_stable_id?(String.duplicate("a", 128)), "a 128-byte id is accepted"
    refute Engine.valid_stable_id?(String.duplicate("a", 129)), "a 129-byte id is rejected"

    # the queue validator rejects the same values as INVALID_DEFINITION
    definition =
      @bindings["baselineDefinition"]
      |> put_in(
        ["stages", "publish", "operations", Access.at!(0), "queue"],
        "_pool"
      )
      |> Map.put("capabilities", TestHarness.definition()["capabilities"] ++ ["task-queues"])

    assert {:error, %{code: :INVALID_DEFINITION}} = Engine.validate_queue(definition)
  end

  # --- Shared queue vectors ----------------------------------------------------

  test "replays every shared queue vector with the canonical pin hash" do
    Enum.each(@bindings["queueCases"], fn vector ->
      name = vector["name"]
      expect = vector["expect"]

      definition =
        baseline_definition(vector)
        |> Map.put("capabilities", vector["capabilities"])

      case Engine.validate_queue(definition) do
        {:ok, queues} ->
          assert expect["ok"], "queue vector #{name}: expected failure"
          assert queues["publish"] == expect["queue"], "queue vector #{name}: #{inspect(queues)}"

          assert {:ok, hash} = FlowkitLang.Canonical.sha256_pin(definition)
          assert hash == expect["hash"], "queue vector #{name}: canonical pin mismatch"

        {:error, reason} ->
          refute expect["ok"], "queue vector #{name}: expected ok, got #{inspect(reason)}"

          assert Atom.to_string(reason.code) == expect["code"],
                 "queue vector #{name}: #{inspect(reason)}"

          if Map.has_key?(expect, "capability") do
            assert reason.capability == expect["capability"],
                   "queue vector #{name}: #{inspect(reason)}"
          end
      end
    end)
  end

  defp baseline_definition(vector) do
    case vector["mutation"] do
      nil ->
        @bindings["baselineDefinition"]

      mutation ->
        operations = @bindings["baselineDefinition"]["stages"][mutation["stage"]]["operations"]
        index = Enum.find_index(operations, &(&1["id"] == mutation["operation"]))

        put_in(
          @bindings["baselineDefinition"],
          ["stages", mutation["stage"], "operations", Access.at!(index), mutation["field"]],
          mutation["value"]
        )
    end
  end

  # --- End-to-end scenario ------------------------------------------------------

  defp scenario_definition do
    TestHarness.definition()
    |> put_in(
      ["stages", "prepare", "operations", Access.at!(0), "input", "attempt"],
      %{"ref" => "$.run.attemptCount"}
    )
  end

  defp nested_value, do: %{"review" => %{"approver" => "ada"}}

  defp prepare_handler(pid, opts \\ []) do
    fail_once? = Keyword.get(opts, :fail_once, false)
    result = Keyword.get(opts, :result, nested_value())

    fn call ->
      Recorder.record(pid, call.input)

      if fail_once? and length(Recorder.calls(pid)) == 1 do
        {:error, ActivityError.failed("transient prepare failure", true)}
      else
        {:ok, result}
      end
    end
  end

  defp publish_handler(pid) do
    fn call ->
      Recorder.record(pid, call.input)
      {:ok, %{"published" => true}}
    end
  end

  defp wrong_value_publish_handler(pid) do
    fn call ->
      Recorder.record(pid, call.input)

      if call.input == %{"prepared" => %{"review" => %{"approver" => "not-ada"}}} do
        {:ok, %{"published" => true}}
      else
        {:error,
         ActivityError.failed(
           "wrong-value control: publication did not carry the expected value",
           false
         )}
      end
    end
  end

  defp native_runtime(store, clock, prepare_pid, publish_pid) do
    Runtime.new(store,
      clock: ManualClock.clock(clock),
      registry:
        Registry.new("handlers-v1", %{
          "prepare.v1" => prepare_handler(prepare_pid, fail_once: true),
          "publish.v1" => publish_handler(publish_pid)
        }),
      native_v2: true
    )
  end

  @tag gate: :native_v2
  test "prepare fails once, attempts 1 and 2 are observed, signal, reload, cooldown tick, publish on its queue exactly once",
       %{store: store} do
    {:ok, clock} = start_supervised({ManualClock, 1_000})
    prepare_pid = recorder!(:prepare)
    publish_pid = recorder!(:publish)

    runtime = native_runtime(store, clock, prepare_pid, publish_pid)

    assert {:ok, _run} =
             Runtime.start(
               runtime,
               scenario_definition(),
               "e2e-run",
               %{"request" => "deploy"},
               "e5"
             )

    # attempt 1 fails and schedules the retry with backoff
    assert {:ok, running} = Runtime.poll_and_execute_in(runtime, "e5", "default", "worker-a")
    assert running["status"] == "Running"
    assert [%{"request" => "deploy", "attempt" => 1}] = Recorder.calls(prepare_pid)

    # attempt 2 succeeds with the nested value; the run parks on the approval wait
    ManualClock.advance(clock, 100)
    assert {:ok, waiting} = Runtime.poll_and_execute_in(runtime, "e5", "default", "worker-b")
    assert waiting["status"] == "Waiting"

    assert [%{"request" => "deploy", "attempt" => 1}, %{"request" => "deploy", "attempt" => 2}] =
             Recorder.calls(prepare_pid)

    wait = waiting["wait"]
    assert wait["event_type"] == "approval.received"
    assert wait["occurrence_id"] == "prepare:approval"

    persisted = read_run!(store, "e5", "e2e-run")
    assert Enum.count(persisted["history"], &(&1["kind"] == "waitOpened")) == 1

    # reload the runtime over the same store, then signal the open wait
    reloaded = native_runtime(store, clock, prepare_pid, publish_pid)

    assert {:ok, accepted} =
             Engine.signal(
               reloaded,
               "e5",
               "e2e-run",
               "evt-approval",
               wait["occurrence_id"],
               "approval.received",
               "e2e-run",
               %{"approved" => true}
             )

    assert accepted["stage"] == "sleep"

    accepted_persisted = read_run!(store, "e5", "e2e-run")
    assert Enum.count(accepted_persisted["history"], &(&1["kind"] == "eventApplied")) == 1
    assert [%{"applied" => true}] = accepted_persisted["signal_inbox"]

    # the cooldown timer is parked; a tick before the deadline is a no-op
    ManualClock.advance(clock, 500)
    assert {:ok, parked} = Engine.tick(reloaded, "e5", "e2e-run")
    assert parked["status"] == "Waiting"

    # reload again and advance past the cooldown
    reloaded2 = native_runtime(store, clock, prepare_pid, publish_pid)
    ManualClock.advance(clock, 500)
    assert {:ok, _fired} = Engine.tick(reloaded2, "e5", "e2e-run")

    # queue isolation: another queue sees no task
    assert {:ok, nil} =
             FlowkitStore.claim_task_protocol(
               store,
               "e5",
               "publish.q",
               native_protocol(),
               "wrong-queue",
               ManualClock.now(clock),
               10
             )

    # the publish queue routes exactly one task and the run completes
    assert {:ok, completed} = Runtime.poll_and_execute_in(reloaded2, "e5", "default", "publisher")
    assert completed["status"] == "Completed"

    published = Recorder.calls(publish_pid)
    assert [%{"prepared" => prepared}] = published
    assert prepared == nested_value(), "the publication carries the nested prepare result"
    assert %{"prepared" => %{"review" => %{"approver" => "ada"}}} = hd(published)

    # reload once more: recovery re-pumps nothing and no second publication occurs
    reloaded3 = native_runtime(store, clock, prepare_pid, publish_pid)
    assert {:ok, 0} = Runtime.recover_in(reloaded3, "e5")
    assert {:ok, completed_again} = FlowkitExec.Recovery.pump_in(reloaded3, "e5", "e2e-run")
    assert completed_again["status"] == "Completed"
    assert length(Recorder.calls(publish_pid)) == 1, "exactly one logical publication"

    final = read_run!(store, "e5", "e2e-run")
    assert final["status"] == "Completed"
    assert final["terminal_output"] == %{"published" => true}
  end

  @tag gate: :native_v2
  test "wrong-value negative control fails the run instead of publishing", %{store: store} do
    {:ok, clock} = start_supervised({ManualClock, 1_000})
    prepare_pid = recorder!(:prepare)
    publish_pid = recorder!(:publish)

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry:
          Registry.new("handlers-v1", %{
            "prepare.v1" => prepare_handler(prepare_pid),
            "publish.v1" => wrong_value_publish_handler(publish_pid)
          }),
        native_v2: true
      )

    assert {:ok, _run} =
             Runtime.start(
               runtime,
               scenario_definition(),
               "control-run",
               %{"request" => "deploy"},
               "e5"
             )

    assert {:ok, waiting} = Runtime.poll_and_execute_in(runtime, "e5", "default", "worker")
    assert waiting["status"] == "Waiting"
    wait = waiting["wait"]

    assert {:ok, _accepted} =
             Engine.signal(
               runtime,
               "e5",
               "control-run",
               "evt-approval",
               wait["occurrence_id"],
               "approval.received",
               "control-run",
               %{"approved" => true}
             )

    ManualClock.advance(clock, 1_000)
    assert {:ok, _} = Engine.tick(runtime, "e5", "control-run")

    assert {:ok, failed} = Runtime.poll_and_execute_in(runtime, "e5", "default", "publisher")
    assert failed["status"] == "Failed"

    assert Enum.any?(failed["history"], &(&1["kind"] == "ACTIVITY_FAILED")),
           "the wrong-value control must fail the run"

    assert Recorder.calls(publish_pid) == [%{"prepared" => nested_value()}],
           "the control observed the real value and its equality check failed it"

    assert read_run!(store, "e5", "control-run")["status"] == "Failed"
  end

  @tag gate: :native_v2
  test "an authored logical queue routes its task to the protocol-partitioned queue with isolation",
       %{store: store, schema: schema} do
    {:ok, clock} = start_supervised({ManualClock, 1_000})
    prepare_pid = recorder!(:prepare)
    publish_pid = recorder!(:publish)

    definition =
      scenario_definition()
      |> put_in(["stages", "publish", "operations", Access.at!(0), "queue"], "publish.q")
      |> put_in(["capabilities"], TestHarness.definition()["capabilities"] ++ ["task-queues"])

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry:
          Registry.new("handlers-v1", %{
            "prepare.v1" => prepare_handler(prepare_pid),
            "publish.v1" => publish_handler(publish_pid)
          }),
        native_v2: true
      )

    assert {:ok, _run} =
             Runtime.start(runtime, definition, "routed-run", %{"request" => "deploy"}, "e5")

    assert {:ok, waiting} = Runtime.poll_and_execute_in(runtime, "e5", "default", "worker")
    assert waiting["status"] == "Waiting"
    wait = waiting["wait"]

    assert {:ok, _accepted} =
             Engine.signal(
               runtime,
               "e5",
               "routed-run",
               "evt-approval",
               wait["occurrence_id"],
               "approval.received",
               "routed-run",
               %{"approved" => true}
             )

    ManualClock.advance(clock, 1_000)
    assert {:ok, _} = Engine.tick(runtime, "e5", "routed-run")

    # the task is physically stored under the protocol partition
    assert [["flowkit.native.protocol/v2:publish.q"]] =
             rows("SELECT queue FROM #{tbl(schema, "tasks")} WHERE run_id='routed-run'")

    # queue isolation: the baseline queue holds nothing
    assert {:ok, nil} =
             FlowkitStore.claim_task_protocol(
               store,
               "e5",
               "default",
               native_protocol(),
               "wrong-queue",
               ManualClock.now(clock),
               10
             )

    assert {:ok, completed} =
             Runtime.poll_and_execute_in(runtime, "e5", "publish.q", "publisher")

    assert completed["status"] == "Completed"
    assert Recorder.calls(publish_pid) == [%{"prepared" => nested_value()}]
  end

  # --- Signal atomicity ----------------------------------------------------------

  @tag gate: :native_v2
  test "an accepted signal persists atomically on the direct path and replays idempotently",
       %{store: store} do
    {:ok, clock} = start_supervised({ManualClock, 1_000})
    prepare_pid = recorder!(:prepare)
    publish_pid = recorder!(:publish)

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry:
          Registry.new("handlers-v1", %{
            "prepare.v1" => prepare_handler(prepare_pid),
            "publish.v1" => publish_handler(publish_pid)
          }),
        native_v2: true
      )

    assert {:ok, _run} =
             Runtime.start(
               runtime,
               scenario_definition(),
               "signal-run",
               %{"request" => "deploy"},
               "e5"
             )

    assert {:ok, waiting} = Runtime.poll_and_execute_in(runtime, "e5", "default", "worker")
    assert waiting["status"] == "Waiting"
    wait = waiting["wait"]
    parked_revision = read_run!(store, "e5", "signal-run")["revision"]

    assert {:ok, accepted} =
             Engine.signal(
               runtime,
               "e5",
               "signal-run",
               "evt-1",
               wait["occurrence_id"],
               "approval.received",
               "signal-run",
               %{"approved" => true}
             )

    assert accepted["stage"] == "sleep"
    assert [%{"applied" => true, "event_id" => "evt-1"} | _rest] = accepted["signal_inbox"]

    persisted = read_run!(store, "e5", "signal-run")

    assert persisted["revision"] == parked_revision + 2,
           "the accepted signal and the parked cooldown commit once each"

    history_kinds = Enum.map(persisted["history"], & &1["kind"])
    assert Enum.count(history_kinds, &(&1 == "eventApplied")) == 1

    # a duplicate signal replays the stored accepted commit without new writes
    assert {:ok, replayed} =
             Engine.signal(
               runtime,
               "e5",
               "signal-run",
               "evt-1",
               wait["occurrence_id"],
               "approval.received",
               "signal-run",
               %{"approved" => true}
             )

    assert replayed["revision"] == parked_revision + 1

    after_duplicate = read_run!(store, "e5", "signal-run")
    assert after_duplicate["revision"] == parked_revision + 2, "the duplicate added no commit"

    assert Enum.count(after_duplicate["history"], &(&1["kind"] == "eventApplied")) == 1
  end

  @tag gate: :native_v2
  test "an early-buffered signal applies atomically when the wait opens", %{store: store} do
    {:ok, clock} = start_supervised({ManualClock, 1_000})
    prepare_pid = recorder!(:prepare)
    publish_pid = recorder!(:publish)

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry:
          Registry.new("handlers-v1", %{
            "prepare.v1" => prepare_handler(prepare_pid),
            "publish.v1" => publish_handler(publish_pid)
          }),
        native_v2: true
      )

    assert {:ok, _run} =
             Runtime.start(
               runtime,
               scenario_definition(),
               "buffered-run",
               %{"request" => "deploy"},
               "e5"
             )

    # the run is still executing prepare: the signal can only be buffered
    assert {:ok, buffered} =
             Engine.signal(
               runtime,
               "e5",
               "buffered-run",
               "evt-early",
               "prepare:approval",
               "approval.received",
               "buffered-run",
               %{"approved" => true}
             )

    assert buffered["status"] == "Running"

    buffered_persisted = read_run!(store, "e5", "buffered-run")
    assert [%{"applied" => false, "event_id" => "evt-early"}] = buffered_persisted["signal_inbox"]

    assert Enum.empty?(
             Enum.filter(buffered_persisted["history"], &(&1["kind"] == "eventApplied"))
           )

    # completing prepare opens the wait; the buffered receipt applies in one commit
    assert {:ok, resumed} = Runtime.poll_and_execute_in(runtime, "e5", "default", "worker")
    assert resumed["stage"] == "sleep"
    assert resumed["status"] == "Waiting", "the run parked on its cooldown after the early apply"

    persisted = read_run!(store, "e5", "buffered-run")
    assert Enum.count(persisted["history"], &(&1["kind"] == "eventApplied")) == 1
    assert [%{"applied" => true, "event_id" => "evt-early"}] = persisted["signal_inbox"]

    ManualClock.advance(clock, 1_000)
    assert {:ok, _} = Engine.tick(runtime, "e5", "buffered-run")

    assert {:ok, completed} = Runtime.poll_and_execute_in(runtime, "e5", "default", "publisher")
    assert completed["status"] == "Completed"
    assert Recorder.calls(publish_pid) == [%{"prepared" => nested_value()}]
  end

  # --- Wait expiry ---------------------------------------------------------------

  @tag gate: :native_v2
  test "a stale late signal cannot resurrect an expired wait or erase its occurrence state",
       %{store: store} do
    {:ok, clock} = start_supervised({ManualClock, 1_000})
    prepare_pid = recorder!(:prepare)
    publish_pid = recorder!(:publish)

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry:
          Registry.new("handlers-v1", %{
            "prepare.v1" => prepare_handler(prepare_pid),
            "publish.v1" => publish_handler(publish_pid)
          }),
        native_v2: true
      )

    assert {:ok, _run} =
             Runtime.start(
               runtime,
               scenario_definition(),
               "expiry-run",
               %{"request" => "deploy"},
               "e5"
             )

    assert {:ok, waiting} = Runtime.poll_and_execute_in(runtime, "e5", "default", "worker")
    assert waiting["status"] == "Waiting"
    wait = waiting["wait"]

    ManualClock.advance(clock, wait["deadline"] - ManualClock.now(clock))

    # the late signal arrives while the wait is still open but past its
    # deadline: it drives the expiry transition instead of applying
    assert {:ok, late} =
             Engine.signal(
               runtime,
               "e5",
               "expiry-run",
               "evt-late",
               wait["occurrence_id"],
               "approval.received",
               "expiry-run",
               %{"approved" => true}
             )

    assert [%{"applied" => false, "event_id" => "evt-late"} | _rest] = late["signal_inbox"]

    persisted = read_run!(store, "e5", "expiry-run")
    assert persisted["status"] == "Completed", "the onExpiry stage is terminal"

    history_kinds = Enum.map(persisted["history"], & &1["kind"])
    assert Enum.count(history_kinds, &(&1 == "waitExpired")) == 1
    assert Enum.count(history_kinds, &(&1 == "WAIT_EXPIRED")) == 1
    assert not Enum.any?(history_kinds, &(&1 == "eventApplied"))

    # a signal on the now-terminal run is fenced; it cannot resurrect anything
    assert {:error, %Error{kind: :unsupported, message: "terminal run is fenced"}} =
             Engine.signal(
               runtime,
               "e5",
               "expiry-run",
               "evt-later",
               wait["occurrence_id"],
               "approval.received",
               "expiry-run",
               %{"approved" => true}
             )

    assert length(read_run!(store, "e5", "expiry-run")["signal_inbox"]) == 1,
           "the fenced signal wrote nothing"

    # the run never publishes and holds no queued work
    assert Recorder.calls(publish_pid) == []

    assert {:ok, nil} =
             FlowkitStore.claim_task_protocol(
               store,
               "e5",
               "default",
               native_protocol(),
               "late-worker",
               ManualClock.now(clock),
               10
             )
  end

  # --- E4 review note: pre-compiled initial binding -------------------------------

  @tag gate: :native_v2
  test "start pre-compiles the initial native binding before create_run", %{
    store: store,
    schema: schema
  } do
    {:ok, clock} = start_supervised({ManualClock, 1_000})
    prepare_pid = recorder!(:prepare)
    publish_pid = recorder!(:publish)

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry:
          Registry.new("handlers-v1", %{
            "prepare.v1" => prepare_handler(prepare_pid),
            "publish.v1" => publish_handler(publish_pid)
          }),
        native_v2: true
      )

    bad_definition =
      scenario_definition()
      |> put_in(
        ["stages", "prepare", "operations", Access.at!(0), "input", "missing"],
        %{"ref" => "$.input.absent"}
      )

    assert {:error, %Error{kind: :invalid_binding}} =
             Runtime.start(runtime, bad_definition, "bad-run", %{"request" => "x"}, "e5")

    assert {:error, %Error{kind: :not_found}} =
             FlowkitStore.read_run(store, %RunKey{namespace: "e5", run_id: "bad-run"})

    assert [] = rows("SELECT 1 FROM #{tbl(schema, "runs")} WHERE run_id='bad-run'"),
           "an invalid initial binding must leave no unpumpable run row"
  end

  test "legacy start pre-resolves the initial input before create_run", %{
    store: store,
    schema: schema
  } do
    {:ok, clock} = start_supervised({ManualClock, 1_000})
    prepare_pid = recorder!(:prepare)
    publish_pid = recorder!(:publish)

    runtime =
      Runtime.new(store,
        clock: ManualClock.clock(clock),
        registry:
          Registry.new("handlers-v1", %{
            "prepare.v1" => prepare_handler(prepare_pid),
            "publish.v1" => publish_handler(publish_pid)
          })
      )

    bad_definition =
      scenario_definition()
      |> put_in(
        ["stages", "prepare", "operations", Access.at!(0), "input", "missing"],
        %{"ref" => "$.input.absent"}
      )

    assert {:error, %Error{kind: :invalid_binding}} =
             Runtime.start(runtime, bad_definition, "bad-legacy-run", %{"request" => "x"}, "e5")

    assert [] = rows("SELECT 1 FROM #{tbl(schema, "runs")} WHERE run_id='bad-legacy-run'"),
           "a legacy invalid initial binding must leave no run row"
  end
end
