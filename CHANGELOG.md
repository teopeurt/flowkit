# Changelog

All notable changes to FlowKit are documented here. Versions are in lockstep
across the workspace (crates, npm packages and the Elixir executor apps).

## 1.3.0 — 2026-12-23

### Added

- Elixir/OTP executor backend (`apps/flowkit_lang`, `apps/flowkit_store`,
  `apps/flowkit_exec`, version-locked at 1.3.0): a PostgreSQL
  `ExecutionStore` wire-compatible with `crates/flowkit-postgres`, lease
  fencing and bounded recovery, binding execution and queue routing, bounded
  worker pools, heartbeat/cancellation/drain, durable branch fan-out and join,
  and full FlowDefinition parity with the TypeScript reference kernel.
- Mixed-fleet proof: Rust ⇄ Elixir run handoff in both directions over one
  shared PostgreSQL 16 schema
  (`apps/flowkit_exec/test/interop_test.exs` +
  `apps/flowkit_exec/test/interop/`); the store boundary now emits the Rust
  run-snapshot wire shape (`engine` marker, camelCase pin identity keys) so
  either engine can read, resume and complete the other's runs.
- Mixed fleets are gated to legacy v1 for branch runs: a runtime configured
  for a legacy v1 peer fleet (`fleet_protocol: :legacy_v1`) refuses to open
  branch plans with a typed diagnostic, and the interop proof shows a legacy
  v1 Rust peer refusing branch work typed while the run stays recoverable
  (`branch-attempt` harness phase). Cross-engine branch execution stays a
  FlowKit upstream item.
- CI gate for the Elixir executor (`.github/workflows/elixir.yml`): format,
  Credo, Dialyzer and the full test suites for all three apps against a real
  `postgres:16` service, every action pinned to a full commit SHA.
- `docs/elixir-executor.md`: architecture, ownership boundary, tasks/queues,
  configuration, the interop proof and known gaps.
- The executor enforces strict definition decoding: a missing required field
  fails with a missing-field error instead of decoding to nil, while explicit
  null stays distinguishable from omission.

### Fixed

- Dead 3-tuple error clause in the FlowDefinition op replay no longer crashes
  the interpreter on a failing script op (it surfaces the tagged error).
- Signal receipts carry the Rust `SignalReceipt.key` field, so cross-engine
  readers no longer fail on Elixir-written inboxes.
