import { z } from 'zod';

import { CanonicalJsonError, canonicalizeJson, sha256Hex } from './canonical';

export const DURABLE_DEFINITION_FORMAT = 'flowkit.durable/v1' as const;

export const DURABLE_CAPABILITY_PROFILE_VERSION = 1 as const;

/** Capabilities guaranteed by the portable target (Workers + native baseline). */
export const PORTABLE_DURABLE_CAPABILITIES = [
  'durable-activities',
  'retries',
  'events',
  'waits',
  'timers',
  'status',
  'terminal-output',
] as const;

/** Capabilities a profile may advertise, including native/hosted extensions. */
export const KNOWN_DURABLE_CAPABILITIES = [
  ...PORTABLE_DURABLE_CAPABILITIES,
  'output-reuse',
  'signals',
  'updates',
  'queries',
  'task-queues',
  'lease-fencing',
  'lifecycle-controls',
  'cancellation',
  'strict-deadline-ordering',
  'history',
  'synchronous-updates',
] as const;

export type DurableCapability =
  | (typeof KNOWN_DURABLE_CAPABILITIES)[number]
  | (string & {});

export interface DurableLimits {
  /** Maximum complete encoded workflow input envelope, including metadata, in UTF-8 bytes. */
  maxInputBytes: number;
  /** Maximum complete encoded event/signal envelope, including metadata, in UTF-8 bytes. */
  maxEventBytes: number;
  /** Maximum complete encoded command envelope, including metadata, in UTF-8 bytes. */
  maxCommandBytes: number;
  /** Maximum accepted checkpoint payload, in UTF-8 bytes. */
  maxCheckpointBytes: number;
  /** Maximum complete encoded activity result record, including metadata, in UTF-8 bytes. */
  maxResultBytes: number;
  /** How long deduplication records are retained, in milliseconds. */
  dedupeRetentionMs: number;
  /** How long terminal runs remain queryable, in milliseconds. */
  terminalRetentionMs: number;
}

const DAY_MS = 24 * 60 * 60 * 1000;

export type DurableRetentionProfile = 'portable' | 'cloudflareFree' | 'cloudflarePaid';

export const RETENTION_PROFILES: Readonly<Record<DurableRetentionProfile, Readonly<{
  dedupeRetentionMs: number;
  terminalRetentionMs: number;
  maxRetentionDays: number;
}>>> = Object.freeze({
  portable: Object.freeze({ dedupeRetentionMs: 3 * DAY_MS, terminalRetentionMs: 3 * DAY_MS, maxRetentionDays: 3 }),
  cloudflareFree: Object.freeze({ dedupeRetentionMs: 3 * DAY_MS, terminalRetentionMs: 3 * DAY_MS, maxRetentionDays: 3 }),
  cloudflarePaid: Object.freeze({ dedupeRetentionMs: 7 * DAY_MS, terminalRetentionMs: 7 * DAY_MS, maxRetentionDays: 30 }),
});

/**
 * Frozen phase-1 portable limits. These are deliberately conservative and
 * match the smallest portable backend ceiling so a definition accepted here is
 * acceptable on every portable configuration without truncation.
 */
export const PORTABLE_DURABLE_LIMITS: Readonly<DurableLimits> = Object.freeze({
  maxInputBytes: 1 * 1024 * 1024,
  maxEventBytes: 1 * 1024 * 1024,
  maxCommandBytes: 1 * 1024 * 1024,
  maxCheckpointBytes: 1 * 1024 * 1024,
  maxResultBytes: 1 * 1024 * 1024,
  dedupeRetentionMs: RETENTION_PROFILES.portable.dedupeRetentionMs,
  terminalRetentionMs: RETENTION_PROFILES.portable.terminalRetentionMs,
});

export interface DurableLimitResolutionOptions {
  profile?: DurableRetentionProfile;
  retentionDays?: number;
  overrides?: Partial<DurableLimits>;
}

/** Resolve backend-aware retention without claiming a universal retention window. */
export function resolveDurableLimits({
  profile = 'portable',
  retentionDays,
  overrides = {},
}: DurableLimitResolutionOptions = {}): DurableLimits {
  const selected = RETENTION_PROFILES[profile];
  if (!selected) throw new RangeError(`Unknown durable retention profile "${profile}".`);
  if (retentionDays !== undefined && (!Number.isInteger(retentionDays) || retentionDays <= 0 || retentionDays > selected.maxRetentionDays)) {
    throw new RangeError(`Retention must be a positive whole number of days no greater than ${selected.maxRetentionDays} for ${profile}.`);
  }
  const days = retentionDays ?? selected.terminalRetentionMs / DAY_MS;
  const resolved = {
    ...PORTABLE_DURABLE_LIMITS,
    dedupeRetentionMs: days * DAY_MS,
    terminalRetentionMs: days * DAY_MS,
    ...overrides,
  };
  const maximumRetentionMs = selected.maxRetentionDays * DAY_MS;
  if (resolved.dedupeRetentionMs > maximumRetentionMs || resolved.terminalRetentionMs > maximumRetentionMs) {
    throw new RangeError(`Retention overrides cannot exceed ${selected.maxRetentionDays} days for ${profile}.`);
  }
  return resolved;
}

/** Frozen retry defaults for activities that do not specify a multiplier. */
export const DURABLE_RETRY_DEFAULTS = Object.freeze({
  maxAttempts: 3,
  backoffMs: 1000,
  maxBackoffMs: 30_000,
  multiplier: 2,
});

export interface DurableBindingRef {
  ref: string;
}

export type DurableBindingValue =
  | DurableBindingRef
  | string
  | number
  | boolean
  | null
  | DurableBindingValue[]
  | { [key: string]: DurableBindingValue };

export interface DurableRetryPolicy {
  maxAttempts: number;
  backoffMs: number;
  maxBackoffMs: number;
  multiplier?: number;
}

export interface DurableActivityOperation {
  kind: 'activity';
  id: string;
  handler: string;
  input?: Record<string, DurableBindingValue>;
  retry: DurableRetryPolicy;
  timeoutMs: number;
  next?: string;
}

export interface DurableWaitForEventOperation {
  kind: 'waitForEvent';
  id: string;
  eventType: string;
  correlation: DurableBindingRef;
  deadlineMs: number;
  onSuccess: string;
  onExpiry: string;
}

export interface DurableSleepOperation {
  kind: 'sleep';
  id: string;
  durationMs: number;
  next?: string;
}

export interface DurableSleepUntilOperation {
  kind: 'sleepUntil';
  id: string;
  until: DurableBindingRef;
  next?: string;
}

export type DurableOperation =
  | DurableActivityOperation
  | DurableWaitForEventOperation
  | DurableSleepOperation
  | DurableSleepUntilOperation;

export interface DurableStage {
  operations?: DurableOperation[];
  terminal?: boolean;
}

export interface DurableDefinition {
  format: typeof DURABLE_DEFINITION_FORMAT;
  workflowId: string;
  definitionId: string;
  version: number;
  initialStage: string;
  stages: Record<string, DurableStage>;
  capabilities: DurableCapability[];
}

export type DurableValidationErrorCode =
  | 'INVALID_DEFINITION'
  | 'UNSUPPORTED_CAPABILITY'
  | 'MISSING_CAPABILITY'
  | 'INVALID_LIMITS'
  | 'INPUT_TOO_LARGE'
  | 'COMMAND_TOO_LARGE'
  | 'EVENT_TOO_LARGE'
  | 'MISSING_BINDING_REF'
  | 'INVALID_BINDING_REF'
  | 'UNKNOWN_STAGE_REF'
  | 'INVALID_ENVELOPE'
  | 'FORGED_ACTOR'
  | 'RUN_MISMATCH'
  | 'STALE_REVISION'
  | 'EVENT_TYPE_MISMATCH'
  | 'DEFINITION_HASH_MISMATCH';

export interface DurableValidationSuccess {
  ok: true;
  definition: DurableDefinition;
}

export interface DurableValidationFailure {
  ok: false;
  code: DurableValidationErrorCode;
  message: string;
  path?: string;
  capability?: string;
  limit?: keyof DurableLimits;
  actualBytes?: number;
  limitBytes?: number;
}

export type DurableValidationResult =
  | DurableValidationSuccess
  | DurableValidationFailure;

export interface DurableValidationOptions {
  supportedCapabilities?: readonly string[];
  limits?: Partial<DurableLimits>;
  profile?: DurableRetentionProfile;
  retentionDays?: number;
}

const STABLE_ID_PATTERN = /^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$/;
const HANDLER_PATTERN = /^[A-Za-z0-9][A-Za-z0-9._:/-]{0,191}$/;
const REF_SEGMENT_PATTERN = /^[A-Za-z_][A-Za-z0-9_-]*$/;
const HASH_PATTERN = /^sha256:[0-9a-f]{64}$/;

const utf8ByteLength = (input: string): number => {
  let bytes = 0;

  for (let index = 0; index < input.length; index += 1) {
    const code = input.charCodeAt(index);

    if (code < 0x80) {
      bytes += 1;
    } else if (code < 0x800) {
      bytes += 2;
    } else if (code >= 0xd800 && code <= 0xdbff && index + 1 < input.length) {
      const next = input.charCodeAt(index + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        bytes += 4;
        index += 1;
      } else {
        bytes += 3;
      }
    } else {
      bytes += 3;
    }
  }

  return bytes;
};

const stableId = z.string().regex(STABLE_ID_PATTERN, 'Expected a stable identifier.');
const handlerName = z.string().regex(HANDLER_PATTERN, 'Expected a handler name.');

const bindingRefSchema: z.ZodType<DurableBindingRef> = z
  .object({ ref: z.string().min(1) })
  .strict();

const bindingValueSchema: z.ZodType<DurableBindingValue> = z.union([
  bindingRefSchema,
  z.string(),
  z.number(),
  z.boolean(),
  z.null(),
  z.array(z.unknown()),
  z.record(z.unknown()),
]) as unknown as z.ZodType<DurableBindingValue>;

const retryPolicySchema: z.ZodType<DurableRetryPolicy> = z
  .object({
    maxAttempts: z.number().int().min(1).max(1000),
    backoffMs: z.number().int().nonnegative().max(2_147_483_647),
    maxBackoffMs: z.number().int().nonnegative().max(2_147_483_647),
    multiplier: z.number().finite().min(1).max(100).optional(),
  })
  .strict()
  .superRefine((retry, ctx) => {
    if (retry.maxBackoffMs < retry.backoffMs) {
      ctx.addIssue({
        code: z.ZodIssueCode.custom,
        path: ['maxBackoffMs'],
        message: 'maxBackoffMs must be greater than or equal to backoffMs.',
      });
    }
  });

const positiveTimeout = z.number().int().positive().max(2_147_483_647);

const activityOperationSchema: z.ZodType<DurableActivityOperation> = z
  .object({
    kind: z.literal('activity'),
    id: stableId,
    handler: handlerName,
    input: z.record(bindingValueSchema).optional(),
    retry: retryPolicySchema,
    timeoutMs: positiveTimeout,
    next: stableId.optional(),
  })
  .strict();

const waitForEventOperationSchema: z.ZodType<DurableWaitForEventOperation> = z
  .object({
    kind: z.literal('waitForEvent'),
    id: stableId,
    eventType: stableId,
    correlation: bindingRefSchema,
    deadlineMs: positiveTimeout,
    onSuccess: stableId,
    onExpiry: stableId,
  })
  .strict();

const sleepOperationSchema: z.ZodType<DurableSleepOperation> = z
  .object({
    kind: z.literal('sleep'),
    id: stableId,
    durationMs: positiveTimeout,
    next: stableId.optional(),
  })
  .strict();

const sleepUntilOperationSchema: z.ZodType<DurableSleepUntilOperation> = z
  .object({
    kind: z.literal('sleepUntil'),
    id: stableId,
    until: bindingRefSchema,
    next: stableId.optional(),
  })
  .strict();

const durableOperationSchema: z.ZodType<DurableOperation> = z.union([
  activityOperationSchema,
  waitForEventOperationSchema,
  sleepOperationSchema,
  sleepUntilOperationSchema,
]) as unknown as z.ZodType<DurableOperation>;

const durableStageSchema: z.ZodType<DurableStage> = z
  .object({
    operations: z.array(durableOperationSchema).min(1).optional(),
    terminal: z.boolean().optional(),
  })
  .strict();

/**
 * Structural strict schema for a versioned durable definition. Cross-field
 * reference checks, capability negotiation, and payload limits run in
 * `validateDurableDefinition`; JSON Schema generation uses this schema.
 */
export const durableDefinitionSchema: z.ZodType<DurableDefinition> = z
  .object({
    format: z.literal(DURABLE_DEFINITION_FORMAT),
    workflowId: stableId,
    definitionId: stableId,
    version: z.number().int().positive().max(2_147_483_647),
    initialStage: stableId,
    stages: z.record(durableStageSchema),
    capabilities: z
      .array(z.string().min(1).max(64))
      .min(1)
      .max(64),
  })
  .strict() as unknown as z.ZodType<DurableDefinition>;

const formatIssues = (issues: readonly z.ZodIssue[]) =>
  issues
    .map((issue) => {
      const path = issue.path.length > 0 ? issue.path.join('.') : '<root>';
      return `${path}: ${issue.message}`;
    })
    .join('\n');

const failure = (
  code: DurableValidationErrorCode,
  message: string,
  extra: Partial<Omit<DurableValidationFailure, 'ok' | 'code' | 'message'>> = {},
): DurableValidationFailure => ({ ok: false, code, message, ...extra });

const RUN_BINDING_FIELDS = new Set([
  'workflowId',
  'runId',
  'definitionId',
  'definitionVersion',
  'namespace',
  'attemptCount',
]);

interface BindingContext {
  activityIds: ReadonlySet<string>;
  eventTypes: readonly string[];
}

type RefCheck =
  | { ok: true }
  | { ok: false; code: 'MISSING_BINDING_REF' | 'INVALID_BINDING_REF'; message: string };

const checkBindingRef = (ref: string, context: BindingContext): RefCheck => {
  if (!ref.startsWith('$.')) {
    return {
      ok: false,
      code: 'INVALID_BINDING_REF',
      message: `Binding ref "${ref}" must start with "$.".`,
    };
  }

  const segments = ref.slice(2).split('.');
  if (segments.length < 2 || segments.some((segment) => !REF_SEGMENT_PATTERN.test(segment))) {
    return {
      ok: false,
      code: 'INVALID_BINDING_REF',
      message: `Binding ref "${ref}" is not a valid explicit reference.`,
    };
  }

  const [root, ...rest] = segments;

  switch (root) {
    case 'input':
      return { ok: true };
    case 'run':
      if (!RUN_BINDING_FIELDS.has(rest[0])) {
        return {
          ok: false,
          code: 'MISSING_BINDING_REF',
          message: `Binding ref "${ref}" names unknown run field "${rest[0]}".`,
        };
      }
      return { ok: true };
    case 'activities': {
      const activityId = rest[0];
      if (!context.activityIds.has(activityId)) {
        return {
          ok: false,
          code: 'MISSING_BINDING_REF',
          message: `Binding ref "${ref}" names undeclared activity "${activityId}".`,
        };
      }
      if (rest.length !== 2 || rest[1] !== 'result') {
        return {
          ok: false,
          code: 'INVALID_BINDING_REF',
          message: `Binding ref "${ref}" must select ".result" from activity "${activityId}".`,
        };
      }
      return { ok: true };
    }
    case 'events': {
      const suffix = rest.join('.');
      const matches = context.eventTypes.some(
        (eventType) => suffix === eventType || suffix.startsWith(`${eventType}.`),
      );
      if (!matches) {
        return {
          ok: false,
          code: 'MISSING_BINDING_REF',
          message: `Binding ref "${ref}" names no declared event type.`,
        };
      }
      return { ok: true };
    }
    default:
      return {
        ok: false,
        code: 'INVALID_BINDING_REF',
        message: `Binding ref "${ref}" has unsupported root "${root}".`,
      };
  }
};

const validateBindingValue = (
  value: unknown,
  path: string,
  context: BindingContext,
): DurableValidationFailure | undefined => {
  if (value === null || typeof value === 'string' || typeof value === 'boolean') {
    return undefined;
  }

  if (typeof value === 'number') {
    return Number.isFinite(value)
      ? undefined
      : failure('INVALID_BINDING_REF', `Binding literal at "${path}" must be finite.`, { path });
  }

  if (Array.isArray(value)) {
    for (let index = 0; index < value.length; index += 1) {
      const issue = validateBindingValue(value[index], `${path}[${index}]`, context);
      if (issue) return issue;
    }
    return undefined;
  }

  if (typeof value === 'object') {
    const record = value as Record<string, unknown>;
    if (Object.hasOwn(record, 'ref')) {
      if (Object.keys(record).length !== 1 || typeof record.ref !== 'string') {
        return failure(
          'INVALID_BINDING_REF',
          `Binding at "${path}" must contain only a string "ref" field.`,
          { path },
        );
      }

      const checked = checkBindingRef(record.ref, context);
      return checked.ok
        ? undefined
        : failure(checked.code, checked.message, { path });
    }

    for (const [key, child] of Object.entries(record)) {
      const issue = validateBindingValue(child, `${path}.${key}`, context);
      if (issue) return issue;
    }
    return undefined;
  }

  return failure('INVALID_DEFINITION', `Binding at "${path}" is not a JSON value.`, { path });
};

const resolveLimits = (
  options: Pick<DurableValidationOptions, 'limits' | 'profile' | 'retentionDays'>,
): { ok: true; limits: DurableLimits } | DurableValidationFailure => {
  const overrides = options.limits;
  try {
    const resolved = resolveDurableLimits({
      profile: options.profile,
      retentionDays: options.retentionDays,
      overrides,
    });
    if (overrides !== undefined) {
    for (const key of Object.keys(overrides) as Array<keyof DurableLimits>) {
      if (!(key in PORTABLE_DURABLE_LIMITS)) {
        return failure('INVALID_LIMITS', `Unknown durable limit "${String(key)}".`, {
          path: `limits.${String(key)}`,
        });
      }

      const value = overrides[key];
      if (value === undefined) {
        return failure('INVALID_LIMITS', `Durable limit "${String(key)}" cannot be undefined.`, {
          path: `limits.${String(key)}`,
        });
      }

      if (!Number.isFinite(value) || !Number.isInteger(value) || value <= 0) {
        return failure(
          'INVALID_LIMITS',
          `Durable limit "${String(key)}" must be a positive integer.`,
          { path: `limits.${String(key)}` },
        );
      }
    }
  }
    return { ok: true, limits: resolved };
  } catch (error) {
    return failure('INVALID_LIMITS', error instanceof Error ? error.message : String(error));
  }
};

const requiredCapabilities = (definition: DurableDefinition): string[] => {
  const required = new Set<string>();

  for (const stage of Object.values(definition.stages)) {
    for (const operation of stage.operations ?? []) {
      switch (operation.kind) {
        case 'activity':
          required.add('durable-activities');
          required.add('retries');
          break;
        case 'waitForEvent':
          required.add('events');
          required.add('waits');
          break;
        case 'sleep':
        case 'sleepUntil':
          required.add('timers');
          break;
      }
    }
  }

  return [...required];
};

/**
 * Validate a durable definition before any run is created. Strict structural
 * validation runs first, then capability negotiation, payload limits, and
 * binding/stage reference checks.
 */
export function validateDurableDefinition(
  input: unknown,
  options: DurableValidationOptions = {},
): DurableValidationResult {
  const parsed = durableDefinitionSchema.safeParse(input);
  if (!parsed.success) {
    return failure('INVALID_DEFINITION', formatIssues(parsed.error.issues));
  }

  const definition = parsed.data;
  const supported = new Set(
    options.supportedCapabilities ?? KNOWN_DURABLE_CAPABILITIES,
  );

  const seenCapabilities = new Set<string>();
  for (const capability of definition.capabilities) {
    if (seenCapabilities.has(capability)) {
      return failure(
        'INVALID_DEFINITION',
        `Duplicate capability "${capability}".`,
        { path: 'capabilities' },
      );
    }
    seenCapabilities.add(capability);

    if (!supported.has(capability)) {
      return failure(
        'UNSUPPORTED_CAPABILITY',
        `Capability "${capability}" is not supported by the selected profile.`,
        { path: 'capabilities', capability },
      );
    }
  }

  for (const required of requiredCapabilities(definition)) {
    if (!seenCapabilities.has(required)) {
      return failure(
        'MISSING_CAPABILITY',
        `Operation requires capability "${required}", which the definition does not declare.`,
        { path: 'capabilities', capability: required },
      );
    }
  }

  const limitsResult = resolveLimits(options);
  if (!limitsResult.ok) {
    return limitsResult;
  }
  const { limits } = limitsResult;

  let canonical: string;
  try {
    canonical = canonicalizeJson(definition);
  } catch (error) {
    const message = error instanceof CanonicalJsonError ? error.message : String(error);
    return failure('INVALID_DEFINITION', `Definition is not canonical JSON: ${message}`);
  }

  const inputBytes = utf8ByteLength(canonical);
  if (inputBytes > limits.maxInputBytes) {
    return failure(
      'INPUT_TOO_LARGE',
      `Definition payload is ${inputBytes} bytes, exceeding maxInputBytes ${limits.maxInputBytes}.`,
      {
        path: 'limits.maxInputBytes',
        limit: 'maxInputBytes',
        actualBytes: inputBytes,
        limitBytes: limits.maxInputBytes,
      },
    );
  }

  const stageNames = Object.keys(definition.stages);
  if (stageNames.length === 0) {
    return failure('INVALID_DEFINITION', 'Expected at least one stage.', { path: 'stages' });
  }

  if (!Object.hasOwn(definition.stages, definition.initialStage)) {
    return failure(
      'UNKNOWN_STAGE_REF',
      `Unknown initial stage "${definition.initialStage}".`,
      { path: 'initialStage' },
    );
  }

  const activityIds = new Set<string>();
  const eventTypes: string[] = [];
  const operationIds = new Set<string>();

  for (const [stageName, stage] of Object.entries(definition.stages)) {
    if (!STABLE_ID_PATTERN.test(stageName)) {
      return failure('INVALID_DEFINITION', `Stage name "${stageName}" is not a stable id.`, {
        path: `stages.${stageName}`,
      });
    }

    const perStageOperationIds = new Set<string>();
    for (const operation of stage.operations ?? []) {
      if (perStageOperationIds.has(operation.id)) {
        return failure(
          'INVALID_DEFINITION',
          `Duplicate operation id "${operation.id}" in stage "${stageName}".`,
          { path: `stages.${stageName}.operations` },
        );
      }
      perStageOperationIds.add(operation.id);

      if (operationIds.has(operation.id)) {
        return failure(
          'INVALID_DEFINITION',
          `Operation id "${operation.id}" is not unique across the definition.`,
          { path: `stages.${stageName}.operations` },
        );
      }
      operationIds.add(operation.id);

      if (operation.kind === 'activity') {
        if (activityIds.has(operation.id)) {
          return failure(
            'INVALID_DEFINITION',
            `Duplicate activity id "${operation.id}".`,
            { path: `stages.${stageName}.operations` },
          );
        }
        activityIds.add(operation.id);
      }
      if (operation.kind === 'waitForEvent') {
        eventTypes.push(operation.eventType);
      }
    }
  }

  const bindingContext: BindingContext = { activityIds, eventTypes };

  for (const [stageName, stage] of Object.entries(definition.stages)) {
    const operations = stage.operations ?? [];
    for (let index = 0; index < operations.length; index += 1) {
      const operation = operations[index];
      const operationPath = `stages.${stageName}.operations[${index}]`;

      const checkStageTarget = (target: string | undefined, field: string) => {
        if (target !== undefined && !Object.hasOwn(definition.stages, target)) {
          return failure(
            'UNKNOWN_STAGE_REF',
            `Operation "${operation.id}" ${field} targets unknown stage "${target}".`,
            { path: `${operationPath}.${field}` },
          );
        }
        return undefined;
      };

      if (operation.kind === 'activity') {
        const inputIssue = validateBindingValue(
          operation.input ?? {},
          `${operationPath}.input`,
          bindingContext,
        );
        if (inputIssue) return inputIssue;
        const nextIssue = checkStageTarget(operation.next, 'next');
        if (nextIssue) return nextIssue;
      } else if (operation.kind === 'waitForEvent') {
        const correlationIssue = validateBindingValue(
          operation.correlation,
          `${operationPath}.correlation`,
          bindingContext,
        );
        if (correlationIssue) return correlationIssue;
        const successIssue = checkStageTarget(operation.onSuccess, 'onSuccess');
        if (successIssue) return successIssue;
        const expiryIssue = checkStageTarget(operation.onExpiry, 'onExpiry');
        if (expiryIssue) return expiryIssue;
      } else if (operation.kind === 'sleep') {
        const nextIssue = checkStageTarget(operation.next, 'next');
        if (nextIssue) return nextIssue;
      } else {
        const untilIssue = validateBindingValue(
          operation.until,
          `${operationPath}.until`,
          bindingContext,
        );
        if (untilIssue) return untilIssue;
        const nextIssue = checkStageTarget(operation.next, 'next');
        if (nextIssue) return nextIssue;
      }
    }
  }

  return { ok: true, definition };
}

/* -------------------------------------------------------------------------- */
/* Public run pin, command and event contracts                                */
/* -------------------------------------------------------------------------- */

export interface DurableRunPin {
  namespace?: string;
  workflowId: string;
  runId: string;
  definitionId: string;
  definitionVersion: number;
  definitionFormat: typeof DURABLE_DEFINITION_FORMAT;
  definitionHash: string;
  handlerRegistryVersion: string;
  definitionSnapshot: DurableDefinition;
  engine?: string;
}

const durableRunPinSchema: z.ZodType<DurableRunPin> = z
  .object({
    namespace: stableId.optional(),
    workflowId: stableId,
    runId: stableId,
    definitionId: stableId,
    definitionVersion: z.number().int().positive().max(2_147_483_647),
    definitionFormat: z.literal(DURABLE_DEFINITION_FORMAT),
    definitionHash: z.string().regex(HASH_PATTERN, 'Expected a sha256 content hash.'),
    handlerRegistryVersion: stableId,
    definitionSnapshot: durableDefinitionSchema,
    engine: stableId.optional(),
  })
  .strict() as unknown as z.ZodType<DurableRunPin>;

export function validateDurableRunPin(
  input: unknown,
  options: DurableValidationOptions = {},
): { ok: true; pin: DurableRunPin } | DurableValidationFailure {
  const parsed = durableRunPinSchema.safeParse(input);
  if (!parsed.success) {
    return failure('INVALID_ENVELOPE', formatIssues(parsed.error.issues));
  }

  const pin = parsed.data;
  const snapshotResult = validateDurableDefinition(pin.definitionSnapshot, options);
  if (!snapshotResult.ok) {
    return snapshotResult;
  }

  if (
    pin.definitionSnapshot.workflowId !== pin.workflowId ||
    pin.definitionSnapshot.definitionId !== pin.definitionId ||
    pin.definitionSnapshot.version !== pin.definitionVersion
  ) {
    return failure(
      'INVALID_ENVELOPE',
      'Run pin identity does not match its definition snapshot.',
    );
  }

  const actualHash = computeDurableDefinitionHash(pin.definitionSnapshot);
  if (actualHash !== pin.definitionHash) {
    return failure(
      'DEFINITION_HASH_MISMATCH',
      `Definition snapshot hash ${actualHash} does not match pinned hash ${pin.definitionHash}.`,
      { path: 'definitionHash' },
    );
  }

  return { ok: true, pin };
}

export function computeDurableDefinitionHash(definition: DurableDefinition): string {
  return `sha256:${sha256Hex(canonicalizeJson(definition))}`;
}

export type DurableCommandType = 'update' | 'signal' | 'cancel' | 'terminate' | 'query';

export interface DurableCommandEnvelope {
  operationId: string;
  runId: string;
  expectedRevision: number;
  type: DurableCommandType;
  name?: string;
  payload?: unknown;
}

const durableCommandEnvelopeSchema: z.ZodType<DurableCommandEnvelope> = z
  .object({
    operationId: stableId,
    runId: stableId,
    expectedRevision: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER),
    type: z.enum(['update', 'signal', 'cancel', 'terminate', 'query']),
    name: stableId.optional(),
    payload: z.unknown().optional(),
  })
  .strict() as unknown as z.ZodType<DurableCommandEnvelope>;

export interface DurableEnvelopeOptions {
  runId?: string;
  currentRevision?: number;
  eventType?: string;
  limits?: Partial<DurableLimits>;
}

const envelopeSizeFailure = (
  kind: 'command' | 'event',
  envelope: unknown,
  limits: Partial<DurableLimits> | undefined,
): DurableValidationFailure | undefined => {
  const resolved = resolveLimits({ limits });
  if (!resolved.ok) return resolved;
  let actualBytes: number;
  try {
    actualBytes = utf8ByteLength(canonicalizeJson(envelope));
  } catch (error) {
    const message = error instanceof CanonicalJsonError ? error.message : String(error);
    return failure('INVALID_ENVELOPE', `${kind} envelope is not canonical JSON: ${message}`);
  }
  const limit = kind === 'command' ? 'maxCommandBytes' : 'maxEventBytes';
  const limitBytes = resolved.limits[limit];
  if (actualBytes > limitBytes) {
    return failure(
      kind === 'command' ? 'COMMAND_TOO_LARGE' : 'EVENT_TOO_LARGE',
      `${kind} envelope is ${actualBytes} bytes, exceeding ${limit} ${limitBytes}.`,
      { path: limit, limit, actualBytes, limitBytes },
    );
  }
  return undefined;
};

export function validateDurableCommandEnvelope(
  input: unknown,
  options: DurableEnvelopeOptions = {},
): { ok: true; command: DurableCommandEnvelope } | DurableValidationFailure {
  const parsed = durableCommandEnvelopeSchema.safeParse(input);
  if (!parsed.success) {
    return failure('INVALID_ENVELOPE', formatIssues(parsed.error.issues));
  }

  const command = parsed.data;

  if (options.runId !== undefined && command.runId !== options.runId) {
    return failure('RUN_MISMATCH', `Command runId "${command.runId}" does not match run.`);
  }

  if (
    options.currentRevision !== undefined &&
    command.expectedRevision !== options.currentRevision
  ) {
    return failure(
      'STALE_REVISION',
      `Command expects revision ${command.expectedRevision}, current revision is ${options.currentRevision}.`,
      { path: 'expectedRevision' },
    );
  }

  if (command.payload !== undefined) {
    try {
      canonicalizeJson(command.payload);
    } catch (error) {
      const message = error instanceof CanonicalJsonError ? error.message : String(error);
      return failure('INVALID_ENVELOPE', `Command payload is not canonical JSON: ${message}`);
    }
  }

  const sizeIssue = envelopeSizeFailure('command', command, options.limits);
  if (sizeIssue) return sizeIssue;

  return { ok: true, command };
}

export interface DurableEventEnvelope {
  eventId: string;
  runId: string;
  eventType: string;
  correlation: string;
  payload?: unknown;
}

const durableEventEnvelopeSchema: z.ZodType<DurableEventEnvelope> = z
  .object({
    eventId: stableId,
    runId: stableId,
    eventType: stableId,
    correlation: z.string().min(1).max(256),
    payload: z.unknown().optional(),
  })
  .strict() as unknown as z.ZodType<DurableEventEnvelope>;

const FORBIDDEN_ACTOR_FIELDS = new Set([
  'actor',
  'actorId',
  'actorRole',
  'actorRoles',
  'authenticatedActor',
]);

export function validateDurableEventEnvelope(
  input: unknown,
  options: DurableEnvelopeOptions = {},
): { ok: true; event: DurableEventEnvelope } | DurableValidationFailure {
  if (typeof input === 'object' && input !== null && !Array.isArray(input)) {
    for (const key of Object.keys(input)) {
      if (FORBIDDEN_ACTOR_FIELDS.has(key)) {
        return failure(
          'FORGED_ACTOR',
          `Event body must not carry actor identity "${key}"; authenticate origin outside the kernel.`,
          { path: key },
        );
      }
    }
  }

  const parsed = durableEventEnvelopeSchema.safeParse(input);
  if (!parsed.success) {
    return failure('INVALID_ENVELOPE', formatIssues(parsed.error.issues));
  }

  const event = parsed.data;

  if (options.runId !== undefined && event.runId !== options.runId) {
    return failure('RUN_MISMATCH', `Event runId "${event.runId}" does not match run.`);
  }

  if (options.eventType !== undefined && event.eventType !== options.eventType) {
    return failure(
      'EVENT_TYPE_MISMATCH',
      `Event type "${event.eventType}" does not match expected "${options.eventType}".`,
    );
  }

  if (event.payload !== undefined) {
    try {
      canonicalizeJson(event.payload);
    } catch (error) {
      const message = error instanceof CanonicalJsonError ? error.message : String(error);
      return failure('INVALID_ENVELOPE', `Event payload is not canonical JSON: ${message}`);
    }
  }

  const sizeIssue = envelopeSizeFailure('event', event, options.limits);
  if (sizeIssue) return sizeIssue;

  return { ok: true, event };
}
