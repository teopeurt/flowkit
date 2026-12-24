defmodule FlowkitExec.ActivityError do
  @moduledoc """
  Handler outcome error (Rust `ActivityError`): `:failed` (optionally
  retryable), `:timeout` and `:reconciliation_required` (effect uncertainty is
  explicit; never retryable).
  """

  @enforce_keys [:type, :message, :retryable]
  defstruct [:type, :message, :retryable]

  @type t :: %__MODULE__{
          type: :failed | :timeout | :reconciliation_required,
          message: String.t(),
          retryable: boolean
        }

  def failed(message, retryable \\ false) do
    %__MODULE__{type: :failed, message: message, retryable: retryable}
  end

  def timeout(message), do: %__MODULE__{type: :timeout, message: message, retryable: false}

  def reconciliation_required(message) do
    %__MODULE__{type: :reconciliation_required, message: message, retryable: false}
  end
end
