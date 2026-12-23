# Elixir Executor Implementation Plan

> **For agentic workers:** execute task by task in order. Each task ends with RED/GREEN evidence, an independent read-only review and a parent rerun before the next starts. Never stage, commit, push, publish or deploy during this plan.

**Goal:** An Elixir/OTP FlowKit-Executor backend with the durable semantics proven by the Rust native engine.

**Architecture:** Phoenix-less Mix umbrella app `flowkit_elixir` with `flowkit_lang` (fixtures and canonical hashing), `flowkit_store` (Ecto/Postgrex, wire-compatible with the Rust schema) and `flowkit_exec` (claims, leases, worker pools, supervisor, branches). PostgreSQL is the queue of record; Broadway supplies bounded consumers; the BEAM scheduler is execution capacity.

**Tech stack:** Elixir 1.17+/OTP 27, Ecto SQL 3.15, Postgrex 0.23.1, Broadway 1.3.1, optional Oban 2.24.3, PostgreSQL 16, ExUnit, Credo, Dialyxir.

**Spec:** [../specs/2026-12-23-elixir-executor.md](../specs/2026-12-23-elixir-executor.md)

## Global constraints

- FlowKit language rules are consumed, never reimplemented: pinned snapshot, canonical JSON and hashes come from the TS/Rust layer; the shared fixtures in `test/conformance/fixtures/` are the oracle.
- Preserve legacy pins/profiles/wire shapes; new store tables match the Rust PostgreSQL schema and protocol partition exactly.
- No feature claim without a demonstrated behavioral gate; emulator tests never establish hosted behavior.
- Attempts are bounded and effect uncertainty is explicit: exhausting attempts proves neither success nor absence of an external effect.
- All work stays local: no hosted calls, releases, pushes or deployments.

## Task 1 (E1): Bootstrap and conformance harness

**Files:** `mix.exs`, `apps/flowkit_lang/{mix.exs,lib/fixtures.ex,test/fixtures_test.exs}`, `test/conformance/fixtures/` (copied from the FlowKit checkout), `.formatter.exs`, `README.md`.

**Interfaces:** fixture directory → decoded canonical value + expected hash.

- [ ] **Write the regression:** `flowkit_lang` test loads `portable-approval.json`, `kernel-vectors.json` and `kernel-profiles.json`, asserts each expected pin, and asserts a deliberately altered expectation fails.
- [ ] **Observe RED:** `mix test apps/flowkit_lang` before the loader exists (`mix.exs` may not compile yet) — capture the failure.
- [ ] **Implement:** `mix new`-less hand-written umbrella, Jason for JSON, canonical JSON encoder matching the TS `canonicalizeJson` (sorted keys, no float coercion surprises), SHA-256 pinning.
- [ ] **Rerun GREEN:** `mix test apps/flowkit_lang`; also `mix format --check-formatted`.
- [ ] **Independent review:** reproduce the altered-expectation control and inspect the canonical encoder against the pinned vectors.

## Task 2 (E2): Strict definition decoding

**Files:** `apps/flowkit_lang/lib/profile.ex`, `test/profile_test.exs`, shared `kernel-profiles.json` vectors.

**Interfaces:** tagged `{profile, definition}` map → `{:ok, validated | canonical | pin}` or `{:error, %{code, path}}`.

- [ ] **Write the regression:** replay every vector; malformed vs unsupported must be classified exactly as TS/Rust do; omitted vs explicit null must hash distinctly.
- [ ] **Observe RED:** decoder missing.
- [ ] **Implement:** profile-aware decode with `deny_unknown_fields` equivalents (Atom-key whitelist per level; never arbitrary atom creation from input), path-specific errors, safe-integer enforcement on identity fields.
- [ ] **Rerun GREEN:** `mix test apps/flowkit_lang`.
- [ ] **Independent review:** check against a counterexample where a nested unknown field coexists with an invalid sibling.

## Task 3 (E3): PostgreSQL store core

**Files:** `apps/flowkit_store/{mix.exs,lib/flowkit_store.ex,lib/migrations/001_initial.exs,test/store_test.exs}`, `config/test.exs`.

**Interfaces:** `ExecutionStore` behaviour (`claim_task/5`, `claim_task_protocol/6`, `complete_task/2`, `commit/1`, `read_run/1`, `renew_task/3`, `recover_expired/2`, `cleanup/1`, `due_work/2`, `rollback_to_legacy/0`).

- [ ] **Write the regression:** port `crates/flowkit-runtime/tests/shared/sql_contract.rs` scenario bodies to ExUnit against a real PG16 (`FLOWKIT_TEST_POSTGRES_URL`), one schema per test.
- [ ] **Observe RED:** behaviour unimplemented.
- [ ] **Implement:** Ecto schema mirroring the Rust tables; claim with `FOR UPDATE SKIP LOCKED` filtered by namespace+queue+protocol+`available_at`+unleased+Running; protocol-partitioned queue names; terminal retention cleanup.
- [ ] **Rerun GREEN:** `mix test apps/flowkit_store`; migration runs twice idempotently.
- [ ] **Independent review:** diff the SQL predicate against `crates/flowkit-postgres/src/lib.rs` claim.

## Task 4 (E4): Lease fencing and bounded recovery

**Files:** `apps/flowkit_store/lib/lease.ex`, `test/lease_test.exs`, `apps/flowkit_exec/lib/runtime.ex`.

**Interfaces:** claim identity + authoritative expiry → renewal or `:lease_lost`; exhausted claim → fenced outcome.

- [ ] **Write the regression:** two independent connections race at exact expiry and after renewal; original claim after extension loses; stale/forged tokens lose; absent run is `:not_found`; attempt budget 1/2 crash-recovery with a dedupe sink.
- [ ] **Observe RED:** renewal unsupported.
- [ ] **Implement:** transactional renew/complete checking owner+token+occurrence+attempt+namespace+run against stored expiry (`<= now` expired); never shorten expiry, rotate token or trust caller timestamps; Running-only claims; PinMismatch fence parity; budget enforced before handler I/O with `reconciliation_required`.
- [ ] **Rerun GREEN:** `mix test apps/flowkit_store apps/flowkit_exec`.
- [ ] **Independent review:** reproduce the exact-expiry race on two connections.

## Task 5 (E5): Binding execution and queue routing

**Files:** `apps/flowkit_exec/lib/bindings.ex`, `lib/engine.ex`, `test/bindings_test.exs`, shared `bindings.json`.

**Interfaces:** pinned template + attempt + accepted occurrence → handler input and queue.

- [ ] **Write the regression:** replay all shared binding vectors; then the full prepare-fail-once → attempt 1/2 → signal → reload → cooldown 1000ms → tick → publish scenario, asserting exactly one logical publication with the nested value and a wrong-value negative control.
- [ ] **Observe RED:** resolution stub.
- [ ] **Implement:** event history (`wait_opened`/`event_applied`/`wait_expired`) with per-occurrence states; longest dotted prefix; own-property lookup; missing ≠ null; frozen literal templates with authored attempt slots (one-based at dispatch, zero elsewhere); logical queue validation.
- [ ] **Rerun GREEN:** same command.
- [ ] **Independent review:** check stale expiry cannot erase a settled occurrence and duplicate applies cannot replace it.

## Task 6 (E6): Bounded worker pools

**Files:** `apps/flowkit_exec/lib/pool.ex`, `lib/supervisor.ex`, `test/pool_test.exs`.

**Interfaces:** supervisor + pool config → admitted claims on lanes.

- [ ] **Write the regression:** barriers and `self()`/process IDs prove independent handlers overlap; a single slot serializes; saturate one queue then inject another; count leases and active slots; kill a worker and assert no permit leak.
- [ ] **Observe RED:** pool absent.
- [ ] **Implement:** GenServer supervisor with start/health/stop-admission/drain/bounded shutdown (never auto-start), permit-before-claim, release on empty/failure/exit, fair namespace/queue rotation, separate bounded capacity for blocking/NIF/CPU work (Task.Supervisor + port boundary), no prefetched leased backlog.
- [ ] **Rerun GREEN:** `mix test apps/flowkit_exec`.
- [ ] **Independent review:** inspect monitor/DEMONITOR handling for permit accounting on crash.

## Task 7 (E7): Heartbeat, cancellation, drain

**Files:** `apps/flowkit_exec/lib/heartbeat.ex`, `lib/cancellation.ex`, `test/supervision_test.exs`.

**Interfaces:** live claim → bounded renewal loop; durable cancel → local handler notification.

- [ ] **Write the regression:** renewals stop on losing ownership; a cancelled run cannot advance; drain finishes bounded with unfinished work recoverable.
- [ ] **Observe RED:** features absent.
- [ ] **Implement:** heartbeat before expiry with bounded retries; cancel/terminate fences durably first, then notifies local processes; shutdown stops claims, renews while draining, then releases for recovery; lease loss ≠ timeout.
- [ ] **Rerun GREEN:** same command.
- [ ] **Independent review:** race a cancel against a completing handler and assert no post-cancel commit.

## Task 8 (E8): Durable fan-out and join

**Files:** `apps/flowkit_exec/lib/branch.ex`, `test/branch_test.exs`, shared `sql_contract.rs` branch scenarios.

**Interfaces:** validated plan → persisted ordered tasks → per-branch outcomes → unique join.

- [ ] **Write the regression:** persisted plan/join rows, per-branch claim/retry/deadline/cancel, unique join decision, concurrent hosts cannot over-admit.
- [ ] **Observe RED:** branch tables unused.
- [ ] **Implement:** scoped ordered branch IDs (`flowkit.branch/v1/...`), plan/join persistence in the run transaction, per-branch state, atomic join commit or recoverable equivalent.
- [ ] **Rerun GREEN:** same command.
- [ ] **Independent review:** crash between branch completion and join, recover, assert exactly one join.

## Task 9 (E9): Full FlowDefinition parity

**Files:** `apps/flowkit_exec/lib/flow_definition.ex`, `test/parity_test.exs`, TS reference fixtures.

**Interfaces:** full `FlowDefinition` (entry epochs, gates, SLAs, notification intents) → ordered observable outcomes.

- [ ] **Write the regression:** run the TS reference kernel over representative fixtures and compare ordered observable outcomes (stage transitions, intents), not provider-internal history.
- [ ] **Observe RED:** unsupported constructs.
- [ ] **Implement:** entry epochs with stale-timer fencing, pure rules/guards/policies, human and automatic gates, SLA deadlines, notification intents (delivery stays with the consumer).
- [ ] **Rerun GREEN:** same command.
- [ ] **Independent review:** diff the parity matrix against the spec's C2 list.

## Task 10 (E10): Packaging, CI and mixed-fleet proof

**Files:** `.github/workflows/elixir.yml`, `mix.exs` release config, `docs/elixir-executor.md`, `CHANGELOG.md`.

**Interfaces:** Hex/embedded package → CI with PG16 → mixed Rust/Elixir handoff.

- [ ] **Write the regression:** a Rust worker creates a wait; the Elixir worker resumes it after reload and publishes; the reverse direction too. CI workflow with real `postgres:16`.
- [ ] **Observe RED:** no interop test.
- [ ] **Implement:** pinned GitHub Actions by commit SHA, package docs and version lockstep with FlowKit.
- [ ] **Rerun GREEN:** full `mix test`, Credo, Dialyzer and the interop test against a fresh PG16.
- [ ] **Independent review:** verify no hosted-run claim without a hosted run; cleanup all containers.

## Self-review

- Every spec workstream E1–E10 has one task; each has a RED → GREEN → review gate.
- No task reimplements FlowKit language rules; fixtures are the oracle.
- Store compatibility is wire-compatible, not merely contract-compatible.
- Deferred/blocked: Elixir toolchain is not installed on this host; E1 installs it.
- Open questions from the spec (mixed fleet, repo location, Hex publication) are resolved as mixed-fleet-capable, `elixir/` inside this repo, private-first packaging; revisit before E10.

## Approval gate

Execution starts only after explicit approval of this plan.
