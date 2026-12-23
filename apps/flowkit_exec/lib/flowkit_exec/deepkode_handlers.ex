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

  alias FlowkitExec.{Registry, RemoteActivity}

  @version "deepkode-v1"

  @doc "The registry version pinned on every claim and completion."
  def version, do: @version

  @doc """
  Binds the Deepkode handlers to `context` (the wire run context:
  `%{"namespace" => ..., "runId" => ..., "subject" => ...}`), forwarding
  every invocation to Deepkode's activity server on `socket` with the shared
  `token`, bounded by `timeout_ms`.
  """
  def registry(context, socket, token, timeout_ms) do
    forward = fn handler, input ->
      RemoteActivity.call(socket, token, context, handler, input, timeout_ms)
    end

    subject = context["subject"] || %{}

    handlers = %{
      "kernel.system_step" => fn input -> forward.("kernel.system_step", input) end,
      "kernel.ai_step" => fn input -> forward.("kernel.ai_step", input) end,
      "kernel.plan" => fn input -> forward.("kernel.plan", input) end,
      # The branch worker adapter (E13): the durable branch engine dispatches
      # each planned task with `%{external_activity_id: ..., input: task_input}`
      # — the wrapper unwraps to the task-activity input the Deepkode activity
      # contract expects (taskId/agent/entryEpoch/stepIndex plus the planned
      # task input).
      "kernel.branch_task" => fn %{input: input} -> forward.("kernel.branch_task", input) end,
      "kernel.synthesize" => fn input -> forward.("kernel.synthesize", input) end,
      # The `engineering` orchestration registration (Spec §4): bounded agents
      # and task/concurrency limits. Local mode serializes file-writing branch
      # tasks at one in flight (Spec §8).
      "kernel.orchestrator:engineering" => %{
        "agents" => ["coder", "tester"],
        "maxTasks" => 8,
        "maxConcurrency" => if(subject["localMode"] == true, do: 1, else: 2),
        "failFast" => false,
        "maxOutputBytes" => 65_536,
        "retry" => %{
          "maxAttempts" => 5,
          "backoffMs" => 2_000,
          "multiplier" => 2.0,
          "maxBackoffMs" => 10_000
        }
      },
      "kernel.rule:routeTriage" => rule("routeTriage", ["proceed", "reject"], forward),
      "kernel.rule:routeAssess" => rule("routeAssess", ["proceed", "revise", "block"], forward),
      "kernel.rule:allTasksCompleted" => rule("allTasksCompleted", ["complete", "fail"], forward)
    }

    Registry.new(@version, handlers)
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
