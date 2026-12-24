defmodule FlowkitExec.Registry do
  @moduledoc """
  Handler registry: a pinned version plus named activity handlers. Claimed
  tasks and pinned runs must carry this version or they are fenced with a
  registry mismatch (Rust `ActivityRegistry`).
  """

  defstruct [:version, :handlers]

  def new(version, handlers) when is_binary(version) and is_map(handlers) do
    %__MODULE__{version: version, handlers: handlers}
  end
end
