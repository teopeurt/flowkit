# FlowKit durable execution: implementation plan

**Goal:** Implement the [engine-neutral contract](../specs/2026-12-22-durable-execution.md) in FlowKit only. Architecture and review direction approved. Implementation not started. Baseline `e220045acd80dff90e60b0d37b7e2ce6477d4564`.

**Planning basis:** FlowKit cards [#18](https://fiz.naakwulabs.com/1/cards/18) (Rust executor) and [#19](https://fiz.naakwulabs.com/1/cards/19) (conformance) inform the work. This plan generalizes the PostgreSQL-only proposal and uses neutral examples. Consumer-specific adoption and board edits are separate. See [package contracts](../../package-contracts.md) and [operations](../../testing-and-operations.md).

**Order:** 1 → 2 → 3 → 4 for native. After 1, start 5 and 6 independently; 7 integrates all lanes. The contract owner alone coordinates shared manifests, generated schema, lockfiles and CI edits. New paths and test targets below are proposed deliverables, not existing commands. For each phase add a failing behavioral test, verify the expected failure, implement, rerun and record evidence before checking the box. A missing dependency is not a behavioral failure.

## 1. Contract and fixtures — TypeScript contract owner

- [ ] Baseline with `bun install --frozen-lockfile`, `bun run build`, `bun run typecheck`, `bun run test`. Record existing failures separately. Inspect public exports and preserve current consumers.
- [ ] In `packages/core`, `packages/definitions` and proposed `test/conformance/`, freeze format discriminator, strict schema, typed bindings, command/event envelopes, stable IDs, pinning and capability negotiation. Regenerate `packages/definitions/schema/flowdefinition.schema.json` through the package generator. Preserve legacy hashes and rejection semantics.
- [ ] Lock concrete retry defaults, portable payload ceilings, retention windows and wait ordering against documented engine limits. Record which features each adapter can guarantee. Supply valid examples, expected decisions and negative fixtures including missing refs, forged actors, oversize input, unsupported features and stale operations.
- [ ] Gate: `bun test packages/core packages/definitions test/conformance` and `bun run typecheck`. Require old fixtures unchanged and new errors before run creation. Stop dependent lanes until schema, capability profile, error codes, fixture format and version routing are reviewed and frozen.

## 2. Kernel parity — Rust kernel owner, after 1

- [ ] Introduce the Cargo workspace and proposed `crates/flowkit-core` with no SQL, network or provider dependency. Implement initial state, actions, tracks, policy-before-guard evaluation, decision outputs and pinned snapshot verification. Match existing TypeScript canonicalization, including Unicode ordering and JSON number edge cases.
- [ ] Run identical fixture files from Bun and Rust, not separately maintained expected results. Include legal/illegal edges, returning to the same stage, missing guards, policy denial and altered snapshots. Gate: `bun test test/conformance` and `cargo test -p flowkit-core --test conformance`. Deliberately change one expected outcome in an isolated test and prove both runners reject it. Do not start persistence with divergent results.

## 3. Native execution — Rust runtime owner, after 2

- [ ] Create proposed `crates/flowkit-runtime` and a store interface for run creation, transactional decisions, inbox receipt, wait resolution, querying, leasing and fenced completion. Use a controllable clock for deterministic tests. Keep I/O in registered activities, not in transitions.
- [ ] Exercise replay before revision checks, changed payload conflicts, duplicate starts, retries with stable activity identity, repeated step occurrences, bounded backoff, timeout versus exhaustion, cancellation versus termination and late completion. Verify queries add no events. Test missing handler versions fail closed after upgrade.
- [ ] Gate: `cargo test -p flowkit-runtime --lib`. Freeze the shared transaction and claim tests before splitting store work. A memory test double cannot close either persistence gate.

## 4. Native persistence — two store owners, after 3

- [ ] PostgreSQL: proposed `crates/flowkit-postgres` with migrations, concurrent claims and revision-checked transactions. Run against an isolated disposable PostgreSQL database using a CI-provided test connection, never production.
- [ ] SQLite: proposed `crates/flowkit-sqlite` with independent file connections, bounded busy handling and reopen tests. Do not replace files with in-memory databases in acceptance tests.
- [ ] Both run the same store contract: competing transitions, concurrent identical and conflicting IDs, denied writes, rollback after injected failure, reclaim after lease expiry, stale finalization, crash after an external effect, duplicate signal and timer races, migration from supported prior state and retention cleanup. Reopen after interruption; assert no partial state, orphan work or duplicate logical publication.
- [ ] Gates: `cargo test -p flowkit-postgres --test store_contract` and `cargo test -p flowkit-sqlite --test store_contract`. Require the actual backend and independent connections; a missing backend must fail the job. Keep the two SQL dialects out of the kernel.

## 5. Cloudflare Workflows — Workers adapter owner, after 1

- [ ] Create proposed `packages/cloudflare` with a generic interpreter using public TypeScript exports. Map durable activity, event, wait, sleep and status primitives. Pin handler versions, distinguish repeated activities and reject unsupported capabilities before starting. Do not require a separate SQL execution store.
- [ ] Gate: `bun test packages/cloudflare/test` with pinned emulator dependencies. Test wrong/duplicate/late events, retry identity, deadline races, checkpoint reuse, upgrades during suspension and rejected unsupported features. Verify status by outputs and effects, not by assuming an emulator exposes a specific waiting label.
- [ ] Prior reference only: local Miniflare passed retry/approval and no-approval expiry. Its broad timeout catch incorrectly reported expiry after a successful approval followed by an injected timeout. Add a negative control that fails under that implementation. This was not a FlowKit or hosted test.
- [ ] Release-only gate: after separate authorization, the deployment owner runs the same cases in isolated managed staging, records version, sanitized run IDs, outcomes and cleanup. Define the exact smoke command with the new Worker harness; no such entrypoint exists at baseline. Without that evidence the managed adapter remains unreleased.

## 6. Temporal compatibility — existing adapter maintainer, after 1

- [ ] Audit `packages/temporal` and `packages/consumer` against the new capability profile. Preserve existing public inputs, signals, gate behavior and snapshot identity. Do not introduce the Temporal SDK into the native runtime or make existing callers adopt the new format.
- [ ] Gate: `bun test packages/temporal packages/consumer` and `bun run typecheck`. Compare legacy fixtures with the baseline. Record unsupported extensions explicitly; distinguish local regression coverage from a real Temporal server run.

## 7. Integration and release — CI owner and independent reviewer, after 2–6

- [ ] Build one neutral approval workflow in `test/conformance/` with a retrying prepare activity, correlated approval, durable sleep and publication. Run it on PostgreSQL, SQLite and the Workers emulator. Compare outputs and recorded effects, not engine-internal histories. Keep Temporal regression separate.

| Scenario | Required evidence |
| --- | --- |
| First attempt fails, second succeeds, approval arrives | Same activity ID across attempts; prepared output reused; one logical publish after delay |
| Approval absent | `WAIT_EXPIRED` branch; zero publish attempts |
| Approval then publication times out | Activity timeout or exhaustion with timeout cause; never approval expiry |
| Approval races expiry | One winning branch; exact deadline favors expiry under strict ordering; no late resurrection |
| Early or repeated approval | Correlated once; no spill into a later wait |
| Interrupted execution and handler upgrade | Resume original snapshot and handler, or fail closed; no replay of completed preparation |
| Duplicate external submission | Stable idempotency key or explicit reconciliation, not a promise of exactly-once I/O |

- [ ] Add independent required jobs in `.github/workflows/ci.yml` for both kernel runners, both real stores, the portable scenario and managed-adapter local tests. Fail skipped or empty suites. Preserve release checks and keep new packages aligned with the workspace publication policy.
- [ ] Final local gates: `bun run build`, `bun run version:check`, `bun run typecheck`, `bun run test`, `bun test test/conformance`, `bun run pack:check`, `bun run publish:shape`, `cargo fmt --all -- --check`, `cargo clippy --workspace --all-targets -- -D warnings`, `cargo test --workspace`. Run each phase-specific gate too. Verify fresh install, generated schema drift and public exports.
- [ ] Document operational limits, migration and rollback, retention, recovery of uncertain effects, observability and redaction in `docs/testing-and-operations.md`. Prove rollback preserves in-flight handlers; do not destructively downgrade a live store. Require independent review of contract drift and race evidence. Separate local completion, managed release authorization and publication. No deployment, merge or publish is implied by this plan.
