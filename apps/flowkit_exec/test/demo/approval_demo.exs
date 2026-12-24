# End-to-end approval demo: start → prepare → wait → signal → timer → publish.
#
# Run through scripts/demo.sh (it provisions PostgreSQL). Expects
# FLOWKIT_TEST_POSTGRES_URL to point at a disposable PostgreSQL 16.

alias FlowkitExec.{Engine, Registry, Runtime}
alias FlowkitLang.Fixtures
alias FlowkitStore.RunKey

url = System.fetch_env!("FLOWKIT_TEST_POSTGRES_URL")
schema = "flowkit_demo_" <> Integer.to_string(System.unique_integer([:positive]))

{:ok, _} =
  FlowkitStore.Repo.start_link(
    url: url,
    pool_size: 4,
    log: false
  )

# The bounded control pool (E17): renewals, recovery and cleanup progress here
# while the data pool is saturated. Routing follows configuration.
Application.put_env(:flowkit_store, FlowkitStore.ControlRepo,
  url: url,
  pool_size: 2,
  log: false
)

{:ok, _} =
  FlowkitStore.ControlRepo.start_link(
    url: url,
    pool_size: 2,
    log: false
  )

{:ok, store} = FlowkitStore.connect(url, schema)
definition = Fixtures.load!("portable-approval.json")
namespace = "demo"
run_id = "approval-demo"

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

IO.puts("== start #{run_id}")
{:ok, _run} = Runtime.start(runtime, definition, run_id, %{"request" => "purchase-42"}, namespace)
{:ok, run} = Runtime.poll_and_execute_in(runtime, namespace, "default", "demo-worker")
IO.puts("   status=#{run["status"]} wait=#{get_in(run, ["wait", "event_type"])}")

IO.puts("== signal approval")

{:ok, accepted} =
  Engine.signal(
    runtime,
    namespace,
    run_id,
    "approval-1",
    run["wait"]["occurrence_id"],
    run["wait"]["event_type"],
    run["wait"]["correlation"],
    %{"approved" => true}
  )

IO.puts("   accepted stage=#{accepted["stage"]}")
IO.puts("== cooldown 1000ms")
Process.sleep(1_100)
{:ok, _fired} = Engine.tick(runtime, namespace, run_id)

{:ok, completed} = Runtime.poll_and_execute_in(runtime, namespace, "default", "demo-worker")

IO.puts("== terminal")
IO.puts("   status=#{completed["status"]}")
IO.puts("   output=#{inspect(completed["terminal_output"])}")

{:ok, persisted} = FlowkitStore.read_run(store, %RunKey{namespace: namespace, run_id: run_id})
published = length(:ets.tab2list(publications))

true = persisted["status"] == "Completed"
true = published == 1

IO.puts("   persisted status=#{persisted["status"]}, publications=#{published}")
IO.puts("== OK: exactly one publication, run Completed")
_ = FlowkitStore.drop_schema(schema)
