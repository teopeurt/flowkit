# Elixir Executor Closeout Implementation Plan

> **For agentic workers:** execute task by task in order. Each task ends with RED/GREEN evidence, an independent read-only review and a parent rerun before the next starts. Never stage, commit, push, publish or deploy during this plan.

**Goal:** Make the Elixir executor releasable and end-to-end durable for full FlowDefinitions, closing the consumer review's executor-owned gaps.

**Architecture:** Extend `flowkit_exec` so the durable `Runtime`/`Recovery` pump drives the full-FlowDefinition interpreter with state persisted in the run snapshot, orchestration phases mapped onto the durable `Branch` engine, and parity fixtures generated from the TS kernel through the durable path. Repo hygiene and packaging metadata land first so the work is committable.

**Tech stack:** Elixir 1.18.3 / OTP 27, Ecto SQL 3.15, Postgrex 0.23.1, PostgreSQL 16, ExUnit, Credo, Dialyxir. No new runtime dependencies expected.

**Spec:** [../specs/2026-12-23-elixir-executor-closeout.md](../specs/2026-12-23-elixir-executor-closeout.md)

## Global constraints

- Existing suites keep passing: flowkit_lang 18, flowkit_store 35, flowkit_exec 75 (+2 interop).
- FlowKit language rules are consumed, never reimplemented: the TS kernel is the oracle; parity fixtures are generated, never hand-edited.
- Mixed Rust/Elixir fleets stay on legacy v1 wire until a branch protocol is proven across engines.
- Disposable loopback PostgreSQL 16 only; never touch unrelated databases or the Rust reference worktree.
- Local only: no staging, commits, pushes, publishing, hosted calls or deployments.

## Task 1 (E11): Repo hygiene and packaging readiness

**Files:** `.gitignore`, `apps/*/mix.exs` (package metadata), `apps/flowkit_exec/test/demo/approval_demo.exs` if formatting needs it.

**Interfaces:** source-only worktree → buildable, packageable app set.

- [ ] **Write the regression:** a shell assertion that `git status --porcelain -uall` contains no `_build/`, `deps/` or `erl_crash.dump` entries once artifacts exist, and that `mix hex.build` for each app lists expected files.
- [ ] **Observe RED:** current `.gitignore` misses all of them; `mix hex.build` fails with "Missing package metadata".
- [ ] **Implement:** add `apps/*/_build/`, `apps/*/deps/`, `erl_crash.dump` to `.gitignore`; delete the crash dumps; add `package/0` (`licenses`, `links`, `files`) to each app's `mix.exs`; keep path deps for development.
- [ ] **Rerun GREEN:** the assertion passes; `mix hex.build --unpack=false` produces `*.tar` locally for each app (delete after).
- [ ] **Independent review:** verify no source file is hidden by the new ignore rules (e.g. a fixture named `deps`).

## Task 2 (E12): Durable interpreter state

**Files:** `apps/flowkit_exec/lib/flowkit_exec/flow_definition.ex`, `lib/flowkit_exec/recovery.ex`, `test/durable_parity_test.exs` (new).

**Interfaces:** full-profile pinned run → persisted interpreter state → resumed identical state.

- [ ] **Write the regression:** drive a full-profile fixture through `Runtime`; reload it from the store mid-run (discard the runtime); assert the same ordered events continue with no duplicate stage entries and no lost intents; a stale timer from the previous entry epoch cannot advance the run.
- [ ] **Observe RED:** the durable runtime rejects full-profile operations (only activity/wait/sleep/sleepUntil are handled).
- [ ] **Implement:** encode the interpreter state (stage, status, tracks, entry epoch, pending intents, phase) into the run snapshot's native fields; `Recovery.pump_in` advances it by one interpreter step per pump using the registered activities; persist intents as history records; keep the scripted API for unit tests by extracting the pure step function.
- [ ] **Rerun GREEN:** same test plus all existing suites.
- [ ] **Independent review:** diff the pure step function against the scripted harness to prove identical semantics; check snapshot round-trip is lossless.

## Task 3 (E13): Orchestration-to-branch bridge

**Files:** `apps/flowkit_exec/lib/flowkit_exec/branch.ex`, `lib/flowkit_exec/recovery.ex`, `test/durable_branch_parity_test.exs` (new), `test/conformance/fixtures/parity-specs.ts` (read-only oracle).

**Interfaces:** orchestrate phase → durable branch plan → branch outcomes → synthesis → next interpreter step.

- [ ] **Write the regression:** through the durable runtime only (no manual `Branch.fan_out`): more branches than slots, reversed finish order, crash between final outcome and synthesis, duplicate branch result replay, stale-epoch branch rejection.
- [ ] **Observe RED:** `:wait_planned`/`:tick_orchestrations` are script-driven; the durable pump never dispatches a branch plan.
- [ ] **Implement:** when the interpreter enters an orchestrate phase, open a branch plan via `Branch.fan_out` (reusing Task E8/E11 Rust parity semantics); branch tasks are ordinary v2 tasks; on join, feed synthesis into the interpreter and continue. Parent run stays parked without a slot.
- [ ] **Rerun GREEN:** same test on memory/SQLite/PostgreSQL where supported.
- [ ] **Independent review:** assert no double dispatch, exactly one join, and no replay of completed branches after restart.

## Task 4 (E14): Parity through the durable runtime

**Files:** `test/conformance/fixtures/generate-parity.ts` (extend), `apps/flowkit_exec/test/durable_parity_test.exs`.

**Interfaces:** TS oracle scenario → durable Elixir run → ordered observable outcomes.

- [ ] **Write the regression:** every existing parity scenario also runs through the durable runtime and must match the oracle exactly; a deliberately altered event fails.
- [ ] **Observe RED:** the generator only drives the scripted harness.
- [ ] **Implement:** add a durable mode to the generator/harness driver persisting state between steps; regenerate `parity-outcomes.json` with a `durable` section (generated, not hand-edited).
- [ ] **Rerun GREEN:** both scripted and durable parity pass.
- [ ] **Independent review:** confirm the oracle was regenerated by running the kernel, not edited.

## Task 5 (E15): Cross-engine branch protocol

**Files:** `docs/elixir-executor.md`, `test/conformance/fixtures/orchestrate/`, `apps/flowkit_exec/test/interop_test.exs`.

**Interfaces:** branch plan → executed across engines or explicitly gated.

- [ ] **Write the regression:** a branch plan opened by one engine and continued by the other; today the Rust side rejects branch execution, so assert the typed refusal and that the run stays recoverable.
- [ ] **Observe RED:** no branch interop test exists.
- [ ] **Implement:** gate mixed fleets to legacy v1 for branch runs in both docs and code; file the native-v2 branch protocol as a FlowKit upstream item. If Rust branch support lands in this worktree, implement the interop proof instead.
- [ ] **Rerun GREEN:** interop tests pass with the gate; docs state the proven boundary.
- [ ] **Independent review:** no unproven compatibility claim.

## Task 6 (E16): Oracle coverage expansion

**Files:** `test/conformance/fixtures/parity-specs.ts`, `parity-outcomes.json` (regenerated), `apps/flowkit_exec/test/parity_test.exs`.

**Interfaces:** new scenarios → oracle outcomes → Elixir parity.

- [ ] **Write the regression:** add signal-origin command, `priorResult` replay, Continue-As-New, orchestration fail-fast/task-failure and SLA firing (injectable clock) scenarios.
- [ ] **Observe RED:** unsupported/uncovered scenarios.
- [ ] **Implement:** extend the TS driver and Elixir interpreter where semantics are missing; regenerate the oracle; update the documented gap list to only retained gaps.
- [ ] **Rerun GREEN:** parity suite passes; retained gaps listed in the receipt.
- [ ] **Independent review:** each previously documented gap is closed or explicitly retained with cause.

## Task 7 (E17): Data/control pool split and TLS policy in the Elixir store

**Files:** `apps/flowkit_store/lib/flowkit_store/{repo.ex,postgres.ex}`, `config/*.exs`, `apps/flowkit_store/test/store_test.exs`, `apps/flowkit_exec/test/demo/approval_demo.exs`.

**Interfaces:** saturated data pool → renewal/heartbeat progresses; TLS config → verified modes.

- [ ] **Write the regression:** with the data pool held, `renew_task` still succeeds; TLS trusted success, plaintext refusal on a TLS-required profile, untrusted CA and hostname mismatch rejected with no downgrade.
- [ ] **Observe RED:** one shared pool; no transport policy.
- [ ] **Implement:** second Ecto repo (control) for renew/recover/cleanup/migrate, bounded checkout; transport policy config mapping to Postgrex ssl options with explicit CA roots and redacted URLs.
- [ ] **Rerun GREEN:** same tests against disposable PG16 (plain and TLS).
- [ ] **Independent review:** reproduce saturation and certificate negatives.

## Self-review

- Every spec workstream E11–E17 has one task; each has a RED → GREEN → review gate.
- The bridge tasks (E12–E14) depend on each other in order; E15–E17 are independent afterwards.
- No task edits the Rust reference worktree or reimplements language rules.
- Deferred: Rust-side branch protocol (documented upstream gap), Hex publishing (metadata only).

## Task 8 (E18): Service contract and gRPC over Unix socket

**Files:** `apps/flowkit_exec/lib/flowkit_exec/service.ex` (new), `apps/flowkit_exec/lib/flowkit_exec/service/grpc_server.ex` (new), `proto/flowkit_executor.proto` (new), `clients/node/` (new, minimal Node client for the demo), `apps/flowkit_exec/test/service_test.exs` (new).

**Interfaces:** service contract (start, signal, poll/tick, cancel, status, stream events) → gRPC on a Unix domain socket (Node parent consumes it).

Use grpc-elixir (or an equivalent BEAM gRPC implementation) pinned to a released version; if no maintained BEAM gRPC server exists, implement the contract as length-prefixed protobuf frames over the Unix socket and document the deviation before coding.

- [ ] **Write the regression:** a Node client connects to the Unix socket, starts the portable approval run, streams events, signals approval, and sees the published intent; cancelling a second run yields a terminal Cancelled stream end. Restart the Elixir service and prove state is re-read from PostgreSQL (no in-memory dependence).
- [ ] **Observe RED:** no service boundary exists.
- [ ] **Implement:** define `flowkit_executor.proto` (StartRun, Signal, Poll, Tick, Cancel, Status, StreamEvents); a gRPC server GenServer started explicitly under the supervisor with a configurable socket path and bounded handlers that call the existing `Runtime`/`Engine` APIs (no new execution semantics); a minimal Node client script under `clients/node/` for the demo.
- [ ] **Rerun GREEN:** `mix test apps/flowkit_exec` plus a scripted Node round-trip against the Unix socket (recorded transcript in the receipt).
- [ ] **Independent review:** verify no semantics were reimplemented in the service layer, socket permissions are restrictive, and restart independence is real.

## Task 9 (E19): erlnode integration spike — DROPPED

Dropped 2026-12-23: the user chose gRPC-only (E18). The erlnode spike is not part of this
plan; the rationale is recorded in the spec decision D6. No work is executed here.

## Approval gate

Execution starts only after explicit approval of this plan.
