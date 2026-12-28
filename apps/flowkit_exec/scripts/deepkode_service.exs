# Runs the FlowKit executor sidecar for Deepkode RC3 (Spec §6 configuration):
#
#   FLOWKIT_POSTGRES_URL      required — the PostgreSQL 16 URL of the workflow
#                               database
#   FLOWKIT_SERVICE_SOCKET    required — the gRPC Unix socket Deepkode's client
#                               connects to
#   FLOWKIT_ACTIVITY_SOCKET   required — the Unix socket Deepkode's activity
#                               callback server listens on
#   FLOWKIT_ACTIVITY_TOKEN    required — the shared private token used by
#                               activity callbacks and the narrow human Update
#                               RPC (never persisted or logged)
#   FLOWKIT_SCHEMA            optional — the store schema (default
#                               `flowkit_deepkode`)
#   FLOWKIT_ACTIVITY_TIMEOUT_MS
#                             optional — the activity wait bound (default
#                               1_800_000, i.e. 30 minutes)
#
# Run from apps/flowkit_exec: `mix run scripts/deepkode_service.exs`. The
# script raises on missing required configuration, starts the store Repo,
# connects a native-v2 store schema and starts `FlowkitExec.Service` with a
# `runtime_factory` that binds the Deepkode handlers to each incoming run
# context (kernel runs) plus a static runtime for the portable RPCs. The
# private Update RPC is authenticated with the existing activity token and
# derives its trusted owner scope per run; the token is never logged. It parks until the service stops; the socket is removed by
# the service's terminate.
required = [
  "FLOWKIT_POSTGRES_URL",
  "FLOWKIT_SERVICE_SOCKET",
  "FLOWKIT_ACTIVITY_SOCKET",
  "FLOWKIT_ACTIVITY_TOKEN"
]

missing = Enum.filter(required, &is_nil(System.get_env(&1)))

if missing != [] do
  raise "deepkode service requires these environment variables: #{Enum.join(missing, ", ")}"
end

url = System.fetch_env!("FLOWKIT_POSTGRES_URL")
service_socket = System.fetch_env!("FLOWKIT_SERVICE_SOCKET")
activity_socket = System.fetch_env!("FLOWKIT_ACTIVITY_SOCKET")
token = System.fetch_env!("FLOWKIT_ACTIVITY_TOKEN")
schema = System.get_env("FLOWKIT_SCHEMA") || "flowkit_deepkode"

activity_timeout_ms =
  String.to_integer(System.get_env("FLOWKIT_ACTIVITY_TIMEOUT_MS") || "1800000")

if activity_timeout_ms <= 0 do
  raise "FLOWKIT_ACTIVITY_TIMEOUT_MS must be a positive number of milliseconds"
end

{:ok, _} =
  FlowkitStore.Repo.start_link(
    url: url,
    pool_size: 12,
    queue_target: 2_000,
    queue_interval: 10_000,
    log: false
  )

{:ok, store} =
  case FlowkitStore.connect(url, schema, gate: :native_v2) do
    {:ok, store} ->
      {:ok, store}

    {:error, error} ->
      raise "flowkit store connect failed for schema #{schema}: #{error.message || inspect(error)}"
  end

IO.puts("flowkit store connected (schema #{schema})")

# Kernel runs bind the Deepkode handlers to their own context, so the bridge
# carries the run identity and subject with every activity invocation.
runtime_factory = fn %{namespace: namespace, run_id: run_id, subject: subject} ->
  context = %{"namespace" => namespace, "runId" => run_id, "subject" => subject}

  FlowkitExec.Runtime.new(
    store,
    registry:
      FlowkitExec.DeepkodeHandlers.registry(context, activity_socket, token, activity_timeout_ms),
    native_v2: true
  )
end

# The static runtime serves the portable RPCs (and the kernel fallback path):
# its registry carries the same handler set over an unbound root context —
# kernel runs are always served per-run through the factory above.
static_registry =
  FlowkitExec.DeepkodeHandlers.registry(%{}, activity_socket, token, activity_timeout_ms)

static_runtime = FlowkitExec.Runtime.new(store, registry: static_registry, native_v2: true)

{:ok, _} =
  Supervisor.start_link(
    [
      {FlowkitExec.Service,
       socket_path: service_socket,
       runtime: static_runtime,
       runtime_factory: runtime_factory,
       authorization_token: token,
       name: FlowkitExec.Service,
       stream_poll_ms: 25,
       stream_timeout_ms: 120_000,
       stream_max_events: 100_000}
    ],
    strategy: :one_for_one
  )

IO.puts("flowkit service listening on #{service_socket}")

# Park until the service stops; the socket removal happens in the service's
# terminate.
ref = Process.monitor(Process.whereis(FlowkitExec.Service))

receive do
  {:DOWN, ^ref, :process, _pid, reason} ->
    IO.puts("flowkit service stopped: #{inspect(reason)}")
end

System.halt(0)
