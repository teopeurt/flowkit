# Elixir Executor Alternative

**Status:** Draft for review
**Date:** 2026-12-23
**Scope:** A third FlowKit-Executor backend in Elixir/OTP, beside the Rust native engine and the Temporal adapter.

## Goal

Provide an Elixir executor that runs pinned FlowKit definitions with the same durable
semantics as the Rust native engine: leases with authoritative expiry, fencing,
retries with attempt budgets, waits and signals, timers, cancellation, recovery and
durable branch fan-out/join. FlowKit remains the definition language; this app is a
consumer that executes definitions, never a second source of definition semantics.

## Ownership boundary

- **FlowKit (language):** schema, validation, canonicalization, hashing, transitions,
  binding semantics. The Elixir executor consumes its pinned snapshot and hashes;
  it never parses YAML or re-implements language rules.
- **FlowKit-Executor (this app):** claims, leases, queues, worker pools, recovery,
  branch persistence, joins, supervision and host lifecycle.
- **Consumer:** activity handlers, provider/model selection, credentials, business
  workflows, notifications delivery and projections.

## Decisions

### S1. Store compatibility

- **Chosen: A. Wire-compatible PostgreSQL store.** The Elixir store implements the
  same tables (`runs`, `tasks`, `branch_plans`, `branch_tasks`, `branch_joins`,
  `operations`, `schema_migrations`) and the same protocol partition
  (`flowkit.native.protocol/v2:<queue>`) as the Rust engine. A mixed fleet is
  possible and the existing cross-reader, rollback and protocol-isolation gates
  apply unchanged.
- Rejected: B. an independent schema that only satisfies the logical contract. It
  duplicates conformance evidence, cannot share a fleet and doubles migration risk.

### S2. Libraries

- **Oban** for durable job dispatch is *optional*; the FlowKit task tables stay the
  queue of record. If Oban is used, it is a scheduling accelerator whose rows never
  become authoritative for lease, attempt or fencing state.
- **Broadway/GenStage** for bounded consumers with demand-driven backpressure.
- **Task.Supervisor** for per-branch work and joins.
- **Ecto/Postgrex** for the store; `FOR UPDATE SKIP LOCKED` claims mirror the Rust SQL.
- Pinned versions (verified on hex.pm 2026-12-23): `postgrex 0.23.1`,
  `ecto_sql 3.15.0`, `broadway 1.3.1`, `oban 2.24.3` (all Apache-2.0).
  `postgrex 0.23.0` is retired for a SCRAM security issue and several older releases
  carry SQL-injection advisories, so the latest patched release is required.

### S3. Definition source

The executor receives canonical definition JSON plus the pinned snapshot and hash,
produced by the TypeScript or Rust language layer. Cross-language hash vectors from
`test/conformance/fixtures/` are the acceptance oracle.

### S4. Runtime shape

- The BEAM scheduler is the execution capacity; a "worker" is a logical claimant
  process, not a thread. Heavy CPU work and NIFs are isolated behind a bounded
  dirty-scheduler or port boundary.
- Construction never starts workers. A supervisor exposes start, health,
  stop-admission, drain and bounded shutdown, mirroring B1.
- PostgreSQL first; SQLite may follow only if it satisfies the same shared contract.

## Global constraints

- No backend feature claim without a demonstrated behavioral gate.
- Legacy pins, profiles and wire shapes stay readable.
- Every task keeps RED before implementation, GREEN without weakened assertions, an
  independent read-only review and a parent rerun before the next task starts.
- No hosted provider calls, releases, pushes or deployments during hardening.
- Elixir `mix format`/Credo/Dialyzer gates plus the shared TS/Rust fixture corpus.

## Workstreams

| # | Workstream | Gate |
|---|---|---|
| E1 | Bootstrap and conformance harness | Fixture runner replays portable approval and rejects altered expectations |
| E2 | Strict definition decoding | Profile-aware decode with path-specific errors |
| E3 | PostgreSQL store core | Shared SQL contract passes on real PG16 |
| E4 | Lease fencing | Exact-expiry race, takeover, stale/forged tokens |
| E5 | Binding execution and routing | Retry → reload → signal → cooldown → publish with wrong-value control |
| E6 | Worker pools | Overlap, serialization, saturation, fairness, no permit leaks |
| E7 | Heartbeat, cancellation, drain | Cancelled run cannot advance; bounded drain |
| E8 | Durable fan-out and join | Exactly-once branch outcomes and unique join |
| E9 | Full FlowDefinition parity | Ordered observable outcomes equal the TS reference |
| E10 | Packaging and release proof | Hex package, CI with PG16, mixed-fleet interop |

## Review focus

- Store compatibility: no divergent SQL semantics hidden behind library helpers.
- Canonical hashing: identical bytes/hashes for omission-vs-null variants.
- Fencing: process death is not a fence; only the stored token and expiry are.
- Supervision: crashes are contained and leases recover without double effects.
- Evidence: BEAM tests prove concurrency behavior, not hosted-provider behavior.

## Prerequisites

Elixir/Erlang are not installed on this host. E1 starts with toolchain installation
(pinned via `mise`) and `mix deps.get` from the local hex cache or network.
