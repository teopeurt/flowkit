# Elixir Executor Closeout

**Status:** Draft for approval
**Date:** 2026-12-23
**Scope:** Close the gaps a consumer review found in the Elixir executor (E1–E10 complete). Repo hygiene, a durable bridge between the full FlowDefinition interpreter and the runtime/branch engine, cross-engine branch protocol parity, and oracle coverage.

## Goal

Make the Elixir executor releasable and end-to-end durable for full FlowDefinitions: a consumer can start a full-profile run, have it persisted and executed by the durable runtime, fan out orchestration phases as durable branches, and resume after a crash — with parity evidence generated from the TS kernel through the durable path, not only a scripted harness.

## Ownership boundary (unchanged)

- FlowKit language: schema, validation, canonicalization, hashes, transitions, binding semantics.
- This executor: claims, leases, queues, pools, recovery, branches, joins, supervision, host lifecycle.
- Consumer: activity handlers, providers/models, credentials, notification delivery, projections.

## Global constraints

- No feature claim without a demonstrated behavioral gate; emulators never establish hosted behavior.
- Preserve legacy v1 wire shapes and existing pins; mixed fleets stay on legacy v1 until native-v2 branch protocols are mutually supported.
- Each task: RED before implementation with hashes, GREEN without weakened assertions, independent read-only review, parent rerun before advancing.
- No staging, commits, pushes, publishing, hosted calls or deployments during this plan.
- Existing apps keep passing: flowkit_lang 18, flowkit_store 35, flowkit_exec 75 (+2 interop).

## Decisions

- **D1. Repo hygiene first.** Ignore `apps/*/_build/`, `apps/*/deps/`, `erl_crash.dump`; delete crash dumps; add Hex `package/0` metadata with `files` allowlist. No release is claimed, only commit/release readiness.
- **D2. Durable bridge shape.** Persist the full-FlowDefinition interpreter state inside the run snapshot (pinned definition + entry epoch + stage/status/tracks + pending intents) and make the durable runtime the driver: each pump advances the interpreter, emits notification intents as history records (never delivered), and maps orchestration phases onto the durable branch engine (plan → branch tasks → synthesis) instead of `:wait_planned`/`:tick_orchestrations` script steps.
- **D3. Parity through the durable path.** Extend the parity generator to run the same scenarios through the durable runtime on PostgreSQL, comparing ordered observable outcomes with the TS oracle exactly as the scripted harness does. Scripted interpreter tests stay as fast unit-level coverage.
- **D4. Cross-engine branch protocol.** Native-v2 branches are Elixir-only today (Rust rejects branch execution). Either implement the same branch protocol in Rust or explicitly gate mixed fleets to legacy v1 and document it in both repos. Proof requires executing a branch plan across engines, not reading code.
- **D5. Oracle coverage.** Add scenarios for signal origin, `priorResult` replay, Continue-As-New, orchestration fail-fast/task failure, and SLA firing with an injectable clock (no real 72h wait).
- **D6. Service boundary (approved 2026-12-23; gRPC-only per user 2026-12-23).** Expose the executor through an explicit service contract (start, signal, poll/tick, cancel, status, event stream) implemented over gRPC on a Unix socket for co-located Node/BEAM integration. erlnode is not pursued: the gRPC contract covers commands, queries, streaming and cancellation, and the BEAM distribution protocol stays unexposed. Revisit erlnode only if a concrete need for raw process monitoring emerges that gRPC streaming cannot satisfy.

## Workstreams

| # | Workstream | Gate |
|---|---|---|
| E11 | Repo hygiene and packaging readiness | `git status -uall` shows only source; `mix hex.build` produces a package with expected files (not published) |
| E12 | Durable interpreter state | Crash/restart between stages resumes exactly once; stale epoch timers cannot advance |
| E13 | Orchestration-to-branch bridge | More branches than slots, reversed finish order, crash before synthesis, duplicate results — through the durable path |
| E14 | Parity through the durable runtime | Durable-path ordered outcomes equal the TS oracle for every fixture |
| E15 | Cross-engine branch protocol | A branch plan executes across Rust and Elixir, or mixed fleets are gated to legacy with executed proof |
| E16 | Oracle coverage expansion | New scenarios pass; each documented gap from E9 is either closed or explicitly retained |
| E17 | Data/control pool split and TLS policy in the Elixir store | Renewal progresses under data-pool saturation; TLS success/refusal/CA/hostname negatives |
| E18 | Service contract and gRPC over Unix socket | A Node client starts, signals, streams and cancels a durable run through the socket; restart re-reads state from PostgreSQL |
| E19 | erlnode integration spike | **Dropped 2026-12-23** (gRPC chosen). Not executed; rationale in D6 |

## Review focus

- No hidden state outside the persisted snapshot; replay after reload produces identical outcomes.
- Branch bridge must not double-dispatch or replay completed branches; join exactly once.
- Parity fixtures must be generated: never hand-edited expectations.
- Every "gated" claim needs an executed test, not a comment.

## Open questions

1. Should E15 implement branch protocol in Rust, or gate mixed fleets? (Recommendation: gate first, implement later.)
2. Should the durable bridge reuse the existing `Branch` API, or extend the pump itself? (Recommendation: reuse `Branch`.)
3. Do you want Hex packaging metadata now, or only when committing for real?

Resolved 2026-12-23: the gRPC service boundary is the product path (E18). erlnode (E19) was dropped after the user chose gRPC-only.

## Approval gate

Execution starts only after explicit approval of this plan.
