# FlowKit Inspector LV5–LV6 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:subagent-driven-development.

**Goal:** Turn the run list into a filterable, paged run explorer showing current stage, wait/timer deadlines, and add a trace view that keeps durable history order separate from kernel interpreter event order.

**Base:** branch `feat/flowkit-inspector`, HEAD `c5ec420`. Paths relative to `apps/flowkit_live`.

## Constraints

- Read-only. New SQL views expose only the JSON paths listed; no `data` of history entries, no event `command`/`notifications`, no task `input`/`lease_token`/`lease_owner`, no `snapshot` base access. Reader gains SELECT only on the two new views.
- Trace ordering: durable history rows are ordered by their own `sequence` (history order). Kernel transitions are ordered by their own `sequence` (event order). They are shown in two separate sections and never merged, re-sequenced or claimed to be one timeline.
- Durations/attempts/durations are shown only when recorded. These runs record `at` timestamps and transition sequences, not activity attempt durations — show an explicit "not recorded" note; never infer durations.
- Pagination is keyset (`updated_at` desc, `run_id` desc) with validated URL cursor params (`cursor` integer text, `cursor_id`). Invalid cursor → first page or neutral message, never crash. Filter chips preserve the cursor reset (new filter starts at page one).
- All reads after `Access.scope/2`. Existing tests must pass.

## Task 7: explorer + trace data (views + reader)

**Files:** repo `apps/flowkit_live/test/support/executor_fixture.exs`, `lib/flowkit_live/reader.ex`, new `test/explorer_reader_test.exs`.

Views (setup identity; GRANT SELECT to `inspector_reader`; REVOKE PUBLIC):

```sql
CREATE OR REPLACE VIEW inspector_gate.run_overview AS
SELECT namespace, run_id, status, revision, updated_at,
  snapshot ->> 'stage' AS stage,
  snapshot -> 'wait' ->> 'event_type' AS wait_event_type,
  CASE WHEN snapshot -> 'wait' ->> 'deadline' ~ '^[0-9]{1,18}$' THEN (snapshot -> 'wait' ->> 'deadline')::bigint END AS wait_deadline,
  snapshot -> 'timer' ->> 'occurrence_id' AS timer_occurrence,
  CASE WHEN snapshot -> 'timer' ->> 'deadline' ~ '^[0-9]{1,18}$' THEN (snapshot -> 'timer' ->> 'deadline')::bigint END AS timer_deadline
FROM inspector_gate.runs;

CREATE OR REPLACE VIEW inspector_gate.run_trace AS
SELECT namespace, run_id,
  COALESCE((SELECT jsonb_agg(jsonb_build_object('seq', h->>'sequence', 'at', h->>'at', 'kind', h->>'kind'))
    FROM jsonb_array_elements(COALESCE(snapshot->'history', '[]'::jsonb)) h
    WHERE h->>'sequence' ~ '^[0-9]{1,18}$'), '[]'::jsonb) AS history,
  COALESCE((SELECT jsonb_agg(jsonb_build_object('seq', e->>'sequence', 'action', e->'transition'->>'action',
      'from', e->'transition'->>'fromStage', 'to', e->'transition'->>'nextStage', 'status', e->'transition'->>'status'))
    FROM jsonb_array_elements(COALESCE(snapshot #> '{projections,kernelState,events}', '[]'::jsonb)) e
    WHERE e->>'t' = 'transition'), '[]'::jsonb) AS kernel_events
FROM inspector_gate.runs;
```

Reader API (keep existing `page/5` and `detail/3` unchanged; add):
- `overview(conn, ns, status, cursor, limit)` → `{:ok, rows, next_cursor}`; row = `%{id, status, revision, updated_at, stage, wait_event_type, wait_deadline, timer_occurrence, timer_deadline}` (nil when absent); same validation/limit rules and cursor as `page/5`.
- `trace(conn, ns, run_id)` → `{:ok, %{history: [%{seq: int, at: int|nil, kind: bin}], kernel_events: [%{seq: int, action: bin|nil, from: bin|nil, to: bin|nil, status: bin|nil}]}} | :not_found | {:error, :invalid | :unavailable}`; cap each list to the latest 200 entries (keep highest seq) and return `history_truncated?`/`kernel_truncated?` booleans; entries validated, malformed entries dropped or unavailable per your judgment but no crash. `at` parsed integer or nil.

Tests `test/explorer_reader_test.exs` (PG):
- alpha/Completed filter → approval-demo with `stage`; alpha/Waiting → second + kernel-review, kernel-review has `wait_event_type` `"approval.received"`-like non-nil and `wait_deadline` integer; beta isolated (same IDs different namespace).
- overview paging with cursor returns no duplicates and terminates.
- trace(alpha/approval-demo): history non-empty with integer seq/at and string kind, ordered by seq; every entry has keys exactly `[:at,:kind,:seq]`; trace(alpha/kernel-review): kernel_events has one transition with `from: "draft"`, `to: "review"`, `action: "submit"`, seq 1; trace pages exclude canary strings.
- reader still cannot SELECT `snapshot`, `history`, `kernel_definition` from base tables (insufficient_privilege).
- RED then GREEN with same test hash.

## Task 8: explorer + trace UI

**Files:** `lib/flowkit_live/inspector.ex`, `test/support/host.ex` (only if needed), new `test/explorer_test.exs`, `README.md`.

UI:
- `/flowkit` list page uses `Reader.overview/5`: status filter links (`All`, `Running`, `Waiting`, `Completed`, `Failed`, `Cancelled`; active filtered state highlighted; `status` param validated against known set, unknown → All or neutral) preserving base path; next-page link when `next_cursor` present with `cursor`/`cursor_id` params and the active status; page-one reset link; each row shows id link, status, stage, revision, updated time, and a wait/timer summary (`waiting for <event_type> until <UTC time>` / `sleeping until <UTC>` computed from recorded deadline ms; omitted when nil).
- Run detail keeps existing summary and links to `?run=<id>&view=statechart`, `view=workflow`, and new `view=trace`.
- `/flowkit?run=<id>&view=trace`: pinned identity row (id, version, hash, stage, entry epoch) via `Reader.definition/3`; two separate sections: "Durable history (history sequence)" ordered by seq (columns: seq, recorded at UTC or "unavailable", kind) and "Interpreter transitions (kernel event order)" ordered by seq (columns: seq, action, from → to, status); a note that durations and retry attempts are shown only when recorded and are not recorded for this run; truncation notices when lists were capped; neutral empty/unsupported messages. No payloads.
- `test/explorer_test.exs` (PG, via TestHost/TestPolicy): unauthorised filtered list and trace redirect with read_count unchanged; `/flowkit?status=Waiting` shows second + kernel-review and not approval-demo; next-page link followed returns the remaining row; trace page shows history kinds for alpha/approval-demo and transition `submit` `draft` → `review` for kernel-review; no canary in any response/diff/log; durable/history and kernel sections are separate headings.
- `README.md`: document `run_overview`/`run_trace` views + grants (including the explicit statement that the reader role can read definition maps via `run_definitions` at DB level while the UI allowlists), routes, paging/filter params, trace ordering rule and the "not recorded" durations note, and rollback.

## Verification

`export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 MIX_ENV=test`; from `apps/flowkit_live`:
`mix format --check-formatted && mix compile --warnings-as-errors && mix credo && mix dialyzer && bash test/support/pg16.sh mix test --warnings-as-errors` — all pass, including existing 60 tests. Then parent Chromium check of filter + paging + trace views.
