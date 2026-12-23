defmodule FlowkitStore.Repo do
  @moduledoc """
  Shared PostgreSQL data pool. Store data lives in per-instance schemas; every
  SQL statement is schema-qualified so one pool serves many isolated stores
  (the Rust adapter uses one pooled client per store instead).

  Run/task/claim traffic (runs, tasks, branch plans and joins) uses this pool.
  Renewals, recovery and cleanup use `FlowkitStore.ControlRepo` when the
  data/control pool split is configured, so bounded control work keeps
  progressing while this pool is saturated.
  """

  use Ecto.Repo, otp_app: :flowkit_store, adapter: Ecto.Adapters.Postgres
end

defmodule FlowkitStore.ControlRepo do
  @moduledoc """
  Bounded control pool (E17) for renewals (`renew_task`), recovery
  (`recover_expired`), cleanup and schema maintenance, mirroring the Rust
  reference's separate `control_pool` (`crates/flowkit-postgres/src/lib.rs`):
  a saturated data pool can no longer starve lease renewals or heartbeats.

  Start it with a small pool (2 connections is the default in test config).
  When this repo is neither configured under `:flowkit_store` nor started,
  `FlowkitStore.Postgres` routes control work to the shared `FlowkitStore.Repo`
  pool, preserving the single-pool behavior for hosts that do not configure the
  split.
  """

  use Ecto.Repo, otp_app: :flowkit_store, adapter: Ecto.Adapters.Postgres
end

defmodule FlowkitStore.Transport do
  @moduledoc """
  Explicit PostgreSQL transport policy (E17), mirroring the Rust
  `TransportPolicy`/`TlsMode` (`crates/flowkit-postgres/src/lib.rs`):

  - `:plaintext` maps to `ssl: false` and is local-only: the policy API refuses
    non-loopback endpoints before any connection is attempted;
  - `:require` maps to authenticated TLS (`verify: :verify_peer` with explicit
    CA roots) and never falls back to plaintext;
  - `:prefer` offers TLS first (PostgreSQL `SSLRequest` probe) and, like the
    documented driver behavior, continues in plaintext only when the server
    answers `N`. Certificate or hostname verification failures never downgrade.

  Apply the policy to a repo at start:

      {:ok, policy} = FlowkitStore.Transport.policy(:require, cacertfile: ca_path)
      {:ok, opts} = FlowkitStore.Transport.connection_opts(policy, url)
      FlowkitStore.Repo.start_link(Keyword.merge(config, opts))

  Error text carrying connection URLs is redacted (`redact_url/1`): user
  passwords become `***`.
  """

  defstruct [:mode, :cacerts, :cacertfile]

  @loopback_literals ["localhost", "::1"]
  @url_credentials_regex ~r{([a-zA-Z][a-zA-Z0-9+.-]*://)([^@/\s]+):([^@/\s]+)@}

  @type mode :: :plaintext | :prefer | :require
  @type t :: %__MODULE__{mode: mode, cacerts: [binary()] | nil, cacertfile: String.t() | nil}

  alias FlowkitStore.Error

  @doc "Explicit local plaintext profile."
  @spec policy(:plaintext) :: {:ok, t} | {:error, Error.t()}
  def policy(:plaintext), do: {:ok, %__MODULE__{mode: :plaintext}}

  def policy(mode) when mode in [:prefer, :require] do
    {:error,
     Error.storage(
       "TLS trust roots must contain at least one PEM certificate; pass :cacerts or :cacertfile"
     )}
  end

  def policy(other), do: {:error, Error.storage("unknown transport policy #{inspect(other)}")}

  @doc """
  Builds an authenticated TLS policy for `:prefer`/`:require`. The explicit CA
  roots are either PEM bytes (`:cacerts`) or a PEM file path (`:cacertfile`).
  """
  @spec policy(mode, keyword()) :: {:ok, t} | {:error, Error.t()}
  def policy(mode, opts) when mode in [:prefer, :require] and is_list(opts) do
    unknown = Keyword.keys(opts) -- [:cacerts, :cacertfile]

    cond do
      unknown != [] ->
        {:error, Error.storage("unknown transport policy options #{inspect(unknown)}")}

      true ->
        with {:ok, cacerts, cacertfile} <- resolve_roots(opts) do
          {:ok, %__MODULE__{mode: mode, cacerts: cacerts, cacertfile: cacertfile}}
        end
    end
  end

  def policy(mode, _opts) when mode in [:prefer, :require] do
    {:error, Error.storage("TLS trust roots must be passed as a keyword list")}
  end

  def policy(_mode, _opts), do: {:error, Error.storage("unknown transport policy")}

  defp resolve_roots(opts) do
    cacerts = opts[:cacerts]
    cacertfile = opts[:cacertfile]

    cond do
      is_binary(cacerts) ->
        case decoded_certificates(cacerts) do
          [_ | _] = certs -> {:ok, certs, nil}
          [] -> {:error, pem_roots_error()}
        end

      is_binary(cacertfile) and File.regular?(cacertfile) ->
        case File.read(cacertfile) do
          {:ok, pem} ->
            case decoded_certificates(pem) do
              [_ | _] -> {:ok, nil, cacertfile}
              [] -> {:error, pem_roots_error()}
            end

          {:error, reason} ->
            {:error, Error.storage("unreadable CA PEM #{cacertfile}: #{inspect(reason)}")}
        end

      is_binary(cacertfile) ->
        {:error, Error.storage("unreadable CA PEM #{cacertfile}: file does not exist")}

      true ->
        {:error, pem_roots_error()}
    end
  end

  defp pem_roots_error,
    do: Error.storage("TLS trust roots must contain at least one PEM certificate")

  defp decoded_certificates(pem) do
    try do
      pem
      |> :public_key.pem_decode()
      |> Enum.flat_map(fn
        {:Certificate, der, :not_encrypted} -> [der]
        _ -> []
      end)
    catch
      _kind, _reason -> []
    end
  end

  @doc """
  Connection options for a repo start against `url`. Plaintext is refused for
  non-loopback hosts through this API; `:prefer` downgrades to plaintext only
  when the server itself refuses TLS (protocol `N` response).
  """
  @spec connection_opts(t, String.t()) :: {:ok, keyword()} | {:error, Error.t()}
  def connection_opts(%__MODULE__{mode: :plaintext}, url) do
    if loopback_host?(url) do
      {:ok, [ssl: false]}
    else
      {:error,
       Error.storage(
         "plaintext transport is local-only; refused non-loopback endpoint #{redact_url(url)}"
       )}
    end
  end

  def connection_opts(%__MODULE__{mode: :prefer} = policy, url) do
    if tls_offered?(url) do
      tls_opts(policy)
    else
      # Documented protocol behavior: the server answered N to SSLRequest, so
      # the connection continues in plaintext. This is a server refusal, not a
      # verification downgrade.
      {:ok, [ssl: false]}
    end
  end

  def connection_opts(%__MODULE__{mode: :require} = policy, _url), do: tls_opts(policy)

  defp tls_opts(%__MODULE__{cacerts: cacerts, cacertfile: cacertfile}) do
    ssl_opts =
      if cacerts do
        [cacerts: cacerts, verify: :verify_peer]
      else
        [cacertfile: cacertfile, verify: :verify_peer]
      end

    {:ok, [ssl: ssl_opts]}
  end

  @doc "Masks user passwords in any connection URL embedded in text."
  @spec redact_url(String.t()) :: String.t()
  def redact_url(text) when is_binary(text) do
    Regex.replace(@url_credentials_regex, text, fn _whole, scheme, user, _password ->
      scheme <> user <> ":***@"
    end)
  end

  defp loopback_host?(url) do
    case URI.parse(url).host do
      host when host in @loopback_literals ->
        true

      "127." <> _ ->
        true

      host when is_binary(host) ->
        case :inet.parse_address(String.to_charlist(host)) do
          {:ok, {127, _, _, _}} -> true
          {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
          _ -> false
        end

      _ ->
        false
    end
  end

  # PostgreSQL SSLRequest: length 8, request code 80877103. 'S' means the
  # server supports TLS, 'N' means it refuses.
  @ssl_request_code 80_877_103

  defp tls_offered?(url) do
    case endpoint(url) do
      {:ok, host, port} ->
        case :gen_tcp.connect(host, port, [:binary, active: false], 3_000) do
          {:ok, sock} ->
            # The probe socket is closed on every path: success, send/recv
            # failure and timeout alike (no leak on the failure branch).
            try do
              with :ok <- :gen_tcp.send(sock, <<8::32-size(32), @ssl_request_code::32-size(32)>>),
                   {:ok, <<answer>>} <- :gen_tcp.recv(sock, 1, 3_000) do
                answer == ?S
              else
                _ ->
                  # An unreachable endpoint is not a downgrade decision; the
                  # real connection attempt surfaces the failure.
                  true
              end
            after
              :gen_tcp.close(sock)
            end

          {:error, _error} ->
            # An unreachable endpoint is not a downgrade decision; the real
            # connection attempt surfaces the failure.
            true
        end

      {:error, _error} ->
        true
    end
  end

  defp endpoint(url) do
    uri = URI.parse(url)

    if is_binary(uri.host) and is_integer(uri.port) do
      {:ok, String.to_charlist(uri.host), uri.port}
    else
      {:error, Error.storage("invalid PostgreSQL endpoint URL")}
    end
  end
end
