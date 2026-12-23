defmodule FlowkitStore.Lease do
  @moduledoc """
  Claim lease: owner + one-time token + authoritative expiry (ms).

  Expiry arithmetic mirrors the Rust PostgreSQL adapter: `now + lease_ms`
  must fit PostgreSQL BIGINT, and renewal takes `max(stored, now + lease_ms)`
  so it can never shorten the authoritative stored expiry.
  """

  defstruct [:owner, :token, :expires_at]

  @type t :: %__MODULE__{owner: String.t(), token: String.t(), expires_at: non_neg_integer}

  alias FlowkitStore.Error

  @i64_max 9_223_372_036_854_775_807

  @spec checked_expiry(integer, integer) :: {:ok, integer} | {:error, Error.t()}
  def checked_expiry(now, lease_ms) when is_integer(now) and is_integer(lease_ms) do
    if now + lease_ms > @i64_max do
      {:error, Error.storage("lease timestamp overflow")}
    else
      {:ok, now + lease_ms}
    end
  end

  @doc "Renewal expiry: `max(stored, now + lease_ms)` — never shortens the stored expiry."
  @spec next_expiry(integer, integer, integer) :: {:ok, integer} | {:error, Error.t()}
  def next_expiry(stored, now, lease_ms) do
    with {:ok, candidate} <- checked_expiry(now, lease_ms) do
      {:ok, max(stored, candidate)}
    end
  end
end
