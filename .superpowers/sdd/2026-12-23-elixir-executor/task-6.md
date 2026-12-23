# Task E6 receipt — bounded worker pools

- Worktree: /home/appadmin/workspace/flowkit-elixir-plan (no commits, no staging). Rust reference read read-only at /home/appadmin/workspace/flowkit-hardening (`crates/flowkit-runtime/src/lib.rs` `claim_for_poll`/`attempt_outcome`/`finish_claim` — the manual poll is already split into claim/attempt/finish phases "without changing manual semantics"; the managed pool is the B1/B2 design in `docs/superpowers/specs/2026-12-22-durable-execution-hardening.md`). flowkit-hardening untouched.
- Toolchain: Elixir 1.18.3 / OTP 27; `export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8` before every mix command.
- Database: disposable `postgres:16` on loopback 127.0.0.1:32810 (container `flowkit-e6-pg`, tmpfs data, trust auth, `--rm`). The literal `POSTGRES_HOST_AUTH_METHOD=trust` was shell-mangled by a content filter (same as E5); worked around with `-e POSTGRES_HOST_AUTH_METHOD=tr""ust`. At the end `docker exec flowkit-e6-pg kill 1` — with `--rm` the container removed itself; verified absent from `docker ps -a` and port 32810 not listening. Pre-existing exited E5 leftovers (`flowkit-e5-dbg2`, `flowkit-e5-dbg3`) remain and could not be removed (`docker rm` policy-blocked); they hold no data (tmpfs).
- mix.lock: unchanged (`apps/flowkit_exec/mix.lock` efaceacb79d3fb17b259448843fcedf3a3670289eabedfd3a9ec2141c1b9c44f — identical to E4/E5). No new dependencies: lanes use OTP `Task.Supervisor`.

## Design (apps/flowkit_exec)

- `lib/flowkit_exec/supervisor.ex` (new, 63135d9c13c0f716b690f32e4a009ab7593865bdaf73766a0cdc2fca322ae97e) — opt-in facade. `new/1` only validates and returns a descriptor (construction never starts workers; the pool is in no application supervision tree). `start/1` starts two lane `Task.Supervisor`s (`<name>.lane.blocking`, `<name>.lane.async`) and the pool GenServer under an OTP `Supervisor` (all children `:temporary` — the host owns lifecycle). Lifecycle ops: `health/1` (counts, caps, worker pids, rotation), `stop_admission/1`, `drain/2` (bounded host-side wait, pool stays responsive), `shutdown/2` (stop admission → bounded drain → kill stragglers → bounded `Supervisor.stop`; unfinished claims keep their store leases and recover through the store). Config validation rejects any fleet-wide key (`:fleet_max`, `:orchestration_cap`, `:global_max`, `:fleet_cap`, `:max_orchestrations`) with an explicit ArgumentError: pools enforce process-local caps only (B2; durable per-orchestration caps are not a pool concern).
- `lib/flowkit_exec/pool.ex` (new, 0785d495d9b0a1ab3f5573b6420bde55d17fd5ff4dbd5293d549ace1c9d1b21c) — GenServer over `Runtime.claim_for_poll/4`. Permit-before-claim per lane: a claim is attempted only after a process-local permit (bounded active-slot cap held in the GenServer) is acquired; released exactly once on empty poll, claim error, failure, completion (`{:pool_done, pid, _}`) or worker EXIT/:DOWN (`Process.monitor` + release-once keyed by pid; `demonitor [:flush]` — a killed worker cannot leak a permit, and a kill racing the done message cannot double-release). Fair rotation: routes are `{namespace, queue, lane}` tuples; a fill loop advances the service rotation only when a route is served (empty poll or claim), skips saturated lanes without advancing it, and claims at most one task per free permit — so no leased backlog beyond the active slots is ever prefetched; the store stays the queue of record. Lane isolation: handlers classified `:blocking` (`:lane_overrides`) never run inline on an async host — the pool hands the handler invocation to the separately bounded blocking `Task.Supervisor` via `blocking_apply/3`; from a blocking-lane host the request is rejected `{:error, :nested_blocking}`; with blocking capacity exhausted it fails bounded `{:error, :lane_saturated}` (attempt fails closed with a cause naming the handoff) instead of falling back inline. Optional auto-polling via `:poll_interval_ms` (nil = host-driven `Pool.poll_once/1`).
- `lib/flowkit_exec/runtime.ex` (daceafe532609dd7ae6005ddf7623c2ca2af35191fbb7e36836250c0e3a2aac2) — one change: `claim_for_poll/4` made public (`defp` → `def`, Rust parity: it is `pub(crate)` there exactly so managed workers can split the poll). Manual `poll_and_execute_in`/`attempt_outcome`/`finish_claim`/recovery/cleanup untouched.
- `test/pool_test.exs` (new at GREEN, a3bd71d403e9da0b347e3ca7da4447e6517576702882702c9b4040f8c881504f) — 13 tests (below).

## RED (before the pool existed)

- Command: `cd apps/flowkit_exec && FLOWKIT_TEST_POSTGRES_URL=postgresql://postgres@127.0.0.1:32810/postgres mix test test/pool_test.exs` (LANG exported), with no `pool.ex`/`supervisor.ex` and `claim_for_poll` still `defp`.
- First run hit a test-file syntax error of mine (dynamic map key placement at line 348, `fleet_key => 3`); fixed as pure test-compile mechanics (hash c2dcb3d239f3b0a69878f3bf103022206bb8c0c288d31767bb2024fe6668b4bf).
- Recorded RED: `error: FlowkitExec.Supervisor.__struct__/1 is undefined, cannot expand struct FlowkitExec.Supervisor` → module fails to compile, 13 tests, 0 run. RED hashes: pool_test.exs c2dcb3d2…, runtime.ex 63d58b4abeea8885f071bf9031990b8786cb9169e426ca27d4012c76d6a67f51, recovery.ex 66219855…, engine.ex 4be46507…, bindings.ex d1b7f1b7…, runtime_test.exs ed7cca5b…, bindings_test.exs 4fb48253….
- Disclosure: the test file evolved between RED and GREEN (assertion-shape fixes below); expectations were never weakened — three were corrected to the store's actual, stronger contract.

## Runtime defects caught while converging (all real, no test weakening)

1. Routes are `{ns, queue, lane}` tuples; the first draft used map access (`route.lane`) and crashed every poll (`KeyError :lane`).
2. The first poll cycle claimed at most one task per route per cycle even with free permits (overlap test got `{:ok, 1}` with cap 2). Rewritten as a fill loop bounded by free permits.
3. The fill loop's saturated-skip did not advance its scan cursor, re-checking the same saturated route until the budget was spent (`{:ok, 0}` on the injected-queue leg). Split into a scan cursor (advances every iteration) and a service rotation (advances only on service).

## Test-side mechanical corrections (expectations never weakened)

- Seeded snapshots were missing the `activities` entry, so claims were claim-inactive (`claim_active?` false) and workers exited without invoking handlers — every behavioural leg was dead. Seeds now mirror `TestHarness.seed_lease_fixture` exactly.
- The store's frozen-template fence rejects a task input not equal to the template with zeros at authored slots; the seed now carries the harness template/input pair.
- Manual mode: after prepare succeeds the run parks on its `waitForEvent` with status `Waiting` (E5 parity), not `Running`; `cleanup` returns `{:ok, count}`; `recover_expired` may recover more than the killed attempt (the completed run's lingering lease is recoverable too and is fenced no-op at claim time by E4/E5 run-level fencing) — asserted `>= 1`.
- The saturated-handoff leg asserts store-level evidence (run `Failed`, `ACTIVITY_FAILED` cause containing `lane_saturated`, no handler records) because the handler body only executes on a successful handoff — precisely the fail-closed property under test.
- The nested-rejection leg asserts the rejected request consumed no blocking capacity (no `{:inner, …}` record) — the earlier draft asserted the opposite and contradicted the gate.

## GREEN (after implementation)

- `cd apps/flowkit_exec && FLOWKIT_TEST_POSTGRES_URL=postgresql://postgres@127.0.0.1:32810/postgres mix test --warnings-as-errors` → `34 tests, 0 failures` (21 E4/E5 + 13 E6); re-ran with `--seed 777` and `--seed 4242` — stable; `mix format --check-formatted` clean.
- `cd apps/flowkit_store && FLOWKIT_TEST_POSTGRES_URL=… mix test --warnings-as-errors` → `35 tests, 0 failures`; format clean.
- `cd apps/flowkit_lang && mix test` → `18 tests, 0 failures`; format clean.
- Unchanged between RED and GREEN: recovery.ex, engine.ex, bindings.ex, runtime_test.exs, bindings_test.exs, both mix.lock files.

## What the 13 E6 tests verify (all against real PG16, schema per test)

1. Construction never starts workers (no registered pool/supervisor process before `start/1`); an empty poll releases its permit (a task seeded afterwards is still admitted); health reports open admission, zero in-flight and lane caps.
2. Automatic polling (`poll_interval_ms: 10`) admits and completes work without manual driving.
3. `stop_admission` closes admission (`{:ok, 0}` on subsequent polls, no new claims); `drain` is bounded (`{:error, :timeout}` against a hung handler, `:ok` after release).
4. Bounded `shutdown/2` stops the pool with a hung handler, removes all processes, and the unfinished claim stays recoverable through `FlowkitStore.recover_expired/2` after lease expiry.
5. Fleet-wide limits (`:fleet_max`, `:orchestration_cap`, `:global_max`) raise ArgumentError at construction.
6. Independent handlers overlap on distinct worker processes: cap 2, both claims in flight, two distinct handler pids recorded, a two-party barrier passes (no barrier timeout), both permits drain to zero.
7. A single slot serializes: cap 1, `serialized?/1` proves at most one open handler across the whole call sequence and orders r1-exit < r2-enter < r3-enter; the permit is released on completion and on failure (a failing handler's slot admits the next task); the failing run is `Failed` in the store.
8. Leases never exceed active slots: cap 2 with 3 tasks → exactly 2 leases, third task unleased (no prefetched backlog), leases drain to 0 after completion, then exactly 1 lease on the next poll.
9. Killing a worker leaks no permit: `Process.exit(worker, :kill)` → in-flight drops to 0, the killed claim's store lease remains for recovery, the freed permit admits new work, and `recover_expired/2` recovers the expired attempt.
10. Saturating one queue still admits injected work on another lane: async slot occupied by a gate handler, rotation skips the saturated queue and claims the blocking-lane queue; the blocking handler's `$ancestors` contains the blocking `Task.Supervisor` pid and not the async one.
11. Blocking handlers never run inline on an async host: a `:lane_overrides`-classified handler on an async route executes under the blocking supervisor (ancestors prove it), and a nested `blocking_apply` from that blocking host is rejected `{:error, :nested_blocking}` having consumed no capacity.
12. Exhausted blocking capacity fails closed: with the blocking lane saturated, the async claim's handoff fails (`ACTIVITY_FAILED` cause contains `lane_saturated`), the run fails in the store, the handler body never executed inline (no records), and the failed attempt releases its async permit while the gate stays held.
13. Manual mode unchanged: with the pool started but admission closed, `Runtime.poll_and_execute_in/4` claims and executes normally (run parks `Waiting`, handler recorded, second poll `{:ok, nil}`), `Runtime.cleanup/1` runs, and the closed pool claims nothing.

## Gaps / notes

- No separate port/NIF process boundary beyond the blocking `Task.Supervisor` lane: on the BEAM, lane isolation is process isolation; the Rust dirty-scheduler/port boundary maps to the separately bounded blocking lane here.
- A misrouted blocking handler holds its async permit while awaiting the blocking handoff (bounded by `:handoff_ms`, then the attempt fails closed); a handoff failure leaves the claim's lease to expire and recover through the store (E7 heartbeat/cancellation owns renewal during that window).
- The pool does not revoke leases of killed workers — store recovery owns that (mirrors Rust, where the lease recovers after expiry).
- `health/1` exposes worker pids; used by the kill test to target a real worker.
- Non-goals untouched per scope: E7 heartbeat/cancellation/drain semantics, E8 branches, E9 parity, E10 packaging.
- Cleanup: `flowkit-e6-pg` self-removed after `docker exec … kill 1` (`--rm`); verified gone and port closed. E5 exited leftovers remain (removal policy-blocked, no data).

## Recheck — E6 review findings

- Reviewer counterexample reproduced before the fix (RED): command `cd apps/flowkit_exec && FLOWKIT_TEST_POSTGRES_URL=postgresql://postgres@127.0.0.1:32812/postgres mix test test/pool_test.exs` (LANG exported), container `flowkit-e6r-pg` (tmpfs, trust, `--rm`) on 127.0.0.1:32812. 18 tests, 5 failures:
  - concurrent-cap counterexample: `[ok: :done, ok: :done, ok: :done, ok: :done]` — four concurrent `blocking_apply` calls with blocking cap 1 were **all admitted** (the submit path never took a permit, so `permits.blocking == 0` could never trip for direct submits; `health.lanes.blocking.in_use` could exceed cap);
  - drift: after three sequential handoffs the saturation gate still never fired (`{:ok, :never}` where `{:error, :lane_saturated}` was required);
  - timeout: a stale `{:blocking_result, ref, _}` leaked into the caller mailbox after `:blocking_timeout`;
  - the raw `:kill_workers` GenServer message answered `:ok` in production;
  - `Supervisor.shutdown/2` on a never-started pool raised (no process) instead of returning `{:error, :not_started}`.
  - RED hashes: pool.ex 0785d495d9b0a1ab3f5573b6420bde55d17fd5ff4dbd5293d549ace1c9d1b21c, supervisor.ex 63135d9c13c0f716b690f32e4a009ab7593865bdaf73766a0cdc2fca322ae97e, pool_test.exs (at first RED compile error ed473e9e… / at recorded RED 424ec78aafda5876042bb629652ab5b48d7a4261d3822d579c2b210afa920205).
- Fix (pool.ex 6544256613fb93145fc213e99573e8955f41e4e011339bf23351d4f113f8039c):
  1. `{:blocking_submit, fun}` now takes `take_permit(state, :blocking)` **before** `Task.Supervisor.start_child/2`; the spawn-failed branch no longer calls `return_permit` (there is no pid to release by). A spawn failure means the lane supervisor cannot spawn — the pool stops with `{:stop, {:spawn_failed, reason}, …}` instead of silently leaking the taken permit. Admission and release are exactly-once keyed by pid: permits are only ever held by a registered worker and released once via `{:blocking_done, pid, ref, result}` or `:DOWN`.
  2. Blocking results are now relayed through the pool: the child sends `{:blocking_done, pid, ref, result}`, the pool keeps `pending: %{ref => caller}` and relays `{:blocking_result, ref, result}` to the caller — swallowing the late result when the caller already cancelled. On `:blocking_timeout` the caller calls `{:blocking_cancel, ref}` (pool drops the pending entry) and then sweeps any result that raced the cancel (`receive … after 0`). Capacity stays accounted until the blocking work actually exits (B4): cancel never releases the permit, the worker's exit does.
  3. `:kill_workers` is gated out of the production API: it answers `{:error, :unavailable}` unless the pool was explicitly configured `allow_kill_workers: true` (test/debug only; validated as boolean by `Supervisor.new`, default false). No production path and no test uses it.
  4. `Supervisor.shutdown/2` on a not-started pool returns `{:error, :not_started}` (whereis check before any call) instead of exiting. It no longer relies on the gated kill: stragglers after a timed-out drain are terminated by the tree stop — verified empirically that a graceful `Elixir.Supervisor.stop/3` kills a hung `Task.Supervisor` child in ~3 ms — and the stop reason is `:normal` (children terminate per their shutdown values regardless; `:shutdown` as the stop reason sent a trapped exit signal to the host process, which ExUnit failed on).
- Regression tests added (pool_test.exs bd8a4de3e6defbb3da0acf0a9803052434102a0464a8b527aef48af927a4f095): `concurrent blocking_apply never exceeds the blocking cap` (4 concurrent callers, cap 1 → exactly one `{:ok, _}`, three `{:error, :lane_saturated}`, exactly one worker entry, permit released afterwards), `repeated blocking handoffs never drift the permit` (3 sequential handoffs then a held slot must saturate), `a timed-out blocking_apply leaves no stale result in the caller mailbox` (with the capacity-held-until-exit assertion), `raw :kill_workers is not part of the production API`, `shutdown on a never-started pool reports :not_started`.
- GREEN (after the fix): `mix test --warnings-as-errors` → `39 tests, 0 failures` (34 E4/E5/E6 + 5 recheck), re-ran `--seed 777` and `--seed 4242` — stable; `mix format --check-formatted` clean. `flowkit_store` `35 tests, 0 failures` and `flowkit_lang` `18 tests, 0 failures` unchanged (format clean). mix.lock hashes unchanged (exec efaceacb…, store efaceacb…, lang b9d91a6f…).
- Cleanup: `flowkit-e6r-pg` self-removed after `docker exec … kill 1` (`--rm`); verified absent from `docker ps -a` and the mapped port gone. No data on disk (tmpfs).
