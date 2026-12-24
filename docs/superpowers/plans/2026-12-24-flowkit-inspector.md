# FlowKit Inspector Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Prove an optional, read-only Phoenix LiveView can securely display an Elixir executor run from PostgreSQL without changing how FlowKit evaluates or executes workflows.

**Architecture:** A separate `apps/flowkit_live` Mix library mounts in a Phoenix host. A host policy grants one namespace, and a dedicated SELECT-only connection returns bounded, allowlisted projections. A loopback test host demonstrates the same mount independently of the executor.

**Tech Stack:** Elixir 1.18.3, OTP 27, Phoenix, LiveView, HEEx, Bandit, Postgrex, PG16, ExUnit and a real browser.

**Spec:** `/home/appadmin/workspace/flowkit-elixir-plan/.omh/plans/2026-12-24T131740710936Z-optional-flowkit-liveview-inspector-separate-statechart-workflow-fea768.md` (accepted design). This is a new implementation draft for review, not an execution receipt.

## Global Constraints

- Worktree `/home/appadmin/workspace/flowkit-inspector`, branch `feat/flowkit-inspector`, base `2f3aa4cb5c91eac46b6cfa871ede18f794d7ea16` verified against origin/main. All paths below are relative to `apps/flowkit_live` unless marked repo-root.
- No changes to language, executor, store, persistence format or gRPC. No writes, signals, cancellation, retry controls or worker processes in the Inspector. No dependency from any existing app to Phoenix. No deployment, publication, staging or commits without separate permission.
- A failed authorization must prevent reads, including after a reconnect. Never assign, log or send raw snapshots, handler inputs, outputs, error text, connection strings or lease tokens. Use only disposable local fixtures. Never point tests at a consumer database.
- This plan ends at the LV1–LV2 feasibility gate. The downstream acceptance map retains all nine milestones without assuming a compatible asset pipeline, a reliable event corpus or usable span timings. Do not mark the Inspector delivered when this gate passes.

---

## Product acceptance map

| ID | Deliverable | Evidence required to close |
|---|---|---|
| LV1 | Optional authenticated mount | Tasks 1–2 and 4: dependency isolation, local assets, real socket and revoked session |
| LV2 | Read-only observation | Tasks 3–4: PG16, namespace isolation, bounded results, redaction and no writes |
| LV3 | Definition browser and statechart | Vetted unexecuted definitions render stages, legal actions, guards, self-loops and `final` nodes including untaken routes. Highlight stage visits by entry epoch only against the matching pin. |
| LV4 | Workflow graph | Separately render ordered steps, gates, SLA paths, orchestration templates and joins. Materialised tasks are a run overlay, not authored topology. Text alternative and keyboard navigation. |
| LV5 | Run explorer | Filter and page every status, inspect selected run, current stage, tracks, waits, deadlines and safe metadata. Compare two runs of different definition versions without substituting latest. |
| LV6 | Trace | Keep history sequence and kernel event order distinct. Show repeated visits, retries, signals and concurrent work with stable occurrence identifiers. Waterfalls require measured start/end pairs. Mark missing evidence unavailable; no inferred replay. |
| LV7 | Diagnostics | Queue, task, branch, join, lease and failure summaries. Distinguish observed leases from worker health or capacity. Do not expose tokens or private payloads. |
| LV8 | Live follow | Coalesce viewers, bound query load and memory, pause/resume, refresh within two seconds locally, identify stale reads, stop terminal polling, catch lease changes without a run revision change. Test UI restart during concurrent retry/join, no duplicated events and one completion. |
| LV9 | Distribution | Exercise authenticated embedded and standalone Docker modes with the same components. Ship a mount guide, local demo, CI and removal instructions; verify executor still works after removing UI. |

**Dependency order:** LV1 + LV2 → LV3 and LV4 → LV5 → LV6 and LV7 → LV8 → LV9. The definition views need no execution to render. Their implementation follows the gate so the presentation and security boundaries are settled first. A definition answers what is possible; a snapshot answers what is true now; a trace answers what was recorded. A single stage can contain several activities.

## Scope and evidence

`apps/flowkit_store/lib/flowkit_store/migrations/001_initial.ex:14–34,47–82` defines composite namespace/run identity, integer timestamps, revision, status, snapshot and separate task/branch records. Do not query by run ID alone. `apps/flowkit_exec/test/demo/approval_demo.exs:35–98` exercises a portable approval through one publication. Use that execution path, not handcrafted run JSON. `apps/flowkit_exec/lib/flowkit_exec/recovery.ex:1175–1204` handles the kernel envelope; raw portable and kernel pins are not interchangeable. `proto/flowkit_executor.proto` has inclusive stream resume, not an all-status listing or complete attempt ledger.

Prefer a read adapter over modifying the executor protocol. A gRPC-only viewer would need discovery extensions; PubSub-only loses disconnected periods. PostgreSQL is the first adapter, not a new requirement for FlowKit definitions. The trade-off is schema coupling: verify against the store migration and fail closed on incompatible data. A read-only role limits mutation, not tenant visibility; the policy and query predicates remain mandatory.

## Execution and review protocol

One writer per task, then a different read-only reviewer and parent rerun. Use `export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 MIX_ENV=test`. Before each change record `git status --short -uall` and `git rev-parse HEAD`. In repo-root `.superpowers/sdd/2026-12-24-flowkit-inspector/task-N.md` record the exact command, test hash before RED and after GREEN, exit codes, findings, changed paths and cleanup. Use a scoped hash manifest instead of committing. Never weaken a test to pass. Missing dependencies are setup failures, not behavioral RED. Stop on unresolved security or correctness findings.

### Task 1: Prove the optional host and local assets (LV1)

**Files:** Create `mix.exs`, `mix.lock`, `.gitignore`, `.formatter.exs`, `config/config.exs`, `lib/flowkit_live/router.ex`, `lib/flowkit_live/inspector.ex`, `test/support/host.ex`, `test/test_helper.exs`, `test/assets_test.exs`.

**Interfaces:** `FlowkitLive.Router` supplies `flowkit_live(path)` inside a Phoenix browser scope. `FlowkitLive.Inspector` is the routed LiveView. `FlowkitLive.TestEndpoint` and `FlowkitLive.TestRouter` are test-only. No application starts a listener by default.

- [ ] **1. Baseline.** From repo root run the following; a dependency resolution error is not proof of isolation.

```bash
set -eu
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 MIX_ENV=test
for app in flowkit_lang flowkit_store flowkit_exec; do
  (cd apps/$app && mix deps.get && mix compile --warnings-as-errors && mix deps.tree > "$TMPDIR/$app-inspector.tree")
  if grep -Ei 'phoenix|flowkit_live' "$TMPDIR/$app-inspector.tree"; then exit 1; fi
done
```

- [ ] **2. Bootstrap only.** Follow repo-root `apps/flowkit_exec/mix.exs` for Elixir floor, version, PLT and test paths. Resolve these candidate constraints via `mix deps.get`; keep the resulting lock and record resolved versions. Inspect installed `priv/static` assets and licences before selecting paths. Stop if versions or assets are incompatible. Ignore `_build/`, `deps/` and crash dumps. Configure a test-only Endpoint with generated secret, signed session, CSRF, same-origin `/live` socket and `server: false`; start it and its PubSub under test supervision. Begin with a catch-all 404 for missing test assets. Do not edit sibling apps.

```elixir
[{:phoenix, "~> 1.8.0"}, {:phoenix_live_view, "~> 1.1.0"},
 {:phoenix_html, "~> 4.1"}, {:jason, "~> 1.4"}, {:postgrex, "~> 0.21"},
 {:bandit, "~> 1.5", only: :test}, {:lazy_html, "~> 0.1", only: :test},
 {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
 {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}]
```

- [ ] **3. RED.** In an ExUnit case importing `Plug.Conn` and `Phoenix.ConnTest`, set `@endpoint FlowkitLive.TestEndpoint`. Run `mix test test/assets_test.exs --trace`; expect 404 rather than 200.

```elixir
test "serves the installed browser clients locally" do
  for {app, file} <- [phoenix: "phoenix.min.js", phoenix_live_view: "phoenix_live_view.min.js"] do
    conn = get(build_conn(), "/inspector-assets/#{file}")
    assert conn.status == 200
    assert conn.resp_body == File.read!(Application.app_dir(app, "priv/static/#{file}"))
    assert byte_size(conn.resp_body) > 0
  end
end
```

- [ ] **4. GREEN.** Once names are verified, mount only those files before the router. Implement the macro with `live path, FlowkitLive.Inspector, :index` in an unaliased scope; test host mounts `/flowkit`. Keep the initial page denied until Task 2. Serve bootstrap JS locally from the test host, not a CDN. Initialize one `LiveView.LiveSocket` with `Phoenix.Socket`, `/live` and the CSRF meta token; call `connect()`.

```elixir
plug Plug.Static, at: "/inspector-assets", from: :phoenix, only: ~w(phoenix.min.js)
plug Plug.Static, at: "/inspector-assets", from: :phoenix_live_view, only: ~w(phoenix_live_view.min.js)
```

- [ ] **5. Checkpoint.** Run `mix test test/assets_test.exs --trace && mix compile --warnings-as-errors`. Re-run baseline, confirm zero reverse dependencies and no diff in the three existing apps. Record hashes and review.

### Task 2: Authorize before HTTP, socket and navigation reads (LV1)

**Files:** Create `lib/flowkit_live/access.ex`, `test/mount_test.exs`; modify `lib/flowkit_live/inspector.ex`, `test/support/host.ex`.

**Interfaces:** `FlowkitLive.Access.scope(policy, session) :: {:ok, binary()} | :denied`. Host supplies a unary function via trusted server configuration, returning one authorized namespace or `:denied`; session contains an opaque identity, never a browser-selected namespace. `FlowkitLive.TestPolicy` is a test-only supervised Agent holding permission by identity and sending read notifications to the test process. No policy means deny.

- [ ] **1. RED.** Start with a compiling deny-all scope. In `test/mount_test.exs` import `Phoenix.ConnTest` and `Phoenix.LiveViewTest`, set `@endpoint FlowkitLive.TestEndpoint`, alias `FlowkitLive.Access`. Run `mix test test/mount_test.exs --trace`; the valid scope assertion must fail.

```elixir
test "only a positive server decision grants a namespace" do
  policy = fn %{"actor" => "reader"} -> {:ok, "alpha"}; _ -> :denied end
  assert Access.scope(policy, %{"actor" => "reader", "namespace" => "beta"}) == {:ok, "alpha"}
  assert Access.scope(policy, %{}) == :denied
  assert Access.scope(nil, %{}) == :denied
  assert Access.scope(fn _ -> {:ok, ""} end, %{}) == :denied
  assert Access.scope(fn _ -> raise "unavailable" end, %{}) == :denied
end
```

- [ ] **2. Implement the boundary.** Place this body in `FlowkitLive.Access`. `mount/3` and `handle_params/3` must recheck the current decision before fetching. On failure redirect to a host-owned `/forbidden` outside the LiveView; clear prior run data. Never retain the full session. Reauthorize refresh events even on an already-connected socket.

```elixir
def scope(policy, session) when is_function(policy, 1) do
  case policy.(session) do
    {:ok, ns} when is_binary(ns) and byte_size(ns) in 1..255 -> {:ok, ns}
    _ -> :denied
  end
rescue
  _ -> :denied
catch
  :exit, _ -> :denied
end
def scope(_, _), do: :denied
```

- [ ] **3. Pin lifecycle RED before wiring reads.** `TestPolicy.grant/2` stores the actor and caller PID; `revoke/1` removes the permission, retaining the probe PID. The test read callback sends `{:read, namespace}` to that PID. Use synchronous cases and reset the Agent per test. With only HTTP authorization, the reconnect refusal must fail.

```elixir
test "revocation after HTTP prevents a connected read" do
  FlowkitLive.TestPolicy.grant("reader", self())
  conn = build_conn() |> Plug.Test.init_test_session(%{"actor" => "reader"}) |> get("/flowkit")
  assert html_response(conn, 200) =~ "FlowKit Inspector"
  assert_receive {:read, "alpha"}
  FlowkitLive.TestPolicy.revoke("reader")
  assert {:error, {:redirect, %{to: "/forbidden"}}} = live(conn)
  refute_receive {:read, _}
end
```

- [ ] **4. GREEN.** Repeat `mix test test/mount_test.exs --trace`. Include a granted connected mount, missing actor redirect with zero reads, and revoke then `render_patch(view, "/flowkit?namespace=beta")` with no further reads. Drain only confirmed initial notifications before revoking. Verify denial and a new positive read after re-grant. Review policy failures and data eviction before advancing.

### Task 3: Read real executor runs with bounded tenant-scoped SQL (LV2)

**Files:** Create `lib/flowkit_live/reader.ex`, `test/reader_test.exs`, `test/support/executor_fixture.exs`, `test/support/pg16.sh`. Reference only repo-root `apps/flowkit_exec/test/demo/approval_demo.exs` and `apps/flowkit_store/lib/flowkit_store/migrations/001_initial.ex`.

**Interfaces:** `FlowkitLive.Reader.page(conn, ns, status, cursor, limit)` returns `{:ok, rows, next_cursor}`; `detail(conn, ns, id)` returns `{:ok, row}` or `:not_found`. Both return `{:error, :invalid}` for malformed filters or `{:error, :unavailable}` for database errors without driver text. Row is `%{id: binary(), status: binary(), revision: integer(), updated_at: integer()}`. Cursor is `nil` or `{updated_at, id}`. Namespace comes only from Task 2. Fixed disposable schema `inspector_gate`; production schema selection is not part of this fixture.

- [ ] **1. Prepare isolated evidence.** Harness owns a new loopback-only PG16 container, random port, generated local credentials, cleanup trap keyed by captured container ID, readiness check and recorded image ID. Never reuse active databases. Run fixture through `MIX_ENV=test mix run` from `apps/flowkit_exec`, adapting demo lines 1–97 without logging payloads or dropping the schema mid-test. Start `approval-demo` in `alpha` and `beta`; signal, tick and publish only alpha, leave beta waiting. Add `alpha/second` waiting and `beta/private` waiting. Confirm one publication through the executor. Create a non-owner, non-superuser reader with schema USAGE and SELECT only on namespace, run_id, status, revision and updated_at in runs. Pass connection settings privately to the test process. A separate setup identity alone can create fixtures or grant access.
- [ ] **2. RED.** Compile a reader returning empty results, never a fake successful row. `pg16.sh` runs its arguments from `apps/flowkit_live` with a connected Postgrex PID supplied by ExUnit setup as `:db`. Run `bash test/support/pg16.sh mix test test/reader_test.exs --trace`; the completed row must be absent before implementation.

```elixir
test "same ID cannot cross tenant scope", %{db: db} do
  alias FlowkitLive.Reader
  assert {:ok, %{status: "Completed"} = row} = Reader.detail(db, "alpha", "approval-demo")
  assert Enum.sort(Map.keys(row)) == [:id, :revision, :status, :updated_at]
  assert {:ok, %{status: "Waiting"}} = Reader.detail(db, "beta", "approval-demo")
  assert :not_found = Reader.detail(db, "alpha", "private")
  assert {:ok, [a], cursor} = Reader.page(db, "alpha", nil, nil, 1)
  assert is_tuple(cursor)
  assert {:ok, [b], nil} = Reader.page(db, "alpha", nil, cursor, 1)
  assert MapSet.new([a.id, b.id]) == MapSet.new(["approval-demo", "second"])
  assert {:ok, [^row], nil} = Reader.page(db, "alpha", "Completed", nil, 10)
  assert {:error, :invalid} = Reader.page(db, "alpha", nil, nil, 51)
end
```

- [ ] **3. Implement.** Bind values with `Postgrex.query/4` and a finite timeout. Use the same column tuple for both queries, converting only these columns to the row map. Use the last returned row, not the extra row, as the next cursor when more exist. Limit 1–50, fetch one extra. Validate both cursor parts together. A mutating list is not a snapshot: reset to page one on refresh and deduplicate visible IDs. Never interpolate schema or user strings. Use a dedicated bounded connection, not the executor pool.

```sql
SELECT run_id, status, revision, updated_at FROM inspector_gate.runs
WHERE namespace = $1 AND ($2::text IS NULL OR status = $2)
  AND ($3::bigint IS NULL OR (updated_at, run_id) < ($3, $4::text))
ORDER BY updated_at DESC, run_id DESC LIMIT $5;

SELECT run_id, status, revision, updated_at FROM inspector_gate.runs
WHERE namespace = $1 AND run_id = $2;
```

- [ ] **4. Prove least privilege.** Run these assertions through the reader connection in separate autocommit statements. Check privilege failure, not a syntactic error. Repeat the harness twice; each run must pass with a fresh container and leave no owned container or anonymous volume.

```elixir
test "reader cannot consume snapshots or mutate rows", %{db: db} do
  for sql <- ["SELECT snapshot FROM inspector_gate.runs LIMIT 0",
              "UPDATE inspector_gate.runs SET status = 'Completed' WHERE false"] do
    assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
             Postgrex.query(db, sql, [])
  end
end
```

- [ ] **5. Checkpoint.** Record nonzero and zero results, hashes, row identities, PG image ID and cleanup. Review missing namespace predicates, malformed cursors, tie ordering and leaked driver errors. Stop if the real store cannot be read with restricted permissions.

### Task 4: Exercise the joined surface and issue the gate decision (LV1 + LV2)

**Files:** Modify `lib/flowkit_live/inspector.ex`, `test/support/host.ex`, `test/support/pg16.sh`; create `test/surface_test.exs`, `test/support/browser_host.exs`, `README.md`.

**Interfaces:** Host-owned configured reader connection and Task 2 policy; `/flowkit` lists scoped rows, `/flowkit?run=approval-demo` shows a detail. Route params cannot supply scope. `#run-status` and `#refresh` are accessible HEEx controls. `refresh` rechecks permission before calling Task 3. No arbitrary JSON inspector.

- [ ] **1. RED.** With the real PG fixture, add this test using the same Endpoint imports as Task 2. `bash test/support/pg16.sh mix test test/surface_test.exs --trace` must fail on the missing selected status before binding the reader.

```elixir
test "authorized detail comes from alpha, even on a forged namespace parameter" do
  FlowkitLive.TestPolicy.grant("reader", self())
  conn = Plug.Test.init_test_session(build_conn(), %{"actor" => "reader"})
  {:ok, view, html} = live(conn, "/flowkit?run=approval-demo&namespace=beta")
  assert has_element?(view, "#run-status", "Completed")
  refute html =~ "INSPECTOR_PRIVATE_CANARY"
  patch = view |> element("#refresh") |> render_click()
  assert patch =~ "Completed"
  refute patch =~ "INSPECTOR_PRIVATE_CANARY"
end
```

- [ ] **2. GREEN.** Plant distinct `INSPECTOR_PRIVATE_CANARY`-prefixed synthetic inputs, outputs, errors, lease tokens and dummy credential fields in disposable fixture evidence; assert their presence through a privileged fixture check before negative assertions. Capture logs as well as HTML, connected diffs and refresh responses. Never log the values. On unavailable reads show a neutral stale/unavailable message, not success. Render only safe returned fields, for example:

```heex
<p :if={@row} id="run-status" role="status">{@row.status}</p>
<button id="refresh" type="button" phx-click="refresh">Refresh</button>
```

- [ ] **3. Real browser.** `bash test/support/pg16.sh mix run --no-halt test/support/browser_host.exs` must start a loopback-only host on a free port, print the local URL only and reuse the real router. Use a test-only local authenticated session, never a production auth bypass. Check an anonymous denial, authorized list and detail, local JS responses, WebSocket upgrade, offline/online recovery, then revoke and reconnect. Verify zero new denied reads and no prior detail displayed after refusal. Stop only the launched host and verify cleanup. Record screenshots with synthetic data only.
- [ ] **4. Regression.** From the new app run `mix format --check-formatted && mix credo && mix dialyzer && bash test/support/pg16.sh mix test --warnings-as-errors`. Repeat the Task 1 dependency check. Run each existing Mix app’s `mix format --check-formatted && mix credo && mix dialyzer && mix test --warnings-as-errors` against independent disposable plain and TLS fixtures matching repo-root `.github/workflows/elixir.yml`. Record exclusions literally. Never equate local runs with hosted CI.
- [ ] **5. Decision.** Parent reruns focused gates and inspects actual browser evidence. Independent reviewer checks policy bypasses, data minimisation and dependency isolation. Require zero open critical/important findings. If rejected, retain receipts and diagnose without weakening checks. If passed, record the proven dependency versions, actual asset layout, DB privileges and remaining visibility gaps in `README.md`. Rollback is unmounting the router and shutting down the Inspector pool; no executor migrations.

## Handoff after the gate

Only the run summary fields are authorized in this slice. LV3–LV9 need a subsequent written plan informed by the actual mount and data evidence. Before expanding database permissions, specify safe pin, event and branch projections and test them against portable approval plus a full kernel run with a retry and join. Never grant the browser raw snapshot access to speed up graph work. Exact callback tracing requires durable observations, not guessed timings. The next decision is whether to execute Tasks 1–4 with subagent-driven review. No execution is implied by this document.
