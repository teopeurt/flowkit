# FlowKit Inspector LV8 Live Follow Plan

**Goal:** Optional live follow for run views: coalesced polling across viewers, refresh within two seconds, pause/resume, stale indicator, stop on terminal runs, lease changes noticed independently of the parent run revision, reconnect from durable state.

**Base:** branch `feat/flowkit-inspector`, HEAD `f74ad79`. Paths relative to `apps/flowkit_live`.

## Constraints

- Read-only. PostgreSQL remains the source of truth; PubSub only wakes viewers. Never claim every intermediate snapshot is shown; document this gap.
- Polling is coalesced server-side: one watch poll per watched run regardless of viewer count. Bounded memory: fixed interval, one watch entry per run, terminal entries evicted.
- Authorization: each LiveView re-checks `Access.scope/2` before reloading on a follow message; denied clears data and redirects (same as refresh). Follow must never leak across namespaces (topic includes namespace; watch keyed by {namespace, run_id}).
- Stale display: when a follow reload fails (reader unavailable), keep the last successfully loaded rows and show an explicit stale marker with the time of the last good read; on authorization denial clear (never keep data).
- Optional wiring: follow starts only when host configured `FlowkitLive.Follow` (e.g. `config :flowkit_live, :follow` enabled). Existing no-follow behaviour (manual Refresh) remains valid; default test host may enable follow for tests.

## Design

- New view:
  ```sql
  CREATE OR REPLACE VIEW inspector_gate.run_watch AS
  SELECT r.namespace, r.run_id, r.revision, r.status,
    md5(COALESCE((SELECT string_agg(t.occurrence_id || ':' || t.attempt || ':' || COALESCE(t.available_at::text,'') || ':' || COALESCE(t.lease_expires_at::text,''), '|' ORDER BY t.occurrence_id, t.attempt)
      FROM inspector_gate.tasks t WHERE t.namespace = r.namespace AND t.run_id = r.run_id), '')) AS lease_signature
  FROM inspector_gate.runs r;
  REVOKE ALL ON inspector_gate.run_watch FROM PUBLIC;
  GRANT SELECT ON inspector_gate.run_watch TO inspector_reader;
  ```
- `Reader.watch(conn, ns, run_id)` → `{:ok, %{revision: int, status: binary, lease_signature: binary}} | :not_found | {:error, :invalid | :unavailable}`.
- `FlowkitLive.Follow` GenServer:
  - `start_link(opts)` opts: `name:` (default module), `reader:` zero-arity function returning `{:ok, conn} | :error` or a conn pid (default reads `Application.get_env(:flowkit_live, :reader)`), `pubsub:` (default `FlowkitLive.TestPubSub` or configured), `interval_ms:` default 700.
  - `watch(server \\ __MODULE__, namespace, run_id, watcher_pid)` — idempotent; increments watcher set.
  - `unwatch(server, namespace, run_id, watcher_pid)`; `watchers/2` maybe for tests.
  - On each tick, for each watched run not terminal: call `Reader.watch` once; compare with last `{revision, status, lease_signature}`; on any change broadcast `{:flowkit_follow, %{namespace: ns, run_id: id, revision: rev, status: st, lease_signature: sig}}` on topic `"flowkit_follow:" <> ns <> ":" <> id` to all watchers (or via `Phoenix.PubSub.broadcast`). If `status` in terminal set (`Completed`, `Failed`, `Cancelled`), broadcast once then remove the watch (stops polling). On `:not_found` or `:error`, broadcast nothing (viewers mark stale on their own reload failure only).
  - Server traps nothing destructive; `terminate/2` clears timers.
- Inspector LiveView: when follow enabled and page is a run view (`detail`, statechart/workflow overlay, trace, diagnostics):
  - subscribe to the run topic via `Phoenix.PubSub.subscribe(pubsub, topic)` and `Follow.watch(server, ns, run_id, self())` after authorization; unsubscribe/unwatch on `terminate/2` and on denial.
  - `handle_info({:flowkit_follow, %{...}})` → reauthorize with `Access.scope/2`; if denied clear + redirect; else reload the current page data only when relevant: revision/status change reloads detail/statechart/workflow/trace; `lease_signature` change reloads diagnostics (and any page that shows lease/wait summaries: the detail page's wait/timer summary comes from overview? detail page uses `Reader.detail`; wait summary only on list — so diagnostics on lease signature). If reload returns unavailable, keep previous data, set `stale: true`, `stale_at: DateTime.utc_now()`; on next success clear stale.
  - Terminal status in the follow message: reload once, stop following (no more reloads/timers), show "Run finished — follow stopped" hint.
  - Pause/resume: buttons `#follow-pause` / `#follow-resume` (phx-click "pause"/"resume") toggling follow; paused shows `Paused — showing data as of <last loaded UTC>` and ignores follow messages without reloading. Resume re-watches and reloads once.
  - Responds within 2s locally: interval 700ms.
  - Reconnect: existing mount/handle_params reload covers durable state; re-subscribe on mount/params when following.
- Test host: start `FlowkitLive.Follow` (with real reader conn) in endpoint setup / browser host; enable config.

## Tests

- `test/live_follow_test.exs` (unit-ish with stub reader, no PG):
  - Follow polls once per interval for N watching processes and broadcasts changes to all; coalescing (stub call count ≈ ticks, not ticks*N); terminal status stops polling (call count stops growing); pause/unpause behaviour at the LiveView level (no reload while paused, reload on resume); stale indicator when stub reader returns `{:error, :unavailable}` after a good read (keeps previous rows, shows stale text); namespace isolation (different namespace same run id has separate topic/watch).
- `test/follow_integration_test.exs` (PG, TestHost + TestPolicy):
  - authorised run detail subscribes on mount; a follow broadcast triggers a re-read (read_count increases) and renders updated data when the underlying row view changes (use a controlled stub layer? If PG data is static, inject a page reload via broadcasting a synthetic follow message after modifying nothing — assert re-read count increase and that denied path clears on revoke broadcast); revoke → next broadcast redirects to /forbidden with no data; pause then broadcast → read_count unchanged; resume → reload; terminal broadcast stops further reloads.
  - Keep tests deterministic with injected interval/stub, no sleeps longer than 2s; use `assert_receive` with timeouts.
- Keep existing 87 tests passing (update only truthful expectations if fixture adds a row — prefer not adding rows).

## Verification

`export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 MIX_ENV=test`; from `apps/flowkit_live`: `mix format --check-formatted && mix compile --warnings-as-errors && mix credo && mix dialyzer && bash test/support/pg16.sh mix test --warnings-as-errors`. Parent Chromium check: open a run view, pause/resume, verify stale/terminal states and <2s refresh with a live run (can use Follow stub or a run being driven by fixture? at least observer UI states). README: document follow, pause, stale, terminal stop, coalescing, and the no-intermediate-snapshots gap.
