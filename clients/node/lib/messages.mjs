// flowkit_executor protobuf message specs (see proto/flowkit_executor.proto).
// Field numbers must match the contract exactly; wire types are the minimal
// set this client uses (strings, uint64).

export const StartRunRequest = [
  { n: 1, name: "namespace", type: "string" },
  { n: 2, name: "runId", type: "string" },
  { n: 3, name: "definitionJson", type: "string" },
  { n: 4, name: "inputJson", type: "string" },
];

export const StartRunResponse = [{ n: 1, name: "runJson", type: "string" }];

export const SignalRequest = [
  { n: 1, name: "namespace", type: "string" },
  { n: 2, name: "runId", type: "string" },
  { n: 3, name: "eventId", type: "string" },
  { n: 4, name: "occurrenceId", type: "string" },
  { n: 5, name: "eventType", type: "string" },
  { n: 6, name: "correlation", type: "string" },
  { n: 7, name: "payloadJson", type: "string" },
];

export const SignalResponse = [{ n: 1, name: "runJson", type: "string" }];

export const PollRequest = [
  { n: 1, name: "namespace", type: "string" },
  { n: 2, name: "queue", type: "string" },
  { n: 3, name: "worker", type: "string" },
];

export const PollResponse = [{ n: 1, name: "runJson", type: "string" }];

export const TickRequest = [
  { n: 1, name: "namespace", type: "string" },
  { n: 2, name: "runId", type: "string" },
];

export const TickResponse = [{ n: 1, name: "runJson", type: "string" }];

export const CancelRequest = [
  { n: 1, name: "namespace", type: "string" },
  { n: 2, name: "runId", type: "string" },
];

export const CancelResponse = [{ n: 1, name: "runJson", type: "string" }];

export const StatusRequest = [
  { n: 1, name: "namespace", type: "string" },
  { n: 2, name: "runId", type: "string" },
];

export const StatusResponse = [
  { n: 1, name: "runJson", type: "string" },
  { n: 2, name: "kernelStateJson", type: "string" },
];

export const StreamEventsRequest = [
  { n: 1, name: "namespace", type: "string" },
  { n: 2, name: "runId", type: "string" },
  { n: 3, name: "sinceSequence", type: "uint64" },
  { n: 4, name: "maxEvents", type: "uint64" },
  { n: 5, name: "timeoutMs", type: "uint64" },
];

export const RunEvent = [
  { n: 1, name: "kind", type: "string" },
  { n: 2, name: "sequence", type: "uint64" },
  { n: 3, name: "historyJson", type: "string" },
  { n: 4, name: "runJson", type: "string" },
];

export const method = (rpc) => `/flowkit_executor.Executor/${rpc}`;
