# FlowKit durable execution contract

**Status:** Architecture and review direction approved. Target behavior, not a released API. [Execution plan](../plans/2026-12-22-durable-execution.md). Baseline: `teopeurt/flowkit` at `e220045acd80dff90e60b0d37b7e2ce6477d4564`.

## Decision and scope

A workflow describes legal transitions and durable work. An engine executes it. Only the native engine selects a SQL store. Pick an engine and storage configuration once per run; no live migration. Do not require a Temporal server for native runs or a second SQL execution ledger for hosted runs.

| Configuration | Execution owner | Durable execution state |
| --- | --- | --- |
| Native PostgreSQL | Rust executor and consumer workers | PostgreSQL adapter |
| Native SQLite | Same Rust executor and worker contract | File-backed SQLite adapter |
| Cloudflare Workflows | Workers interpreter using the TypeScript kernel | Cloudflare checkpoints, events and timers |
| Existing Temporal | Existing TypeScript adapter | Temporal history and workers |

PostgreSQL-only would hide single-writer constraints. Temporal-only would exclude embedded deployments. Treating managed engines as SQL adapters would create competing sources of truth. Consumer integrations, provider SDKs, arbitrary code replay, Temporal wire compatibility and new child-workflow support are excluded.

## Definition contract

Preserve existing unversioned-format documents and the meaning of their integer definition `version`. Introduce a separate format discriminator for extensions. Keep strict validation: reject unknown fields, unresolved references, inherited registry keys, missing gates and unsupported capabilities before creating a run. Do not silently relax the existing `system`, `rule`, `ai` and `orchestrate` contracts. Existing stage actions, tracks, policy-before-guard evaluation, disabled global actions, SLA escalation and human gates remain valid.

Define a portable sequence of named operations within the stage model. Phase 1 freezes exact YAML syntax, JSON Schema and positive/negative fixtures before executors diverge. These are semantic requirements, not accepted YAML today:

| Operation | Required semantics |
| --- | --- |
| Workflow start | Validated input, initial state and immutable run envelope. Repeated start with the same key and payload returns the same run. |
| Activity | Registered handler, typed input and result, logical invocation key, attempt timeout and finite retry policy. Only the handler performs external I/O. |
| Wait for event | Event type, correlation key, wait occurrence, deadline and separate success/expiry actions. Validate and bind the matched payload. |
| Sleep / sleep until | Relative duration converted once to a persisted deadline, or an absolute UTC deadline. No worker held during suspension. |
| Signal | Acknowledge durable receipt, not workflow completion. Authenticate origin outside the kernel; never trust an actor supplied in the event body. |
| Update | Authorized command with an operation ID and committed outcome. No implicit conversion to an asynchronous signal. |
| Query | Read committed state without appending history, waking work or changing a revision. |
| Task queue | Native routing by handler and queue; separate worker tasks from human task projections. |

Bind only validated workflow inputs, prior successful outputs and accepted event payloads by explicit references. No embedded executable expressions. Reject missing or incompatible bindings before side effects. Keep large artifacts outside history; bind immutable references with integrity metadata. Record successful results once and reuse them after resumption.

## Identity and compatibility

- `workflow_id` names a logical process; `run_id` identifies one execution. Namespace both by consumer scope. Pin engine, definition ID, version, canonical snapshot, definition hash and handler registry version at start.
- Match existing TypeScript canonicalization (recursive UTF-16 key ordering, array order, JSON number rendering and rejection of invalid values). Verify the snapshot against its hash. A definition hash alone does not pin implementation code. Retain immutable handler versions for every active run, route old work to compatible workers and block promotion or dispatch if a required version is missing. Never silently substitute the newest version.
- `activity_id` distinguishes step occurrences, including loops and stage reentry. Retries reuse it as the external idempotency key. Each attempt has a new attempt number and lease token. Derive managed step names from stable logical occurrences, not wall time or retry count.
- Scope `operation_id` and `event_id` by run and namespace. Store a canonical request fingerprint and original result. Authenticate before lookup. For a committed retry, check the operation record before comparing revisions; identical input returns the recorded outcome, changed input conflicts. Rejected stale commands never advance state. Concurrent duplicates converge on the winner.
- `revision` protects state even when a run returns to its original stage. History has a monotonically increasing per-run sequence; distinguish event receipt from application.

## Durable execution and races

The pure kernel consumes a snapshot, state, command and explicit facts. A native transaction commits expected-revision comparison, state, ordered history, operation result, projections, consumed work and new tasks/timers together. Failure leaves no partial changes. Workers run after commit. PostgreSQL and SQLite may differ in locking, migrations and SQL, not visible outcomes. Bound contention retries; distinguish contention from stale revision and lost lease.

Workers claim expiring leases. Completion must match the current unexpired claim and live run. Reject stale, duplicate or superseded outcomes without advancing twice. Retry only classified transient failures using a bounded attempt count (including the first attempt), delay, backoff and cap. A crash after an external effect but before commit may repeat that effect. Require downstream idempotency or explicit reconciliation for uncertain submissions; do not promise exactly-once I/O.

Correlate signals to a specific wait occurrence. Buffer valid early signals for that occurrence; never let a duplicate satisfy a later wait. An accepted matching event before the deadline wins even if a worker processes it later. At the deadline or later expiry wins. Use the engine's durable ordering and time authority, not caller timestamps. Resolve event versus timer once, invalidate the loser, and record late arrivals without reopening a terminal run. If a hosted adapter cannot enforce a requested ordering guarantee, reject that capability rather than claiming parity.

## Lifecycle and failure boundaries

Expose running, waiting, cancelling, completed, failed, cancelled and terminated outcomes where supported. Waiting records the reason and deadline. Cooperative cancellation stops scheduling ordinary work, invalidates waits, requests cancellation of active work and settles or reconciles outstanding effects before closing. Termination fences outstanding claims immediately and never implies an external effect was reversed. Terminal runs reject new work; identical committed requests remain replayable. Pause/resume and mapped cancellation are not assumed portable.

| Classification | Boundary |
| --- | --- |
| `WAIT_EXPIRED` | Only expiry of the current event wait. May follow a declared business branch. |
| `ACTIVITY_TIMEOUT` | A particular attempt exceeded its limit; apply its retry policy. |
| `ACTIVITY_FAILED` | Handler failure with a recorded retryability decision. |
| `RETRY_EXHAUSTED` | Last permitted retryable attempt failed; retain the cause. |
| `WORKFLOW_CANCELLED` | Cooperative cancellation completed. |
| `WORKFLOW_TERMINATED` | Forced stop; report unresolved effects separately. |

Catch the wait provider's typed expiry only around the wait itself. Never classify delivery, sleep or publication failures by matching the text “timeout”. The reference emulator returned `expired` after an approval followed by an injected timeout. Preserve that case as a regression test, not as expected behavior.

## Engine capabilities and operations

The portable target for new configurations is durable activities, retries, successful output reuse, named events, waits, timers, basic status and terminal output. Cloudflare maps these to `WorkflowEntrypoint`, `step.do`, `sendEvent`, `step.waitForEvent`, `step.sleep`, `step.sleepUntil` and `instance.status()`. Use one interpreter, not generated Workers per definition. Optional projections are read models only. See [Workers API](https://developers.cloudflare.com/workflows/build/workers-api/) and [events](https://developers.cloudflare.com/workflows/build/events-and-parameters/).

Native additionally requires queries over state/history, synchronous updates, explicit worker queues, lease fencing and lifecycle controls above. For managed engines declare capabilities independently; external queues, rich queries, synchronous updates, cancellation, strict deadline ordering and history access require evidence. Preserve current Temporal behavior; do not assume an upstream feature is implemented by the adapter. Unsupported requirements fail before run creation with the missing capability named.

Expose run and definition identity, current status, last transition, wait reason, attempt count, error class, next retry and terminal output wherever supported. Redact secrets and payloads from logs. Publish backend limits for input, event, checkpoint and result sizes, plus deduplication and terminal retention windows. Enforce the selected profile before acceptance, never truncate, and keep snapshots, pending work and replay keys while required by live runs or the documented retry window. Test expiry and pruning without losing recovery data. Version these limits with the capability profile; phase 1 must freeze concrete values before portability claims.
