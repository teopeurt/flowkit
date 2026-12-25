# FlowKit Inspector — documented follow-up fixes

Backlog of fixes and gaps found while building and verifying the optional
Phoenix LiveView Inspector (`apps/flowkit_live`, LV1–LV9, commits `24fe1e9` …
`284cd5c`), during the independent read-only reviews, and during the first
end-to-end run against the Deepkode consumer (`flowkit_deepkode` database,
consumer stack + mock LLM, 2026-12-25).

Nothing in this list is implemented in this tree. Each item records the
observed evidence and the suggested change. Priorities: P1 = blocks safe/
correct use against a real consumer; P2 = correctness/UX gap with a known
workaround; P3 = hardening, polish or test coverage.

## Consumer integration

- **IF-1 (P1) Configurable read-model schema and consumer installer.**
  `FlowkitLive.Reader` SQL is hard-coded to the `inspector_gate` schema
  (`reader.ex`: `inspector_gate.runs`, `inspector_gate.run_definitions`,
  `inspector_gate.run_overview`, `inspector_gate.run_trace`,
  `inspector_gate.run_diagnostics`, `inspector_gate.run_watch`). To read a real
  consumer database (`flowkit_deepkode`) a matching `inspector_gate` schema
  had to be created by hand over `flowkit_deepkode` tables plus an
  `inspector_reader` role. Suggested fix: `FLOWKIT_INSPECTOR_SCHEMA`
  (validated `^[a-z_][a-z0-9_]{0,62}$`) threaded through `Reader` and
  `Standalone`, a checked-in installer SQL (views + least-privilege role,
  idempotent) and README instructions; keep `inspector_gate` as default.
  *Update 2026-12-25:* the Deepkode consumer now ships
  `scripts/flowkit-inspector-views.sql` and its launcher installs it over
  `FLOWKIT_SCHEMA` (teopeurt/deepkode PR #6) — consumer-side installer done;
  the `FLOWKIT_INSPECTOR_SCHEMA` option in `Reader`/`Standalone` and a
  FlowKit-repo installer remain open.
- **IF-2 (P2) Consumer end-to-end convenience script.**
  The Deepkode run was assembled manually: install views, start the consumer
  stack (`deepkode-flowkit/scripts/run-flowkit-app.sh --local` with a mock LLM
  provider + `DEEPKODE_PROVIDER_CONFIG`), create a project/workflow through
  `POST /api/projects/:pid/workflows`, then start the standalone Inspector
  against the same PostgreSQL. `apps/flowkit_live/scripts/demo.sh` only runs a
  disposable PG16 + executor fixture + standalone Inspector (no consumer), and
  `run-flowkit-app.sh` does not start the Inspector. Suggested fix: add a
  documented `scripts/consumer-e2e.sh` (or equivalent) in this repo that
  performs the whole path and tears everything down.
  *Update 2026-12-25:* `deepkode-flowkit/scripts/run-flowkit-app.sh` now
  fetches/compiles the FlowKit executor and `flowkit_live`, installs the
  read-model views, starts the standalone Inspector (URL + token in the banner),
  prints the token, and stops Deepkode + sidecar + Inspector together
  (teopeurt/deepkode PR #6). Equivalent wiring for non-Deepkode hosts remains
  open.
- **IF-3 (P2) Standalone definitions catalogue.** The `/definitions` page in
  standalone mode is always empty (`No definitions are configured.`) because
  `FlowkitLive.Definitions.catalogue/0` only reads app-env `:definitions`
  (a test host supplies it); `FLOWKIT_INSPECTOR_*` has no catalogue setting.
  Run overlays work from the pinned definition. Suggested fix: optional
  `FLOWKIT_INSPECTOR_DEFINITIONS_FILE` (vetted JSON list) or documented
  host-only contract.

## Truthful data in diagnostics

- **IF-4 (P1) Branch plan / join timestamps display as 1970-01-01.**
  On the real Deepkode run the diagnostics page showed `Created at (UTC)` =
  `1970-01-01 00:00:00 UTC` for the branch plan and join. The store persists
  literal `0` for `branch_plans.created_at` / `branch_joins.created_at`
  (`flowkit_store/postgres.ex`), and the Inspector formats `0` as epoch.
  Suggested fix: treat non-positive/vendor-zero timestamps as "not recorded"
  in the UI (and/or record real timestamps in the store); add a regression
  test.
- **IF-5 (P2) Tasks list is empty for completed runs.** The store deletes
  `tasks` rows when a run completes (observed on the completed Deepkode run:
  tasks empty while branch plan/branches/joins and `operations_count = 20`
  remained). Document the lifecycle; consider showing a note ("task rows are
  removed when a run completes") instead of only "No tasks recorded."
- **IF-6 (P2) Deterministic ordering under ties in `run_diagnostics`.**
  Review minor: `branch_plans` / `branch_joins` / `branch_tasks` `jsonb_agg`
  `ORDER BY` lists omit some primary-key columns (`phase`, `join_key`,
  `revision`, `branch_id`), so multi-row ordering and the 200-row truncation
  boundary can be nondeterministic.
- **IF-7 (P2) Truncation (>200) and malformed payload tests missing.**
  Trace and diagnostics cap lists at 200 with truncation flags, but no test
  exercises a >200-entry list or a malformed view payload; add a fixture with
  >200 history/kernel events and truncation notices assert.
- **IF-8 (P2) Branch rows not exercised in the fixture.** The disposable
  fixture's runs have no branch plans/branches/joins (tests assert neutral
  empty states). Only the real Deepkode run exercised populated branch rows.
  Add an orchestration-capable fixture scenario so branch diagnostics are
  covered by automated tests.

## Definition views

- **IF-9 (P3) Action order not preserved.** `Definitions` enumerates stage and
  global actions from maps, so declared order is not kept (tests sort names).
  Either sort explicitly in the UI or document that action order is unspecified.
- **IF-10 (P3) Unknown `format` rejected for kernel definitions.** Any
  `"format"` key other than `flowkit.durable/v1` yields `:unsupported`, while
  kernel fixtures omit the key; document this or accept known kernel formats.
- **IF-11 (P3) Refresh message for invalid view.** Refreshing a definitions
  page that failed with `:invalid_view` resets to `:definition_invalid` and
  shows "Definition not available" instead of "not available for the requested
  view". Retain an invalid-view selected state.
- **IF-12 (P3) Definition payloads visible at DB level via the view.** The
  `run_definitions` view returns the whole pinned definition maps
  (`kernel_definition`, `durable_snapshot`) to the reader role; the UI applies
  the allowlist. Acceptable for a read-only role, but record it explicitly and
  consider projecting only allowlisted definition fields in SQL if the reader
  role is not fully trusted.
- **IF-13 (P3) SVG statechart edge labels crowd on wide graphs.** With 5+
  stages the inline SVG transition labels can overlap; the HTML outline is the
  complete accessible alternative. Consider label placement or dropping edge
  labels in the mini-map below a width threshold.

## Authorization and test hardening (LV1–LV2 retained minors)

- **IF-14 (P3) Legacy `:read` callback remains in production code.** The
  Inspector keeps an undocumented `:read` fallback callback (used by tests);
  `README` documents only `:policy`, `:reader`, `:read_observer`. Gate it to
  test-only or replace the test uses with documented hooks.
- **IF-15 (P3) Malformed list rows are silently dropped.** `load_reader`
  filters rows failing `safe_row/1`; detail turns the same case into
  `:unavailable`. Prefer neutral unavailable for the whole list if any row is
  malformed.
- **IF-16 (P3) Missing-asset 404 and env loopback guards untested.**
  `test/assets_test.exs` does not assert `/inspector-assets/unknown.js` → 404,
  and reader tests do not assert `INSPECTOR_READER_HOST` is loopback in test
  setup (defence in depth).

## Live follow (LV8)

- **IF-17 (P2) Standalone reader connection pid after supervisor restart.**
  `Standalone` stores the initial `Postgrex` child PID in app env; a
  supervisor restart of that child leaves a dead pid and reads fail closed
  until the host restarts. Register the reader under a fixed name (e.g.
  `FlowkitLive.Standalone.Reader`) and store the name.
- **IF-18 (P2) LiveView Origin check behind a reverse proxy.**
  With the default loopback bind the socket `Origin` check only accepts
  loopback origins; a TLS reverse-proxy deployment on a public hostname needs
  a configurable allowed-origins setting. Documented in README; implement a
  `FLOWKIT_INSPECTOR_ALLOWED_ORIGINS` style option.
- **IF-19 (P3) Follow unavailability UX.** `#follow-unavailable` +
  `#follow-resume` retry exist; consider automatic retry/backoff and tests for
  the Follow process restarting mid-session.

## Distribution (LV9)

- **IF-20 (P2) Hosted CI has not run this branch.** Workflow edits are local:
  `apps/elixir.yml` now runs `apps/flowkit_live` through `pg16.sh` and adds a
  sibling dependency-isolation step; no hosted run was performed.
- **IF-21 (P2) Docker image was built but never started.** Local
  `docker build` succeeded (non-root user, prod build); the image has not been
  run as a container against PostgreSQL (no runtime smoke in CI).
- **IF-22 (P3) Single-actor, single-namespace demo auth; no TLS.** Token login
  grants one namespace; no rotation/revocation UI, no multi-user directory,
  no TLS termination (`secure: false` cookie on loopback).

## Consumer-side (`deepkode-flowkit`) finding, fixed separately

- The Deepkode consumer branch `feat/workflow-reactflow` called
  `agentCtx.systemPrompt.getSectionOrder('DEPLOYMENT_PERSONA')`
  (`dsh/rc3/deepkode-tasks.js`), but `@deepseek-ai/dsh-system-prompt` only
  defines `DEPLOYMENT_PERSONA_PREFIX` / `DEPLOYMENT_PERSONA_SUFFIX`; the lookup
  returned `undefined`, `baseOrder + 10` became `NaN`, and every workflow
  failed at `triage` with
  `prompt section "workflow:text-only" order must be a finite number`
  (observed on run `wf-bde484df-…`).
  **Fixed** in a one-line commit to `feat/workflow-reactflow`; a live workflow
  then completed (`wf-b961eb53-…`, walk `triage → assess → assess → execute →
  done`). Follow-up: the unit test harness mocks
  `getSectionOrder() { return 0 }`, which hid the bug — add a regression that
  fails on unknown section names (or mock the real `SECTION_ORDERS` table).
