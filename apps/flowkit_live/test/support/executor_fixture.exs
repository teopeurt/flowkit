# Seeds real executor runs into a fresh disposable PostgreSQL 16 schema and
# creates a SELECT-only, non-owner reader role. Never prints payloads or
# credentials, and never drops the schema.
alias FlowkitExec.{ActivityError, Engine, Recovery, Registry, Runtime}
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
  end,
  "kernel.system_step" => fn %{ref: ref} -> {:ok, "system:" <> ref} end,
  "kernel.resolve_context" => fn %{command: command} ->
    {:ok,
     %{
       "actor" => %{
         "id" => command["actorId"] || "author-1",
         "organizationId" => nil,
         "roles" => ["author", "reviewer"]
       },
       "facts" => %{},
       "priorResult" => nil
     }}
  end,
  "parked.v1" => fn _call ->
    {:error, ActivityError.failed("parked retryable failure", true)}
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

# Alpha kernel-review: a pinned kernel run advanced draft -> review by one
# real command transition.
kernel_definition = %{
  "id" => "kernel-review",
  "version" => 1,
  "roles" => ["author", "reviewer"],
  "initialStage" => "draft",
  "stages" => %{
    "draft" => %{
      "pendingRole" => "author",
      "actions" => %{
        "submit" => %{"kind" => "human", "to" => "review"},
        "revise" => %{"kind" => "human", "to" => "draft"}
      }
    },
    "review" => %{
      "pendingRole" => "reviewer",
      "actions" => %{
        "approve" => %{"kind" => "human", "to" => "done"},
        "return" => %{"kind" => "human", "to" => "draft"}
      }
    },
    "done" => %{"final" => true}
  }
}

{:ok, _kernel_started} =
  Recovery.start_kernel(runtime, kernel_definition, "kernel-review", %{"id" => "doc-1"}, "alpha")

{:ok, kernel_run} =
  Recovery.update_kernel(
    runtime,
    "alpha",
    "kernel-review",
    "op-1",
    "human",
    %{"action" => "submit", "actorId" => "author-1"}
  )

true = kernel_run["status"] == "Waiting"
true = kernel_run["stage"] == "review"

# Alpha diagnostics-parked: one activity that fails retryably once, leaving a
# rescheduled attempt-2 task row with no lease through the real executor.
parked_definition = %{
  "format" => "flowkit.durable/v1",
  "workflowId" => "parked-flow",
  "definitionId" => "parked-v1",
  "version" => 1,
  "initialStage" => "work",
  "stages" => %{
    "work" => %{
      "operations" => [
        %{
          "kind" => "activity",
          "id" => "park",
          "handler" => "parked.v1",
          "input" => %{"request" => %{"ref" => "$.input.request"}},
          "retry" => %{"maxAttempts" => 2, "backoffMs" => 5_000, "maxBackoffMs" => 5_000},
          "timeoutMs" => 5_000
        }
      ],
      "terminal" => true
    }
  },
  "capabilities" => ["durable-activities", "retries"]
}

{:ok, _parked_started} =
  Runtime.start(
    runtime,
    parked_definition,
    "diagnostics-parked",
    %{
      "request" => canary_input
    },
    "alpha"
  )

{:ok, parked_result} =
  Runtime.poll_and_execute_in(runtime, "alpha", "default", "inspector-worker")

true = parked_result["status"] == "Running"

%{
  rows: [
    [
      parked_occurrence,
      parked_attempt,
      parked_queue,
      parked_handler,
      parked_available_at,
      parked_lease_token,
      parked_lease_owner,
      parked_lease_expires_at
    ]
  ]
} =
  FlowkitStore.Repo.query!(
    """
    SELECT occurrence_id, attempt, queue, handler, available_at,
           lease_token, lease_owner, lease_expires_at
    FROM inspector_gate.tasks
    WHERE namespace = 'alpha' AND run_id = 'diagnostics-parked'
    ORDER BY occurrence_id, attempt
    LIMIT 1
    """,
    []
  )

true = is_binary(parked_occurrence)
true = parked_attempt >= 1
true = parked_queue == "default"
true = parked_handler == "parked.v1"
true = is_integer(parked_available_at)
true = parked_lease_token == nil
true = parked_lease_owner == nil
true = parked_lease_expires_at == nil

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

FlowkitStore.Repo.query!(
  """
  CREATE OR REPLACE VIEW inspector_gate.run_definitions AS
  SELECT namespace, run_id,
    COALESCE(snapshot #>> '{pin,workflowId}', snapshot #>> '{pin,workflow_id}') AS workflow_id,
    COALESCE(snapshot #>> '{pin,definitionId}', snapshot #>> '{pin,definition_id}') AS definition_id,
    snapshot #>> '{pin,version}'       AS version,
    snapshot #>> '{pin,definition_hash}' AS definition_hash,
    snapshot ->> 'stage'               AS stage,
    snapshot #>> '{projections,kernelState,entryEpoch}' AS entry_epoch,
    snapshot #> '{kernel_definition}'  AS kernel_definition,
    snapshot #> '{pin,snapshot}'       AS durable_snapshot,
    COALESCE((SELECT jsonb_agg(jsonb_build_object('seq', e->'sequence', 'stage', e->'nextState'->>'stage') ORDER BY (e->>'sequence')::bigint)
      FROM jsonb_array_elements(COALESCE(snapshot #> '{projections,kernelState,events}', '[]'::jsonb)) e
      WHERE e->>'t' = 'transition'), '[]'::jsonb) AS stage_visits
  FROM inspector_gate.runs
  """,
  []
)

FlowkitStore.Repo.query!(
  "REVOKE ALL ON inspector_gate.run_definitions FROM PUBLIC",
  []
)

FlowkitStore.Repo.query!(
  "GRANT SELECT ON inspector_gate.run_definitions TO #{reader_role}",
  []
)

FlowkitStore.Repo.query!(
  """
  CREATE OR REPLACE VIEW inspector_gate.run_overview AS
  SELECT namespace, run_id, status, revision, updated_at,
    snapshot ->> 'stage' AS stage,
    snapshot -> 'wait' ->> 'event_type' AS wait_event_type,
    CASE WHEN snapshot -> 'wait' ->> 'deadline' ~ '^[0-9]{1,18}$' THEN (snapshot -> 'wait' ->> 'deadline')::bigint END AS wait_deadline,
    snapshot -> 'timer' ->> 'occurrence_id' AS timer_occurrence,
    CASE WHEN snapshot -> 'timer' ->> 'deadline' ~ '^[0-9]{1,18}$' THEN (snapshot -> 'timer' ->> 'deadline')::bigint END AS timer_deadline
  FROM inspector_gate.runs
  """,
  []
)

FlowkitStore.Repo.query!(
  "REVOKE ALL ON inspector_gate.run_overview FROM PUBLIC",
  []
)

FlowkitStore.Repo.query!(
  "GRANT SELECT ON inspector_gate.run_overview TO #{reader_role}",
  []
)

FlowkitStore.Repo.query!(
  """
  CREATE OR REPLACE VIEW inspector_gate.run_trace AS
  SELECT namespace, run_id,
    COALESCE((SELECT jsonb_agg(jsonb_build_object('seq', h->>'sequence', 'at', h->>'at', 'kind', h->>'kind'))
      FROM jsonb_array_elements(COALESCE(snapshot->'history', '[]'::jsonb)) h
      WHERE h->>'sequence' ~ '^[0-9]{1,18}$'), '[]'::jsonb) AS history,
    COALESCE((SELECT jsonb_agg(jsonb_build_object('seq', e->>'sequence', 'action', e->'transition'->>'action',
        'from', e->'transition'->>'fromStage', 'to', e->'transition'->>'nextStage', 'status', e->'transition'->>'status'))
      FROM jsonb_array_elements(COALESCE(snapshot #> '{projections,kernelState,events}', '[]'::jsonb)) e
      WHERE e->>'t' = 'transition'), '[]'::jsonb) AS kernel_events
  FROM inspector_gate.runs
  """,
  []
)

FlowkitStore.Repo.query!(
  "REVOKE ALL ON inspector_gate.run_trace FROM PUBLIC",
  []
)

FlowkitStore.Repo.query!(
  "GRANT SELECT ON inspector_gate.run_trace TO #{reader_role}",
  []
)

FlowkitStore.Repo.query!(
  """
  CREATE OR REPLACE VIEW inspector_gate.run_diagnostics AS
  SELECT r.namespace, r.run_id,
    COALESCE((SELECT jsonb_agg(jsonb_build_object('occurrence_id', t.occurrence_id, 'attempt', t.attempt,
        'queue', t.queue, 'handler', t.handler, 'available_at', t.available_at,
        'lease_expires_at', t.lease_expires_at) ORDER BY t.occurrence_id, t.attempt)
      FROM inspector_gate.tasks t WHERE t.namespace = r.namespace AND t.run_id = r.run_id), '[]'::jsonb) AS tasks,
    COALESCE((SELECT jsonb_agg(jsonb_build_object('entry_epoch', p.entry_epoch, 'step', p.step, 'phase', p.phase,
        'join_key', p.join_key, 'revision', p.revision, 'created_at', p.created_at) ORDER BY p.created_at, p.entry_epoch, p.step)
      FROM inspector_gate.branch_plans p WHERE p.namespace = r.namespace AND p.run_id = r.run_id), '[]'::jsonb) AS plans,
    COALESCE((SELECT jsonb_agg(jsonb_build_object('entry_epoch', b.entry_epoch, 'step', b.step, 'phase', b.phase,
        'revision', b.revision, 'branch_id', b.branch_id, 'task_id', b.task_id, 'position', b.position, 'queue', b.queue)
        ORDER BY b.entry_epoch, b.step, b.revision, b.position)
      FROM inspector_gate.branch_tasks b WHERE b.namespace = r.namespace AND b.run_id = r.run_id), '[]'::jsonb) AS branches,
    COALESCE((SELECT jsonb_agg(jsonb_build_object('entry_epoch', j.entry_epoch, 'step', j.step, 'phase', j.phase,
        'join_key', j.join_key, 'plan_revision', j.plan_revision, 'revision', j.revision, 'created_at', j.created_at)
        ORDER BY j.created_at, j.entry_epoch, j.step)
      FROM inspector_gate.branch_joins j WHERE j.namespace = r.namespace AND j.run_id = r.run_id), '[]'::jsonb) AS joins,
    (SELECT count(*) FROM inspector_gate.operations o WHERE o.namespace = r.namespace AND o.run_id = r.run_id) AS operations_count
  FROM inspector_gate.runs r
  """,
  []
)

FlowkitStore.Repo.query!(
  "REVOKE ALL ON inspector_gate.run_diagnostics FROM PUBLIC",
  []
)

FlowkitStore.Repo.query!(
  "GRANT SELECT ON inspector_gate.run_diagnostics TO #{reader_role}",
  []
)

FlowkitStore.Repo.query!(
  """
  CREATE OR REPLACE VIEW inspector_gate.run_watch AS
  SELECT r.namespace, r.run_id, r.revision, r.status,
    md5(COALESCE((SELECT string_agg(t.occurrence_id || ':' || t.attempt || ':' || COALESCE(t.available_at::text,'') || ':' || COALESCE(t.lease_expires_at::text,''), '|' ORDER BY t.occurrence_id, t.attempt)
      FROM inspector_gate.tasks t WHERE t.namespace = r.namespace AND t.run_id = r.run_id), '')) AS lease_signature
  FROM inspector_gate.runs r
  """,
  []
)

FlowkitStore.Repo.query!(
  "REVOKE ALL ON inspector_gate.run_watch FROM PUBLIC",
  []
)

FlowkitStore.Repo.query!(
  "GRANT SELECT ON inspector_gate.run_watch TO #{reader_role}",
  []
)

IO.puts("executor fixture ready")
