# flowkit-executor Node client

A dependency-free Node gRPC client for the `FlowkitExecutor.Executor` service
(`proto/flowkit_executor.proto`, served on a Unix domain socket by
`FlowkitExec.Service`).

## Layout

- `lib/wire.mjs` — gRPC over HTTP/2 (h2c prior knowledge) with a custom
  Unix-socket connection factory, plus the length-prefixed protobuf framing
  and a minimal varint/length-delimited codec. No npm dependencies.
- `lib/messages.mjs` — field-number/type specs for the contract messages
  (they must match `proto/flowkit_executor.proto` exactly).
- `demo.mjs` — the scripted round-trip used by the E18 receipt, driven in
  phases so the Elixir service can be restarted mid-run:
  - `phase1` start the portable approval run, stream events until the
    approval wait opens, signal the approval.
  - `phase2` re-read status from the restarted service (state comes back
    from PostgreSQL, not memory), tick the due timer, poll the publish
    activity, stream to completion, assert the published intent.
  - `phase3` start a second run, cancel it, stream its terminal `Cancelled`
    stream end.

## Usage

```sh
# 1. start the service (see apps/flowkit_exec/test/demo/service_demo.exs)
cd apps/flowkit_exec
FLOWKIT_TEST_POSTGRES_URL=postgresql://postgres@127.0.0.1:<port>/postgres \
  mix run test/demo/service_demo.exs &

# 2. run the phases (restart the service between phase1 and phase2)
cd ../..
FLOWKIT_SERVICE_SOCKET=/tmp/flowkit-executor-demo.sock \
  node clients/node/demo.mjs phase1
```

Env: `FLOWKIT_SERVICE_SOCKET` (default `/tmp/flowkit-executor-demo.sock`),
`FLOWKIT_DEMO_FIXTURE` (default the shared conformance fixture). The service
socket is created with owner-only permissions (`0600`).
