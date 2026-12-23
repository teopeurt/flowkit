defmodule FlowkitExec.Recorder do
  @moduledoc """
  Effect recorder for the runtime harness: `prepare_calls` sink (Rust
  `NativeEffects.prepare_calls`) and the dedupe sink for external effects.
  """

  use Agent

  def start_link(_arg), do: Agent.start_link(fn -> [] end)

  def record(pid, item), do: Agent.update(pid, &(&1 ++ [item]))

  def add_unique(pid, item) do
    Agent.update(pid, fn calls ->
      if item in calls, do: calls, else: calls ++ [item]
    end)
  end

  def calls(pid), do: Agent.get(pid, & &1)
end
