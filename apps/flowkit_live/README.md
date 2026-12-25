# FlowKit Live Inspector

`flowkit_live` is an optional, read-only Phoenix LiveView mount that summarizes
executor runs and projects FlowKit definitions from PostgreSQL. It does not
change FlowKit evaluation, execution, persistence formats, gRPC, or any sibling
application.

This slice covers the LV1–LV9 gates: an authenticated optional mount, bounded,
tenant-scoped run summaries, read-only definition pages plus pinned run
overlays, a filterable/paged run explorer with stage and wait/timer summaries,
a separate trace view for durable history and interpreter transitions, a
read-only per-run diagnostics view for tasks, branch plans, branches, joins and
an operations count, opt-in live follow with coalesced polling, pause/resume,
stale display and terminal stop, and standalone distribution (authenticated
standalone host, one-command local demo, Docker packaging and the CI
dependency-isolation gate). Graph execution timelines remain subsequent
milestones.

## Host integration

Import `Phoenix.LiveView.Router` for `live/3` and `FlowkitLive.Router` for
`flowkit_live/1`, then call `flowkit_live/1` inside the host's own Phoenix
browser scope after the host has configured its session, CSRF and
authorization policy. The mount path may be any local path; list/detail and
Back links derive from the current `handle_params` URI path.

```elixir
import Phoenix.LiveView.Router, only: [live: 3]
import FlowkitLive.Router, only: [flowkit_live: 1]

scope "/" do
  pipe_through :browser
  flowkit_live("/flowkit")
end
```

The host owns the trusted server configuration:

- `config :flowkit_live, :policy` — unary function receiving only
  `%{"actor" => opaque_identity}` from the signed session and returning
  `{:ok, namespace}` or `:denied`. Missing/invalid actors, missing policy and
  policy exceptions/throws/exits fail closed before any read.
- `config :flowkit_live, :reader` — a host-owned, dedicated `Postgrex`
  connection PID using a SELECT-only role. The Inspector never reads a
  namespace or connection from route or query parameters.
- `config :flowkit_live, :read_observer` — optional zero-arity host callback
  used by the local test host to count authorized reads. It receives no row or
  payload values.
- `config :flowkit_live, :pubsub` — optional `Phoenix.PubSub` server name used
  for live follow (the test host uses `FlowkitLive.TestPubSub`).
- `config :flowkit_live, :follow` — optional opt-in live follow switch. Set it
  to `true` (default server `FlowkitLive.Follow`) or a keyword map
  `[server: ..., pubsub: ...]`. Live follow starts only when this is enabled
  and the configured `FlowkitLive.Follow` process and PubSub are alive; when
  absent, the existing manual Refresh behavior is unchanged.

Live follow uses the host-started child below (with the same reader connection
and PubSub server used by the Inspector):

```elixir
{FlowkitLive.Follow,
 [name: FlowkitLive.Follow, reader: db_pid, pubsub: MyApp.PubSub, interval_ms: 700]}
```

`/flowkit` renders a scoped, filterable run explorer from
`FlowkitLive.Reader.overview/5`; `/flowkit?run=<run_id>` renders the linked safe
detail (the same surface also works at any other mount path such as
`/ops/inspector`). `#refresh` rechecks authorization before calling
`FlowkitLive.Reader` again. Only allowlisted scalar overview fields (`id`,
`status`, `revision`, `updated_at`, `stage`, `wait_event_type`,
`wait_deadline`, `timer_occurrence`, `timer_deadline`) and detail fields are
assigned and rendered. Unavailable/failed reads show a neutral unavailable
message, never success or cached payloads. No raw snapshot, payload, error
text, lease token, credential or arbitrary JSON inspector is exposed.

## Definition views (LV3–LV4)

`flowkit_live/1` now mounts two LiveView routes: the run surface at the
configured base path and definitions at `base <> "/definitions"`. The
definitions route derives its base path by stripping the trailing
`/definitions` after the existing safe local-path checks, so nested mounts such
as `/ops/inspector/definitions` keep all back links, catalogue links and run
links under `/ops/inspector`. Definition keys and run identifiers are
`URI.encode_www_form/1`-encoded in links.

Routes (all relative to the host mount base):

- `GET {base}/definitions` — authorized catalogue list; shows key, label,
  definition id, version and format. Requires an authorized scope; performs no
  run-data read. An unset or empty catalogue renders a neutral empty message.
- `GET {base}/definitions?id=<key>` — pre-run definition detail rendering both
  projections: a statechart outline and a workflow outline. Unknown keys and
  invalid `view` values render a neutral "Definition not available" message
  without crashing.
- `GET {base}?run=<run_id>` — existing run summary/detail, unchanged.
- `GET {base}?run=<run_id>&view=statechart|workflow` — run overlay built only
  from the run's pinned definition (`kernel_definition` or `pin.snapshot` via
  `FlowkitLive.Reader.definition/3`), never from the catalogue. It displays
  pinned `definition_id`, `workflow_id`, `version`, `definition_hash`, current
  `stage`, `entry_epoch`, recorded stage visits as `seq: stage`, and highlights
  the current stage with `aria-current="step"` / `data-current="true"` and
  visited stages with `data-visited="true"`. A newer catalogue entry with the
  same key never changes the overlay.

The host supplies definitions as trusted server configuration:

```elixir
config :flowkit_live, :definitions, fn ->
  [
    %{key: "review-flow", label: "Review flow", definition: definition_map}
  ]
end
```

`:definitions` must be a zero-arity function returning a list of
`%{key: binary, label: binary, definition: map}` entries. Unset, non-function,
raised/thrown sources and malformed entries fail closed to an empty catalogue.
`FlowkitLive.Definitions.catalogue/0`, `fetch/1`, `statechart/1` and
`workflow/1` project only allowlisted structural fields; inputs, templates,
secrets and notification bodies never enter the UI models. Unsupported formats
(for example durable definitions on the statechart view) render a neutral
"not available for this definition format" message.

### View SQL and grants

The disposable fixture adds a read view owned by the setup identity and grants
SELECT only to `inspector_reader`:

```sql
CREATE OR REPLACE VIEW inspector_gate.run_definitions AS
SELECT namespace, run_id,
  COALESCE(snapshot #>> '{pin,workflowId}', snapshot #>> '{pin,workflow_id}') AS workflow_id,
  COALESCE(snapshot #>> '{pin,definitionId}', snapshot #>> '{pin,definition_id}') AS definition_id,
  snapshot #>> '{pin,version}'         AS version,
  snapshot #>> '{pin,definition_hash}' AS definition_hash,
  snapshot ->> 'stage'                 AS stage,
  snapshot #>> '{projections,kernelState,entryEpoch}' AS entry_epoch,
  snapshot #> '{kernel_definition}'    AS kernel_definition,
  snapshot #> '{pin,snapshot}'         AS durable_snapshot,
  COALESCE((SELECT jsonb_agg(jsonb_build_object(
      'seq', e->'sequence', 'stage', e->'nextState'->>'stage')
      ORDER BY (e->>'sequence')::bigint)
    FROM jsonb_array_elements(
      COALESCE(snapshot #> '{projections,kernelState,events}', '[]'::jsonb)) e
    WHERE e->>'t' = 'transition'), '[]'::jsonb) AS stage_visits
FROM inspector_gate.runs;

REVOKE ALL ON inspector_gate.run_definitions FROM PUBLIC;
GRANT SELECT ON inspector_gate.run_definitions TO inspector_reader;
```

The persisted pin uses camelCase wire keys (`pin.workflowId`,
`pin.definitionId`), hence the `COALESCE` compatibility fallbacks in the view.
The reader role keeps column SELECT on `inspector_gate.runs` and gains no
direct access to `snapshot` or `kernel_definition` as base columns;
`FlowkitLive.Reader.definition/3` binds namespace/run id as parameters and
validates every returned field.

### What is shown and hidden

- Statechart: stages with Initial/Final badges, entry steps (`kind: ref
  (gate: human)`), transitions (`action → target` or `↺ self`), kind, status,
  policy, pending role, guards, tracks, SLA (`after`, escalation action and
  notify), global actions, tracks, plus a simple inline SVG diagram.
- Workflow: ordered steps per stage, including entry kinds `system`/`rule`/`ai`
  and the orchestrate placeholder `tasks: dynamic`, per-action steps, and
  durable operations (`activity`, `waitForEvent`, `sleep`, `sleepUntil`) with
  explicit `unknown operation` placeholders. Missing/unknown operations are
  never expanded or invented.
- Run overlay: pinned identity/hash/version, stage, entry epoch, recorded
  transition visits and current/visited stage marks.
- Hidden: raw `snapshot`, `input`, `inputTemplate`, `secret`, notification
  bodies/templates, payloads, step results, errors, lease tokens, credentials,
  task/operation payloads and arbitrary JSON. Canary checks cover existing
  private fields plus canaries planted in definition inputs, secrets and
  notification bodies; they must be absent from HTML, refresh diffs and logs.

Rollback for these views is removing the extra `flowkit_live/1` definitions
route (or restoring the previous macro), deleting the fixture view/inspector
role with the disposable schema, and shutting down the host-owned reader
connection. No executor state, migrations or store rows are written by the
definition pages or overlay.

## Run explorer and trace views (LV5–LV6)

Routes (all relative to the host mount base):

- `GET {base}` — authorized run explorer backed by
  `FlowkitLive.Reader.overview/5` using `inspector_gate.run_overview`.
  - Status filter links: `All`, `Running`, `Waiting`, `Completed`, `Failed`,
    `Cancelled` via `?status=<status>`; the active link carries
    `aria-current="page"` and a highlighted class. `?status=All` and unknown or
    invalid status values fall back to `All`; every filter link preserves the
    mount base path and resets paging to page one.
  - Keyset paging uses `?cursor=<updated_at_ms_integer_text>&cursor_id=<run_id>`
    and preserves the active `status` and base path. The next-page link is only
    rendered when `Reader.overview/5` returns `next_cursor`; a page-one reset
    link clears the cursor while preserving status/filter and page size.
    Missing/invalid cursor pairs (non-integer, negative, overflow, empty id,
    partial pair) fall back to the first page and never crash. An optional
    `?limit=<1..50>` (default 50) selects the page size for the bounded reader;
    invalid/out-of-range limits fall back to 50.
  - Each row shows the id link, status, current stage, revision, updated time
    formatted as UTC, and a wait/timer summary computed only from recorded
    deadline milliseconds: `waiting for <event_type> until <UTC>` (or `waiting
    until <UTC>` when an event type is absent) and/or `sleeping until <UTC>`.
    A summary is omitted when its recorded deadline is `nil`; no durations or
    deadlines are inferred.
- `GET {base}?run=<run_id>` — existing run summary/detail, unchanged, with
  links to `?run=<id>&view=statechart`, `view=workflow` and `view=trace`.
- `GET {base}?run=<run_id>&view=trace` — trace page. It reads the pinned
  identity via `FlowkitLive.Reader.definition/3` (`definition_id`,
  `workflow_id`, `version`, `definition_hash`, `stage`, `entry_epoch`) and the
  trace via `FlowkitLive.Reader.trace/3`. Two explicitly headed, separate
  sections are rendered:
  - **Durable history (history sequence)** ordered by durable history `seq`
    (ascending), with columns `seq`, `Recorded at (UTC)` (or `unavailable` when
    the recorded `at` is absent) and `kind`.
  - **Interpreter transitions (kernel event order)** ordered by kernel event
    `seq` (ascending), with columns `seq`, `action`, `from → to`, `status`.

  Ordering rule: durable history is ordered only by its own history sequence
  and kernel transitions only by their own event sequence. The two sections are
  never merged, re-sequenced or presented as one timeline. The trace page
  states explicitly that durations and retry attempts are shown only when
  recorded and are **not recorded for this run**; they are never inferred.
  Each list is capped by the reader at the latest 200 entries (highest `seq`),
  with an explicit truncation notice when capped. Empty lists and
  not-found/unavailable reads render neutral messages. Only the allowlisted
  sequence/timestamp/kind/transition fields above are rendered; payloads,
  history `data`, event `command`/notifications and task input/lease details
  are never selected by the view or shown.

Every route authorizes through `Access.scope/2` before any reader call. An
unauthorised filtered list or trace request redirects to `/forbidden` with the
read count unchanged. A successful trace page performs its two bounded reader
calls (`definition/3`, then `trace/3`) only after authorization.

### Run view SQL and grants

The disposable fixture adds `inspector_gate.run_overview` and
`inspector_gate.run_trace` owned by the setup identity, revokes PUBLIC, and
grants SELECT only to `inspector_reader`:

```sql
CREATE OR REPLACE VIEW inspector_gate.run_overview AS
SELECT namespace, run_id, status, revision, updated_at,
  snapshot ->> 'stage' AS stage,
  snapshot -> 'wait' ->> 'event_type' AS wait_event_type,
  CASE WHEN snapshot -> 'wait' ->> 'deadline' ~ '^[0-9]{1,18}$'
    THEN (snapshot -> 'wait' ->> 'deadline')::bigint END AS wait_deadline,
  snapshot -> 'timer' ->> 'occurrence_id' AS timer_occurrence,
  CASE WHEN snapshot -> 'timer' ->> 'deadline' ~ '^[0-9]{1,18}$'
    THEN (snapshot -> 'timer' ->> 'deadline')::bigint END AS timer_deadline
FROM inspector_gate.runs;

REVOKE ALL ON inspector_gate.run_overview FROM PUBLIC;
GRANT SELECT ON inspector_gate.run_overview TO inspector_reader;

CREATE OR REPLACE VIEW inspector_gate.run_trace AS
SELECT namespace, run_id,
  COALESCE((SELECT jsonb_agg(jsonb_build_object(
      'seq', h->>'sequence', 'at', h->>'at', 'kind', h->>'kind'))
    FROM jsonb_array_elements(COALESCE(snapshot->'history', '[]'::jsonb)) h
    WHERE h->>'sequence' ~ '^[0-9]{1,18}$'), '[]'::jsonb) AS history,
  COALESCE((SELECT jsonb_agg(jsonb_build_object(
      'seq', e->>'sequence', 'action', e->'transition'->>'action',
      'from', e->'transition'->>'fromStage',
      'to', e->'transition'->>'nextStage',
      'status', e->'transition'->>'status'))
    FROM jsonb_array_elements(
      COALESCE(snapshot #> '{projections,kernelState,events}', '[]'::jsonb)) e
    WHERE e->>'t' = 'transition'), '[]'::jsonb) AS kernel_events
FROM inspector_gate.runs;

REVOKE ALL ON inspector_gate.run_trace FROM PUBLIC;
GRANT SELECT ON inspector_gate.run_trace TO inspector_reader;
```

The views expose only the listed JSON paths; the reader role gains no base
`snapshot` access and no access to history `data`, event `command`, task
input/lease or notification bodies. `Reader.overview/5` and `Reader.trace/3`
bind namespace/run/status/cursor values as query parameters, validate every
field, and return a neutral `:unavailable` without driver details on failure.

The definition view grants deserve an explicit note: `inspector_reader` can
read the definition map columns (`kernel_definition` and Durable
`durable_snapshot`) through `inspector_gate.run_definitions` **at the database
level**. The UI allowlists which projected structural fields are copied and
rendered (via `FlowkitLive.Definitions` and the Inspector validators); raw maps,
payloads, inputs, secrets, notification bodies and arbitrary JSON never enter
rendered assigns or output.

Rollback for the explorer and trace views is removing the `flowkit_live/1`
route (or reverting `FlowkitLive.Inspector` and this README), dropping
`inspector_gate.run_overview` and `inspector_gate.run_trace` with their
`inspector_reader` grants and the disposable schema, and shutting down the
host-owned reader connection. No executor state, migrations or store rows are
written by the explorer, paging or trace reads.

## Diagnostics view (LV7)

Routes (all relative to the host mount base):

- `GET {base}?run=<run_id>&view=diagnostics` — diagnostics page. Run detail now
  links `Diagnostics view` alongside the statechart, workflow and trace links.
  The page reads the pinned identity via `FlowkitLive.Reader.definition/3`
  (definition id, workflow id, version, definition hash, current stage, entry
  epoch) and the diagnostics projection via `FlowkitLive.Reader.diagnostics/3`.
- Sections are **Tasks** (occurrence id, attempt, queue, handler, available at
  UTC, lease expires UTC or `unleased`), **Branch plans**, **Branches**
  (fan-out members: entry epoch, step, phase, revision, branch id, task id,
  position, queue), **Joins** and an **Operations count**.
- Empty sections render neutral messages (`No tasks recorded.`, `No branch
  plans recorded.`, `No branches recorded.`, `No joins recorded.`). Not-found,
  unavailable and malformed reads render neutral messages without cached data
  or crashes; unknown `view` values are neutral as well.
- Each list is capped at the first 200 entries per run, with explicit
  truncation notices when capped. `Reader.diagnostics/3` returns the four lists
  plus `tasks_truncated?`, `plans_truncated?`, `branches_truncated?`,
  `joins_truncated?` and an integer `operations_count`.
- Leases are shown only as their recorded `lease_expires_at` timestamp in UTC
  (or `unleased` when nil). The page explicitly notes that lease expiry is
  recorded metadata only and that **worker health is not observed**; no expiry
  inference or worker liveness claim is made.
- Hidden and never selected or rendered: `tasks.input`, `tasks.input_template`,
  `tasks.lease_token`, `tasks.lease_owner`, `tasks.external_activity_id`,
  `operations.result`, `operations.snapshot` and `branch_plans.plan`. Only the
  allowlisted columns listed above cross the view, reader and UI validators.
- Every route authorizes through `Access.scope/2` before any reader call. An
  unauthorised diagnostics request redirects to `/forbidden` with the read
  count unchanged; a successful page performs its two bounded reader calls
  (`definition/3`, then `diagnostics/3`) only after authorization.

### Diagnostics view SQL and grants

The disposable fixture adds `inspector_gate.run_diagnostics` owned by the setup
identity, revokes PUBLIC, and grants SELECT only to `inspector_reader`:

```sql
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
FROM inspector_gate.runs r;

REVOKE ALL ON inspector_gate.run_diagnostics FROM PUBLIC;
GRANT SELECT ON inspector_gate.run_diagnostics TO inspector_reader;
```

The fixture seeds a real `alpha/diagnostics-parked` run through the executor:
an activity handler returns a retryable `ActivityError` once, so the executor
commits a rescheduled attempt-2 task row with an unleased lease. No task,
branch or operation rows are inserted by hand. The reader role remains unable
to select `tasks.lease_token`, `tasks.input`, `operations.result` or
`branch_plans.plan` from the base tables (`insufficient_privilege`); only the
projected view columns are readable. `Reader.diagnostics/3` binds namespace and
run id as parameters and validates every returned field, returning
`:not_found`, `{:error, :invalid}` or neutral `{:error, :unavailable}` without
driver details. The fixture's seeded run does not produce branch plan/branch/
join rows (that requires an orchestration branch scenario), so those lists are
empty for the seeded run and the tests assert the neutral empty states.

Rollback for the diagnostics view is removing the `view=diagnostics` link and
route handling from `FlowkitLive.Inspector`, reverting `Reader.diagnostics/3`
and this README, dropping `inspector_gate.run_diagnostics` with its
`inspector_reader` grants and the disposable schema, and shutting down the
host-owned reader connection. No executor state, migrations or store rows are
written by the diagnostics reads.

## Live follow (LV8)

Live follow is opt-in. When `config :flowkit_live, :follow` is enabled and the
`FlowkitLive.Follow` process is running, run views (`?run=<id>`, `view=statechart`,
`view=workflow`, `view=trace`, `view=diagnostics`) subscribe to their namespace
run topic and register as a watcher after authorization. List and definitions
pages never follow.

- **Coalesced polling.** A single interval timer (default 700 ms) calls
  `FlowkitLive.Reader.watch/3` at most once per watched `{namespace, run_id}`
  regardless of how many viewers are watching that run. The first observed
  snapshot is broadcast too (a viewer registered before the first tick is never
  left waiting for a second change); subsequent identical snapshots are not
  re-broadcast. The process never writes to PostgreSQL.
- **Namespaced topic and payload.** Broadcasts go through `Phoenix.PubSub` on
  `"flowkit_follow:<encoded_namespace>:<encoded_run_id>"` (each component
  URL-safe base64 encoded without padding, so `:` inside a namespace or run id
  cannot collide with another pair) as
  `{:flowkit_follow, %{namespace: ns, run_id: id, revision: rev, status: st, lease_signature: sig}}`.
  Different namespaces with the same run id have separate topics and watch
  entries, so follow never crosses a tenant boundary.
- **Bounded memory.** There is one watch entry per run, one timer, terminal
  entries are evicted, watcher pids are monitored and dropped on `:DOWN`, and an
  entry is removed when its last watcher calls `unwatch/4`, dies, or is
  unsubscribed (including on socket termination or authorization denial).
- **Refresh within two seconds locally.** The default 700 ms interval refreshes
  a changed run or lease projection well within two seconds locally; tests inject
  a short interval and deterministic stub readers.
- **Relevance.** A `revision`/`status` change reloads the detail, statechart/
  workflow overlay or trace view. A `lease_signature` change reloads diagnostics
  (and any revision/status change reloads diagnostics as well); lease changes on
  detail/overlay/trace alone do not reload those pages. The lease signature is
  computed independently of the parent run revision from rescheduled task
  `available_at`/`lease_expires_at`, so a lease/task change is observed even
  when `runs.revision` is unchanged (for example the parked attempt-2 task).
- **Authorization on every follow message.** Each incoming `{:flowkit_follow, …}`
  payload is validated for the full shape before use (malformed payloads are
  ignored without reloading or crashing) and re-checks `Access.scope/2` before
  reloading. A denial clears prior data, drops the subscription/watch and
  redirects to `/forbidden` with no new read. A namespace change is also treated
  as denial and cleared.
- **Pause / resume.** `#follow-pause` and `#follow-resume` toggle follow without
  discarding data. Paused views stop subscribing/watching and ignore follow
  messages; the page shows `Paused — showing data as of <UTC>`. Resuming
  re-subscribes/re-watches (only marking follow active when both subscribe and
  watch succeed) and reloads the current page once. If Follow/PubSub is not
  running, the page surfaces `Live follow is unavailable — showing data as of
  <UTC>. Use Resume to retry.` and keeps `#follow-resume` available for retry;
  a successful retry re-subscribes and reloads. A paused view still re-authorizes
  on resume before reloading.
- **Stale display.** If a follow reload fails with reader unavailable, the last
  successfully loaded rows are kept and an explicit stale marker is shown with
  the last-good UTC time (and the last attempt time). On the next successful
  reload the marker clears. Authorization denial never keeps data.
- **Terminal stop.** `Completed`, `Failed` and `Cancelled` are terminal. The
  Follow process broadcasts the terminal state once, evicts the watch entry and
  stops polling. The view reloads once, stops following, and shows
  `Run finished — follow stopped`. Later synthetic messages or broadcasts do not
  reload it.
- **Reconnect.** Mount and `handle_params` rebuild durable page state from the
  database and re-subscribe/re-watch when follow is enabled; a reconnected
  socket gets fresh durable state and resumes following the same run.
- **No every-intermediate-snapshot promise.** Follow observes durable state only
  at each polling tick. Multiple intermediate commits between ticks can be
  coalesced/skipped; the page shows the latest durable state observed, not a
  claim that every intermediate snapshot was displayed. PubSub only wakes
  viewers; PostgreSQL remains the source of truth.
- **Reader shape.** `FlowkitLive.Reader.watch/3` binds namespace and run id and
  returns `{:ok, %{revision: int, status: binary, lease_signature: binary}}`,
  `:not_found`, `{:error, :invalid}` (invalid identifiers) or
  `{:error, :unavailable}` (query failure/malformed row). It validates the
  integer revision, nonempty status and 32-character lowercase md5 signature.

### Live follow SQL and grants

The disposable fixture adds `inspector_gate.run_watch`, owned by the setup
identity, revokes PUBLIC, and grants SELECT only to `inspector_reader`:

```sql
CREATE OR REPLACE VIEW inspector_gate.run_watch AS
SELECT r.namespace, r.run_id, r.revision, r.status,
  md5(COALESCE((SELECT string_agg(t.occurrence_id || ':' || t.attempt || ':' || COALESCE(t.available_at::text,'') || ':' || COALESCE(t.lease_expires_at::text,''), '|' ORDER BY t.occurrence_id, t.attempt)
    FROM inspector_gate.tasks t WHERE t.namespace = r.namespace AND t.run_id = r.run_id), '')) AS lease_signature
FROM inspector_gate.runs r;

REVOKE ALL ON inspector_gate.run_watch FROM PUBLIC;
GRANT SELECT ON inspector_gate.run_watch TO inspector_reader;
```

`Follow` accepts injectable `reader:` (a connection pid or zero-arity function
returning `{:ok, conn} | :error`), `watch_reader:` (default
`&FlowkitLive.Reader.watch/3`, used by stubbed tests), `pubsub:` and
`interval_ms:`. The test host enables follow with its reader connection and
starts `FlowkitLive.Follow`; the browser host does the same.

Rollback for live follow is clearing/removing `config :flowkit_live, :follow`,
stopping the `FlowkitLive.Follow` child and dropping the `#follow-pause`/
`#follow-resume` controls and follow notices/handlers from `FlowkitLive.Inspector`.
The optional `run_watch` view can be dropped with its `inspector_reader` grant;
`Reader.watch/3` remains an additive read helper. No executor state, migrations
or store rows are written by live follow.

## Standalone distribution (LV9)

The standalone host serves the same `FlowkitLive.Router.flowkit_live/1`,
`FlowkitLive.Inspector`, `Access`, `Definitions`, `Reader` and `Follow`
modules as the embedded mount — it is not a behaviour fork. It is read-only and
fail-closed. Live code lives in `lib/flowkit_live/standalone.ex`
(`FlowkitLive.Standalone`, `.Endpoint`, `.Router`, `.Controller`, `.Layout`,
`.SessionPlug`, `.AssetFallback`, `.ErrorHTML`) and never imports test-host
modules. `bandit` is a runtime dependency; `lazy_html` remains test-only.

### Standalone host

Required environment:

| Variable | Contract |
| --- | --- |
| `FLOWKIT_INSPECTOR_TOKEN` | non-empty, non-blank access token |
| `FLOWKIT_INSPECTOR_READER_HOST` | reader PostgreSQL host |
| `FLOWKIT_INSPECTOR_READER_PORT` | reader PostgreSQL port, `1..65535` |
| `FLOWKIT_INSPECTOR_READER_DATABASE` | reader database |
| `FLOWKIT_INSPECTOR_READER_USERNAME` | SELECT-only reader role |
| `FLOWKIT_INSPECTOR_READER_PASSWORD` | reader role password |

Optional environment: `FLOWKIT_INSPECTOR_PORT` (default `4040`),
`FLOWKIT_INSPECTOR_BIND` (default `127.0.0.1`), `FLOWKIT_INSPECTOR_NAMESPACE`
(default `alpha`), `FLOWKIT_INSPECTOR_FOLLOW` (`1`/`0`, default `1`). Missing,
blank or malformed values fail startup before any listener binds, and errors
never include secret values.

`FlowkitLive.Standalone.config/1` validates the environment and returns
`{:ok, config}` or `{:error, reason}`. `FlowkitLive.Standalone.reader_opts/1`
builds the dedicated `Postgrex` connection options (`ssl: false`, 5 s
connect/query timeouts, pool size 1, logging off, sensitive connection errors
suppressed). `FlowkitLive.Standalone.policy/1` grants only the configured
namespace when the session actor equals the token digest
(`:crypto.hash(:sha256, token) |> Base.url_encode64(padding: false)`) compared
with `Plug.Crypto.secure_compare/2`; any other actor, missing actor or absent
session is `:denied`.

Routes:

- `GET /` redirects to `/flowkit`.
- `GET /login` renders the CSRF-protected token form; `POST /login` (CSRF
  required) stores only `%{"actor" => digest}` in the signed session cookie and
  redirects to `/flowkit`; a wrong token returns 403 with a generic message and
  no session.
- `POST /logout` clears the session actor and redirects to `/login`.
- `GET /forbidden` returns an explicit 403 page; denied Inspector mounts
  redirect here.
- `flowkit_live("/flowkit")` mounts the run list/detail and
  `/flowkit/definitions` views with the same server policy and reader.
- `/live` is the Phoenix LiveView socket using the runtime session options;
  `/inspector-assets` serves `phoenix.min.js` and
  `phoenix_live_view.min.js` from the installed `:phoenix` and
  `:phoenix_live_view` `priv/static` directories (no CDN), with a 404 fallback
  for unknown assets.

The endpoint is configured at boot with generated `secret_key_base`, session
signing salt and LiveView signing salt, cookie session options, parsers, CSRF
and local origins. `FlowkitLive.Standalone.main/0` starts `Phoenix.PubSub`,
`FlowkitLive.Follow`, the reader connection and the endpoint (`server: true`),
prints only `http://<bind>:<port>/`, traps `SIGTERM`/`SIGHUP` and halts
cleanly. `scripts/standalone.exs` calls `FlowkitLive.Standalone.main/0`:

```bash
cd apps/flowkit_live
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 MIX_ENV=prod
mix run --no-halt scripts/standalone.exs
```

### Local demo

`scripts/demo.sh` is the one-command loopback demonstration. It requires
Docker (a local `postgres:16` image), Elixir 1.18/OTP 27, `python3` (free local
port selection) and dependencies fetched once with `mix deps.get`. It:

- records the `postgres:16` image ID and creates a disposable container
  published on a random `127.0.0.1` port with generated setup and reader
  passwords passed through the environment (never printed);
- seeds real executor runs through
  `apps/flowkit_live/test/support/executor_fixture.exs`, run with
  `MIX_ENV=test` from `apps/flowkit_exec` with `FLOWKIT_TEST_POSTGRES_URL` and
  `INSPECTOR_READER_PASSWORD`;
- exports the `FLOWKIT_INSPECTOR_READER_*` settings, generates
  `FLOWKIT_INSPECTOR_TOKEN` and picks a free `FLOWKIT_INSPECTOR_PORT`, prints
  the generated demo token once (clearly marked as a local demo credential),
  then runs the standalone host (`MIX_ENV=prod`) which prints the URL once;
- on `EXIT`/`INT`/`TERM` stops only its captured child and removes only the
  captured container ID and that container's anonymous volumes, then verifies
  removal. It never touches unrelated containers.

```bash
cd apps/flowkit_live
bash scripts/demo.sh
# open the printed http://127.0.0.1:PORT/ URL
# stop with Ctrl-C or SIGTERM to the standalone process
```

### Docker

`Dockerfile` is a multi-stage local image on `elixir:1.18.3-otp-27`:

- build stage: `MIX_ENV=prod`, `mix local.hex/rebar`, `mix deps.get --only prod`,
  `mix deps.compile`, then `mix compile --warnings-as-errors`;
- runtime stage: copies `_build/prod` (including `deps` build artifacts), the
  app, config and `scripts/standalone.exs`, runs as non-root user `flowkit`
  (uid 10001), `EXPOSE 4040`, `CMD ["mix","run","--no-halt","scripts/standalone.exs"]`;
- `.dockerignore` excludes `_build`, `deps`, `test`, `.git` and build outputs.

Build locally only (do not push):

```bash
cd apps/flowkit_live
docker build -t flowkit-inspector:local .
docker run --rm -p 127.0.0.1:4040:4040 \
  --add-host=host.docker.internal:host-gateway \
  -e FLOWKIT_INSPECTOR_BIND=0.0.0.0 \
  -e FLOWKIT_INSPECTOR_PORT=4040 \
  -e FLOWKIT_INSPECTOR_TOKEN=demo-token \
  -e FLOWKIT_INSPECTOR_READER_HOST=host.docker.internal \
  -e FLOWKIT_INSPECTOR_READER_PORT=5432 \
  -e FLOWKIT_INSPECTOR_READER_DATABASE=flowkit_inspector \
  -e FLOWKIT_INSPECTOR_READER_USERNAME=inspector_reader \
  -e FLOWKIT_INSPECTOR_READER_PASSWORD=... \
  flowkit-inspector:local
```

Set `FLOWKIT_INSPECTOR_BIND=0.0.0.0` inside the container and publish only on
`127.0.0.1`. The container prints the URL for its bind address; access it
through the published host port. Do not publish the image or deploy it from
this slice.

### CI isolation check

`.github/workflows/elixir.yml` adds a `Check sibling dependency isolation` step
after dependency installation. For `apps/flowkit_lang`,
`apps/flowkit_store` and `apps/flowkit_exec` it runs `mix deps.tree` and fails
if the output matches `phoenix|flowkit_live|inspector`, proving the executor,
store and language apps have not gained the Phoenix/Inspector stack. Existing
pinned action SHAs and the `pg16.sh` routing for `apps/flowkit_live/` are
unchanged. Per the existing workflow, hosted GitHub Actions runs are not
claimed by this local slice.

### Removal / rollback

Unmount `flowkit_live/1` from the host router (or remove the standalone
endpoint, `FlowkitLive.Standalone`, `scripts/standalone.exs`,
`scripts/demo.sh`, `Dockerfile`, `.dockerignore` and the CI isolation step),
stop the endpoint, `Phoenix.PubSub`/`FlowkitLive.Follow` and the
`Postgrex` reader connection; drop the disposable `inspector_gate` views and
`inspector_reader` grants with the schema. That removes the UI and its
packaging. FlowKit executor evaluation, store formats/migrations, binaries and
sibling apps are unchanged. Verify sibling apps with `mix deps.tree` (no
`phoenix`, `flowkit_live` or `inspector`) and run their existing suites. No
executor state or store rows are written by the standalone host or demo beyond
the disposable fixture seeding used for the demo.

### What was locally verified vs not exercised

Locally verified for LV9 (from `apps/flowkit_live` with
`LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 MIX_ENV=test`):

- `mix deps.get` (bandit runtime change; lock resolved with no drift),
  `mix format --check-formatted`, `mix compile --warnings-as-errors`,
  `mix credo` (57 checks, no issues) and `mix dialyzer` (0 errors);
- `bash test/support/pg16.sh mix test --warnings-as-errors`: **119 tests, 0
  failures** (106 existing + 13 new standalone tests, no existing test edits),
  with fixture container/anonymous-volume cleanup verified;
- `bash -n scripts/demo.sh` and a bounded loopback demo smoke that seeded the
  fixture, started the standalone host, printed the demo token once and the URL
  once, and cleaned up its captured container and anonymous volumes;
- sibling `mix deps.tree` for `apps/flowkit_lang`, `apps/flowkit_store` and
  `apps/flowkit_exec` shows no `phoenix`, `flowkit_live` or `inspector`;
- `docker build --check .` reported no warnings, and a real local
  `docker build -t flowkit-inspector:lv9-local .` completed (no push).

Not exercised or not claimed:

- hosted GitHub Actions CI (no push/run was performed);
- the built Docker image was not started as a container against PostgreSQL,
  and no image was published or deployed;
- full browser/Chromium click-through was run by the parent in a loopback
  session against `scripts/demo.sh` (standalone host + disposable PG16):
  `/flowkit` unauthenticated → `/forbidden`, `/login` wrong token rejected,
  correct token → scoped alpha list, definitions page, trace
  (`submit draft → review`), diagnostics (operations), follow pause — no
  console errors;
- production schema selection, TLS termination and multi-user/multi-namespace
  token management are out of scope.

Remaining LV9 gaps:

- the fixed `inspector_gate` schema/view/role expectations remain the only
  supported production reader schema;
- token authentication is demo-grade and single-actor/single-namespace (one
  configured token, one namespace; no user directory, rotation UI or per-actor
  revocation beyond changing the token);
- no TLS termination is included: the standalone host serves local HTTP and the
  session cookie is `secure: false` for loopback; put a TLS reverse proxy in
  front for any non-loopback deployment. LiveView's socket `Origin` check only
  accepts loopback origins unless the bind address matches the public origin,
  so a reverse-proxied hostname needs the bind/origins config adjusted;
- the standalone `Postgrex` reader connection is registered under its initial
  process id in application env; a supervisor restart of that child fails
  closed (reads unavailable) until the host restarts. A registered reader name
  would remove that availability gap;
- Docker image runtime smoke and hosted CI remain unverified until exercised in
  an environment with a reachable reader database and hosted runner.

## Proven dependency versions

Resolved in `mix.lock` for Elixir 1.18.3 / OTP 27 on Linux:

| Package | Version |
| --- | --- |
| phoenix | 1.8.19 |
| phoenix_live_view | 1.1.36 |
| phoenix_html | 4.4.0 |
| phoenix_pubsub | 2.4.1 |
| phoenix_template | 1.1.0 |
| jason | 1.4.5 |
| postgrex | 0.23.1 |
| db_connection | 2.10.3 |
| bandit | 1.16.0 |
| thousand_island | 1.6.0 |
| plug | 1.21.0 |
| plug_crypto | 2.2.1 |
| websock | 0.5.4 |
| websock_adapter | 0.7.2 |
| hpax | 1.1.1 |
| telemetry | 1.4.3 |
| lazy_html | 0.1.17 (test only) |
| credo | 1.7.19 (dev/test) |
| dialyxir | 1.4.9 (dev/test) |

## Actual asset layout and browser client

If the host is a Phoenix app using `flowkit_live` in a browser layout, it serves
the browser clients locally from its installed dependency `priv/static`
directories. The test host in `test/support/host.ex` mounts only these two
files under `/inspector-assets` via `Plug.Static`:

- `phoenix.min.js` — 28,789 bytes from `:phoenix/priv/static/phoenix.min.js`
- `phoenix_live_view.min.js` — 111,875 bytes from
  `:phoenix_live_view/priv/static/phoenix_live_view.min.js`

No CDN, copy pipeline, or externally hosted script is used. The test layout
(`FlowkitLive.TestLayout`) and bootstrap HTML include a CSRF meta token,
the two local script tags, and one `LiveView.LiveSocket("/live", Phoenix.Socket, ...)`
connection with `liveSocket.connect()`. The test-only endpoint listens only on
loopback and is never started as a production listener.

The `/flowkit` HEEx surface is responsive (including narrow viewports and
reduced-width grids), keyboard friendly (native links, semantic button,
visible `:focus-visible` outlines, status/alert roles) and includes a text
status for each selected run.

## Database privileges and fixture evidence

The disposable fixture `test/support/executor_fixture.exs` uses the fixed
fixture schema `inspector_gate` and creates a fresh reader role per container:

- role `inspector_reader`: `LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS`
- `REVOKE ALL` on schema `inspector_gate` and table `inspector_gate.runs` from `PUBLIC`
- `GRANT USAGE ON SCHEMA inspector_gate TO inspector_reader`
- `GRANT SELECT (namespace, run_id, status, revision, updated_at) ON inspector_gate.runs TO inspector_reader`

The reader cannot select `snapshot`, `tasks`, `operations`, `branch_*` or
mutate rows. `FlowkitLive.Reader` binds all values through `Postgrex.query/4`,
uses a 5 second timeout, validates namespace/status/id/cursor/limit, and caps
page size at 50. Production schema selection is deliberately out of scope for
this fixture.

The fixture plants distinct `INSPECTOR_PRIVATE_CANARY_*` synthetic inputs,
outputs, errors, lease tokens and dummy credential fields in disposable
evidence and performs a privileged SQL check that each canary is present before
tests make negative assertions. Values are never printed or logged. Tests
assert their absence from rendered HTML, connected diffs, refresh responses and
captured logs.

## Local browser host (test only)

The test host requires the disposable PostgreSQL fixture and the test-only
endpoint/router. It uses a local authenticated session plus CSRF-protected
login/revoke controls; this is never a production authentication bypass.

```bash
cd apps/flowkit_live
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 MIX_ENV=test
bash test/support/pg16.sh mix run --no-halt test/support/browser_host.exs
```

On startup the script prints only a local URL such as:

```text
http://127.0.0.1:PORT/
```

Then:

1. Open the printed URL, or go directly to `/test-controls`.
2. Anonymous `/flowkit` redirects to `/forbidden` (403). No reads are counted.
3. Use the **Login as local test reader** form at `/test-controls` (POST
   `/test/login` with the hidden CSRF token). It sets the signed test session
   actor `reader` and grants the local test policy scope `alpha`, then opens
   `/flowkit`.
4. Verify the scoped list (only alpha: `approval-demo`, `second`; not beta's
   `private`), the linked detail `/flowkit?run=approval-demo` showing
   `#run-status` `Completed`, local JS responses for `/inspector-assets/...`,
   and the WebSocket upgrade `/live/websocket`. The browser host starts
   `FlowkitLive.Follow` with its reader connection and enables `:follow`; a
   finished run shows `Run finished — follow stopped`, and a live run view
   exposes `#follow-pause` / `#follow-resume`. Toggle the browser offline and
   online to exercise actual LiveView reconnect/recovery.
5. Observe the read count at `GET /test/status` (JSON `read_count` and
   `granted`) or on `/test-controls` (auto-refreshed). Every authorized Reader
   call increments it; denied paths must not.
6. Use the **Revoke local test reader** form (POST `/test/revoke` with CSRF
   token). The session actor remains, but the grant is removed. Refresh or
   reconnect: the socket/page refuses with `/forbidden`, the read count stays
   unchanged (zero new denied reads), and no prior detail row is displayed.
7. Stop only the launched host with Ctrl-C (twice if your shell needs it), or
   send `SIGTERM` to that exact process. `browser_host.exs` traps `SIGTERM`
   and `SIGHUP` and halts after stopping its database connection. `pg16.sh`
   removes only the container it created and its anonymous volumes, then prints:
   `pg16 cleanup ok: verified removal of container <id> and its anonymous volumes (image <id>)`.
   Verify that container ID is absent from `docker ps -a --no-trunc --format '{{.ID}}'`.
   Do not stop unrelated Docker containers or databases.

## Verification commands

From `apps/flowkit_live` with `LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 MIX_ENV=test`:

```bash
mix format --check-formatted
mix compile --warnings-as-errors
mix credo
mix dialyzer
bash test/support/pg16.sh mix test test/explorer_test.exs --trace
bash test/support/pg16.sh mix test test/surface_test.exs --trace
bash test/support/pg16.sh mix test test/live_follow_test.exs test/follow_integration_test.exs --trace
bash test/support/pg16.sh mix test --warnings-as-errors
```

`pg16.sh` creates a fresh random-port loopback PostgreSQL 16 container, runs
the executor fixture, and tears down only that container. Credentials are
generated locally, passed to `docker create` through the environment rather
than command-line argv, and never printed. Local runs are not a claim about
hosted CI.

## Rollback and remaining visibility gaps

Rollback is unmounting the `flowkit_live/1` route, clearing the opt-in
`:follow` setting and stopping the `FlowkitLive.Follow` child, shutting down the
host-owned Inspector `Postgrex` connection, and dropping the disposable
`run_overview`/`run_trace`/`run_definitions`/`run_diagnostics`/`run_watch` views
and reader grants. No executor migrations or store writes are involved.

Remaining visibility gaps for this gate:

- Only run summary fields (`id`, `status`, `revision`, `updated_at`), the
  allowlisted overview fields (`stage`, wait/timer event/deadline fields), the
  trace fields (`seq`, recorded `at`/timestamp, `kind`, transition
  `action`/`from`/`to`/`status`), the diagnostics summaries (task occurrence/
  attempt/queue/handler/`available_at`/`lease_expires_at`, branch plan
  `entry_epoch`/`step`/`phase`/`join_key`/`revision`/`created_at`, branch
  entry/task/position/queue, join keys/revisions/`created_at`, operations count)
  and the allowlisted definition projections described above are visible.
  Snapshots, inputs/outputs, errors, lease tokens/owners, history payload
  `data`, event commands/notifications, operation result/snapshot payloads and
  branch plan payloads stay hidden. Trace activity durations and retry attempts
  are not recorded for these runs and are not inferred.
- Diagnostics shows recorded `lease_expires_at` metadata only; live worker
  health, heartbeats and claim ownership are not observed or inferred. The
  seeded fixture run has no branch plans/branches/joins, so those sections are
  exercised as neutral empty states rather than populated rows.
- Explorer paging is bounded to at most 50 rows per page (default 50); trace
  history and kernel transition lists are each capped at the latest 200
  entries with explicit truncation notices, and each diagnostics list is capped
  at the first 200 entries with explicit notices.
- Host authentication, production schema selection and TLS deployment remain
  host-owned and out of scope for the fixed disposable fixture.
- Live follow polls durable state at a fixed interval (default 700 ms); it does
  not promise every intermediate snapshot/between-tick commit is displayed, and
  PubSub messages only wake authorized viewers. Lease observation comes from the
  `run_watch` lease signature over task `available_at`/`lease_expires_at` and
  stays recorded metadata, not worker health.
- Graph execution timelines, distribution and other later milestones are not
  delivered by these gates.
- Browser evidence was recorded only with disposable synthetic fixture data.
- Open follow-up fixes and gaps (documented backlog from implementation,
  independent reviews and the first Deepkode consumer run):
  `../../docs/flowkit-inspector-followups.md`.
