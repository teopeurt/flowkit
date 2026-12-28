defmodule FlowkitExec.FlowDefinition do
  @moduledoc """
  Full FlowDefinition interpreter: the Elixir port of the TypeScript reference
  kernel's stage execution (`packages/temporal/src/workflow.ts` over the pure
  `packages/core` transition kernel).

  Semantics ported verbatim:

  - entry epochs — every committed transition increments the epoch; each stage
    entry records its steps under `"<epoch>:<index>"`; a detached orchestration
    whose epoch is stale is superseded, its unfinished tasks are cancelled and
    a late result can never enqueue a command;
  - pure rules, guards and authorization policies with own-property lookup; a
    missing ref fails fast, it never authorizes;
  - human and automatic gates — `gate: auto` steps decide through the named
    rule; a missing rule, a throw or no answer leaves the stage to a human;
  - SLA deadlines — the deadline branch emits the escalation notification
    intent (`operationKey: "sla:<epoch>"`, template from `escalate.notify`,
    channels `[]`) and enqueues the escalation action as a `sla`-origin
    command that may only target a system action;
  - notification intents as data — action and stage-entry notifications are
    recorded on the transition; delivery stays with the consumer
    (`dispatch_notification` handler).

  The interpreter is deterministic: consumer activities (step handlers,
  context resolution, orchestration phases) are supplied as a `Handlers`
  struct, mirroring the TS activities boundary. Ordered observable
  outcomes accumulate as plain string-keyed maps with the same camelCase keys
  the TS reference emits, so parity against
  `test/conformance/fixtures/parity-outcomes.json` is a plain `==`.

  The same interpreter drives the durable runtime (E12): `advance/1` is the
  pure one-step function the scripted `pump/1` and the committed-per-step
  durable pump share, and `export/1`/`restore/3` move the interpreter state
  into and out of the run snapshot losslessly.

  Orchestration phases bridge onto the durable branch engine (E13) through
  three more pure driver hooks the durable pump shares with the scripted
  phases: `plan_job/2` materializes a detached plan (the `wait_planned`
  equivalent), `advance/2` with `{:branch_join, key, outcome}` feeds a
  durable branch join's results into the interpreter in authored order
  (synthesis, gate decision and stale supersession included), and
  `supersede_stale/1` settles orchestration jobs of earlier entry epochs.
  """

  defstruct [
    :definition,
    :subject,
    :handlers,
    :max_automatic,
    :state,
    :sequence,
    :entry_epoch,
    :step_results,
    :sla_deadline,
    :completed,
    :cursor,
    commands: [],
    automatic_transitions: 0,
    orchestrations: %{},
    orchestration_order: [],
    orchestration: %{plan_calls: 0, started: [], synthesized: []},
    events_reversed: []
  ]

  @type t :: %__MODULE__{}
  @default_max_automatic 32
  @hard_limit 64
  @defaults %{max_tasks: 16, max_concurrency: 4, fail_fast: false, max_output_bytes: 65_536}

  defmodule Handlers do
    @moduledoc """
    Consumer-supplied activities for the interpreter. `nil` handlers are only
    valid when the corresponding construct never runs.
    """

    defstruct policies: %{},
              guards: %{},
              rules: %{},
              orchestrators: %{},
              system_step: nil,
              ai_step: nil,
              resolve_context: nil,
              dispatch_notification: nil,
              record_transition: nil,
              record_stage_ready: nil,
              plan: nil,
              task: nil,
              synthesize: nil

    @type t :: %__MODULE__{}
  end

  alias FlowkitExec.FlowDefinition.Definition

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Starts the interpreter (initial entry + SLA arming) and replays the script
  ops. Returns `{:ok, engine}` or `{:error, %{message: message}}` when the
  interpreter itself fails (for example the automatic-transition budget).
  """
  @spec run(map(), [term()], keyword()) :: {:ok, t()} | {:error, %{message: String.t()}}
  def run(input, ops, opts \\ []) do
    with {:ok, engine} <- start(input, opts) do
      replay(engine, ops)
    end
  end

  @doc """
  Builds the interpreter without executing the initial entry. `start/2` boots
  and then drives the initial entry; the durable driver boots a run from the
  persisted snapshot and advances the entry one committed step at a time
  through `advance/1`.
  """
  @spec boot(map(), keyword()) :: t()
  def boot(input, opts \\ []) do
    definition =
      Keyword.get(opts, :definition) ||
        Definition.decode!(input["definition"], input["orders"] || %{})

    handlers =
      Keyword.get(opts, :handlers, nil) ||
        %Handlers{
          system_step: Keyword.get(opts, :system_step),
          ai_step: Keyword.get(opts, :ai_step),
          resolve_context: Keyword.get(opts, :resolve_context)
        }

    max_automatic =
      case Keyword.fetch(opts, :max_automatic_transitions_per_turn) do
        {:ok, value} when is_integer(value) and value > 0 -> value
        _ -> @default_max_automatic
      end

    state = initial_state(definition, input["initialState"])

    %__MODULE__{
      definition: definition,
      subject: input["subject"] || %{},
      handlers: handlers,
      max_automatic: max_automatic,
      state: state,
      sequence: 0,
      entry_epoch: 0,
      step_results: %{},
      sla_deadline: nil,
      completed: Definition.final?(definition, state["stage"]),
      cursor: nil
    }
  end

  @doc "Starts a run: boots the interpreter, runs the initial entry (SLA arming included) and pumps to quiescence."
  @spec start(map(), keyword()) :: {:ok, t()} | {:error, %{message: String.t()}}
  def start(input, opts \\ []) do
    engine = boot(input, opts)

    case run_entry(engine, "initial", nil, nil) do
      {:cont, engine} -> pump(engine)
      {:abort, engine, message} -> {:error, %{message: message, engine: engine}}
    end
  end

  @doc "Applies one script op and pumps the command loop to quiescence."
  @spec step(t(), term()) :: {:ok, t()} | {:error, %{message: String.t()}}
  def step(engine, {:apply, origin, operation_id, command}) do
    envelope = %{
      operationId: operation_id,
      origin: origin,
      command: command,
      completion: %{update_id: operation_id}
    }

    engine = push_command(engine, envelope)
    pump(engine)
  end

  def step(engine, :sla_expire) do
    case advance(engine, :sla_expire) do
      {:cont, engine} -> pump(engine)
      {:parked, engine} -> {:ok, engine}
    end
  end

  def step(engine, :tick_orchestrations) do
    {:cont, engine} = run_orchestrations(engine)
    pump(engine)
  end

  def step(engine, {:wait_planned, key}) do
    # Mirrors the reference driver's "wait until the plan settled" poll: the
    # detached plan materializes here (tasks recorded `running`), still without
    # executing any subagent handler.
    case Map.get(engine.orchestrations, key) do
      %{epoch: epoch, phase: :plan} = job when epoch == engine.entry_epoch ->
        {:ok, plan_phase(engine, job)}

      _ ->
        {:ok, engine}
    end
  end

  def step(engine, :noop), do: {:ok, engine}

  @doc "Ordered observable outcomes accumulated so far."
  @spec events(t()) :: [map()]
  def events(engine), do: Enum.reverse(engine.events_reversed)

  @doc "The state view the TS reference returns from `getState` and updates."
  @spec view(t()) :: map()
  def view(engine) do
    %{
      "state" => engine.state,
      "sequence" => engine.sequence,
      "completed" => engine.completed,
      "nextActions" => Definition.declared_actions(engine.definition, engine.state["stage"]),
      "slaArmed" => sla_armed?(engine),
      "stepResults" => engine.step_results
    }
  end

  @doc "Handler-side orchestration observations (plan calls, started tasks, synthesize inputs)."
  @spec orchestration_summary(t()) :: map()
  def orchestration_summary(engine) do
    summary = engine.orchestration

    %{
      "planCalls" => summary.plan_calls,
      "started" => summary.started,
      "synthesized" => summary.synthesized
    }
  end

  @doc "Whether an SLA deadline is currently armed for the current entry epoch."
  @spec sla_armed?(t()) :: boolean()
  def sla_armed?(%__MODULE__{sla_deadline: %{epoch: epoch}, entry_epoch: current})
      when epoch == current,
      do: true

  def sla_armed?(%__MODULE__{}), do: false

  # ---------------------------------------------------------------------------
  # Pure step function (E12 durable bridge)
  # ---------------------------------------------------------------------------

  @doc """
  Enqueues a consumer command without pumping: the durable driver commits the
  acceptance before the interpreter advances.
  """
  @spec enqueue(t(), {:apply, String.t(), String.t(), map()}) :: t()
  def enqueue(engine, {:apply, origin, operation_id, command}) do
    enqueue(engine, {:apply, origin, operation_id, command}, nil)
  end

  @doc """
  Enqueues a consumer command with authenticated provenance persisted on the
  private envelope outside the user command. Generic callers omit provenance so
  exported snapshots keep their wire shape; the private human Update carries
  the trusted resolver's provenance here.
  """
  @spec enqueue(t(), {:apply, String.t(), String.t(), map()}, map() | nil) :: t()
  def enqueue(engine, {:apply, origin, operation_id, command}, nil) do
    push_command(engine, command_envelope(origin, operation_id, command))
  end

  def enqueue(engine, {:apply, origin, operation_id, command}, provenance)
      when is_map(provenance) do
    push_command(engine, command_envelope(origin, operation_id, command, provenance))
  end

  defp command_envelope(origin, operation_id, command, provenance \\ nil) do
    envelope = %{
      operationId: operation_id,
      origin: origin,
      command: command,
      completion: %{update_id: operation_id}
    }

    if is_map(provenance), do: Map.put(envelope, :provenance, provenance), else: envelope
  end

  @doc "Whether the interpreter has no pending work (parked on a human action, SLA or orchestration)."
  @spec parked?(t()) :: boolean()
  def parked?(%__MODULE__{cursor: nil, commands: []}), do: true
  def parked?(%__MODULE__{}), do: false

  @doc """
  Arms the initial entry cursor without executing it: durable starts drive the
  entry through `advance/1` one committed step at a time.
  """
  @spec begin_entry(t(), String.t()) :: {:cont, t()} | {:parked, t()}
  def begin_entry(%__MODULE__{completed: true} = engine, _reason), do: {:parked, engine}

  def begin_entry(engine, reason) do
    if Definition.final?(engine.definition, engine.state["stage"]) do
      {:parked, %{engine | completed: true}}
    else
      {:cont, put_cursor(engine, reason, nil, nil, 0, %{"entryFacts" => %{}}, [])}
    end
  end

  @doc """
  The pure step function: advances the interpreter by exactly one progress
  unit — one pending command envelope, or one entry step of the entry the
  interpreter is currently inside — and reports whether more work remains.
  The scripted `pump/1` drives advances to quiescence in-process; the durable
  driver commits the snapshot between advances, so a reload resumes at the
  exact same step without re-running committed work.
  """
  @spec advance(t()) :: {:cont, t()} | {:parked, t()} | {:abort, t(), term()}
  def advance(%__MODULE__{cursor: nil, commands: []} = engine), do: {:parked, engine}

  def advance(%__MODULE__{cursor: nil} = engine) do
    [envelope | rest] = engine.commands
    engine = %{engine | commands: rest}

    # envelope processing only resolves or rejects; aborts come from entry
    # steps (the automatic-transition budget) and entry finalization (SLA
    # arming), both advanced on the cursor path
    {:next, engine} = process_envelope(engine, envelope)
    cont_or_parked(engine)
  end

  def advance(%__MODULE__{cursor: cursor} = engine) when cursor != nil do
    stage = Definition.stage!(engine.definition, engine.state["stage"])
    advance_entry(engine, stage.entry || [], cursor)
  end

  @doc """
  Fires the SLA branch once (a consumed or absent deadline parks without
  advancing), or — the E13 durable branch bridge — feeds a branch plan's join
  outcome into the parked interpreter: synthesis (with its gate decision and
  command enqueue) or stale-epoch supersession.
  """
  @spec advance(t(), :sla_expire | {:branch_join, term(), map()}) ::
          {:cont, t()} | {:parked, t()}
  def advance(engine, :sla_expire) do
    armed = sla_armed?(engine)
    {:cont, engine} = sla_branch(engine)

    if armed or engine.commands != [] do
      cont_or_parked(engine)
    else
      {:parked, engine}
    end
  end

  def advance(engine, {:branch_join, key, outcome}) do
    engine = settle_join(engine, key, outcome)
    cont_or_parked(engine)
  end

  defp cont_or_parked(%__MODULE__{cursor: nil, commands: []} = engine) do
    # workflow.ts:571 — the per-turn automatic-transition budget resets once a
    # turn fully drains: the released follow-up entry has run (the cursor is
    # gone) and the command queue is empty. Every park an advance reaches sits
    # after that drain, on the envelope path and at entry finalization alike.
    {:parked, %{engine | automatic_transitions: 0}}
  end

  defp cont_or_parked(engine), do: {:cont, engine}

  defp advance_entry(engine, steps, %{index: index} = cursor) when index >= length(steps) do
    # Entry complete: the entry's automatic commands front the queue (the human
    # update settles only after the last of them settles) and the new stage's
    # SLA arms here, exactly where the scripted flow armed it.
    automatic = attach_completion(cursor.automatic, cursor.completion)
    engine = %{engine | commands: Enum.reverse(automatic) ++ engine.commands, cursor: nil}

    case arm_sla(engine) do
      {:ok, engine} ->
        engine = settle_completion(engine, cursor.completion)
        cont_or_parked(engine)

      {:abort, engine, message} ->
        {:abort, engine, message}
    end
  end

  defp advance_entry(engine, steps, cursor) do
    step = Enum.at(steps, cursor.index)
    key = "#{engine.entry_epoch}:#{cursor.index}"

    case run_step(
           engine,
           step,
           key,
           cursor.index,
           cursor.acc,
           cursor.reason,
           cursor.prior_transition,
           cursor.completion,
           cursor.automatic
         ) do
      {:cont, engine, acc, automatic} ->
        engine =
          put_cursor(
            engine,
            cursor.reason,
            cursor.prior_transition,
            cursor.completion,
            cursor.index + 1,
            acc,
            automatic
          )

        {:cont, engine}

      {:abort, engine, message} ->
        {:abort, engine, message}
    end
  end

  # workflow.ts: the human update's completion is transferred onto the last
  # automatic command of the follow-up entry (it resolves when that command
  # settles); otherwise it settles now.
  defp settle_completion(engine, completion) do
    transferred =
      completion != nil and Enum.any?(engine.commands, &(&1.completion == completion))

    if transferred, do: engine, else: resolve_completion(engine, completion)
  end

  defp resolve_completion(engine, completion) do
    if completion do
      emit(engine, %{
        "t" => "applied",
        "updateId" => completion.update_id,
        "view" => view(engine)
      })
    else
      engine
    end
  end

  # ---------------------------------------------------------------------------
  # Durable snapshot: export/restore of the interpreter state
  # ---------------------------------------------------------------------------

  @doc """
  Serializes the interpreter state — everything except the pinned definition
  (the run snapshot's `kernel_definition`) and the handlers (re-registered
  consumer activities) — as a JSON-safe camelCase map for the run snapshot's
  `projections.kernelState` native field.
  """
  @spec export(t()) :: map()
  def export(%__MODULE__{} = engine) do
    %{
      "phase" => phase(engine),
      "state" => engine.state,
      "subject" => engine.subject,
      "sequence" => engine.sequence,
      "entryEpoch" => engine.entry_epoch,
      "completed" => engine.completed,
      "stepResults" => engine.step_results,
      "slaMs" => engine.sla_deadline && engine.sla_deadline[:ms],
      "slaEpoch" => engine.sla_deadline && engine.sla_deadline[:epoch],
      "automaticTransitions" => engine.automatic_transitions,
      "maxAutomatic" => engine.max_automatic,
      "commands" => Enum.map(engine.commands, &export_envelope/1),
      "cursor" => engine.cursor && export_cursor(engine.cursor),
      "orchestrations" =>
        Map.new(engine.orchestrations, fn {key, job} -> {key, export_job(job)} end),
      "orchestrationOrder" => engine.orchestration_order,
      "orchestration" => export_summary(engine.orchestration),
      "events" => Enum.reverse(engine.events_reversed)
    }
  end

  @doc """
  Restores an interpreter from its exported state, the decoded pinned
  definition and the re-registered handlers. Lossless against `export/1`.
  """
  @spec restore(map(), Definition.t(), Handlers.t()) :: t()
  def restore(state, definition, handlers) do
    %__MODULE__{
      definition: definition,
      subject: state["subject"] || %{},
      handlers: handlers,
      max_automatic: state["maxAutomatic"] || @default_max_automatic,
      state: state["state"],
      sequence: state["sequence"] || 0,
      entry_epoch: state["entryEpoch"] || 0,
      step_results: state["stepResults"] || %{},
      sla_deadline:
        state["slaMs"] &&
          %{
            ms: state["slaMs"],
            epoch: state["slaEpoch"] || state["entryEpoch"] || 0
          },
      completed: state["completed"] || false,
      cursor: state["cursor"] && restore_cursor(state["cursor"]),
      commands: Enum.map(state["commands"] || [], &restore_envelope/1),
      automatic_transitions: state["automaticTransitions"] || 0,
      orchestrations:
        Map.new(state["orchestrations"] || %{}, fn {key, job} -> {key, restore_job(job)} end),
      orchestration_order: state["orchestrationOrder"] || [],
      orchestration: restore_summary(state["orchestration"]),
      events_reversed: Enum.reverse(state["events"] || [])
    }
  end

  defp phase(%__MODULE__{completed: true}), do: "completed"
  defp phase(%__MODULE__{cursor: cursor}) when cursor != nil, do: "entry"
  defp phase(%__MODULE__{commands: [_ | _]}), do: "pump"
  defp phase(%__MODULE__{orchestration_order: [_ | _]}), do: "orchestration"

  defp phase(%__MODULE__{sla_deadline: %{epoch: epoch}, entry_epoch: current})
       when epoch == current,
       do: "sla"

  defp phase(%__MODULE__{}), do: "human"

  defp export_envelope(envelope) do
    exported = %{
      "operationId" => envelope.operationId,
      "origin" => envelope.origin,
      "command" => envelope.command,
      "completion" => envelope.completion && %{"updateId" => envelope.completion.update_id}
    }

    case Map.get(envelope, :provenance) do
      nil -> exported
      provenance -> Map.put(exported, "provenance", provenance)
    end
  end

  defp export_cursor(cursor) do
    %{
      "reason" => cursor.reason,
      "priorTransition" => cursor.prior_transition,
      "completion" => cursor.completion && %{"updateId" => cursor.completion.update_id},
      "index" => cursor.index,
      "acc" => cursor.acc,
      "automatic" => Enum.map(cursor.automatic, &export_envelope/1)
    }
  end

  defp export_job(job) do
    %{
      "key" => job.key,
      "epoch" => job.epoch,
      "index" => job.index,
      "step" => %{
        "kind" => job.step.kind,
        "ref" => job.step.ref,
        "gate" => job.step.gate,
        "decide" => job.step.decide
      },
      "registration" => job.registration,
      "limits" => %{
        "maxTasks" => job.limits.max_tasks,
        "maxConcurrency" => job.limits.max_concurrency,
        "failFast" => job.limits.fail_fast,
        "maxOutputBytes" => job.limits.max_output_bytes
      },
      "baseFacts" => job.base_facts,
      "startState" => job.start_state,
      "reason" => job.reason,
      "priorTransition" => job.prior_transition,
      "phase" => Atom.to_string(job.phase),
      "tasks" => job.tasks
    }
  end

  defp export_summary(summary) do
    %{
      "planCalls" => summary.plan_calls,
      "started" => summary.started,
      "synthesized" => summary.synthesized
    }
  end

  defp restore_cursor(cursor) do
    %{
      reason: cursor["reason"],
      prior_transition: cursor["priorTransition"],
      completion: restore_completion(cursor["completion"]),
      index: cursor["index"],
      acc: cursor["acc"] || %{"entryFacts" => %{}},
      automatic: Enum.map(cursor["automatic"] || [], &restore_envelope/1)
    }
  end

  defp restore_envelope(envelope) do
    restored = %{
      operationId: envelope["operationId"],
      origin: envelope["origin"],
      command: envelope["command"],
      completion: restore_completion(envelope["completion"])
    }

    case Map.get(envelope, "provenance") do
      nil -> restored
      provenance -> Map.put(restored, :provenance, provenance)
    end
  end

  defp restore_completion(nil), do: nil
  defp restore_completion(%{"updateId" => update_id}), do: %{update_id: update_id}

  defp restore_job(job) do
    %{
      key: job["key"],
      epoch: job["epoch"],
      index: job["index"],
      step: %{
        kind: job["step"]["kind"],
        ref: job["step"]["ref"],
        gate: job["step"]["gate"],
        decide: job["step"]["decide"]
      },
      registration: job["registration"],
      limits: %{
        max_tasks: job["limits"]["maxTasks"],
        max_concurrency: job["limits"]["maxConcurrency"],
        fail_fast: job["limits"]["failFast"],
        max_output_bytes: job["limits"]["maxOutputBytes"]
      },
      base_facts: job["baseFacts"],
      start_state: job["startState"],
      reason: job["reason"],
      prior_transition: job["priorTransition"],
      phase: String.to_existing_atom(job["phase"]),
      tasks: job["tasks"] || []
    }
  end

  defp restore_summary(nil), do: %{plan_calls: 0, started: [], synthesized: []}

  defp restore_summary(summary) do
    %{
      plan_calls: summary["planCalls"] || 0,
      started: summary["started"] || [],
      synthesized: summary["synthesized"] || []
    }
  end

  # step/2's error arm is reachable (a transition whose target stage arms an
  # invalid SLA duration aborts the pump, proven by the parity replay control);
  # dialyzer's inferred success typing for the private call graph is
  # over-narrow here, hence the suppressed pattern_match.
  @dialyzer {:nowarn_function, [replay: 2]}

  defp replay(engine, ops) do
    Enum.reduce_while(ops, {:ok, engine}, fn
      op, {:ok, engine} ->
        case step(engine, op) do
          {:ok, engine} -> {:cont, {:ok, engine}}
          {:error, error} -> {:halt, {:error, error}}
        end

      _op, error ->
        {:halt, error}
    end)
  end

  # ---------------------------------------------------------------------------
  # Initial state (buildInitialState)
  # ---------------------------------------------------------------------------

  defp initial_state(definition, overrides) do
    stage_name = (overrides && overrides["stage"]) || definition.initial_stage
    stage = Definition.stage!(definition, stage_name)

    base_tracks = Map.new(definition.tracks, fn {name, track} -> {name, track.initial} end)
    tracks = Map.merge(base_tracks, (overrides && overrides["tracks"]) || %{})
    validate_tracks!(definition, tracks)

    pending_role =
      if overrides == nil or not Map.has_key?(overrides, "pendingRole") do
        stage_pending_role(stage)
      else
        overrides["pendingRole"]
      end

    %{
      "stage" => stage_name,
      "status" => (overrides && overrides["status"]) || definition.initial_status || "pending",
      "pendingRole" => pending_role,
      "tracks" => tracks
    }
  end

  defp stage_pending_role(stage), do: Definition.pending_role(stage)

  # ---------------------------------------------------------------------------
  # Entry execution (runEntry) — cursor-based, one resumable step at a time
  # ---------------------------------------------------------------------------

  defp run_entry(engine, reason, prior_transition, completion) do
    stage = engine.state["stage"]

    if Definition.final?(engine.definition, stage) do
      {:cont, %{engine | completed: true}}
    else
      engine =
        put_cursor(engine, reason, prior_transition, completion, 0, %{"entryFacts" => %{}}, [])

      drive_entry(engine)
    end
  end

  # Drives the current entry (and everything it releases) to quiescence
  # in-process — the scripted semantics. The durable driver runs the same
  # `advance/1` steps one commit at a time instead.
  defp drive_entry(engine) do
    case advance(engine) do
      {:cont, engine} -> drive_entry(engine)
      {:parked, engine} -> {:cont, engine}
      {:abort, engine, message} -> {:abort, engine, message}
    end
  end

  defp put_cursor(engine, reason, prior_transition, completion, index, acc, automatic) do
    %{
      engine
      | cursor: %{
          reason: reason,
          prior_transition: prior_transition,
          completion: completion,
          index: index,
          acc: acc,
          automatic: automatic
        }
    }
  end

  # workflow.ts: `automaticCommands.at(-1)!.completion = completion` — the human
  # update settles only after the last automatic command of the entry settles.
  defp attach_completion(automatic, completion)

  defp attach_completion([], _completion), do: []

  defp attach_completion(automatic, nil), do: automatic

  defp attach_completion(automatic, completion) do
    List.update_at(automatic, -1, fn envelope -> Map.put(envelope, :completion, completion) end)
  end

  defp run_step(
         engine,
         %{kind: "system"} = step,
         key,
         index,
         acc,
         reason,
         prior_transition,
         _completion,
         automatic
       ) do
    input = %{
      entry_epoch: engine.entry_epoch,
      step_index: index,
      ref: step.ref,
      state: engine.state,
      reason: reason,
      prior_transition: prior_transition
    }

    case engine.handlers.system_step.(input) do
      {:ok, output} ->
        result = %{
          "ref" => step.ref,
          "kind" => "system",
          "status" => "completed",
          "entryEpoch" => engine.entry_epoch,
          "output" => output
        }

        engine =
          emit(engine, %{
            "t" => "system_step",
            "entryEpoch" => engine.entry_epoch,
            "stepIndex" => index,
            "ref" => step.ref
          })

        engine = put_step_result(engine, key, result)
        {:cont, engine, merge_facts(acc, output), automatic}

      {:error, message} ->
        # An unhandled system-step failure fails the interpreter, like the TS workflow task.
        {:abort, engine, message}
    end
  end

  defp run_step(
         engine,
         %{kind: "ai"} = step,
         key,
         index,
         acc,
         reason,
         prior_transition,
         _completion,
         automatic
       ) do
    input = %{
      entry_epoch: engine.entry_epoch,
      step_index: index,
      ref: step.ref,
      state: engine.state,
      reason: reason,
      prior_transition: prior_transition
    }

    case engine.handlers.ai_step.(input) do
      {:ok, output} ->
        result = %{
          "ref" => step.ref,
          "kind" => "ai",
          "status" => "completed",
          "entryEpoch" => engine.entry_epoch,
          "output" => output
        }

        engine =
          emit(engine, %{
            "t" => "ai_step",
            "entryEpoch" => engine.entry_epoch,
            "stepIndex" => index,
            "ref" => step.ref
          })

        engine = put_step_result(engine, key, result)

        case auto_gate(engine, step, key, acc["entryFacts"], output, automatic) do
          {:cont, engine, automatic} -> {:cont, engine, merge_facts(acc, output), automatic}
          {:abort, engine, message} -> {:abort, engine, message}
        end

      {:error, _message} ->
        result = %{
          "ref" => step.ref,
          "kind" => "ai",
          "status" => "degraded_to_human",
          "entryEpoch" => engine.entry_epoch
        }

        {:cont, put_step_result(engine, key, result), acc, automatic}
    end
  end

  defp run_step(
         engine,
         %{kind: "orchestrate"} = step,
         key,
         index,
         acc,
         reason,
         prior_transition,
         _completion,
         automatic
       ) do
    case own_ref(engine.handlers.orchestrators, step.ref) do
      nil ->
        result = %{
          "ref" => step.ref,
          "kind" => "orchestrate",
          "status" => "degraded_to_human",
          "entryEpoch" => engine.entry_epoch
        }

        {:cont, put_step_result(engine, key, result), acc, automatic}

      registration ->
        # The orchestration is detached: the step records `running` with no task
        # progress and returns immediately, exactly like the TS interpreter's
        # non-blocking start. The plan materializes on `wait_planned` and the
        # rest runs on `tick_orchestrations`.
        result = %{
          "ref" => step.ref,
          "kind" => "orchestrate",
          "status" => "running",
          "entryEpoch" => engine.entry_epoch,
          "tasks" => []
        }

        job = %{
          key: key,
          epoch: engine.entry_epoch,
          index: index,
          step: step,
          registration: registration,
          limits: orchestration_limits(registration),
          base_facts: acc["entryFacts"],
          start_state: engine.state,
          reason: reason,
          prior_transition: prior_transition,
          phase: :plan,
          tasks: []
        }

        {:cont, add_orchestration(put_step_result(engine, key, result), job), acc, automatic}
    end
  end

  defp run_step(
         engine,
         %{kind: "rule"} = step,
         _key,
         index,
         acc,
         _reason,
         prior_transition,
         _completion,
         automatic
       ) do
    case own_ref(engine.handlers.rules, step.ref) do
      nil ->
        {:cont, engine, acc, automatic}

      rule ->
        context = %{
          "definition" => engine.definition,
          "state" => engine.state,
          "subject" => subject_metadata(engine),
          "facts" => acc["entryFacts"],
          "priorTransition" => prior_transition
        }

        case rule_action(rule, context) do
          nil ->
            {:cont, engine, acc, automatic}

          action ->
            if engine.automatic_transitions >= engine.max_automatic do
              {:abort, engine, "Automatic transition limit exceeded."}
            else
              engine = %{engine | automatic_transitions: engine.automatic_transitions + 1}

              envelope = %{
                operationId: "rule:#{engine.entry_epoch}:#{index}",
                origin: "rule",
                command: %{"action" => action, "actorId" => "system"},
                completion: nil
              }

              {:cont, engine, acc, [envelope | automatic]}
            end
        end
    end
  end

  defp run_step(_engine, step, _key, _index, _acc, _reason, _prior, _completion, _automatic) do
    raise ArgumentError, "unsupported entry step kind #{inspect(step.kind)}"
  end

  defp merge_facts(acc, output) do
    if is_map(output) and not is_struct(output) do
      Map.update!(acc, "entryFacts", &Map.merge(&1, output))
    else
      acc
    end
  end

  # Auto gate on an AI step: `gate: auto` + `decide` may release a system action.
  defp auto_gate(engine, step, key, entry_facts, output, automatic) do
    if step.gate == "auto" and step.decide != nil do
      rule = own_ref(engine.handlers.rules, step.decide)

      action =
        rule_action(rule, %{
          "definition" => engine.definition,
          "state" => engine.state,
          "subject" => subject_metadata(engine),
          "facts" => entry_facts,
          "priorTransition" => nil,
          "gatedOutput" => output
        })

      cond do
        action == nil ->
          engine =
            update_step_result(engine, key, fn result ->
              Map.put(result, "gateDecision", %{"outcome" => "human"})
            end)

          {:cont, engine, automatic}

        engine.automatic_transitions >= engine.max_automatic ->
          {:abort, engine, "Automatic transition limit exceeded."}

        true ->
          engine = %{engine | automatic_transitions: engine.automatic_transitions + 1}

          engine =
            update_step_result(engine, key, fn result ->
              Map.put(result, "gateDecision", %{"outcome" => "auto", "action" => action})
            end)

          index = String.to_integer(List.last(String.split(key, ":")))

          envelope = %{
            operationId: "gate:#{engine.entry_epoch}:#{index}",
            origin: "rule",
            command: %{"action" => action, "actorId" => "system"},
            completion: nil
          }

          {:cont, engine, [envelope | automatic]}
      end
    else
      {:cont, engine, automatic}
    end
  end

  defp rule_action(nil, _context), do: nil

  defp rule_action(rule, context) do
    run =
      case rule do
        %{"run" => run} -> run
        %{run: run} -> run
        _ -> nil
      end

    if is_function(run, 1) do
      safe_apply(run, context)
    end
  end

  # Fail closed: a throwing rule is treated as "no answer" (gate decision human).
  defp safe_apply(run, context) do
    run.(context)
  catch
    _kind, _reason -> nil
  end

  defp own_ref(registry, name) when is_map(registry) do
    if Map.has_key?(registry, name), do: Map.get(registry, name)
  end

  defp own_ref(_registry, _name), do: nil

  # ---------------------------------------------------------------------------
  # Orchestration (detached; the plan materializes on `wait_planned`, the rest
  # of the phases run on `tick_orchestrations`; stale epochs are superseded at
  # tick time without invoking any handler)
  # ---------------------------------------------------------------------------

  defp plan_phase(engine, job) do
    engine = bump_plan_calls(engine)

    case engine.handlers.plan.(%{
           ref: job.step.ref,
           entry_epoch: job.epoch,
           step_index: job.index
         }) do
      {:ok, %{"tasks" => tasks}} ->
        case plan_problem(tasks, job.registration, job.limits.max_tasks) do
          nil ->
            # The TS worker launches subagents immediately after the plan
            # returns, so launched tasks are recorded `running` in launch order.
            task_states =
              Enum.map(tasks, fn task ->
                %{"id" => task["id"], "agent" => task["agent"], "status" => "running"}
              end)

            engine =
              update_step_result(engine, job.key, fn result ->
                Map.put(result, "tasks", task_states)
              end)

            engine =
              Enum.reduce(tasks, engine, fn task, engine -> record_started(engine, task["id"]) end)

            put_job(engine, %{job | phase: :tasks, tasks: tasks})

          _problem ->
            degrade_orchestration(engine, job)
        end

      {:error, _message} ->
        degrade_orchestration(engine, job)
    end
  end

  defp degrade_step(engine, key) do
    update_step_result(engine, key, fn result -> %{result | "status" => "degraded_to_human"} end)
  end

  defp orchestration_limits(registration) do
    get = fn key, default ->
      value = registration[key] || registration[Atom.to_string(key)]
      if value == nil, do: default, else: value
    end

    %{
      max_tasks: min(get.(:maxTasks, @defaults.max_tasks), @hard_limit),
      max_concurrency: min(get.(:maxConcurrency, @defaults.max_concurrency), @hard_limit),
      fail_fast: get.(:failFast, @defaults.fail_fast) == true,
      max_output_bytes: get.(:maxOutputBytes, @defaults.max_output_bytes)
    }
  end

  defp plan_problem(tasks, registration, max_tasks) do
    cond do
      not is_list(tasks) ->
        "plan did not return a task list"

      length(tasks) > max_tasks ->
        "plan has #{length(tasks)} tasks, more than the limit of #{max_tasks}"

      true ->
        agents = registration[:agents] || registration["agents"] || []
        plan_task_problem(tasks, agents, MapSet.new())
    end
  end

  defp plan_task_problem([], _agents, _seen), do: nil

  defp plan_task_problem([task | rest], agents, seen) do
    cond do
      not is_map(task) or not is_binary(task["id"]) or task["id"] == "" ->
        "plan task has no id"

      MapSet.member?(seen, task["id"]) ->
        ~s(plan repeats task id "#{task["id"]}")

      not is_binary(task["agent"]) or task["agent"] not in agents ->
        ~s(plan names unknown agent "#{task["agent"]}")

      true ->
        plan_task_problem(rest, agents, MapSet.put(seen, task["id"]))
    end
  end

  defp add_orchestration(engine, job) do
    %{
      engine
      | orchestrations: Map.put(engine.orchestrations, job.key, job),
        orchestration_order: engine.orchestration_order ++ [job.key]
    }
  end

  defp put_job(engine, job),
    do: %{engine | orchestrations: Map.put(engine.orchestrations, job.key, job)}

  defp run_orchestrations(engine) do
    engine.orchestration_order
    |> Enum.reduce(engine, fn key, engine ->
      case Map.get(engine.orchestrations, key) do
        %{epoch: epoch} = job ->
          cond do
            epoch != engine.entry_epoch ->
              # A stale orchestration settles like the TS cancelled scope: the
              # step is superseded, unfinished tasks cancelled, no handler runs.
              engine = supersede_orchestration_result(engine, key)
              remove_orchestration(engine, key)

            job.phase == :plan ->
              e2 = plan_phase(engine, job)
              run_orchestration(e2, e2.orchestrations[key])

            true ->
              run_orchestration(engine, job)
          end

        nil ->
          engine
      end
    end)
    |> then(fn engine -> {:cont, engine} end)
  end

  defp run_orchestration(engine, job) do
    {engine, results} = run_orchestration_tasks(engine, job, job.tasks, %{})

    ordered =
      Enum.map(job.tasks, fn task ->
        Map.get(results, task["id"]) ||
          %{"id" => task["id"], "agent" => task["agent"], "status" => "cancelled"}
      end)

    synthesize_results(engine, job, ordered)
  end

  # The reference runs the planned tasks through a bounded worker pool; the
  # scripted model launches them sequentially in authored order. A fail-fast
  # failure stops launching (workflow.ts:317): the in-flight sibling and every
  # not-yet-started task settle cancelled through the cancelled fan-out scope
  # and no further task handler runs.
  defp run_orchestration_tasks(engine, _job, [], results), do: {engine, results}

  defp run_orchestration_tasks(engine, job, [task | rest], results) do
    engine = mark_task(engine, job, task["id"], "running")

    case engine.handlers.task.(%{
           task_id: task["id"],
           agent: task["agent"],
           entry_epoch: job.epoch,
           step_index: job.index
         }) do
      {:ok, output} ->
        engine = mark_task(engine, job, task["id"], "completed", output_ref(output))
        results = Map.put(results, task["id"], task_result(task, "completed", output))
        run_orchestration_tasks(engine, job, rest, results)

      {:error, message} ->
        engine = mark_task(engine, job, task["id"], "failed")
        results = Map.put(results, task["id"], task_result(task, "failed", %{"error" => message}))

        if job.limits.fail_fast do
          {mark_remaining_cancelled(engine, job), results}
        else
          run_orchestration_tasks(engine, job, rest, results)
        end

      :cancelled ->
        engine = mark_task(engine, job, task["id"], "cancelled")
        results = Map.put(results, task["id"], task_result(task, "cancelled", nil))
        run_orchestration_tasks(engine, job, rest, results)
    end
  end

  # The synthesis tail shared by the scripted task loop and the durable branch
  # join (E13): statuses recorded, the synthesize handler runs, the output size
  # limit degrades, completion (with its auto gate) finishes the job.
  defp synthesize_results(engine, job, ordered) do
    engine = record_synthesized(engine, ordered)

    case engine.handlers.synthesize.(%{
           results: ordered,
           entry_epoch: job.epoch,
           step_index: job.index
         }) do
      {:ok, %{"output" => output}} ->
        cond do
          output != nil and utf8_size(output) > job.limits.max_output_bytes ->
            degrade_orchestration(engine, job)

          true ->
            complete_orchestration(engine, job, output, ordered)
        end

      {:ok, _} ->
        degrade_orchestration(engine, job)

      {:error, _message} ->
        degrade_orchestration(engine, job)
    end
  end

  defp task_result(task, status, extra) do
    base = %{"id" => task["id"], "agent" => task["agent"], "status" => status}
    if extra == nil, do: base, else: Map.merge(base, extra)
  end

  defp complete_orchestration(engine, job, output, ordered) do
    engine =
      update_step_result(engine, job.key, fn result ->
        Map.merge(result, %{"status" => "completed", "output" => output})
      end)

    engine = remove_orchestration(engine, job.key)

    if job.step.gate != "auto" or job.step.decide == nil do
      engine
    else
      decider = own_ref(engine.handlers.rules, job.step.decide)

      action =
        rule_action(decider, %{
          "definition" => engine.definition,
          "state" => job.start_state,
          "subject" => subject_metadata(engine),
          "facts" => merge_facts_maps(job.base_facts, output),
          "priorTransition" => job.prior_transition,
          "gatedOutput" => output,
          "tasks" =>
            Enum.map(ordered, fn task ->
              %{"id" => task["id"], "agent" => task["agent"], "status" => task["status"]}
            end)
        })

      cond do
        action == nil ->
          update_step_result(engine, job.key, fn result ->
            Map.put(result, "gateDecision", %{"outcome" => "human"})
          end)

        engine.automatic_transitions >= engine.max_automatic ->
          update_step_result(engine, job.key, fn result ->
            Map.put(result, "gateDecision", %{"outcome" => "human"})
          end)

        true ->
          engine = %{engine | automatic_transitions: engine.automatic_transitions + 1}

          engine =
            update_step_result(engine, job.key, fn result ->
              Map.put(result, "gateDecision", %{"outcome" => "auto", "action" => action})
            end)

          envelope = %{
            operationId: "orch:#{job.epoch}:#{job.index}",
            origin: "rule",
            command: %{"action" => action, "actorId" => "system"},
            completion: nil
          }

          push_command(engine, envelope)
      end
    end
  end

  defp degrade_orchestration(engine, job) do
    engine |> degrade_step(job.key) |> remove_orchestration(job.key)
  end

  defp output_ref(%{"outputRef" => ref}) when is_binary(ref), do: ref
  defp output_ref(_), do: nil

  defp mark_task(engine, job, task_id, status, output_ref \\ nil) do
    update_step_result(engine, job.key, fn result ->
      tasks =
        Enum.map(result["tasks"] || [], fn task ->
          if task["id"] == task_id do
            if output_ref do
              Map.put(task, "status", status) |> Map.put("outputRef", output_ref)
            else
              Map.put(task, "status", status)
            end
          else
            task
          end
        end)

      Map.put(result, "tasks", tasks)
    end)
  end

  defp mark_remaining_cancelled(engine, job) do
    update_step_result(engine, job.key, fn result ->
      tasks =
        Enum.map(result["tasks"] || [], fn task ->
          if task["status"] in ["pending", "running"],
            do: Map.put(task, "status", "cancelled"),
            else: task
        end)

      Map.put(result, "tasks", tasks)
    end)
  end

  defp bump_plan_calls(engine) do
    %{engine | orchestration: Map.update!(engine.orchestration, :plan_calls, &(&1 + 1))}
  end

  defp record_started(engine, task_id) do
    %{engine | orchestration: Map.update!(engine.orchestration, :started, &(&1 ++ [task_id]))}
  end

  defp record_synthesized(engine, ordered) do
    statuses = Enum.map(ordered, fn task -> %{"id" => task["id"], "status" => task["status"]} end)

    %{
      engine
      | orchestration: Map.update!(engine.orchestration, :synthesized, &(&1 ++ [statuses]))
    }
  end

  defp utf8_size(value) when is_binary(value), do: byte_size(value)
  defp utf8_size(value), do: byte_size(Jason.encode!(value))

  defp merge_facts_maps(a, b) when is_map(a) and is_map(b), do: Map.merge(a, b)
  defp merge_facts_maps(a, _) when is_map(a), do: a
  defp merge_facts_maps(_, b) when is_map(b), do: b
  defp merge_facts_maps(_, _), do: %{}

  # ---------------------------------------------------------------------------
  # SLA
  # ---------------------------------------------------------------------------

  defp arm_sla(engine) do
    stage = Definition.stage(engine.definition, engine.state["stage"])
    sla = stage && stage.sla

    cond do
      sla == nil ->
        {:ok, %{engine | sla_deadline: nil}}

      parse_sla_duration(sla.after) == nil ->
        {:abort, engine, "Invalid SLA duration \"#{sla.after}\"."}

      true ->
        duration = parse_sla_duration(sla.after)

        # workflow.ts:454 — the deadline anchors at the arm moment, per entry
        # epoch; the epoch tag keeps a stale deadline from arming a later entry.
        engine = %{engine | sla_deadline: %{ms: duration, epoch: engine.entry_epoch}}

        if engine.handlers.record_stage_ready do
          _ =
            engine.handlers.record_stage_ready.(%{
              entry_epoch: engine.entry_epoch,
              sla_ms: duration
            })
        end

        {:ok,
         emit(engine, %{
           "t" => "stage_ready",
           "entryEpoch" => engine.entry_epoch,
           "slaMs" => duration
         })}
    end
  end

  defp sla_branch(engine) do
    stage = Definition.stage(engine.definition, engine.state["stage"])
    sla = stage && stage.sla
    armed = sla_armed?(engine)
    engine = %{engine | sla_deadline: nil}

    if armed do
      engine =
        if sla && sla.escalate.notify do
          intent = %{
            "operationKey" => "sla:#{engine.entry_epoch}",
            "template" => sla.escalate.notify,
            "channels" => []
          }

          if engine.handlers.dispatch_notification do
            _ = engine.handlers.dispatch_notification.(intent)
            engine
          else
            engine
          end
          |> emit(%{
            "t" => "sla_notification",
            "operationKey" => intent["operationKey"],
            "template" => intent["template"],
            "channels" => intent["channels"]
          })
        else
          engine
        end

      engine =
        if sla && sla.escalate.action do
          envelope = %{
            operationId: "sla:#{engine.entry_epoch}",
            origin: "sla",
            command: %{"action" => sla.escalate.action, "actorId" => "system"},
            completion: nil
          }

          push_command(engine, envelope)
        else
          engine
        end

      {:cont, engine}
    else
      # No armed deadline: a stale expiry cannot advance anything.
      {:cont, engine}
    end
  end

  # ---------------------------------------------------------------------------
  # Durable branch bridge (E13): pure driver hooks the durable pump shares
  # with the scripted orchestration phases
  # ---------------------------------------------------------------------------

  @doc """
  Materializes a detached orchestration plan (the `wait_planned` equivalent):
  the plan handler runs, the planned tasks are validated against the
  orchestrator registration and recorded `running` in launch order. A job
  whose epoch is stale, already materialized or unknown is left untouched.
  """
  @spec plan_job(t(), term()) :: t()
  def plan_job(%__MODULE__{} = engine, key) do
    case Map.get(engine.orchestrations, key) do
      %{epoch: epoch, phase: :plan} = job when epoch == engine.entry_epoch ->
        plan_phase(engine, job)

      _ ->
        engine
    end
  end

  @doc """
  Feeds a durable branch join's outcome into the interpreter: the authored
  task order of the plan drives the per-task results (branch values become
  completed outputs, `error` maps failed results), synthesis runs through the
  interpreter's synthesize handler, and a stale-epoch job is superseded
  instead — its branch results can never enqueue a command.
  """
  @spec settle_join(t(), term(), map()) :: t()
  def settle_join(%__MODULE__{} = engine, key, outcome) when is_map(outcome) do
    case Map.get(engine.orchestrations, key) do
      %{epoch: epoch} when epoch != engine.entry_epoch ->
        engine |> supersede_orchestration_result(key) |> remove_orchestration(key)

      %{phase: :plan} ->
        settle_join(plan_job(engine, key), key, outcome)

      %{phase: :tasks} = job ->
        by_task = outcome["branches"] || %{}

        ordered =
          Enum.map(job.tasks, fn task ->
            case by_task[task["id"]] do
              %{"error" => cause} ->
                task_result(task, "failed", %{"error" => cause})

              value when is_map(value) ->
                task_result(task, "completed", value)

              _ ->
                %{"id" => task["id"], "agent" => task["agent"], "status" => "cancelled"}
            end
          end)

        engine =
          Enum.reduce(ordered, engine, fn result, engine ->
            mark_task(engine, job, result["id"], result["status"], result["outputRef"])
          end)

        synthesize_results(engine, job, ordered)

      _ ->
        engine
    end
  end

  @doc "Supersedes every orchestration job of an earlier entry epoch (cancelled scope)."
  @spec supersede_stale(t()) :: t()
  def supersede_stale(%__MODULE__{} = engine) do
    Enum.reduce(engine.orchestration_order, engine, fn key, engine ->
      case Map.get(engine.orchestrations, key) do
        %{epoch: epoch} when epoch != engine.entry_epoch ->
          engine |> supersede_orchestration_result(key) |> remove_orchestration(key)

        _ ->
          engine
      end
    end)
  end

  defp parse_sla_duration(input) when is_binary(input) do
    parts = Regex.scan(~r/(\d+)(ms|s|m|h|d)/, input, capture: :all_but_first)
    joined = Enum.map_join(parts, "", &Enum.join/1)

    if joined == input do
      units = %{"ms" => 1, "s" => 1000, "m" => 60_000, "h" => 3_600_000, "d" => 86_400_000}

      total =
        Enum.reduce(parts, 0, fn [digits, unit], total ->
          total + String.to_integer(digits) * units[unit]
        end)

      if total > 0, do: total
    end
  end

  defp parse_sla_duration(_), do: nil

  # ---------------------------------------------------------------------------
  # Command loop
  # ---------------------------------------------------------------------------

  defp push_command(engine, envelope), do: %{engine | commands: engine.commands ++ [envelope]}

  defp pump(engine) do
    case advance(engine) do
      {:cont, engine} -> pump(engine)
      {:parked, engine} -> {:ok, engine}
      {:abort, engine, message} -> {:error, %{message: message, engine: engine}}
    end
  end

  defp expected_kind("human"), do: "human"
  defp expected_kind("signal"), do: "signal"
  defp expected_kind(_), do: "system"

  # workflow.ts:531 — a signal-origin command's caller actorId is an ingress
  # hint only: it is stripped before the context resolution, whose actor is
  # authoritative and re-stamped onto the command for the transition.
  defp strip_caller_identity(%{origin: "signal", command: command} = envelope),
    do: %{envelope | command: Map.delete(command, "actorId")}

  defp strip_caller_identity(envelope), do: envelope

  defp process_envelope(engine, envelope) do
    envelope = strip_caller_identity(envelope)
    stage = engine.state["stage"]
    action_name = envelope.command["action"]
    action = Definition.action_definition(engine.definition, stage, action_name)
    kind = (action && action.kind) || "human"
    expected = expected_kind(envelope.origin)

    if action == nil or kind != expected do
      message =
        ~s(Action "#{action_name}" is not a valid #{expected} action from stage "#{stage}".)

      engine = reject(engine, envelope, message)
      {:next, engine}
    else
      engine = emit_command_resolved(engine, envelope)

      case resolve_context(engine, envelope) do
        {:error, message} ->
          engine = reject(engine, envelope, message)
          {:next, engine}

        {:ok, context} ->
          prior_result = context["priorResult"]

          cond do
            prior_result ->
              engine = %{engine | state: prior_result["state"]}
              engine = resolve_completion(engine, envelope.completion)
              {:next, engine}

            envelope.origin in ["human", "signal"] and
                (context["actor"] == nil or
                   context["actor"]["organizationId"] != organization_id(engine)) ->
              engine =
                reject(
                  engine,
                  envelope,
                  "Actor organization does not match the workflow subject organization."
                )

              {:next, engine}

            true ->
              resolved_command =
                if envelope.origin in ["human", "signal"] and context["actor"] do
                  Map.put(envelope.command, "actorId", context["actor"]["id"])
                else
                  envelope.command
                end

              case transition(engine, resolved_command, context) do
                {:ok, outcome} ->
                  apply_transition(engine, envelope, resolved_command, action, outcome)

                {:error, message} ->
                  engine = reject(engine, envelope, message)
                  {:next, engine}
              end
          end
      end
    end
  end

  defp apply_transition(engine, envelope, resolved_command, action, outcome) do
    next_stage = outcome.state["stage"]

    notifications =
      action_notifications(action) ++ entry_notifications(engine.definition, next_stage)

    record_input = %{
      operation_id: envelope.operationId,
      origin: envelope.origin,
      sequence: engine.sequence + 1,
      command: resolved_command,
      previous_state: engine.state,
      next_state: outcome.state,
      transition: outcome.transition,
      notifications: notifications
    }

    case record_transition(engine, record_input) do
      {:ok, projected} ->
        engine =
          emit(engine, %{
            "t" => "transition",
            "operationId" => envelope.operationId,
            "origin" => envelope.origin,
            "sequence" => engine.sequence + 1,
            "command" => %{
              "action" => resolved_command["action"],
              "actorId" => resolved_command["actorId"]
            },
            "previousState" => record_input.previous_state,
            "nextState" => record_input.next_state,
            "transition" => outcome.transition,
            "notifications" => notifications
          })

        engine = %{
          engine
          | state: projected["state"] || record_input.next_state,
            sequence: engine.sequence + 1,
            entry_epoch: engine.entry_epoch + 1
        }

        # Stale orchestration jobs settle (superseded, no handlers) on the next
        # tick_orchestrations, like the TS cancellation scope.
        engine = %{
          engine
          | completed: Definition.final?(engine.definition, engine.state["stage"])
        }

        cond do
          engine.completed ->
            {:next, resolve_completion(engine, envelope.completion)}

          true ->
            # The follow-up entry is driven one resumable step at a time: the
            # scripted pump runs it in-process, the durable driver commits
            # after each step.
            engine =
              put_cursor(
                engine,
                "transition",
                outcome.transition,
                envelope.completion,
                0,
                %{"entryFacts" => %{}},
                []
              )

            {:next, engine}
        end

      {:error, message} ->
        engine = reject(engine, envelope, message)
        {:next, engine}
    end
  end

  defp reject(engine, envelope, message) do
    if envelope.completion do
      emit(engine, %{
        "t" => "rejected",
        "updateId" => envelope.completion.update_id,
        "action" => envelope.command["action"],
        "message" => message
      })
    else
      engine
    end
  end

  defp emit_command_resolved(engine, envelope) do
    base = %{"t" => "command_resolved", "origin" => envelope.origin}

    event =
      if envelope.command["actorId"] != nil do
        Map.put(base, "actorId", envelope.command["actorId"])
      else
        base
      end

    emit(engine, event)
  end

  defp resolve_context(engine, envelope) do
    handler = engine.handlers.resolve_context

    if handler do
      result =
        handler.(%{
          origin: envelope.origin,
          operation_id: envelope.operationId,
          command: envelope.command,
          state: engine.state,
          provenance: Map.get(envelope, :provenance)
        })

      case result do
        {:error, message} -> {:error, message}
        {:ok, context} -> {:ok, normalize_context(context)}
        context -> {:ok, normalize_context(context)}
      end
    else
      {:ok, %{"actor" => nil, "facts" => %{}, "priorResult" => nil}}
    end
  end

  defp normalize_context(%{"actor" => actor, "facts" => facts} = context) do
    prior = Map.get(context, "priorResult") || Map.get(context, "prior_result")

    %{
      "actor" => actor,
      "facts" => facts,
      "priorResult" =>
        if is_map(prior) and Map.has_key?(prior, "state") do
          prior
        end
    }
  end

  defp normalize_context(%{actor: actor, facts: facts} = context) do
    normalize_context(%{
      "actor" => actor,
      "facts" => facts,
      "priorResult" => Map.get(context, :prior_result)
    })
  end

  defp organization_id(engine),
    do: engine.subject["organizationId"] || engine.subject["organization_id"]

  defp subject_metadata(engine), do: engine.subject["metadata"] || %{}

  defp record_transition(engine, input) do
    if engine.handlers.record_transition do
      engine.handlers.record_transition.(input)
    else
      {:ok, %{"state" => input.next_state}}
    end
  end

  defp action_notifications(action), do: normalize_notifications(action.notify)

  defp entry_notifications(definition, stage_name) do
    case Definition.stage(definition, stage_name) do
      nil -> []
      stage -> normalize_notifications(stage.entry_notify)
    end
  end

  defp normalize_notifications(nil), do: []
  defp normalize_notifications(notifications) when is_list(notifications), do: notifications
  defp normalize_notifications(notification) when is_map(notification), do: [notification]

  # ---------------------------------------------------------------------------
  # Orchestration supersession: stale epochs cannot advance or release
  # ---------------------------------------------------------------------------

  defp supersede_orchestration_result(engine, key) do
    update_step_result(engine, key, fn result ->
      tasks =
        Enum.map(result["tasks"] || [], fn task ->
          if task["status"] in ["pending", "running"],
            do: Map.put(task, "status", "cancelled"),
            else: task
        end)

      %{result | "status" => "superseded", "tasks" => tasks}
    end)
  end

  defp remove_orchestration(engine, key) do
    %{
      engine
      | orchestrations: Map.delete(engine.orchestrations, key),
        orchestration_order: List.delete(engine.orchestration_order, key)
    }
  end

  defp put_step_result(engine, key, result) do
    %{engine | step_results: Map.put(engine.step_results, key, result)}
  end

  defp update_step_result(engine, key, fun) do
    %{engine | step_results: Map.update(engine.step_results, key, %{}, fun)}
  end

  defp emit(engine, event), do: %{engine | events_reversed: [event | engine.events_reversed]}

  # ---------------------------------------------------------------------------
  # Transition kernel (packages/core transition.ts)
  # ---------------------------------------------------------------------------

  defp transition(engine, command, context) do
    definition = engine.definition
    state = engine.state

    validate_state!(definition, state)

    action_name = command["action"]
    action = Definition.action_definition(definition, state["stage"], action_name)

    if action == nil do
      sources = Definition.action_source_stages(definition, action_name)
      declared = if sources == [], do: "<none>", else: Enum.join(sources, ", ")

      {:error,
       ~s(Invalid action "#{action_name}" from stage "#{state["stage"]}". Declared on: #{declared})}
    else
      predicate_context = %{
        "definition" => definition,
        "state" => state,
        "command" => command,
        "subject" => subject_metadata(engine),
        "facts" => context["facts"] || %{},
        "actor" => context["actor"]
      }

      with {:ok, _context} <- check_policy(engine, action, action_name, predicate_context),
           {:ok, _context} <- check_guards(engine, action, action_name, predicate_context) do
        build_outcome(definition, state, action, action_name)
      end
    end
  end

  defp check_policy(_engine, %{policy: nil}, _action_name, context), do: {:ok, context}

  defp check_policy(engine, %{policy: policy}, action_name, context) do
    case own_ref(engine.handlers.policies, policy) do
      nil ->
        {:error, ~s(Missing authorization policy "#{policy}" for action "#{action_name}".)}

      predicate ->
        if predicate.(context) do
          {:ok, context}
        else
          {:error, ~s(Authorization policy "#{policy}" rejected action "#{action_name}".)}
        end
    end
  end

  defp check_guards(engine, action, action_name, context) do
    Enum.reduce_while(action.guards || [], {:ok, context}, fn guard_name, {:ok, context} ->
      case own_ref(engine.handlers.guards, guard_name) do
        nil ->
          {:halt, {:error, ~s(Missing guard "#{guard_name}" for action "#{action_name}".)}}

        guard ->
          if guard.(context) do
            {:cont, {:ok, context}}
          else
            {:halt, {:error, ~s(Guard "#{guard_name}" rejected action "#{action_name}".)}}
          end
      end
    end)
  end

  defp build_outcome(definition, state, action, action_name) do
    next_stage = Definition.stage!(definition, action.to)

    track_updates = action.tracks || %{}
    next_tracks = Map.merge(state["tracks"], track_updates)
    validate_tracks!(definition, next_tracks)

    pending_role =
      case action.pending_role do
        :omitted -> Definition.pending_role(next_stage)
        :null -> nil
        role -> role
      end

    next_state = %{
      "stage" => action.to,
      "status" => action.status || state["status"],
      "pendingRole" => pending_role,
      "tracks" => next_tracks
    }

    {:ok,
     %{
       state: next_state,
       transition: %{
         "action" => action_name,
         "fromStage" => state["stage"],
         "nextStage" => action.to,
         "status" => next_state["status"],
         "pendingRole" => pending_role,
         "trackUpdates" => track_updates
       }
     }}
  end

  defp validate_state!(definition, state) do
    Definition.stage!(definition, state["stage"])
    validate_tracks!(definition, state["tracks"])
    :ok
  end

  defp validate_tracks!(_definition, tracks) when map_size(tracks) == 0, do: :ok

  defp validate_tracks!(definition, tracks) do
    Enum.each(tracks, fn {name, value} ->
      track = definition.tracks[name] || raise ArgumentError, ~s(Unknown track "#{name}".)

      unless value in track.values do
        raise ArgumentError,
              ~s(Invalid value "#{value}" for track "#{name}". Expected one of: #{Enum.join(track.values, ", ")})
      end
    end)

    :ok
  end
end
