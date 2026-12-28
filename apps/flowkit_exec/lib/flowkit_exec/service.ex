defmodule FlowkitExec.Service do
  @moduledoc """
  The E18 service boundary: gRPC (per `proto/flowkit_executor.proto`) served
  on a Unix domain socket for co-located Node/BEAM integrations.

  Nothing is started implicitly: the host builds the child spec and starts it
  explicitly under its own supervisor, passing the socket path and the
  `FlowkitExec.Runtime` the contract handlers delegate to. Kernel runs
  (`StartKernel`/`Work`) may additionally be served through an optional
  `runtime_factory` (a 1-arity function of `%{namespace, run_id, subject}`
  returning a `FlowkitExec.Runtime`); the portable RPCs keep using the static
  runtime. The GenServer owns
  the socket lifecycle:

  - the configured path is probed before binding: a live listener is refused
    with `FlowkitExec.Service.SocketInUse` and left intact; a stale path
    (dead socket, regular file) is reclaimed;
  - the listener binds inside a private staging directory (`0o700`, created
    next to the configured path) and the socket is `chmod 0600`d there, then
    renamed to the configured path — so the configured path carries
    owner-only permissions from the moment it appears (there is no permissive
    bind→chmod window on it);
  - the socket file and the staging directory are removed on stop.

  Every handler is bounded (see `FlowkitExec.Service.Handler`), and all
  execution semantics stay in the existing `Runtime`/`Engine`/`Cancellation`
  APIs.
  """

  use GenServer

  alias FlowkitExec.Service.GrpcServer

  defstruct [:sup, :server, :socket_path, :staging_dir, :staging_socket]

  @socket_permissions 0o600
  @socket_timeout_ms 10_000

  @default_stream_poll_ms 25
  @default_stream_timeout_ms 120_000
  @default_stream_max_events 100_000

  defmodule SocketInUse do
    @moduledoc """
    Raised when the configured socket path is already served by a live
    listener: the service refuses to start and the live socket is left intact.
    """

    defexception [:message, :socket_path]
  end

  @doc "Validated child spec; starts nothing until the host starts it."
  def child_spec(opts) when is_list(opts) do
    config = config!(opts)

    %{id: config.name, start: {__MODULE__, :start_link, [opts]}}
  end

  def start_link(opts) do
    config = config!(opts)
    claim_socket_path!(config.socket_path)
    GenServer.start_link(__MODULE__, config, name: config.name)
  end

  @doc "The gRPC server module backing a started service (transport introspection)."
  def server(name), do: GenServer.call(name, :server)

  @impl true
  def handle_call(:server, _from, %__MODULE__{} = state) do
    {:reply, state.server, state}
  end

  @impl true
  def init(config) do
    Process.flag(:trap_exit, true)

    server = GrpcServer.build()

    :persistent_term.put({FlowkitExec.Service.Handler, :config, server}, %{
      runtime: config.runtime,
      runtime_factory: config.runtime_factory,
      authorization_token_digest: config.authorization_token_digest,
      stream_poll_ms: config.stream_poll_ms,
      stream_timeout_ms: config.stream_timeout_ms,
      stream_max_events: config.stream_max_events
    })

    # The socket binds inside a private staging directory next to the
    # configured path (same filesystem, so the rename is atomic): the staging
    # socket is chmod 0600'd there and then renamed to the configured path,
    # which therefore never exists with permissive permissions. The staging
    # name is a short hash of the final path (sun_path caps a socket path at
    # ~108 bytes) and only ever touched by services for that same final path.
    staging_dir = staging_dir(config.socket_path)
    staging_socket = Path.join(staging_dir, "s")

    unless byte_size(staging_socket) <= 107 do
      raise ArgumentError,
            "socket_path #{config.socket_path} leaves no room for the private staging path; use a shorter path"
    end

    # A leftover staging socket from a start that crashed between bind and
    # rename belongs to this path by naming convention and is reclaimed.
    File.rm(staging_socket)
    File.mkdir_p!(staging_dir)
    File.chmod!(staging_dir, 0o700)

    children = [
      {GRPC.Server.Supervisor,
       [
         servers: [server],
         port: 0,
         start_server: true,
         adapter_opts: [ip: {:local, staging_socket}]
       ]}
    ]

    {:ok, sup} = Supervisor.start_link(children, strategy: :one_for_one)
    await_socket!(staging_socket)
    File.chmod!(staging_socket, @socket_permissions)

    # Re-check the configured path right before the rename (shrinks the
    # check-then-bind window to the rename call itself).
    claim_socket_path!(config.socket_path)
    File.rename!(staging_socket, config.socket_path)

    {:ok,
     %__MODULE__{
       sup: sup,
       server: server,
       socket_path: config.socket_path,
       staging_dir: staging_dir,
       staging_socket: staging_socket
     }}
  end

  @impl true
  def terminate(_reason, %__MODULE__{} = state) do
    :persistent_term.erase({FlowkitExec.Service.Handler, :config, state.server})

    if state.sup do
      try do
        Supervisor.stop(state.sup, :normal, 5_000)
      rescue
        _ -> :ok
      end
    end

    File.rm(state.socket_path)
    File.rm(state.staging_socket)
    # Only succeeds while no sibling service still stages in this directory.
    File.rmdir(state.staging_dir)
    :ok
  end

  @doc false
  def config!(opts) do
    socket_path = opts[:socket_path]

    unless is_binary(socket_path) and socket_path != "" do
      raise ArgumentError, "socket_path must be a non-empty binary"
    end

    runtime = opts[:runtime]

    unless is_struct(runtime, FlowkitExec.Runtime) do
      raise ArgumentError, "runtime must be a FlowkitExec.Runtime"
    end

    runtime_factory = opts[:runtime_factory]

    unless is_nil(runtime_factory) or is_function(runtime_factory, 1) do
      raise ArgumentError,
            "runtime_factory must be a 1-arity function returning a FlowkitExec.Runtime"
    end

    authorization_token = opts[:authorization_token]

    unless is_nil(authorization_token) or
             (is_binary(authorization_token) and authorization_token != "") do
      raise ArgumentError, "authorization_token must be a non-empty binary"
    end

    %{
      name: opts[:name] || __MODULE__,
      socket_path: socket_path,
      runtime: runtime,
      runtime_factory: runtime_factory,
      authorization_token_digest:
        if(is_binary(authorization_token),
          do: :crypto.hash(:sha256, authorization_token),
          else: nil
        ),
      stream_poll_ms: positive_int(opts[:stream_poll_ms], @default_stream_poll_ms),
      stream_timeout_ms: positive_int(opts[:stream_timeout_ms], @default_stream_timeout_ms),
      stream_max_events: positive_int(opts[:stream_max_events], @default_stream_max_events)
    }
  end

  defp positive_int(nil, default), do: default

  defp positive_int(value, _default) when is_integer(value) and value > 0, do: value

  defp positive_int(value, _default),
    do: raise(ArgumentError, "stream bounds must be positive integers, got #{inspect(value)}")

  # Probe the socket path before binding:
  #   ENOENT            → free: bind directly
  #   ECONNREFUSED/...  → stale: nothing serves the path, reclaim it
  #   connect succeeds  → live: refuse to start and leave the socket alone
  # The probe runs in start_link so the typed refusal surfaces to the caller
  # of `Service.start_link/1`. There is an inherent check-then-bind window
  # (a live listener appearing between probe and bind fails the bind itself,
  # which crashes the start — the live socket is never deleted).
  defp claim_socket_path!(socket_path) do
    case probe_socket(socket_path) do
      :free ->
        :ok

      :stale ->
        File.rm!(socket_path)

      :live ->
        raise SocketInUse,
          message:
            "socket #{socket_path} is already served by a live listener; refusing to start",
          socket_path: socket_path

      {:error, reason} ->
        raise ArgumentError,
              "socket path #{socket_path} could not be probed: #{inspect(reason)}"
    end
  end

  defp probe_socket(socket_path) do
    case :gen_tcp.connect({:local, socket_path}, 0, [], 250) do
      {:ok, sock} ->
        :gen_tcp.close(sock)
        :live

      {:error, :enoent} ->
        :free

      # An existing path that refuses connections is not served: a dead socket
      # file (unclean shutdown) or a regular file is stale and safe to reclaim.
      {:error, :econnrefused} ->
        :stale

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp await_socket!(socket_path) do
    wait_socket(socket_path, System.monotonic_time(:millisecond) + @socket_timeout_ms)
  end

  # A deterministic private staging dir next to the configured path: same
  # filesystem for the atomic rename, named by a hash of the final path so
  # concurrent services never share one, and short enough for sun_path.
  defp staging_dir(socket_path) do
    hash =
      socket_path
      |> then(&:erlang.phash2(&1, 4_294_967_296))
      |> Integer.to_string(16)
      |> String.pad_leading(8, "0")

    Path.join(Path.dirname(socket_path), ".f18-" <> hash)
  end

  defp wait_socket(socket_path, deadline) do
    cond do
      File.exists?(socket_path) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        raise "flowkit service socket did not materialize: #{socket_path}"

      true ->
        Process.sleep(5)
        wait_socket(socket_path, deadline)
    end
  end
end
