# FlowKit Live Inspector (LV1–LV2 gate)

`flowkit_live` is an optional, read-only Phoenix LiveView mount that summarizes
executor runs from PostgreSQL. It does not change FlowKit evaluation,
execution, persistence formats, gRPC, or any sibling application.

This slice authorizes only the LV1–LV2 gate: an authenticated optional mount
and bounded, tenant-scoped run summaries. Definitions, graphs, traces,
diagnostics, live follow and distribution remain subsequent milestones.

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

`/flowkit` renders a scoped run list; `/flowkit?run=<run_id>` renders the
linked safe detail (the same surface also works at any other mount path such as
`/ops/inspector`). `#refresh` rechecks authorization before calling
`FlowkitLive.Reader` again. Only allowlisted scalar row fields (`id`, `status`,
`revision`, `updated_at`) are assigned and rendered. Unavailable/failed reads
show a neutral unavailable message, never success or cached payloads. No raw
snapshot, payload, error text, lease token, credential or arbitrary JSON
inspector is exposed.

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
   and the WebSocket upgrade `/live/websocket`. Toggle the browser offline and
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
bash test/support/pg16.sh mix test test/surface_test.exs --trace
bash test/support/pg16.sh mix test --warnings-as-errors
```

`pg16.sh` creates a fresh random-port loopback PostgreSQL 16 container, runs
the executor fixture, and tears down only that container. Credentials are
generated locally, passed to `docker create` through the environment rather
than command-line argv, and never printed. Local runs are not a claim about
hosted CI.

## Rollback and remaining visibility gaps

Rollback is unmounting the `flowkit_live/1` route and shutting down the
host-owned Inspector `Postgrex` connection. No executor migrations or store
writes are involved.

Remaining visibility gaps for this gate:

- Only run summary fields (`id`, `status`, `revision`, `updated_at`) are
  visible. Snapshots, inputs/outputs, errors, leases, tasks, branches, joins,
  operations, definitions/statecharts and traces stay hidden.
- The list is bounded to the first 50 rows; cursor UI/paging is not yet
  exposed.
- Host authentication, production schema selection and TLS deployment remain
  host-owned and out of scope for the fixed disposable fixture.
- LV3–LV9 (definition/statechart browser, workflow graph, run explorer,
  trace, diagnostics, live follow, distribution) are not delivered by this
  gate.
- Browser evidence was recorded only with disposable synthetic fixture data.
