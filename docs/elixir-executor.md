# The Elixir Executor

A third FlowKit-Executor backend in Elixir/OTP, beside the Rust native engine
and the Temporal adapter. It runs pinned FlowKit definitions with the same
durable semantics as the Rust engine: leases with authoritative expiry,
fencing, bounded attempt budgets, waits and signals, timers, cancellation,
recovery and durable branch fan-out/join.

- **Mix apps** (no umbrella root project; each app builds standalone):
  - `apps/flowkit_lang` — fixture loading, canonical JSON and SHA-256 pinning
    for the FlowKit language oracle (`test/conformance/fixtures/`). Language
    rules are consumed, never reimplemented.
  - `apps/flowkit_store` — the PostgreSQL `ExecutionStore`
    (Ecto/Postgrex), wire-compatible with `crates/flowkit-postgres`:
    the same tables, the same physical protocol partitions
    (`flowkit.native.protocol/v1` bare queues, `flowkit.native.protocol/v2:<queue>`)
    and the same SQL claim predicate (`FOR UPDATE SKIP LOCKED`, Running-only,
    lease-aware). Persistence gates mirror `flowkit_runtime::PersistenceGate`
    (`:legacy_v1`, `:native_v2`).
  - `apps/flowkit_exec` — the runtime: claims, bounded worker pools,
    lease fencing, heartbeats, cancellation, drain, durable branches and the
    full FlowDefinition interpreter (E9 parity with the TS reference kernel).
- **Toolchain:** Elixir 1.18.3 / OTP 27; PostgreSQL 16.
- **Version lockstep:** all three apps release `1.3.0`, matching the FlowKit
  workspace version (`Cargo.toml` `workspace.package.version`, `packages/*`).

## Ownership boundary

| Layer | Owns | Never does |
| --- | --- | --- |
| FlowKit (TS/Rust) | schema, validation, canonicalization, hashes, transitions, binding semantics | — |
| This executor | claims, leases, queues, pools, recovery, branches, joins, supervision, host lifecycle | parse YAML, invent language rules |
| Consumer | activity handlers, provider/model selection, credentials, notification delivery, projections | write store state directly |

## Quick demo (Docker)

`scripts/demo.sh` provisions a disposable loopback PostgreSQL 16 container,
runs the portable approval definition end to end and removes the container:

```sh
bash scripts/demo.sh
```

Real sample output from this worktree (Elixir 1.18.3 / OTP 27):

```text
== starting disposable PostgreSQL 16
   postgres ready on 127.0.0.1:32834
== running the approval demo
== start approval-demo
   prepare.v1 attempt input=%{"request" => "purchase-42"}
   status=Waiting wait=approval.received
== signal approval
   accepted stage=sleep
== cooldown 1000ms
   publish.v1 input=%{"prepared" => %{"prepared" => "purchase-42"}}
== terminal
   status=Completed
   output=%{"published" => %{"prepared" => "purchase-42"}}
   persisted status=Completed, publications=1
== OK: exactly one publication, run Completed
== demo complete
```

The demo script is `apps/flowkit_exec/test/demo/approval_demo.exs`; it asserts
the persisted run is `Completed` and that exactly one publication happened.

Pins come from `FlowkitLang.Canonical.sha256_pin/1`; a run's pinned definition
snapshot and its canonical hash are verified on every claim and every pump
(`FlowkitExec.Runtime.verify_pinned/2`, Rust `verify_pinned_run`). A registry
version mismatch, pin mismatch or unknown definition field fails closed.

## Runs, tasks and queues

- **Runs** are `Running` → `Waiting` → `Running` … → `Completed`/`Failed`/
  `Cancelled`/`Terminated` state machines persisted as JSONB snapshots in
  `runs` with optimistic revision CAS and an operation replay ledger
  (`operations`) for exactly-once idempotency.
- **Tasks** are work items claimed by a logical worker. Claims take an owner +
  token lease with an authoritative expiry; renewal and completion both check
  owner, token, occurrence, attempt and stored expiry — never caller
  timestamps. Exhausting an attempt budget fences the claim
  (`ATTEMPT_EXHAUSTED`, `reconciliation_required`) before any handler I/O.
- **Queues** are logical names routed through the protocol partition:
  legacy v1 tasks sit on their bare queue name, native v2 tasks on
  `flowkit.native.protocol/v2:<queue>`. Authored logical queues on activities
  require the `task-queues` capability (`FlowkitExec.Engine.validate_queue/1`).
- **Waits, timers and signals** park runs durably; `FlowkitExec.Engine.signal/8`
  persists accepted, buffered and late signals atomically, and
  `FlowkitExec.Engine.tick/3` fires due waits/timers. Signals carry the Rust
  `SignalReceipt` wire shape (including the `key` namespace/run_id pair), so
  either engine can read the other's inbox.
- **Branches** persist ordered plans/tasks in `branch_plans`/`branch_tasks`
  and join decisions in `branch_joins` inside the run transaction; a crash
  between completion and join recovers to exactly one join. Mixed fleets are
  gated to legacy v1 for branch runs: a runtime configured with
  `fleet_protocol: :legacy_v1` refuses to open branch plans with a typed
  `:unsupported_capability` diagnostic (`branch-execution` at
  `fleet.protocol`) — see the proven boundary under *Mixed fleet*.

## Configuration

- Tests read `FLOWKIT_TEST_POSTGRES_URL` and each test creates a fresh schema
  via `FlowkitStore.connect/3` (schema + migrations are created on connect,
  idempotent, mirroring the Rust adapter's migrations).
- Runtime options: `:clock` (injectable millisecond clock), `:registry`
  (pinned handler registry version), `:lease_ms`, `:native_v2`,
  `:fleet_protocol` (`:native_v2` default; `:legacy_v1` marks a mixed fleet
  whose peer engines only speak the legacy v1 durable wire and gates branch
  plans closed).
- Construction never starts workers: `FlowkitExec.Supervisor` exposes
  start/health/stop-admission/drain/bounded shutdown and must be started
  explicitly.

## Mixed fleet (Rust ↔ Elixir)

The wire contract is proven end-to-end in
`apps/flowkit_exec/test/interop_test.exs` against ONE shared PostgreSQL schema
created by the Elixir migration, with each engine phase running as a separate
OS process:

1. **Rust parks, Elixir resumes:** the Rust reference runtime
   (`flowkit-hardening` `crates/flowkit-{runtime,postgres}`) starts the pinned
   `portable-approval` durable run, executes `prepare.v1` and parks on the
   `approval.received` wait. The Elixir worker reloads the run, accepts the
   signal, fires the cooldown timer, claims and executes `publish.v1` and
   completes the run.
2. **Elixir parks, Rust completes:** the Elixir worker starts its own run and
   parks it on the same wait; the Rust worker reloads it, signals, ticks the
   cooldown and drives it to `Completed`.
3. **Branch boundary (E15):** a durable branch plan opened by the Elixir
   engine is refused typed by the legacy v1 Rust peer, and the run stays
   recoverable. The harness `branch-attempt` phase runs the peer's
   mixed-fleet worker posture (`PostgresStore::connect` legacy-v1 persistence
   gate, legacy runtime, the branch tasks' own registry version) and attempts
   two surfaces against the Elixir-opened plan:

   - claiming/executing a branch task on the branch queue
     (`poll_and_execute_in`) refuses with
     `UnsupportedCapability{engine: "native", feature: "persistence-reader", path: "persistence", reason: "Legacy reader cannot interpret native v2 snapshot state."}`;
   - the branch-execution surface (`recover_branches_in`) refuses with
     `UnsupportedCapability{feature: "branch-execution", path: "branch.recover"}`.

   The peer runs no branch handler and leaves nothing the Elixir engine
   cannot recover: after the peer's short stranded claim lease expires, the
   Elixir engine executes every planned branch exactly once, joins exactly
   once (the downstream join task is enqueued exactly once), and the parent
   run still completes through the ordinary durable interpreter. The
   assertions live in `apps/flowkit_exec/test/interop_test.exs`; the boundary
   contract fixture is
   `test/conformance/fixtures/orchestrate/branch-boundary.json`.

   Mixed fleets are therefore **gated to legacy v1 for branch runs in code**:
   `Runtime.new(fleet_protocol: :legacy_v1)` refuses to open branch plans with
   a typed diagnostic (`FlowkitExec.Branch`), so a branch plan is never opened
   on a protocol a peer engine cannot execute. Cross-engine branch
   **execution** is not proven and is filed as a FlowKit upstream item
   (native v2 branch protocol across engines); this documentation claims the
   refused-and-recoverable boundary, nothing more.

The store boundary translates only the run pin between the internal
snake_case spelling and the Rust wire shape (`FlowkitStore.RunWire`): the wire
adds the `engine` marker and camelCase identity keys (`workflowId`, `runId`,
`definitionId`), drops a legacy `persistence: null` block and leaves the
pinned definition snapshot and canonical hash untouched, so Rust
`RunSnapshot`/`RunPin` deserialization and `verify_pinned_run` succeed on
Elixir-written rows and vice versa.

To reproduce locally (never editing the reference worktree):

```sh
export FLOWKIT_TEST_POSTGRES_URL=postgresql://postgres@127.0.0.1:<port>/postgres
bin=$(bash apps/flowkit_exec/test/interop/build_harness.sh)   # copies the three
                                                              # crates into a
                                                              # scratch dir,
                                                              # builds --locked
export FLOWKIT_INTEROP_RUST_BIN="$bin"
(cd apps/flowkit_exec && mix test test/interop_test.exs)
```

`build_harness.sh` sets `CARGO_TARGET_DIR` inside its scratch directory and
builds with `--locked`, so nothing inside the Rust reference worktree is
written.

## CI

`.github/workflows/elixir.yml` gates every PR touching `apps/**` or the
fixture corpus: `mix format --check-formatted`, `mix credo`, `mix dialyzer`
and `mix test --warnings-as-errors` for all three apps against a real
`postgres:16` service. Every action is pinned to a full commit SHA with a
version comment.

## Known gaps

- **Interop in CI:** the mixed-fleet proof runs locally (it needs the pinned
  Rust reference worktree and a harness binary); CI does not claim a hosted
  run for it. The test is tag-excluded unless `FLOWKIT_INTEROP_RUST_BIN` is
  set.
- **Cross-engine branch execution (filed upstream):** the proven fleet path
  is the legacy v1 durable wire for activities, waits and timers; branch
  plans run only on a single-engine native v2 fleet. The peer boundary itself
  is proven (typed refusal, recoverable run — the `branch-attempt` phase), and
  mixed fleets are gated to legacy v1 for branch runs so a branch plan is
  never opened on a protocol a peer cannot execute. A native v2 branch
  protocol across engines is filed as a FlowKit upstream item. Attempt
  budgets across engines remain unexercised.
- **Refactor-category Credo checks are disabled with cause** in each app's
  `.credo.exs`: the Elixir modules are direct ports of the reviewed Rust/TS
  references, and their case/cond ladders mirror the reference control flow;
  semantics are frozen by the conformance/contract/parity suites.
- Dialyzer ignores, each with justification in source: always-raise decode
  helpers (`flowkit_lang` `profile.ex`), a defensive non-object catch-all
  (`flowkit_store` `branch.ex` `exact_fields/3`), and `replay/2`'s reachable
  error arm whose inferred success type is over-narrow (`flowkit_exec`
  `flow_definition.ex`).
- The E16 oracle now covers signal-origin commands (`signal-commands`),
  `priorResult` replay (`prior-result-replay`), Continue-As-New
  (`continue-as-new`), orchestration fail-fast/task failure
  (`orchestrate-fail-fast`) and 72-hour SLA firing (`profile-sla-fire`). The
  fired 72-hour vector runs against the time-skipping test server
  (`TestWorkflowEnvironment.createTimeSkipping`, probed: the dev server
  `createLocal` has no time-skipping — `env.sleep` is a real sleep); retained
  kernel boundaries: one Continue-As-New per scenario (`workflow.ts:618` gates
  further resumes on `!input.resume`) and orchestrations never cross a run
  (`workflow.ts:194/621`).
- **Fail-fast late-completion fence, proven at the store/API level.** A
  fail-fast cancellation settles the remaining branches; a stale claim that
  finishes *after* the cancellation is refused typed (`branch was cancelled by
  fail-fast; its outcome can no longer commit`) and commits nothing — the run
  snapshot, the cancelled branch's leased row, the join decision and the
  downstream effects are all unchanged, and recovery still joins exactly once
  with the cancelled branch omitted
  (`apps/flowkit_exec/test/branch_test.exs`, "a late completion of a
  fail-fast-cancelled branch is refused typed and changes nothing"). The
  durable parity driver cannot reach this state (its claim loop consumes a
  cancelled branch's queued row before any completion), so the test constructs
  it directly: two claims held before the cancellation, then the late
  completion with the still-valid lease. What is **not** proven: a
  concurrent-deployment worker genuinely racing the cancellation (no
  concurrent-worker test exists); the parity oracle's fail-fast scenario is
  deterministic and single-threaded by construction.
