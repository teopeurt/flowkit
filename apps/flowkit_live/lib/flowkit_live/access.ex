defmodule FlowkitLive.Access do
  @moduledoc """
  Server-side authorization boundary for the FlowKit Inspector.

  A host-supplied unary policy receives only the nonempty opaque session actor
  and returns either one authorized namespace or `:denied`. Missing or invalid
  actors never consult the policy. Any other result, missing policy, raised
  error, throw or exit fails closed. No policy means deny.
  """

  @spec scope((map() -> {:ok, binary()} | :denied) | nil, map()) :: {:ok, binary()} | :denied
  def scope(policy, %{"actor" => actor})
      when is_function(policy, 1) and is_binary(actor) and byte_size(actor) > 0 do
    case policy.(%{"actor" => actor}) do
      {:ok, ns} when is_binary(ns) and byte_size(ns) in 1..255 -> {:ok, ns}
      _ -> :denied
    end
  rescue
    _ -> :denied
  catch
    _kind, _reason -> :denied
  end

  def scope(_, _), do: :denied
end
