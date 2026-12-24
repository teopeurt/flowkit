# FlowKit Inspector LV7 Diagnostics Plan

**Goal:** Add a diagnostics view per run showing task/queue/attempt/lease-expiry summaries, branch plans, branches, joins and an operations count — without exposing lease tokens, owners, inputs or payloads.

**Base:** branch `feat/flowkit-inspector`, HEAD `bdcb2a7`. Paths relative to `apps/flowkit_live`.

## Constraints

- Read-only. Expose only the columns listed below. Never select/render: `tasks.input`, `tasks.input_template`, `tasks.lease_token`, `tasks.lease_owner`, `tasks.external_activity_id`, `operations.result`, `operations.snapshot`, `branch_plans.plan` (only `entry_epoch`, `step`, `phase`, `join_key`, `revision`, `created_at`).
- Leases are shown as recorded `lease_expires_at` timestamps only (UTC, or "unleased" when nil). Do not claim live worker health; if you show "expired" it must compare against a request-time clock in the UI only, labelled observed at read time — simplest is to display the timestamp and leave expiry inference out.
- All reads after `Access.scope/2`; denied clears state; refresh rechecks.
- Empty states are neutral text; malformed view data → neutral unavailable, never crash.

## Data (Task 9A)

**Files:** repo `test/support/executor_fixture.exs`, `lib/flowkit_live/reader.ex`, new `test/diagnostics_reader_test.exs`.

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

Reader: `diagnostics(conn, ns, run_id)` → `{:ok, %{tasks: [%{occurrence_id, attempt, queue, handler, available_at, lease_expires_at}], plans: [%{entry_epoch, step, phase, join_key, revision, created_at}], branches: [%{entry_epoch, step, phase, revision, branch_id, task_id, position, queue}], joins: [%{entry_epoch, step, phase, join_key, plan_revision, revision, created_at}], operations_count: integer}} | :not_found | {:error, :invalid | :unavailable}`. Validate types; integers parsed or nil where nullable; lists capped at 200 with truncation booleans like `trace/3`.

Fixture: seed one real run with a parked task row through the executor (a definition whose activity fails retryably once, e.g. handler returning an error that leaves a rescheduled task with attempt ≥ 1; inspect `apps/flowkit_exec/test/runtime_test.exs`/`branch_test.exs` for the real retryable-error shape). Do not insert rows by hand. If branch rows cannot be produced by a seeded run without an orchestration scenario, leave branch lists empty in fixtures and assert empty; record the gap in the receipt. Assert via the reader: tasks non-empty for that run with queue/handler/attempt/available_at (lease fields nil or integer), reader cannot select `lease_token`, `input`, `operations.result`, `branch_plans.plan` (insufficient_privilege), same-ID namespace isolation, invalid args, unavailable.

## UI (Task 9B)

**Files:** `lib/flowkit_live/inspector.ex`, new `test/diagnostics_test.exs`, `README.md`.

- Run detail links add `view=diagnostics`. `/flowkit?run=<id>&view=<...>` accepts `diagnostics` alongside statechart/workflow/trace.
- Diagnostics page: pinned identity row via `Reader.definition/3`; sections: Tasks (occurrence id, attempt, queue, handler, available at UTC, lease expires UTC or "unleased"), Branch plans, Branches (fan-out members), Joins, and Operations count. Neutral empty messages; truncation notices; explicit note that lease expiry is recorded metadata and worker health is not observed; no lease token/owner/input/payload.
- Tests (PG): unauthorised diagnostics redirect + read_count unchanged; authorised page renders the parked task's queue/handler/attempt and neutral empty branches; no canary/lease token/input in HTML/diffs/logs; malformed params neutral.

## Verification

`export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 MIX_ENV=test`; from `apps/flowkit_live`: `mix format --check-formatted && mix compile --warnings-as-errors && mix credo && mix dialyzer && bash test/support/pg16.sh mix test --warnings-as-errors` (all pass incl. existing 77). Parent Chromium check.
