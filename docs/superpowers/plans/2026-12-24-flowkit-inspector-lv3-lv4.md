# FlowKit Inspector LV3–LV4 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax.

**Goal:** Render FlowKit definitions as two distinct, read-only projections — a statechart (stages/actions/guards/finals) and a workflow (ordered steps/gates/SLA/dynamic fan-out) — before any execution exists, and overlay a selected run using only its own pinned definition.

**Architecture:** A pure projection module `FlowkitLive.Definitions` allowlists definition fields into UI models. A SQL view `inspector_gate.run_definitions` (owned by the setup identity, granted SELECT to the reader) exposes only definition paths plus run stage/epoch/transition visits — never raw snapshots. The Inspector adds definition catalogue and per-run projection views rendered as accessible HTML outlines (text alternative first) plus simple inline SVG for the statechart.

**Tech Stack:** Elixir 1.18.3, Phoenix 1.8.19, LiveView 1.1.36, HEEx, Postgrex, PG16, ExUnit.

**Base:** worktree `/home/appadmin/workspace/flowkit-inspector`, branch `feat/flowkit-inspector`, HEAD `24fe1e9`. All paths relative to `apps/flowkit_live` unless stated.

## Global Constraints

- Read-only. No writes to runs, tasks, definitions or executor state. No changes to sibling apps except the test fixture that seeds executor runs (repo `apps/flowkit_live/test/support/executor_fixture.exs` only).
- Never select or render `snapshot`, `input`, `stepResults`, `subject`, events' `command`/`notifications`, or any payload. The new view extracts only the allowlisted JSON paths listed below.
- A definition's `input`/`inputTemplate`/literal payload values are never copied into models. Models contain only: `kind`, `ref`, `handler`, `eventType`, `next`, `onSuccess`, `onExpiry`, `gate`, `policy`, `to`, `status`, `pendingRole`, `guards`, `tracks` (name→value strings), `entry`, `actions`, `sla`, ids/versions/hashes, numeric timings (`durationMs`, `deadlineMs`, `timeoutMs`, `after` string, retry `maxAttempts`/`backoffMs`).
- Statechart and workflow are separate projections. Durable (`format: "flowkit.durable/v1"`) definitions have no state-machine actions: `statechart/1` returns `{:error, :unsupported}` for them, while `workflow/1` renders operations. Kernel FlowKit definitions (maps with `stages` and `initialStage`/`initial_stage`) render both.
- The run overlay always uses the run's pinned definition (`kernel_definition` or `pin.snapshot`), never a catalogue's latest version. A catalogue may contain newer versions; the overlay must show the pinned version/hash.
- Dynamic orchestration tasks are a placeholder (`tasks: :dynamic`), never invented edges or tasks.
- Unsupported or malformed definitions show a neutral "not available for this definition format" message; no crash, no guessed rendering.

## Task 5: Definition projections (`FlowkitLive.Definitions`) + unit tests

**Files:** Create `lib/flowkit_live/definitions.ex`, `test/definitions_test.exs`.

**Interfaces:**
- `FlowkitLive.Definitions.catalogue() :: [%{key: binary, label: binary, definition: map}]` — reads `Application.get_env(:flowkit_live, :definitions)`; must be a zero-arity function returning a list of `%{key: binary, label: binary, definition: map}` entries; drops invalid entries; returns `[]` when unset or invalid.
- `FlowkitLive.Definitions.fetch(key) :: {:ok, %{key: binary, label: binary, definition: map}} | :error`.
- `FlowkitLive.Definitions.statechart(definition) :: {:ok, model} | {:error, :unsupported}` where model:
  ```
  %{kind: :kernel, initial: binary | nil,
    stages: [%{id: bin, initial?: bool, final?: bool, pending_role: bin|nil, steady?: bool,
               entry: [%{kind: bin, ref: bin|nil, gate: bin|nil}],
               sla: %{after: bin, action: bin|nil, notify: bin|nil} | nil,
               actions: [%{name: bin, to: bin, kind: bin|nil, status: bin|nil,
                           policy: bin|nil, pending_role: bin|nil, guards: [bin],
                           tracks: %{bin=>bin}, self_loop: boolean}]}],
    global_actions: [same action map with name], tracks: [%{name: bin, initial: bin|nil, values: [bin]}]}
  ```
  Actions keep declared order. Self-loop is true when `to == stage id`. Guard/policy/role values are strings; any non-scalar or unknown key is dropped.
- `FlowkitLive.Definitions.workflow(definition) :: {:ok, model} | {:error, :unsupported}` where model:
  ```
  %{kind: :kernel | :durable, initial: binary | nil,
    stages: [%{id: bin, terminal?: bool, initial?: bool,
               steps: [step],
               actions: [statechart action maps],
               sla: as above}],
    global_actions: [action], tracks: [...]}
  ```
  Kernel `steps` = each `entry` item as `%{kind: "system"|"rule"|"ai"|"orchestrate", ref: bin|nil, gate: bin|nil, tasks: :dynamic when kind == "orchestrate"}` plus per-action steps `%{kind: "action", name: bin, action_kind: bin|nil, to: bin}`. Kernel stage with `entry: []` still renders (empty steps).
  Durable `steps` = each `operations` item mapped to `%{kind: "activity", id, handler: bin|nil, next: bin|nil, retry: %{max_attempts, backoff_ms, max_backoff_ms}|nil, timeout_ms: int|nil}` | `%{kind: "waitForEvent", id, event_type: bin|nil, deadline_ms: int|nil, on_success: bin|nil, on_expiry: bin|nil}` | `%{kind: "sleep"|"sleepUntil", id, duration_ms/deadline_ms..., next: bin|nil}`; unknown kinds become `%{kind: "unknown"}` placeholders (never dropped silently, never expanded). Stage `terminal?: true` from `"terminal"`. `initial` from `initialStage` or `initial_stage`.
  Detection: `format == "flowkit.durable/v1"` → durable; map with `stages` map and `initialStage`/`initial_stage` → kernel; else `{:error, :unsupported}`.

- [ ] 1. Write `test/definitions_test.exs` first. Use `test/conformance/fixtures/portable-approval.json` (durable) and an inline kernel definition with: initial stage, self-loop action, guarded action, policy, `final: true` stage, `entry` with `system` ref, `ai` ref with `gate: "human"`, `sla: %{"after" => "72h", "escalate" => %{"action" => "escalate", "notify" => "supervisor"}}`, an `orchestrate` entry, a global action, a `tracks` map, and a stage never referenced by any action (untaken route). Also include a definition with canary payload strings under `input`, `inputTemplate`, `secret`, and an action `notify` body, asserting none of those strings appear in `inspect(model)`. Run `mix test test/definitions_test.exs --trace` → RED (module missing). Provide GREEN after implementing. Verify both functions return expected structures, unsupported cases, and catalogue fail-closed behaviour (unset, non-function, invalid entries).
- [ ] 2. Run `mix format --check-formatted && mix compile --warnings-as-errors && mix test --warnings-as-errors`; record hashes in receipt.

## Task 6: Safe definition read model + definition pages + run overlay

**Files:**
- Repo `apps/flowkit_live/test/support/executor_fixture.exs` (add view, grants, kernel run + one command transition).
- `lib/flowkit_live/reader.ex` (add `definition/3`).
- `lib/flowkit_live/inspector.ex` (add definition routes/views + run overlay views).
- `test/support/host.ex` (test catalogue config, routes, login flow stays).
- `test/views_test.exs` (new PG surface tests).
- `README.md` (document views + view SQL + config).

**Interfaces:**
- View (setup identity):
  ```sql
  CREATE OR REPLACE VIEW inspector_gate.run_definitions AS
  SELECT namespace, run_id,
    snapshot #>> '{pin,workflow_id}'   AS workflow_id,
    snapshot #>> '{pin,definition_id}' AS definition_id,
    snapshot #>> '{pin,version}'       AS version,
    snapshot #>> '{pin,definition_hash}' AS definition_hash,
    snapshot ->> 'stage'               AS stage,
    snapshot #>> '{projections,kernelState,entryEpoch}' AS entry_epoch,
    snapshot #> '{kernel_definition}'  AS kernel_definition,
    snapshot #> '{pin,snapshot}'       AS durable_snapshot,
    COALESCE((SELECT jsonb_agg(jsonb_build_object('seq', e->'sequence', 'stage', e->'nextState'->>'stage') ORDER BY (e->>'sequence')::bigint)
      FROM jsonb_array_elements(COALESCE(snapshot #> '{projections,kernelState,events}', '[]'::jsonb)) e
      WHERE e->>'t' = 'transition'), '[]'::jsonb) AS stage_visits
  FROM inspector_gate.runs;
  REVOKE ALL ON inspector_gate.run_definitions FROM PUBLIC;
  GRANT SELECT ON inspector_gate.run_definitions TO inspector_reader;
  ```
  The reader role still has column SELECT on `inspector_gate.runs`; it gains no direct access to `snapshot` or `kernel_definition`.
- `FlowkitLive.Reader.definition(conn, ns, run_id) :: {:ok, %{row: row, pin: %{workflow_id, definition_id, version, definition_hash}, stage: binary|nil, entry_epoch: int|nil, visits: [%{seq: int, stage: binary}], definition: map | nil}} | :not_found | {:error, :invalid | :unavailable}`. Version parsed to string (keep as text from view; compare as string). Definition chosen: `kernel_definition || durable_snapshot`. All values validated; unavailable on bad shapes.
- Fixture kernel run: start a kernel run `kernel-review` in namespace `alpha` via `FlowkitExec.Recovery.start_kernel(runtime, definition, "kernel-review", %{"id" => "doc-1"}, "alpha")` with a minimal FlowKit definition (stages `draft` → `review` → `done`, actions `submit` (human, no policy) and `approve`; `done` final; `draft` has a self-loop action or a guarded action for rendering). Then invoke one command transition with `Recovery.update_kernel(runtime, "alpha", "kernel-review", "op-1", "test", %{"action" => "submit", "actorId" => "author-1"})` and pump if needed so a `transition` event exists (stage `draft` → `review`). If the kernel run cannot be driven in this fixture without handlers, record what worked and use `stage_visits` from whatever transitions occurred; do not fake rows. Record the exact persisted state (status/stage/entry epoch/visit list) in the receipt.
- Inspector routes (all under the current mount base path; no hardcoded `/flowkit`):
  - `GET {base}/definitions` — catalogue list (key, label, definition id/version/format); requires authorized scope; no run data read. Render empty message when catalogue empty.
  - `GET {base}/definitions?id=<key>` — renders statechart + workflow for the definition, pre-run. Unknown key → neutral "Definition not available".
  - `GET {base}?run=<id>&view=statechart|workflow` — run overlay: shows pin identity (definition_id, version, definition_hash, workflow_id), current `stage`, `entry_epoch`, the projection rendered from the pinned definition, stage highlight (`data-current="true"` on current stage), visited stages marked from `stage_visits`, and neutral notes when the definition format does not support the view (durable → statechart unsupported). Default run view remains the existing summary/detail; an unparameterised `view` keeps current behaviour.
  - Definitions and overlay read only after `Access.scope/2` authorization; revocation/refresh/reconnect rules unchanged.
- Rendering: semantic HTML (`<ol>`, `<ul>`, `<dl>`, headings, `aria-current="step"` for the current stage) with labels: stage name, Initial/Final badges, entry steps list (`kind: ref (gate: human)`), action transitions (`actionName → target` or `↺ self`), guards/policy/role/tracks, SLA, global actions. Statechart also gets a simple inline SVG (stages as nodes in order, transitions as arrows with action label; self-loops drawn as a small arc; visited/current highlighted) and the HTML list is the accessible text alternative. No client JS for rendering.

- [ ] 1. RED: add PG tests in `test/views_test.exs` before the new routes/reader exist (or with deny-all stubs). Tests:
  1. unauthorized `/definitions` and `/definitions?id=...` redirect to `/forbidden` and `read_count` unchanged;
  2. authorised catalogue lists configured definitions; unknown key shows neutral message;
  3. `/definitions?id=review-flow` renders the statechart: initial stage, final stage, self-loop marker, guard and policy text, untaken final stage present; and the workflow: entry system step, ai step with `gate`, orchestrate step placeholder `tasks: dynamic`, SLA route;
  4. durable definition renders workflow operations (`activity`, `waitForEvent`, `sleep`) and statechart shows the unsupported message;
  5. run overlay `/flowkit?run=kernel-review&view=statechart`: shows pinned `definition_hash`, pinned version (not the newer catalogue version with an extra stage), current stage highlighted (`aria-current`/`data-current`), visited stage from `stage_visits` marked;
  6. canaries absent from every response (reuse `INSPECTOR_PRIVATE_CANARY` fixture canaries + add a canary inside a definition `input`/`secret` and in a stage `notify`).
  Run `bash test/support/pg16.sh mix test test/views_test.exs --trace` → RED. Implement, then GREEN with identical test hash.
- [ ] 2. `mix format --check-formatted && mix compile --warnings-as-errors && mix credo && mix dialyzer && bash test/support/pg16.sh mix test --warnings-as-errors`. Cleanup verified.
- [ ] 3. Browser: extend `test/support/browser_host.exs`/manual check (parent) — definitions pages render, run overlay highlights stage; screenshots; no console errors.
- [ ] 4. Update `README.md` with the view SQL, grants, routes, catalogue config and a "Definition views (LV3–LV4)" section listing what is visible and what stays hidden.

## Gate criteria (LV3–LV4)

- Both projections render before any run exists; untaken transitions/stages shown; self-loop, guards, finals, SLA, gates and orchestrate placeholder present; durable statechart shows neutral unsupported message.
- Run overlay uses only the pinned definition and identity; a newer catalogue entry never changes the overlay.
- Revisit/visit marks come from recorded transition events; current stage highlighted; entry epoch displayed.
- No canary/payload/secret appears in HTML, diffs, refresh or logs. Reader gains no access to `snapshot`, `kernel_definition` or other tables directly.
- Existing LV1–LV2 tests still pass; sibling gates untouched.
