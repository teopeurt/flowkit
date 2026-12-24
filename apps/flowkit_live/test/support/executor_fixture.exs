# Seeds real executor runs into a fresh disposable PostgreSQL 16 schema and
# creates a SELECT-only, non-owner reader role. Never prints payloads or
# credentials, and never drops the schema.
alias FlowkitExec.{Engine, Registry, Runtime}
alias FlowkitLang.Fixtures
alias FlowkitStore.RunKey

url = System.fetch_env!("FLOWKIT_TEST_POSTGRES_URL")
reader_password = System.fetch_env!("INSPECTOR_READER_PASSWORD")

unless Regex.match?(~r/\A[A-Za-z0-9]{32,128}\z/, reader_password) do
  raise "generated reader password has an invalid shape"
end

schema = "inspector_gate"
reader_role = "inspector_reader"

canary_prefix = "INSPECTOR_PRIVATE_CANARY"
canary_input = canary_prefix <> "_INPUT"
canary_output = canary_prefix <> "_OUTPUT"
canary_error = canary_prefix <> "_ERROR"
canary_lease = canary_prefix <> "_LEASE"
canary_credential = canary_prefix <> "_CREDENTIAL"

{:ok, _} =
  FlowkitStore.Repo.start_link(
    url: url,
    pool_size: 4,
    log: false,
    timeout: 5_000,
    connect_timeout: 5_000
  )

Application.put_env(:flowkit_store, FlowkitStore.ControlRepo,
  url: url,
  pool_size: 2,
  log: false,
  timeout: 5_000,
  connect_timeout: 5_000
)

{:ok, _} =
  FlowkitStore.ControlRepo.start_link(
    url: url,
    pool_size: 2,
    log: false,
    timeout: 5_000,
    connect_timeout: 5_000
  )

{:ok, store} = FlowkitStore.connect(url, schema)
definition = Fixtures.load!("portable-approval.json")

publications = :ets.new(:inspector_publications, [:public, :bag])

handlers = %{
  "prepare.v1" => fn call ->
    {:ok, %{"prepared" => call.input["request"]}}
  end,
  "publish.v1" => fn call ->
    :ets.insert(publications, {make_ref(), call.input})
    {:ok, %{"published" => call.input["prepared"]}}
  end
}

runtime =
  Runtime.new(store,
    clock: fn -> System.system_time(:millisecond) end,
    registry: Registry.new("handlers-v1", handlers)
  )

# Alpha approval-demo: start, prepare, wait, signal, tick, publish once.
{:ok, _run} =
  Runtime.start(runtime, definition, "approval-demo", %{"request" => canary_input}, "alpha")

{:ok, waiting_alpha} =
  Runtime.poll_and_execute_in(runtime, "alpha", "default", "inspector-worker")

true = waiting_alpha["status"] == "Waiting"
true = is_binary(get_in(waiting_alpha, ["wait", "occurrence_id"]))

{:ok, _accepted} =
  Engine.signal(
    runtime,
    "alpha",
    "approval-demo",
    "approval-1",
    waiting_alpha["wait"]["occurrence_id"],
    waiting_alpha["wait"]["event_type"],
    waiting_alpha["wait"]["correlation"],
    %{"approved" => true}
  )

Process.sleep(1_100)
{:ok, _fired} = Engine.tick(runtime, "alpha", "approval-demo")

{:ok, completed} =
  Runtime.poll_and_execute_in(runtime, "alpha", "default", "inspector-worker")

true = completed["status"] == "Completed"

{:ok, persisted_alpha} =
  FlowkitStore.read_run(store, %RunKey{namespace: "alpha", run_id: "approval-demo"})

true = persisted_alpha["status"] == "Completed"
true = length(:ets.tab2list(publications)) == 1

# Beta approval-demo: same run ID, left waiting.
{:ok, _run} =
  Runtime.start(runtime, definition, "approval-demo", %{"request" => "inspector-beta"}, "beta")

{:ok, waiting_beta} = Runtime.poll_and_execute_in(runtime, "beta", "default", "inspector-worker")
true = waiting_beta["status"] == "Waiting"

{:ok, persisted_beta} =
  FlowkitStore.read_run(store, %RunKey{namespace: "beta", run_id: "approval-demo"})

true = persisted_beta["status"] == "Waiting"

# Alpha second and beta private: waiting runs with distinct IDs.
{:ok, _run} =
  Runtime.start(runtime, definition, "second", %{"request" => "inspector-second"}, "alpha")

{:ok, waiting_second} =
  Runtime.poll_and_execute_in(runtime, "alpha", "default", "inspector-worker")

true = waiting_second["status"] == "Waiting"

{:ok, _run} =
  Runtime.start(runtime, definition, "private", %{"request" => "inspector-private"}, "beta")

{:ok, waiting_private} =
  Runtime.poll_and_execute_in(runtime, "beta", "default", "inspector-worker")

true = waiting_private["status"] == "Waiting"

true = length(:ets.tab2list(publications)) == 1

%{rows: [[tie_timestamp]]} =
  FlowkitStore.Repo.query!(
    "SELECT MAX(updated_at) FROM inspector_gate.runs WHERE namespace = 'alpha'",
    []
  )

FlowkitStore.Repo.query!(
  "UPDATE inspector_gate.runs SET updated_at = $1 WHERE namespace = 'alpha'",
  [tie_timestamp]
)

FlowkitStore.Repo.query!(
  """
  UPDATE inspector_gate.runs
  SET snapshot = snapshot || jsonb_build_object(
    'synthetic_input', $1::text,
    'synthetic_output', $2::text,
    'synthetic_error', $3::text,
    'synthetic_lease_token', $4::text,
    'dummy_credentials', jsonb_build_object('password', $5::text)
  )
  WHERE namespace = 'alpha' AND run_id = 'approval-demo'
  """,
  [canary_input, canary_output, canary_error, canary_lease, canary_credential]
)

# Privileged fixture check: prove every planted canary is present before the
# negative assertions. Never prints payload values.
%{rows: [[snapshot_text]]} =
  FlowkitStore.Repo.query!(
    "SELECT snapshot::text FROM inspector_gate.runs WHERE namespace = 'alpha' AND run_id = 'approval-demo'",
    []
  )

for canary <- [canary_input, canary_output, canary_error, canary_lease, canary_credential] do
  true = String.contains?(snapshot_text, canary)
end

# Reader is a fresh non-owner login. Public gets no table/schema privileges.
FlowkitStore.Repo.query!("REVOKE ALL ON SCHEMA inspector_gate FROM PUBLIC", [])
FlowkitStore.Repo.query!("REVOKE ALL ON TABLE inspector_gate.runs FROM PUBLIC", [])

FlowkitStore.Repo.query!(
  "CREATE ROLE #{reader_role} LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS PASSWORD '#{reader_password}'",
  []
)

FlowkitStore.Repo.query!("GRANT USAGE ON SCHEMA inspector_gate TO #{reader_role}", [])

FlowkitStore.Repo.query!(
  "GRANT SELECT (namespace, run_id, status, revision, updated_at) ON inspector_gate.runs TO #{reader_role}",
  []
)

IO.puts("executor fixture ready")
