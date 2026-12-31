defmodule FlowkitExec.DeepkodeHandlers do
  @moduledoc """
  The `deepkode-v1` handler registry: per-run activity closures bound to the
  run's context (`{"namespace","runId","subject"}`), forwarding over the
  `FlowkitExec.RemoteActivity` Unix-socket bridge to Deepkode's activity
  callback server (Spec §5/§6).

  The five kernel activities forward their whole interpreter invocation (the
  step/phase call shape, atom-keyed, JSON-encoded on the wire); the three
  definition rules forward a bounded, JSON-safe rule projection and fail
  closed to `nil` on any error, unknown action or no answer — a rule wrapper
  never invents a gate action.
  """

  alias FlowkitExec.{ActivityError, Registry, RemoteActivity, TrustedOwner}

  @version "deepkode-v1"
  @max_attempts 5

  @retry %{
    "maxAttempts" => @max_attempts,
    "backoffMs" => 2_000,
    "multiplier" => 2.0,
    "maxBackoffMs" => 10_000
  }

  @doc "The registry version pinned on every claim and completion."
  def version, do: @version

  @doc """
  Binds the Deepkode handlers to `context` (the wire run context:
  `%{"namespace" => ..., "runId" => ..., "subject" => ...}`), forwarding
  every invocation to Deepkode's activity server on `socket` with the shared
  `token`, bounded by `timeout_ms`. The four non-branch kernel activities retry
  a retryable `ActivityError` under the engineering registration's retry policy
  (the `:sleep` option overrides the backoff wait for tests).
  """
  def registry(context, socket, token, timeout_ms, opts \\ []) do
    sleep = Keyword.get(opts, :sleep, &Process.sleep/1)

    forward = fn handler, input ->
      RemoteActivity.call(socket, token, context, handler, input, timeout_ms)
    end

    retrying = fn handler, input ->
      retry_retryable(fn -> forward.(handler, input) end, sleep, 1)
    end

    subject = Map.get(context, "subject") || Map.get(context, :subject) || %{}

    handlers = %{
      "kernel.system_step" => fn input -> retrying.("kernel.system_step", input) end,
      "kernel.ai_step" => fn input -> retrying.("kernel.ai_step", input) end,
      "kernel.plan" => fn input -> retrying.("kernel.plan", input) end,
      # The branch worker adapter (E13): the durable branch engine dispatches
      # each planned task with `%{external_activity_id: ..., input: task_input}`
      # — the wrapper unwraps to the task-activity input the Deepkode activity
      # contract expects (taskId/agent/entryEpoch/stepIndex plus the planned
      # task input).
      "kernel.branch_task" => fn %{input: input} -> forward.("kernel.branch_task", input) end,
      "kernel.synthesize" => fn input -> retrying.("kernel.synthesize", input) end,
      # The `engineering` orchestration registration (Spec §4): bounded agents
      # and task/concurrency limits. Local mode serializes file-writing branch
      # tasks at one in flight (Spec §8).
      "kernel.orchestrator:engineering" => %{
        "agents" => ["coder", "tester"],
        "maxTasks" => 8,
        "maxConcurrency" => if(subject["localMode"] == true, do: 1, else: 2),
        "failFast" => false,
        "maxOutputBytes" => 65_536,
        "timeoutMs" => timeout_ms,
        "retry" => @retry
      },
      "kernel.rule:routeTriage" => rule("routeTriage", ["proceed", "reject"], forward),
      "kernel.rule:routeAssess" => rule("routeAssess", ["proceed", "revise", "block"], forward),
      "kernel.rule:allTasksCompleted" => rule("allTasksCompleted", ["complete", "fail"], forward),
      # Investigation loop rule (Phase 2): maps investigation decisions
      # (tool/ask/finish/budget-exhausted) to stage actions.
      "kernel.rule:routeInvestigate" =>
        rule("routeInvestigate", ["continue", "ask", "finish", "fail"], forward),
      # Implement loop rules (Phase 3): proposal -> approval -> sandbox apply ->
      # verification -> bounded repair mappings.
      "kernel.rule:routeProposeChange" =>
        rule("routeProposeChange", ["continue", "propose", "ask", "fail"], forward),
      "kernel.rule:routeApplyChange" => rule("routeApplyChange", ["applied", "fail"], forward),
      "kernel.rule:routeVerifyChange" =>
        rule("routeVerifyChange", ["pass", "repair", "fail"], forward),
      "kernel.rule:routeRepairChange" =>
        rule("routeRepairChange", ["repaired", "give_up"], forward),
      # Coordination loop rules (Phase 4): plan dispatch -> specialist steps ->
      # synthesis.
      "kernel.rule:routeCoordPlan" => rule("routeCoordPlan", ["dispatch", "fail"], forward),
      "kernel.rule:routeCoordStep" =>
        rule("routeCoordStep", ["continue", "synthesize", "fail"], forward),
      "kernel.rule:routeCoordSynth" => rule("routeCoordSynth", ["finish", "fail"], forward),
      # The trusted single-owner human context is derived in the executor, not
      # accepted from a caller: a human update must carry authenticated
      # provenance persisted on its private queued envelope (outside the user
      # command), while every other origin stays the anonymous resolution
      # Signal always used.
      "kernel.resolve_context" => fn input ->
        resolve_trusted_context(input, subject)
      end
    }

    Registry.new(@version, handlers)
  end

  defp resolve_trusted_context(input, subject) when is_map(input) do
    origin = Map.get(input, :origin) || Map.get(input, "origin")
    provenance = Map.get(input, :provenance) || Map.get(input, "provenance")

    if origin in ["human", :human] do
      TrustedOwner.resolve_context(subject, provenance)
    else
      {:ok, %{"actor" => nil, "facts" => %{}, "priorResult" => nil}}
    end
  end

  defp rule(name, actions, forward) do
    %{
      "actions" => actions,
      "run" => fn context ->
        case forward.("kernel.rule", rule_input(name, context)) do
          {:ok, %{"action" => action}} ->
            if action in actions, do: action, else: nil

          _ ->
            nil
        end
      end
    }
  end

  # Retry a retryable activity error under the engineering registration's retry
  # policy. A `{:error, message}` return is a non-retryable final outcome, and
  # the terminal error is returned unchanged after the attempt budget.
  # Because nothing is committed before the step succeeds, a crash mid-retry
  # re-runs the step from the durable snapshot.
  defp retry_retryable(fun, sleep, attempt) do
    case fun.() do
      {:error, %ActivityError{retryable: true}} when attempt < @max_attempts ->
        sleep.(retry_delay(@retry, attempt))
        retry_retryable(fun, sleep, attempt + 1)

      other ->
        other
    end
  end

  defp retry_delay(retry, attempt) do
    multiplier = retry["multiplier"] || 2.0
    truncated = trunc(retry["backoffMs"] * :math.pow(multiplier, max(attempt - 1, 0)))
    min(truncated, retry["maxBackoffMs"])
  end

  # The interpreter's rule context embeds the decoded
  # `%FlowDefinition.Definition{}` struct (not JSON-encodable) and the full
  # kernel state. Deepkode's `kernel.rule` contract only evaluates the
  # facts/task statuses, so the wrapper forwards the bounded JSON-safe
  # projection of the context instead of the whole struct.
  defp rule_input(name, context) do
    context
    |> Map.take(["facts", "tasks", "gatedOutput", "subject"])
    |> Map.put("rule", name)
  end
end
