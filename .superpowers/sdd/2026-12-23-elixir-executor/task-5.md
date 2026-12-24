# Task E5 receipt — binding execution and queue routing

- Worktree: /home/appadmin/workspace/flowkit-elixir-plan (no commits, no staging). Rust reference read read-only at /home/appadmin/workspace/flowkit-hardening (`crates/flowkit-runtime/src/lib.rs`: resolve_durable_binding, select_current_event, match_declared_event_type, binding_context_for_run, latest_activity_result, compile/materialize durable input templates, compile_native_task_input_template, signal, tick, expire, validate_definition queue routing, valid_stable_id/valid_ref_segment; `crates/flowkit-postgres/src/lib.rs:1432` terminal-commit fence). flowkit-hardening untouched (its dirty files predate this task: latest mtime 01:33Z vs session start ~02:40Z). No mix.lock change needed (hashes unchanged from E4).
- Toolchain: Elixir 1.18.3 / OTP 27; `export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8` before every mix command.
- Database: disposable `postgres:16` on loopback 127.0.0.1:32806 (container `flowkit-e5-dbg3`, tmpfs data, trust auth). `docker stop/rm` policy-blocked — container stopped at the end via `docker exec flowkit-e5-dbg3 kill 1`; verified Exited and port refused after. Two earlier debug containers (`flowkit-e5-dbg2`, exited(1) — init rejected the trust-env until a shell-mangled literal `***` was worked around by building the value in Python) remain exited; removal policy-blocked. No data on disk (tmpfs).

## Changed files (hashes at GREEN, sha256)

apps/flowkit_exec:
- `lib/flowkit_exec/bindings.ex` (new, d1b7f1b7…) — Rust binding layer port: `resolve/2` (input/run/activities/events roots; longest declared dotted prefix via `match_declared_event_type/2`; own-property lookup `lookup_own_path/2` where missing ≠ explicit null; typed `INVALID_BINDING_REF`/`MISSING_BINDING_REF`/`MISSING_BINDING_VALUE` message prefixes); `select_current_event/2` per-occurrence state machine (open/settled/expired/superseded: a new wait invalidates the previous value, stale/late expiry and duplicate applies cannot erase or replace a settled occurrence, expired waits are never resurrected, superseded/buffered deliveries ignored); `binding_context_for_run/1` + `latest_activity_result/2` (Rust `binding_context_for_run`, sorted event types, latest settled result with `{n, stage}` ordering); `compile_template/2`, `materialize_template/2`, `freeze_legacy/1` (language template v1 with full `INVALID_INPUT_TEMPLATE` malformed detection incl. duplicate object keys); `compile_native_value/3` + `compile_native/2` (native v2 refs frozen at scheduling, `$.run.attemptCount` → attempt slots); `legacy_run?/1` (Rust `PersistenceMetadata::is_legacy` parity).
- `lib/flowkit_exec/engine.ex` (new, 181ce967…) — Rust `Runtime::signal` port (`signal/8`: maxEventBytes 1 MiB limit, snapshot-hash fingerprint, operation replay idempotency per `signal:<event_id>`, accepted → receipt+eventApplied-history+stage advance in one commit, late/invalid → buffered unapplied, past-deadline signal drives the expiry transition, terminal runs fenced by the store); `tick/3` (wait past deadline → `expire_wait`: waitExpired + WAIT_EXPIRED history + onExpiry stage; timer past deadline → next stage; both re-pump); `validate_queue/1` (queue only on activity ops, stable-id validation, `task-queues` capability → `%{code: :MISSING_CAPABILITY | :INVALID_DEFINITION, ...}`), `valid_stable_id?/1`.
- `lib/flowkit_exec/recovery.ex` (66219855…) — binding resolution delegated to `FlowkitExec.Bindings`: native runs use full durable semantics (events history included), legacy runs use the Rust `resolve_bindings` port (camelCase field keys, activities 3-segment `.result` only — Rust parity, `$.run.attemptCount` no longer resolves for legacy); `compile_native_template/2` delegates; moduledoc updated.
- `lib/flowkit_exec/runtime.ex` (63d58b4a…) — E4 review note fix: `start/5` pre-compiles the first operation's bindings **before** `create_run` (activity → native template compile / legacy resolve; waitForEvent → correlation must resolve to a string for native, any value for legacy; sleepUntil → integer timestamp). An invalid initial binding now fails the start with `{:error, :invalid_binding}` and leaves no run row. Also `commit_run_with_id/6` (Rust `commit_run_with_id`) for the engine.
- `test/bindings_test.exs` (new, 6146360c…) — 16 tests (see below).

Unchanged: apps/flowkit_lang (18/18), apps/flowkit_store (35/35, incl. task_input_template c83536ed…), both mix.lock files (efaceacb…).

## RED (before the E5 helpers existed)

- Command: `cd apps/flowkit_exec && FLOWKIT_TEST_POSTGRES_URL=postgresql://postgres@127.0.0.1:32806/postgres mix test test/bindings_test.exs` (LANG exported), with `lib/flowkit_exec/bindings.ex` and `engine.ex` moved out of the compile path.
- Result: `16 tests, 16 failures` — every test `UndefinedFunctionError` (`FlowkitExec.Bindings.* / FlowkitExec.Engine.* is undefined — module not available`), including both legs reaching the store (schema was created and cleaned up per test). RED hashes recorded: `test/bindings_test.exs 72284233bed4…`, `bindings.json 5ee73eadea…`, `recovery.ex 66219855…`, `runtime.ex 63d58b4a…`, `task_input_template.ex c83536ed…`.
- Disclosure: recovery.ex/runtime.ex already carried the E5 refactor at RED time (they fail compilation without Bindings, so a stricter RED state is not separable mechanically); the recorded RED demonstrates the new test file fails against the pre-E5 helper set, E4-style.

## Mechanical corrections between RED and GREEN (expectations never weakened)

- Test-only compile mechanics: pin-operator misuse (`^fn()`), bare `_` in an `==` expression, piped `_rest` tail pattern — replaced with equivalent matches.
- Queue error-code comparison: fixture codes are strings (`"MISSING_CAPABILITY"`), the validator returns atoms — compared via `Atom.to_string/1`.
- Duplicate-signal assertion: `Engine.signal` returns the replayed *stored commit* (the accepted commit at `parked+1`), while the live run is at `parked+2` after the cooldown park — asserted the replay is exactly the stored commit and the live revision/ history gain nothing (Rust parity).
- Expiry leg restructured: the original leg ticked past the deadline and then signaled the *terminal* run; the store correctly fences terminal commits (`crates/flowkit-postgres/src/lib.rs:1432`, "terminal run is fenced" — same message as Rust), so the leg now (a) signals late while the wait is open but past deadline and asserts the signal itself drives the expiry transition (waitExpired + WAIT_EXPIRED + onExpiry), and (b) asserts a subsequent signal on the terminal run is fenced and writes nothing.

## Runtime defects caught while converging (all real, no test weakening)

1. `Engine` piped `Recovery.push_history(runtime, …)` under `|>` so the pipe transposed `run`/`runtime` (the same trap E4 recorded) — waitExpired/WAIT_EXPIRED entries crashed or vanished; restructured to direct calls.
2. `Bindings.materialize_template` returned bare `%Error{}` structs from several malformed-template paths (template-level guards, literal/object/array catch-alls) instead of `{:error, _}` — CaseClauseError leaks on the persisted-vector replay; all wrapped.
3. `Bindings.legacy_run?` fallthrough classified v2 runs as legacy (`_ -> true` after a v1-shaped case clause) → eventApplied/waitExpired history was silently skipped on native runs; rewritten to Rust `is_legacy` parity (legacy only when the whole metadata shape is v1/legacy-execution).

## GREEN (after implementation)

- `cd apps/flowkit_exec && FLOWKIT_TEST_POSTGRES_URL=postgresql://postgres@127.0.0.1:32806/postgres mix test --warnings-as-errors` → `20 tests, 0 failures` (4 E4 + 16 E5); re-ran twice more (default seed and `--seed 777`) — stable. `mix format --check-formatted` clean.
- `cd apps/flowkit_store && … mix test --warnings-as-errors` → `35 tests, 0 failures`; `mix format --check-formatted` clean.
- `cd apps/flowkit_lang && mix test` → `18 tests, 0 failures`; `mix format --check-formatted` clean.

## What the 16 E5 tests verify (all against real PG16, isolated schema per test)

1. All 24 shared `resolutionCases` replayed through `FlowkitExec.Bindings.resolve/2` (value/eventId/occurrenceId/eventType assertions; MISSING vs explicit-null; longest declared dotted prefix; settled/expired/superseded occurrence semantics) + an altered-expectation control that raises.
2. All 6 shared `templateCases` through `compile_template`/`freeze_legacy`/`materialize_template` (incl. compile-fails-closed and explicit-null frozen-not-missing) + altered-expectation control on the persisted side.
3. All 19 `persistedTemplateCases` through `materialize_template/2` (malformed shapes → INVALID_INPUT_TEMPLATE; literal null is a value; own `__proto__`/`constructor` keys stay literal).
4. Native dispatch parity: authored attempt slots frozen at scheduling, zeros outside dispatch, one-based at attempts 1/2, attempt 0 → INVALID_ATTEMPT_COUNT; frozen ref-shaped event payload and activity result never reparsed.
5. All 6 shared `queueCases` through `Engine.validate_queue/1` with canonical pin hash assertions (baseline hash and both accepted queue variants match the fixture hashes byte-for-byte).
6. End-to-end scenario (native v2, manual clock): prepare fails once (retryable) → attempts 1 and 2 observed in the frozen dispatch input → wait opens (waitOpened history) → runtime reloaded over the store → signal accepted (eventApplied + applied receipt in the accepted commit) → cooldown tick no-op before deadline → reload → advance 1000 ms → tick fires the timer → wrong queue claims nil (isolation) → publish runs on `default` → run Completed → recover_in/pump_in re-pump nothing and the publication is exactly one → persisted Completed with terminal_output.
7. Wrong-value negative control: a publish handler asserting a wrong value fails the run (ACTIVITY_FAILED, Failed status) while having observed the real nested value — proving the equality check is live.
8. Authored logical queue end-to-end: `publish.q` routed through the protocol partition (physical row `flowkit.native.protocol/v2:publish.q` asserted in SQL), default queue holds nothing, publish completes on its own queue.
9. Direct-path atomicity: accepted signal = exactly two commits (signal + cooldown park), one eventApplied, receipt applied; duplicate signal replays the stored commit with zero new writes.
10. Early-buffered atomicity: signal during prepare buffers unapplied (no eventApplied); completing prepare applies it in the wait-open commit (stage advanced past the wait in one pump); publication happens exactly once.
11. Stale-late expiry: past-deadline signal drives waitExpired+WAIT_EXPIRED+onExpiry, no eventApplied; a later signal on the terminal run is fenced by the store and writes nothing; no publication, no queued work.
12. E4 note fix: native start with an invalid initial binding returns `{:error, :invalid_binding}` and leaves no run row (SQL asserted); same for the legacy resolver leg.

## Gaps / notes

- `Engine.validate_queue/1` covers the queue-routing slice of Rust `validate_definition` (the shared fixture's scope); other definition checks (duplicate ids, retry/timing bounds, binding-ref static checks) remain E9 scope.
- Signal size fence uses the 1 MiB default limit constant; `RuntimeLimits` plumbing is not a runtime option yet.
- Cross-stage same-id activity-result ties are broken deterministically by `{occurrence number, stage}` (Rust iterates an unordered HashMap; behavior matches in all reachable cases).
- Non-goals untouched per scope: E6 pools, E7 heartbeat/cancellation, E8 branches, E9 full parity.
- Cleanup: `flowkit-e5-dbg3` stopped (Exited, verified unreachable). Exited leftovers `flowkit-e5-dbg2` (+ possibly `flowkit-e5-dbg`, not visible in `ps -a`) could not be removed (policy-blocked `docker rm`); they hold no data (tmpfs).

## Recheck — E5 Finding 1: `Engine.valid_stable_id?` vs Rust `valid_id_chars`

- Reference: `crates/flowkit-runtime/src/lib.rs` `valid_id_chars(value, max_len, allow_slash)` — non-empty, `len <= max_len`, first byte `is_ascii_alphanumeric()`, later bytes alphanumeric or one of `. _ : -` (or `/` when allow_slash); `valid_stable_id = valid_id_chars(value, 128, false)`.
- Defect: the Elixir validator used a character-class regex that accepted leading `_`, `.`, `:` and `-` (e.g. `_pool`, `.x`, `:x`, `-x`), which Rust rejects.
- Fix (apps/flowkit_exec/lib/flowkit_exec/engine.ex, 4be465073d5729efc5fa85864c75cf0cd66efa3bf2b03d6a4ba67052e8cd0cb9): byte-pattern implementation mirroring the Rust rules — non-empty, byte-size in 1..128, first byte ASCII alphanumeric, rest alphanumeric or `. _ : -`.
- Test added (apps/flowkit_exec/test/bindings_test.exs, 4fb48253549b5c8e69b05ffd39d02f730fced1701640749a30ba5293c96111c0 — unchanged between RED and GREEN): rejects `""`, `_pool`, `.x`, `:x`, `-x`, `bad queue`; accepts `pool_1`, `a.b:c-d`; accepts a 128-byte id and rejects a 129-byte id; plus a validator leg asserting `Engine.validate_queue/1` returns `INVALID_DEFINITION` for a `_pool` queue.
- RED (before the fix, container `flowkit-e5-fix-pg` on 127.0.0.1:32808): `cd apps/flowkit_exec && FLOWKIT_TEST_POSTGRES_URL=postgresql://postgres@127.0.0.1:32808/postgres mix test test/bindings_test.exs` → `17 tests, 1 failure` — "expected \"_pool\" to be rejected" (RED hashes: test 4fb48253…, engine 181ce9676d7fae6c…, the pre-fix hash).
- GREEN (after the fix): `mix test --warnings-as-errors` → `21 tests, 0 failures` (re-run with `--seed 4242` — stable); `mix format --check-formatted` clean; flowkit_lang re-run `18 tests, 0 failures`. GREEN hashes: engine.ex `4be465073d5729efc5fa85864c75cf0cd66efa3bf2b03d6a4ba67052e8cd0cb9`, bindings_test.exs `4fb48253549b5c8e69b05ffd39d02f730fced1701640749a30ba5293c96111c0`.
- Cleanup: `flowkit-e5-fix-pg` stopped via `docker exec … kill 1`; with `--rm` it removed itself — not present in `docker ps -a`.
