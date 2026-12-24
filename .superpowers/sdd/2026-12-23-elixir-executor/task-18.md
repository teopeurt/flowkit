# Task E18 receipt — service contract and gRPC over Unix socket

- Worktree /home/appadmin/workspace/flowkit-elixir-plan (detached, pre-existing task-1..17 state untouched; no staging/commits). Toolchain Elixir 1.18.3 / OTP 27, `LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8` on every mix command; node 26.8.1 via mise. One disposable loopback PG16 container (`flowkit-e18-pg`, docker `--rm -d`, trust auth, tmpfs data, started under a `timeout 7200` wrapper): 127.0.0.1:32867, container id `63d7610031c550ce110995be100613a5a076d9676892ba4ccc6dffe13fc33920`.

## Dependency decision (recorded BEFORE coding, per plan Task 8)

- **A maintained BEAM gRPC server exists — no deviation to length-prefixed frames was needed.** hex.pm check (2026-12-23): `grpc_server` 1.1.0 (released 2026-11-13, Apache-2.0, ~82k downloads) is the elixir-grpc server package; its cowboy adapter documents and tests Unix domain sockets natively (`:ip => {:local, path}`; `cowboy_unix_socket_test.exs` in the repo). Pinned `{:grpc_server, "1.1.0"}` plus `{:grpc, "1.1.0"}` (the elixir-grpc client package, needed only so the protoc-generated `Stub` module compiles; shares `grpc_core`; its HTTP client transports gun/mint/castore are optional and NOT fetched). Both fetched through the normal `mix deps.get` (cowboy ~2.14, cowlib, flow, grpc_core, protobuf ~0.17, ranch).
- **Codegen provisioning (documented, non-hex):** protoc is not installed system-wide; `protoc 37.1` was fetched from the official protocolbuffers/protobuf GitHub release (`protoc-37.1-linux-x86_64.zip`, bin only) into a scratch dir, and `protoc-gen-elixir` (protobuf 0.17.1) installed via `mix escript.install hex protobuf`. Generation: `protoc --proto_path=proto --elixir_out=plugins=grpc:<app>/lib/flowkit_exec/service/pb proto/flowkit_executor.proto` — no option exists to skip stub generation, hence the `grpc` pin instead of hand-trimming generated code.
- The BEAM distribution protocol stays unexposed (spec D6); erlnode remains dropped (E19).

## Changed files (GREEN hashes)

| File | sha256 | Change |
|---|---|---|
| `proto/flowkit_executor.proto` | `57443ef2…` | the service contract: StartRun, Signal, Poll, Tick, Cancel, Status, server-streaming StreamEvents (history/revision/terminal events, since-sequence cursor, event/time bounds) |
| `apps/flowkit_exec/lib/flowkit_exec/service.ex` | `4ca8936d…` | `FlowkitExec.Service`: validated explicit child spec, GenServer owning the socket lifecycle (stale-socket reclaim, `0o600` chmod, removal on stop), starts `GRPC.Server.Supervisor` under itself with `adapter_opts: [ip: {:local, path}]` |
| `apps/flowkit_exec/lib/flowkit_exec/service/grpc_server.ex` | `508e190e…` | builds the per-instance gRPC server module (one module per service so each instance's runtime/bounds live under its own `:persistent_term` key); handlers are pass-throughs |
| `apps/flowkit_exec/lib/flowkit_exec/service/handler.ex` | `f4450ef4…` | the bounded contract handlers: every call is a thin delegation to `Runtime.start/poll_and_execute_in`, `Engine.signal/tick`, `Cancellation.cancel`, store reads (`Status` = read_run + kernelState projection); `stream/8` re-reads the run from PostgreSQL each step; typed `FlowkitStore.Error` → gRPC status mapping |
| `apps/flowkit_exec/lib/flowkit_exec/service/pb/flowkit_executor/flowkit_executor.pb.ex` | `7cec5608…` | protoc-generated messages + `GRPC.Service`/`Stub` (package `flowkit_executor`, service `Executor` → `/flowkit_executor.Executor/<Rpc>`) |
| `apps/flowkit_exec/mix.exs` | `1085957f…` | pins `grpc_server 1.1.0` + `grpc 1.1.0`; `extra_applications: [:logger, :grpc_server]` |
| `apps/flowkit_exec/mix.lock` | `e420ceb6…` | was `354e5f42…` (E17); now includes grpc_server/grpc/grpc_core/cowboy/cowlib/flow/protobuf/ranch |
| `apps/flowkit_exec/test/service_test.exs` | `e21a58cf…` | the E18 regression suite (7 tests) |
| `apps/flowkit_exec/test/demo/service_demo.exs` | `efa5d702…` | long-lived service runner for the scripted Node round-trip (explicit store connect + runtime + Service child spec, parks forever; the shell driver kills/restarts the BEAM) |
| `clients/node/demo.mjs` | `f2e90b3f…` | the scripted Node round-trip in three phases |
| `clients/node/lib/wire.mjs` | `3f1dca79…` | dependency-free gRPC over HTTP/2 (h2c prior knowledge, custom Unix-socket connection factory), length-prefixed protobuf framing, minimal varint/len-delim codec, trailers + trailers-only handling |
| `clients/node/lib/messages.mjs` | `f764f3f7…` | field-number/type specs mirroring the contract |
| `clients/node/README.md` | `31d956dd…` | client layout/usage |

Baseline hashes recorded before any edit: mix.exs `8a356ad1…`, mix.lock `354e5f42…`, runtime.ex `119e54c5…`, engine.ex `ac9a6628…` (both untouched), portable-approval.json `cdc57db8…` (untouched).

## RED (recorded before any implementation edit)

- **RED-1 (service boundary missing)** — `cd apps/flowkit_exec && FLOWKIT_TEST_POSTGRES_URL=…:32867/postgres mix test test/service_test.exs --warnings-as-errors` → **7 tests, 7 failures**: `** (ArgumentError) The module FlowkitExec.Service was given as a child to a supervisor but it does not exist` (5) and `** (UndefinedFunctionError) function FlowkitExec.Service.child_spec/1 is undefined (module FlowkitExec.Service is not available)` (2). RED-state hash: service_test.exs `296a4a16…`.
- **RED-2 (Node client cannot connect)** — `node clients/node/demo.mjs phase1` (hashes demo.mjs `cb19cc31…`, wire.mjs `f49dd0e4…`, messages.mjs `f764f3f7…`): first run failed inside the client itself with `TypeError [ERR_INVALID_ARG_TYPE]: The "headers" argument must be an instance of Array or Object` (an `http2.request(path, headers)` misuse — fixed in `wire.mjs`, next hash `d553f3c3…`), then with the client correct it failed at the boundary as intended: `connect ENOENT` on `address: '/tmp/flowkit-executor-demo.sock'` — no service exists, no socket to connect to.
- RED-2's self-revealed client bugs were fixed while still in RED (before any Elixir service code existed); the recorded failure against the boundary is the ENOENT.

## Implementation notes

- **No new execution semantics**: the handler layer maps one RPC → one existing call (`StartRun`→`Runtime.start`, `Poll`→`Runtime.poll_and_execute_in`, `Signal`→`Engine.signal`, `Tick`→`Engine.tick`, `Cancel`→`Cancellation.cancel`, `Status`→`FlowkitStore.read_run`). StreamEvents is transport-only: it re-reads `read_run` each step (PostgreSQL is the only source of run state), emits persisted history entries (`kind: "history"` with the entry JSON), revision snapshots (`kind: "revision"` with the run JSON), and ends with `kind: "terminal"` + run JSON on a terminal status or with a final revision snapshot at a park (`Waiting` runs end the stream there). Bounded by design: `max_events` caps events (the stream stops with `:bounded`), `timeout_ms` caps wall time (`:deadline`), both clamped to the service configuration; unary handlers are single store/runtime round-trips.
- **Explicit supervision**: `Service.child_spec/1` validates and starts nothing (`GenServer.whereis` nil before start, socket file absent); the host starts it under its own supervisor with `socket_path` + `runtime` (required; validated with the two ArgumentError messages the regression asserts). The GenServer starts the `GRPC.Server.Supervisor` child, waits for the socket to materialize (10s bound), `chmod 0600`s it, and removes it on stop; a stale socket file from an unclean stop is reclaimed at start.
- **Per-instance config**: each service start builds its own server module (`FlowkitExec.Service.GrpcServer.build/0`) and registers `{runtime, stream_poll_ms, stream_timeout_ms, stream_max_events}` under `:persistent_term` keyed by that module (the `GRPC.Server.Stream` carries `:server`), so several services with different runtimes can coexist on one BEAM.
- **JSON carrier fields**: definition/input/payload/run snapshot/history travel as canonical-JSON strings (`FlowkitLang.Canonical.encode`) so consumers read pin/stage/wait/timer/history/terminal_output without per-field wire types; kernel projection rides along as `kernel_state_json`.
- Node client is deliberately dependency-free: Node's HTTP/2 client does h2c prior-knowledge gRPC over a custom Unix-socket connection factory (`http2.connect("http://flowkit-executor.local", {createConnection: () => net.connect({path})})`); gRPC trailers (and cowboy's trailers-only error responses carrying `grpc-status` in the response headers) are both handled; two client-side bugs found by RED/first GREEN run are fixed and listed in RED-2 above plus: response messages were initially decoded with the request spec (fixed by separate request/response specs) and unary resolution waited for end+trailers (Node may deliver `end` before `trailers`).

## GREEN

- **ExUnit regression**: `mix test test/service_test.exs` → **7 tests, 0 failures** (explicit-supervision/socket-lifecycle, 0600 permissions + stale-socket reclaim, config validation, full approval run through the handler contract with exactly one publication and the published intent, cancel → terminal Cancelled stream end, max_events=1 bound, restart independence: fresh service + fresh store handle re-reads status from PostgreSQL, streams the persisted state from cursor 0, and completes the run signal→tick→poll after the restart).
- **Scripted Node round-trip across a real BEAM restart** (recorded transcript; the shell killed `mix run test/demo/service_demo.exs` mid-run after phase 1 and started a fresh BEAM for phase 2):

```
[2026-12-23T15:59:57.748Z]    started approval-service: status=Running stage=prepare
[2026-12-23T15:59:57.773Z]    after poll: status=Waiting stage=prepare wait=approval.received
[2026-12-23T15:59:57.773Z]    ok: run parked on the approval wait
[2026-12-23T15:59:57.781Z]    event kind=revision seq=undefined
[2026-12-23T15:59:57.781Z]    ok: stream produced a run for approval-service
[2026-12-23T15:59:57.781Z]    ok: stream end condition met (final status=Waiting)
[2026-12-23T15:59:57.798Z]    after signal: status=Running stage=sleep
[2026-12-23T15:59:57.798Z]    ok: signal accepted
[2026-12-23T15:59:57.802Z]    after signal park: status=Waiting timer=sleep:cooldown
[2026-12-23T15:59:57.802Z]    ok: run parked on the cooldown timer
[2026-12-23T15:59:57.802Z] phase1 done
# ---- BEAM SIGKILLed mid-run; fresh `mix run test/demo/service_demo.exs` ----
[2026-12-23T16:01:03.610Z]    status re-read: status=Waiting stage=sleep revision=5
[2026-12-23T16:01:03.611Z]    ok: state re-read from PostgreSQL after the service restart
[2026-12-23T16:01:03.647Z]    after tick: status=Running stage=publish
[2026-12-23T16:01:03.647Z]    ok: due timer advanced the run to the publish stage
[2026-12-23T16:01:03.678Z]    after poll: status=Completed output={"published":{"prepared":"purchase-42"}}
[2026-12-23T16:01:03.684Z]    event kind=terminal seq=undefined
[2026-12-23T16:01:03.685Z]    ok: stream produced a run for approval-service
[2026-12-23T16:01:03.685Z]    ok: stream end condition met (final status=Completed)
[2026-12-23T16:01:03.685Z]    ok: published intent present in the terminal output
[2026-12-23T16:01:03.685Z] phase2 done
[2026-12-23T16:01:03.769Z]    started approval-service-cancel: status=Running stage=prepare
[2026-12-23T16:01:03.769Z]    ok: second run started Running
[2026-12-23T16:01:03.780Z]    after cancel: status=Cancelled
[2026-12-23T16:01:03.780Z]    ok: run cancelled
[2026-12-23T16:01:03.782Z]    event kind=terminal seq=undefined
[2026-12-23T16:01:03.782Z]    ok: stream produced a run for approval-service-cancel
[2026-12-23T16:01:03.782Z]    ok: stream end condition met (final status=Cancelled)
[2026-12-23T16:01:03.783Z]    ok: cancelled run has no terminal output
[2026-12-23T16:01:03.783Z] phase3 done
```

  (seq is 0 for revision/terminal events — the proto3 default, not serialized; history events carry the entry sequence.)
- **Full suites** on the disposable endpoint: flowkit_lang **18 tests, 0 failures**; flowkit_store **47 tests, 0 failures**; flowkit_exec **104 tests, 0 failures** (97 baseline + 7 new E18).
- `mix format --check-formatted` clean in all three apps. `mix credo` (flowkit_exec): only the pre-existing E12/E14 finding (`durable_parity_test.exs:328`), none of the E18 files flagged.
- Socket permissions verified on disk: `srw-------` (0600), owner appadmin.

## Review minor fixes (2026-12-23, second review round)

Three review minors on the service boundary were fixed with RED → GREEN evidence. Files touched: `service.ex`, `service/handler.ex`, `test/service_test.exs`, `clients/node/demo.mjs` (cursor), receipt. No git mutations. Disposable loopback PG16 `flowkit-e18b-pg` (127.0.0.1:32869, container `ccbfda15f4a1…`, under `timeout 7200`) — stopped and removed at the end via `pg_ctl fast stop`.

- **RED hashes (before any fix)**: service_test.exs `b342031e…` (11 tests: 3 failures), service.ex `4ca8936d…`, handler.ex `f4450ef4…`, demo.mjs `f2e90b3f…`.

### Minor 1 — restrictive permissions from the start (no permissive bind→chmod window)

- **RED**: the window test (two observers racing the bind: a 1ms BEAM poller and an external `/bin/sh` busy-loop `stat`) **passed against the old code** — the old chmod window was microseconds (the chmod ran in the same scheduler slice right after the bind) and neither observer caught it; recorded as an honest observation, not a fabricated failure. The dangerous part of the old lifecycle was captured by Minor 2's RED instead (it deleted a live socket).
- **Fix**: `:file.umask/1` does not exist on OTP 27 (no BEAM umask API), so the deterministic approach is bind-elsewhere-rename: the listener binds inside a **private staging directory** (`<dirname-of-socket>/.f18-<phash2(final path)>`, created `0700`, short name so the staging socket fits `sun_path`'s ~108 bytes), the socket is `chmod 0600`d there, and then **renamed** to the configured path — the configured path therefore never exists with any other mode. Staging socket/dir are removed on stop (`File.rmdir` only succeeds while no sibling service still stages there); a leftover staging socket from a start that crashed between bind and rename is reclaimed by naming convention; the final path is re-probed immediately before the rename (shrinks the check-then-bind window to the rename call).
- **GREEN**: both observers see **0600 as the first observed mode on the configured path** (deterministic — the file cannot appear at any other mode); test `the socket binds with restrictive permissions — no permissive window after bind`.

### Minor 2 — stale-socket reclaim must not delete a live socket

- **RED**: test `a live socket at the configured path refuses to start and is left intact` → `Expected exception FlowkitExec.Service.SocketInUse but nothing was raised` — the old init blindly `File.rm`'d the path, deleting a **live** listener's socket file and starting over it. Probe facts (verified empirically on this OTP): `gen_tcp.connect({local, path}, …)` returns `{:ok, port}` for a live listener, `{:error, :econnrefused}` for a dead socket/regular file, `{:error, :enoent}` when absent; note `File.Stat.type` of a socket file is `:other` (not `:socket`), and the connect address form `{local, path}` is required (plain string + `[:local]` opts raises `FunctionClauseError` in `local_tcp.getaddrs`).
- **Fix**: `claim_socket_path!/1` in `start_link/1`: `:enoent` → free; `:econnrefused` → stale → `File.rm!` then bind; connect success → **`raise FlowkitExec.Service.SocketInUse`** (typed exception, new in service.ex) and the live socket is left intact; other connect errors → `ArgumentError` (never deletes). The stale reclaim covers both a dead socket and a regular file (test `stale socket files are reclaimed: a dead socket and a regular file`); the live test additionally asserts the listener still accepts after the refused start.
- **GREEN**: both tests pass.

### Minor 3 — event stream correctness (`emit_history` cursor/revision + typed store errors)

- **RED-1 (revision snapshot suppressed)**: test `history emission never suppresses the revision snapshot of that revision` (run parked Running with `ACTIVITY_FAILED` history via a first-attempt-fails handler) → the stream emitted only history events; the failure also exposed a second defect: history entries were filtered `sequence > since` so **sequence 0 was never emitted** although the contract says cursor 0 streams from the beginning.
- **RED-2 (store error not translated)**: test `a mid-stream store error raises the typed RPC error, like every other path` → `Expected exception GRPC.RPCError but nothing was raised` (the stream loop's `with` returned the raw `{:error, %FlowkitStore.Error{}}` tuple).
- **Fix**: `emit_history` filters `sequence >= last_seq` (cursor = count already seen), advances `last_seq` past the emitted entry, and **no longer touches `last_revision`** — the step that follows always emits the revision snapshot for the revision whose history was just emitted; a mid-stream `read_run` failure now goes through the same `raise_rpc/1` translation as the unary paths (typed `GRPC.RPCError`, `GRPC.Status.not_found()` for a missing run); `clients/node/demo.mjs` passes the exact `historyCount` cursor.
- **GREEN**: both focused tests pass (the snapshot's revision equals the run's current revision; the store-error test asserts `GRPC.RPCError` with status 5 and zero events).

### Focused recheck (GREEN)

- `mix test test/service_test.exs` → **11 tests, 0 failures** (service.ex `4bce5eb4…`, handler.ex `e9f9ddcc…`, service_test.exs `f80102d2…`).
- Full flowkit_exec suite with `--warnings-as-errors` at two seeds (100 and 987654): **108 tests, 0 failures** both (97 baseline + 11 service). flowkit_lang 18/0, flowkit_store 47/0 on the same endpoint (unchanged suites).
- `mix format --check-formatted` clean.
- Node round-trip rerun against a fresh `flowkit_service_demo` schema: all three phases pass across the mid-run BEAM restart, now with the corrected cursor (phase 2/3 streams replay the persisted history events and end at the terminal snapshot); demo.mjs GREEN hash `e0a6f77f…`.
- Cleanup: service BEAM killed, demo schema dropped, `flowkit-e18b-pg` stopped and removed. Other `flowkit-*` containers on the host belong to different tasks and were not touched.

## Cleanup

- Demo state dropped: `mix run -e` `FlowkitStore.drop_schema("flowkit_service_demo")`; both service BEAMs killed; scratch socket removed. Disposable PG16 container stopped and removed via `docker exec flowkit-e18-pg su postgres -c "pg_ctl -D /var/lib/postgresql/data -m fast stop"` (exit → `--rm` removes; container id `63d7610031c550ce…` recorded at start). Codegen scratch (protoc zip/dist) lives under /tmp outside the worktree. No git staging/commits; Rust reference worktree untouched.

## Gaps / retained scope notes

- The service is a gRPC-only boundary by decision D6; the BEAM distribution protocol stays unexposed, and there is no BEAM-side gRPC *client* in the repo (the `grpc` pin exists so the generated `Stub` compiles; the demo client is Node, per the plan).
- `Runtime.start`/`Signal` responses are the pre-pump run snapshot (the pump's park is a second commit); consumers read the park through `Status` or the event stream — mirrored in both the ExUnit tests and the Node demo, and unchanged runtime behavior (these are the existing APIs' own return shapes).
- StreamEvents polls the store at `stream_poll_ms` granularity; it is a read-only watch loop, not a push channel (no store-level LISTEN/NOTIFY exists to hook).
- `apps/flowkit_exec/test/demo/service_demo.exs` is an added demo file next to the existing `approval_demo.exs` (the plan's file list did not name it; the scripted round-trip needs a long-lived BEAM runner).
- Regenerating `service/pb/**` requires protoc 37.x + protoc-gen-elixir 0.17.1 (see provisioning above); the checked-in generated file is the source of truth for CI (no codegen step in mix).
