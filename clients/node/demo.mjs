#!/usr/bin/env node
// Scripted Node round-trip against the FlowkitExecutor gRPC service on a Unix
// socket. Run with `node clients/node/demo.mjs <phase>`; phases are driven
// externally so the Elixir service can be restarted between phase 1 and 2:
//
//   phase1  start the portable approval run, stream events until the approval
//           wait opens, signal the approval (run parks on the cooldown timer)
//   phase2  re-read status (state comes back from PostgreSQL, not memory),
//           tick the due timer, poll the publish activity, stream to
//           completion and assert the published intent
//   phase3  start a second run, cancel it, stream its terminal Cancelled end
//
// Env: FLOWKIT_SERVICE_SOCKET (default /tmp/flowkit-executor-demo.sock),
// FLOWKIT_DEMO_FIXTURE (default <repo>/test/conformance/fixtures/portable-approval.json).

import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import * as wire from "./lib/wire.mjs";
import * as m from "./lib/messages.mjs";

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const socketPath = process.env.FLOWKIT_SERVICE_SOCKET ?? "/tmp/flowkit-executor-demo.sock";
const fixturePath =
  process.env.FLOWKIT_DEMO_FIXTURE ?? path.join(repoRoot, "test/conformance/fixtures/portable-approval.json");

const namespace = "demo";
const queue = "default";
const worker = "node-service-worker";
const definition = readFileSync(fixturePath, "utf8");

const run = (json) => (json ? JSON.parse(json) : null);
const log = (...parts) => console.log(`[${new Date().toISOString()}]`, ...parts);

function assert(condition, message) {
  if (!condition) throw new Error(`DEMO FAILED: ${message}`);
  log("   ok:", message);
}

async function connect() {
  const client = wire.connect(socketPath);
  // A unary probe (the lightest call) proves the transport is up before the
  // scripted steps start. A missing run answers NOT_FOUND — also proof the
  // service is alive.
  try {
    await wire.unaryCall(client, m.method("Status"), m.StatusRequest, { namespace, runId: "probe" }, m.StatusResponse, { timeoutMs: 15_000 });
  } catch (error) {
    if (!/status 5/.test(String(error))) throw error;
  }

  return client;
}

async function startRun(client, runId, input) {
  const { message } = await wire.unaryCall(
    client,
    m.method("StartRun"),
    m.StartRunRequest,
    { namespace, runId, definitionJson: definition, inputJson: JSON.stringify(input) },
    m.StartRunResponse,
  );

  const started = run(message.runJson);
  log(`   started ${runId}: status=${started?.status} stage=${started?.stage}`);
  return started;
}

// Streams revision/history events until `until` accepts the run; returns the
// last run seen. `since` resumes after a restart with a history cursor.
async function streamUntil(client, runId, until, since = 0n) {
  let lastRun = null;

  await wire.streamCall(
    client,
    m.method("StreamEvents"),
    m.StreamEventsRequest,
    { namespace, runId, sinceSequence: since, timeoutMs: 120_000, maxEvents: 10_000 },
    (event) => {
      if (event.kind === "revision" && event.runJson) lastRun = run(event.runJson);
      if (event.kind === "terminal" && event.runJson) lastRun = run(event.runJson);
      log(`   event kind=${event.kind} seq=${event.sequence}`);
    },
    m.RunEvent,
  );

  assert(lastRun !== null, `stream produced a run for ${runId}`);
  assert(until(lastRun), `stream end condition met (final status=${lastRun?.status})`);
  return lastRun;
}

async function phase1() {
  const client = await connect();

  try {
    const started = await startRun(client, "approval-service", { request: "purchase-42" });

    const { message: polled } = await wire.unaryCall(
      client,
      m.method("Poll"),
      m.PollRequest,
      { namespace, queue, worker },
      m.PollResponse,
    );

    const parked = run(polled.runJson);
    log(`   after poll: status=${parked.status} stage=${parked.stage} wait=${parked.wait?.event_type}`);
    assert(parked.wait?.event_type === "approval.received", "run parked on the approval wait");

    // Stream events until the wait: the revision events carry the run.
    await streamUntil(client, "approval-service", (r) => r.wait !== null && r.wait.event_type === "approval.received");

    const { message: signalled } = await wire.unaryCall(
      client,
      m.method("Signal"),
      m.SignalRequest,
      {
        namespace,
        runId: "approval-service",
        eventId: "approval-node-1",
        occurrenceId: parked.wait.occurrence_id,
        eventType: parked.wait.event_type,
        correlation: parked.wait.correlation,
        payloadJson: JSON.stringify({ approved: true }),
      },
      m.SignalResponse,
    );

    const afterSignal = run(signalled.runJson);
    log(`   after signal: status=${afterSignal.status} stage=${afterSignal.stage}`);
    // The signal response is pre-pump; the pump parks the run on the timer.
    assert(afterSignal.status === "Running", "signal accepted");

    const { message: parkedStatus } = await wire.unaryCall(
      client,
      m.method("Status"),
      m.StatusRequest,
      { namespace, runId: "approval-service" },
      m.StatusResponse,
    );

    const parkedAfterSignal = run(parkedStatus.runJson);
    log(`   after signal park: status=${parkedAfterSignal.status} timer=${parkedAfterSignal.timer?.occurrence_id}`);
    assert(
      parkedAfterSignal.status === "Waiting" && parkedAfterSignal.timer?.occurrence_id === "sleep:cooldown",
      "run parked on the cooldown timer",
    );
    log("phase1 done");
  } finally {
    wire.close(client);
  }
}

async function phase2() {
  const client = await connect();

  try {
    // Restart independence: this process never saw the run before; state must
    // come back from PostgreSQL.
    const { message: status } = await wire.unaryCall(
      client,
      m.method("Status"),
      m.StatusRequest,
      { namespace, runId: "approval-service" },
      m.StatusResponse,
    );

    const resumed = run(status.runJson);
    log(`   status re-read: status=${resumed.status} stage=${resumed.stage} revision=${resumed.revision}`);
    assert(resumed.status === "Waiting" && resumed.timer?.occurrence_id === "sleep:cooldown", "state re-read from PostgreSQL after the service restart");

    const historyCount = resumed.history?.length ?? 0;
    const { message: ticked } = await wire.unaryCall(client, m.method("Tick"), m.TickRequest, { namespace, runId: "approval-service" }, m.TickResponse);

    const afterTick = run(ticked.runJson);
    log(`   after tick: status=${afterTick.status} stage=${afterTick.stage}`);
    assert(afterTick.stage === "publish", "due timer advanced the run to the publish stage");

    const { message: polled } = await wire.unaryCall(client, m.method("Poll"), m.PollRequest, { namespace, queue, worker }, m.PollResponse);

    const completed = run(polled.runJson);
    log(`   after poll: status=${completed.status} output=${JSON.stringify(completed.terminal_output)}`);

    const final = await streamUntil(
      client,
      "approval-service",
      (r) => r.status === "Completed",
      BigInt(historyCount),
    );

    assert(final.terminal_output?.published?.prepared === "purchase-42", "published intent present in the terminal output");
    log("phase2 done");
  } finally {
    wire.close(client);
  }
}

async function phase3() {
  const client = await connect();

  try {
    const started = await startRun(client, "approval-service-cancel", { request: "purchase-43" });
    assert(started.status === "Running", "second run started Running");

    const { message: cancelled } = await wire.unaryCall(client, m.method("Cancel"), m.CancelRequest, { namespace, runId: "approval-service-cancel" }, m.CancelResponse);

    const cancelledRun = run(cancelled.runJson);
    log(`   after cancel: status=${cancelledRun.status}`);
    assert(cancelledRun.status === "Cancelled", "run cancelled");

    // The terminal Cancelled stream end.
    const final = await streamUntil(client, "approval-service-cancel", (r) => r.status === "Cancelled");
    assert(final.terminal_output === null, "cancelled run has no terminal output");
    log("phase3 done");
  } finally {
    wire.close(client);
  }
}

const phases = { phase1, phase2, phase3 };
const phase = process.argv[2];

if (!phases[phase]) {
  console.error(`usage: node clients/node/demo.mjs ${Object.keys(phases).join("|")}`);
  process.exit(2);
}

phases[phase]().catch((error) => {
  console.error(String(error));
  process.exit(1);
});
