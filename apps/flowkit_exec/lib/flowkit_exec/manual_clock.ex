defmodule FlowkitExec.ManualClock do
  @moduledoc """
  Deterministic millisecond clock for tests (Rust `ManualClock`): a supervised
  agent the runtime polls through a zero-arity clock fun.
  """

  use Agent

  def start_link(now), do: Agent.start_link(fn -> now end)

  def now(pid), do: Agent.get(pid, & &1)

  def advance(pid, ms), do: Agent.update(pid, &(&1 + ms))

  @doc "Zero-arity clock fun to pass as `Runtime.new/2`'s `:clock` option."
  def clock(pid), do: fn -> now(pid) end
end
