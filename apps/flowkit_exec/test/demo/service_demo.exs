# Long-lived gRPC service runner for the scripted Node round-trip
# (clients/node/demo.mjs). Expects FLOWKIT_TEST_POSTGRES_URL; the socket path
# defaults to /tmp/flowkit-executor-demo.sock (FLOWKIT_SERVICE_SOCKET).
#
# The runner starts nothing implicitly: it connects the store, builds the
# Runtime explicitly and starts FlowkitExec.Service under its own supervisor,
# then parks forever — the shell driver kills this BEAM mid-run to prove the
# restarted service re-reads all run state from PostgreSQL.

alias FlowkitExec.{Registry, Runtime, Service}
alias FlowkitLang.Fixtures

url = System.fetch_env!("FLOWKIT_TEST_POSTGRES_URL")
socket_path = System.get_env("FLOWKIT_SERVICE_SOCKET", "/tmp/flowkit-executor-demo.sock")
schema = "flowkit_service_demo"

{:ok, _} = FlowkitStore.Repo.start_link(url: url, pool_size: 4, log: false)

{:ok, store} = FlowkitStore.connect(url, schema)

publications = :ets.new(:publications, [:public, :bag])

handlers = %{
  "prepare.v1" => fn call ->
    IO.puts("   prepare.v1 attempt input=#{inspect(call.input)}")
    {:ok, %{"prepared" => call.input["request"]}}
  end,
  "publish.v1" => fn call ->
    IO.puts("   publish.v1 input=#{inspect(call.input)}")
    :ets.insert(publications, {make_ref(), call.input})
    {:ok, %{"published" => call.input["prepared"]}}
  end
}

runtime =
  Runtime.new(store,
    clock: fn -> System.system_time(:millisecond) end,
    registry: Registry.new("handlers-v1", handlers)
  )

definition = Fixtures.load!("portable-approval.json")

IO.puts(
  "== service runner: definition pinned at #{elem(FlowkitLang.Canonical.sha256_pin(definition), 1)}"
)

{:ok, sup} =
  Supervisor.start_link(
    [
      {Service,
       socket_path: socket_path,
       runtime: runtime,
       stream_poll_ms: 20,
       stream_timeout_ms: 180_000,
       stream_max_events: 10_000}
    ],
    strategy: :one_for_one
  )

IO.puts("== service runner: gRPC listening on #{socket_path}")

ref = Process.monitor(sup)

receive do
  {:DOWN, ^ref, :process, _pid, reason} ->
    IO.puts("== service runner: supervision tree down (#{inspect(reason)})")
end
