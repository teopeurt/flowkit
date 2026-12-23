defmodule FlowkitStore.Error do
  @moduledoc """
  Store error taxonomy mirroring the Rust `RuntimeError` variants used by the
  PostgreSQL adapter and the runtime engine: `:contention`, `:storage`,
  `:not_found`, `:lease_lost`, `:conflict`, `:duplicate_operation`,
  `:pin_mismatch`, `:cross_run_enqueue`, `:unsupported`, `:invalid_definition`,
  `:invalid_binding`, `:handler_registry_mismatch`, `:limit_exceeded` and
  `:unsupported_capability` (carrying `feature`/`path`/`reason`, like Rust's
  `CapabilityDiagnostic`).
  """

  defstruct [
    :kind,
    :message,
    :expected,
    :actual,
    :feature,
    :path,
    :reason
  ]

  @type t :: %__MODULE__{
          kind: atom,
          message: String.t() | nil,
          expected: term | nil,
          actual: term | nil,
          feature: String.t() | nil,
          path: String.t() | nil,
          reason: String.t() | nil
        }

  def contention, do: %__MODULE__{kind: :contention}

  def storage(message), do: %__MODULE__{kind: :storage, message: message}

  def not_found, do: %__MODULE__{kind: :not_found}

  def lease_lost, do: %__MODULE__{kind: :lease_lost}

  def conflict(expected, actual),
    do: %__MODULE__{kind: :conflict, expected: expected, actual: actual}

  def duplicate_operation, do: %__MODULE__{kind: :duplicate_operation}

  def pin_mismatch, do: %__MODULE__{kind: :pin_mismatch}

  def cross_run_enqueue, do: %__MODULE__{kind: :cross_run_enqueue}

  def unsupported(message), do: %__MODULE__{kind: :unsupported, message: message}

  def invalid_definition(message), do: %__MODULE__{kind: :invalid_definition, message: message}

  def invalid_binding(message), do: %__MODULE__{kind: :invalid_binding, message: message}

  def handler_registry_mismatch,
    do: %__MODULE__{kind: :handler_registry_mismatch}

  def limit_exceeded(limit), do: %__MODULE__{kind: :limit_exceeded, message: limit}

  def capability(feature, path, reason) do
    %__MODULE__{kind: :unsupported_capability, feature: feature, path: path, reason: reason}
  end
end
