import {
  DURABLE_DEFINITION_FORMAT,
  PORTABLE_DURABLE_CAPABILITIES,
  computeDurableDefinitionHash,
  validateDurableDefinition,
  validateDurableEventEnvelope,
  type DurableDefinition,
  type DurableLimits,
  type DurableOperation,
  type DurableRetryPolicy,
} from '@teopeurt/flowkit-core';

export const FLOWKIT_CLOUDFLARE_VERSION = '1.3.0';
export const CLOUDFLARE_ENGINE = 'cloudflare-workflows' as const;
export const CLOUDFLARE_SUPPORTED_CAPABILITIES = [...PORTABLE_DURABLE_CAPABILITIES] as const;

export class CloudflareUnsupportedCapabilityError extends Error {
  readonly capability: string;
  constructor(capability: string) {
    super(`Cloudflare Workflows cannot guarantee capability "${capability}" before run creation.`);
    this.name = 'CloudflareUnsupportedCapabilityError';
    this.capability = capability;
  }
}

export class CloudflareHandlerVersionError extends Error {
  constructor(handler: string, registryVersion: string) {
    super(`Handler "${handler}" is not registered in pinned handler registry "${registryVersion}".`);
    this.name = 'CloudflareHandlerVersionError';
  }
}

export class CloudflareRunPinError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'CloudflareRunPinError';
  }
}

export class CloudflareDuplicateEventError extends Error {
  constructor(eventId: string) {
    super(`Event "${eventId}" was already consumed by an earlier wait occurrence.`);
    this.name = 'CloudflareDuplicateEventError';
  }
}

export class CloudflareNonProgressError extends Error {
  constructor(stage: string) {
    super(`Non-terminal stage "${stage}" did not select a next stage.`);
    this.name = 'CloudflareNonProgressError';
  }
}

export interface CloudflareWorkflowStep {
  do<T>(name: string, config: { retries: { limit: number; delay: number; backoff: 'constant' | 'exponential' }; timeout: number }, callback: (ctx: unknown) => Promise<T>): Promise<T>;
  waitForEvent<T = unknown>(name: string, options: { type: string; timeout: number }): Promise<T>;
  sleep(name: string, duration: number): Promise<void>;
  sleepUntil(name: string, timestamp: Date | number): Promise<void>;
}

export interface CloudflareWorkflowEvent<T = unknown> {
  payload: T;
  instanceId: string;
}

export type CloudflareActivityHandler = (input: Record<string, unknown>, context: {
  activityId: string;
  handler: string;
  handlerRegistryVersion: string;
  runId: string;
  attempt: number;
}) => Promise<unknown> | unknown;

export interface CloudflareWorkflowOptions {
  definition: DurableDefinition;
  handlerRegistryVersion: string;
  handlers: Readonly<Record<string, CloudflareActivityHandler>>;
  supportedCapabilities?: readonly string[];
  limits?: Partial<DurableLimits>;
  /** Only these names are treated as the provider's typed wait-expiry error. */
  isWaitExpired?: (error: unknown) => boolean;
}

const waitExpiryError = (error: unknown): boolean => {
  if (!(error instanceof Error)) return false;
  if (error.name === 'WorkflowTimeoutError' || error.name === 'WaitForEventTimeoutError') return true;
  // Miniflare serializes its typed WorkflowTimeoutError as Error while retaining
  // the provider type marker. This is deliberately not a generic timeout match.
  return error.name === 'Error' && error.message.startsWith('WorkflowTimeoutError: Execution timed out after ');
};

const encodedBytes = (value: unknown): number => new TextEncoder().encode(JSON.stringify(value)).byteLength;

const assertEnvelopeLimit = (value: unknown, limit: number, label: string): void => {
  const actual = encodedBytes(value);
  if (actual > limit) throw new RangeError(`${label} is ${actual} bytes, exceeding ${limit} bytes.`);
};

function bindingValue(value: unknown, state: RuntimeState): unknown {
  if (Array.isArray(value)) return value.map((child) => bindingValue(child, state));
  if (!value || typeof value !== 'object') return value;
  const record = value as Record<string, unknown>;
  if (hasOwn(record, 'ref') && typeof record.ref === 'string') return resolveRef(record.ref, state);
  return Object.fromEntries(Object.entries(record).map(([key, child]) => [key, bindingValue(child, state)]));
}

interface RuntimeState {
  input: Record<string, unknown>;
  runId: string;
  activities: Record<string, { result: unknown }>;
  events: Record<string, unknown>;
  consumedEventIds: Set<string>;
  occurrences: Record<string, number>;
}

const hasOwn = (value: object, key: PropertyKey): boolean => Object.prototype.hasOwnProperty.call(value, key);

const ownValue = (value: Record<string, unknown>, key: string): unknown =>
  hasOwn(value, key) ? value[key] : undefined;

function resolveRef(ref: string, state: RuntimeState): unknown {
  const parts = ref.slice(2).split('.');
  const [root, key, field] = parts;
  if (root === 'input') return ownValue(state.input, key);
  if (root === 'run' && key === 'runId') return state.runId;
  if (root === 'activities' && field === 'result') return hasOwn(state.activities, key) ? state.activities[key]?.result : undefined;
  if (root === 'events') return ownValue(state.events, key);
  throw new Error(`Unsupported binding reference at execution: ${ref}`);
}

const CLOUDFLARE_MAX_TIMER_MS = 5 * 365 * 24 * 60 * 60 * 1000;

function assertCloudflareTiming(definition: DurableDefinition): void {
  let operationCount = 0;
  for (const [stageName, stage] of Object.entries(definition.stages)) {
    const operations = stage.operations ?? [];
    operationCount += operations.length;
    if (!stage.terminal && operations.length === 0) throw new CloudflareNonProgressError(stageName);
    const lastOperation = operations[operations.length - 1];
    if (!stage.terminal && lastOperation && lastOperation.kind !== 'waitForEvent' && !('next' in lastOperation && lastOperation.next)) {
      throw new CloudflareNonProgressError(stageName);
    }
    if (lastOperation && 'next' in lastOperation && lastOperation.next === stageName) {
      throw new CloudflareNonProgressError(stageName);
    }
    for (const operation of operations) {
      if (operation.kind === 'activity') {
        if (operation.timeoutMs <= 0 || operation.timeoutMs > CLOUDFLARE_MAX_TIMER_MS) {
          throw new RangeError(`Activity ${operation.id} timeout exceeds Cloudflare timing limits.`);
        }
        if (operation.retry.maxAttempts < 1 || operation.retry.maxAttempts > 10_000) {
          throw new RangeError(`Activity ${operation.id} retry count exceeds Cloudflare limits.`);
        }
      }
      if (operation.kind === 'waitForEvent' && (operation.deadlineMs < 1000 || operation.deadlineMs > CLOUDFLARE_MAX_TIMER_MS)) {
        throw new RangeError(`Wait ${operation.id} deadline exceeds Cloudflare timing limits.`);
      }
      if (operation.kind === 'sleep' && (operation.durationMs < 0 || operation.durationMs > CLOUDFLARE_MAX_TIMER_MS)) {
        throw new RangeError(`Sleep ${operation.id} duration exceeds Cloudflare timing limits.`);
      }
    }
  }
  if (operationCount > 10_000) throw new RangeError('Workflow operation count exceeds Cloudflare limits.');
}

export function assertCloudflareDefinitionSupported(options: CloudflareWorkflowOptions): void {
  const supported = options.supportedCapabilities ?? CLOUDFLARE_SUPPORTED_CAPABILITIES;
  const result = validateDurableDefinition(options.definition, {
    supportedCapabilities: supported,
    limits: options.limits,
  });
  if (!result.ok) {
    if (result.code === 'UNSUPPORTED_CAPABILITY' && result.capability) {
      throw new CloudflareUnsupportedCapabilityError(result.capability);
    }
    throw new Error(`${result.code}: ${result.message}`);
  }
  assertCloudflareTiming(options.definition);
  for (const stage of Object.values(options.definition.stages)) {
    for (const operation of (stage as { operations?: DurableOperation[] }).operations ?? []) {
      if (operation.kind === 'activity' && !hasOwn(options.handlers, operation.handler)) {
        throw new CloudflareHandlerVersionError(operation.handler, options.handlerRegistryVersion);
      }
    }
  }
}

/**
 * Build a WorkflowEntrypoint subclass without importing the Cloudflare-only
 * `cloudflare:workers` module. This keeps the adapter testable and leaves the
 * provider base class to the Worker entrypoint.
 */
export function createCloudflareWorkflowEntrypoint<
  TBase extends new (...args: any[]) => any,
>(Base: TBase, options: CloudflareWorkflowOptions): TBase {
  assertCloudflareDefinitionSupported(options);
  const definition = options.definition;
  const isExpired = options.isWaitExpired ?? waitExpiryError;

  return class FlowKitCloudflareWorkflow extends Base {
    async run(event: CloudflareWorkflowEvent<Record<string, unknown>>, step: CloudflareWorkflowStep) {
      const input = event.payload ?? {};
      const runId = event.instanceId;
      const limits = options.limits;
      assertEnvelopeLimit({ runId, input }, limits?.maxInputBytes ?? 1024 * 1024, 'Workflow input envelope');
      const definitionHash = computeDurableDefinitionHash(definition);
      const expectedPin = { definitionHash, handlerRegistryVersion: options.handlerRegistryVersion };
      assertEnvelopeLimit(expectedPin, limits?.maxCheckpointBytes ?? 1024 * 1024, 'Run pin checkpoint');
      const pin = await step.do(
        'flowkit:run-pin:v1',
        { retries: { limit: 0, delay: 0, backoff: 'constant' }, timeout: 5000 },
        async () => expectedPin,
      );
      assertEnvelopeLimit(pin, limits?.maxCheckpointBytes ?? 1024 * 1024, 'Run pin checkpoint');
      if (pin.definitionHash !== definitionHash || pin.handlerRegistryVersion !== options.handlerRegistryVersion) {
        throw new CloudflareRunPinError('Pinned definition or handler registry differs from the active adapter.');
      }
      const state: RuntimeState = {
        input, runId, activities: {}, events: {}, consumedEventIds: new Set(), occurrences: {},
      };
      let stageName = definition.initialStage;

      while (true) {
        const stage = definition.stages[stageName] as { operations?: DurableOperation[]; terminal?: boolean } | undefined;
        if (!stage) throw new Error(`Unknown stage ${stageName}`);
        const enteredStage = stageName;
        let changedStage = false;
        for (const operation of stage.operations ?? []) {
          if (operation.kind === 'activity') {
            const handler = hasOwn(options.handlers, operation.handler) ? options.handlers[operation.handler] : undefined;
            if (!handler) throw new CloudflareHandlerVersionError(operation.handler, options.handlerRegistryVersion);
            const inputValue = bindingValue(operation.input ?? {}, state) as Record<string, unknown>;
            const occurrenceKey = `${stageName}:${operation.id}`;
            const occurrence = state.occurrences[occurrenceKey] ?? 0;
            state.occurrences[occurrenceKey] = occurrence + 1;
            const activityId = `${runId}:${definition.definitionId}:${stageName}:${operation.id}:${occurrence}`;
            const result = await step.do(
              activityId,
              {
                retries: {
                  limit: Math.max(0, operation.retry.maxAttempts - 1),
                  delay: operation.retry.backoffMs,
                  backoff: operation.retry.multiplier && operation.retry.multiplier !== 1 ? 'exponential' : 'constant',
                },
                timeout: operation.timeoutMs,
              },
              async (ctx: any) => {
                const activityResult = await handler(inputValue, {
                  activityId,
                  handler: operation.handler,
                  handlerRegistryVersion: options.handlerRegistryVersion,
                  runId,
                  attempt: Number(ctx?.attempt ?? 1),
                });
                assertEnvelopeLimit(activityResult, limits?.maxResultBytes ?? 1024 * 1024, `Activity ${operation.id} result`);
                return activityResult;
              },
            );
            assertEnvelopeLimit(result, limits?.maxResultBytes ?? 1024 * 1024, `Activity ${operation.id} result`);
            state.activities[operation.id] = { result };
            if (operation.next) {
              stageName = operation.next;
              changedStage = true;
              break;
            }
          } else if (operation.kind === 'waitForEvent') {
            let received: unknown;
            const occurrenceKey = `${stageName}:${operation.id}`;
            const occurrence = state.occurrences[occurrenceKey] ?? 0;
            state.occurrences[occurrenceKey] = occurrence + 1;
            try {
              received = await step.waitForEvent(`${runId}:${definition.definitionId}:${stageName}:${operation.id}:${occurrence}`, {
                type: operation.eventType,
                timeout: operation.deadlineMs,
              });
            } catch (error) {
              if (!isExpired(error)) throw error;
              stageName = operation.onExpiry;
              changedStage = true;
              break;
            }
            const providerEvent = received && typeof received === 'object' && 'type' in received && 'payload' in received
              ? (received as { payload: unknown }).payload
              : received;
            const envelope = validateDurableEventEnvelope(providerEvent, { runId, eventType: operation.eventType, limits });
            if (!envelope.ok) throw new Error(`${envelope.code}: ${envelope.message}`);
            const expectedCorrelation = bindingValue(operation.correlation, state);
            if (typeof expectedCorrelation !== 'string' || envelope.event.correlation !== expectedCorrelation) {
              throw new Error(`Event correlation does not match declared binding for ${operation.id}.`);
            }
            if (state.consumedEventIds.has(envelope.event.eventId)) {
              throw new CloudflareDuplicateEventError(envelope.event.eventId);
            }
            assertEnvelopeLimit(envelope.event, limits?.maxCheckpointBytes ?? 1024 * 1024, 'Event checkpoint');
            const receipt = await step.do(
              `${runId}:${definition.definitionId}:event-receipt:${envelope.event.eventId}`,
              { retries: { limit: 0, delay: 0, backoff: 'constant' }, timeout: 5000 },
              async () => envelope.event,
            );
            assertEnvelopeLimit(receipt, limits?.maxCheckpointBytes ?? 1024 * 1024, 'Event checkpoint');
            state.consumedEventIds.add(receipt.eventId);
            state.events[operation.eventType] = envelope.event.payload;
            stageName = operation.onSuccess;
            changedStage = true;
            break;
          } else if (operation.kind === 'sleep') {
            const occurrenceKey = `${stageName}:${operation.id}`;
            const occurrence = state.occurrences[occurrenceKey] ?? 0;
            state.occurrences[occurrenceKey] = occurrence + 1;
            await step.sleep(`${runId}:${definition.definitionId}:${stageName}:${operation.id}:${occurrence}`, operation.durationMs);
            if (operation.next) {
              stageName = operation.next;
              changedStage = true;
              break;
            }
          } else {
            const until = bindingValue(operation.until, state);
            if (typeof until !== 'number' && typeof until !== 'string') throw new Error(`sleepUntil binding ${operation.until.ref} is not a timestamp.`);
            const occurrenceKey = `${stageName}:${operation.id}`;
            const occurrence = state.occurrences[occurrenceKey] ?? 0;
            state.occurrences[occurrenceKey] = occurrence + 1;
            await step.sleepUntil(
              `${runId}:${definition.definitionId}:${stageName}:${operation.id}:${occurrence}`,
              typeof until === 'string' ? new Date(until) : until,
            );
            if (operation.next) {
              stageName = operation.next;
              changedStage = true;
              break;
            }
          }
        }
        if (stage.terminal) {
          return { status: 'complete', stage: stageName, activities: state.activities };
        }
        if (!changedStage || stageName === enteredStage) throw new CloudflareNonProgressError(stageName);
      }
    }
  } as TBase;
}

export function validateCloudflareEvent(
  event: unknown,
  options: Pick<CloudflareWorkflowOptions, 'limits'> & { runId: string; eventType: string; correlation?: string },
) {
  const result = validateDurableEventEnvelope(event, options);
  if (result.ok && options.correlation !== undefined && result.event.correlation !== options.correlation) {
    return { ok: false as const, code: 'RUN_MISMATCH' as const, message: 'Event correlation does not match the wait occurrence.' };
  }
  return result;
}

export { DURABLE_DEFINITION_FORMAT };
export type { DurableDefinition, DurableLimits, DurableRetryPolicy };
