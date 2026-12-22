import { describe, expect, test } from 'bun:test';

import {
  DURABLE_DEFINITION_FORMAT,
  PORTABLE_DURABLE_CAPABILITIES,
  PORTABLE_DURABLE_LIMITS,
  canonicalizeJson,
  computeDurableDefinitionHash,
  validateDurableCommandEnvelope,
  validateDurableDefinition,
  validateDurableEventEnvelope,
  validateDurableRunPin,
  type DurableDefinition,
} from './index';

const definition = (): DurableDefinition => ({
  format: DURABLE_DEFINITION_FORMAT,
  workflowId: 'approval',
  definitionId: 'approval-v1',
  version: 1,
  initialStage: 'prepare',
  stages: {
    prepare: {
      operations: [
        {
          kind: 'activity',
          id: 'prepare',
          handler: 'prepare.v1',
          input: { request: { ref: '$.input.request' } },
          retry: { maxAttempts: 2, backoffMs: 100, maxBackoffMs: 1000 },
          timeoutMs: 5000,
        },
        {
          kind: 'waitForEvent',
          id: 'approval',
          eventType: 'approval.received',
          correlation: { ref: '$.run.runId' },
          deadlineMs: 60_000,
          onSuccess: 'sleep',
          onExpiry: 'expired',
        },
      ],
    },
    sleep: {
      operations: [{ kind: 'sleep', id: 'cooldown', durationMs: 1000, next: 'publish' }],
    },
    publish: {
      operations: [
        {
          kind: 'activity',
          id: 'publish',
          handler: 'publish.v1',
          input: { prepared: { ref: '$.activities.prepare.result' } },
          retry: { maxAttempts: 1, backoffMs: 0, maxBackoffMs: 0 },
          timeoutMs: 5000,
        },
      ],
      terminal: true,
    },
    expired: { terminal: true },
  },
  capabilities: [...PORTABLE_DURABLE_CAPABILITIES],
});

describe('durable definition contract', () => {
  test('accepts a valid portable definition', () => {
    const value = definition();
    expect(validateDurableDefinition(value)).toEqual({ ok: true, definition: value });
  });

  test('rejects unknown fields and malformed operations strictly', () => {
    const withUnknown = { ...definition(), extra: true };
    expect(validateDurableDefinition(withUnknown)).toMatchObject({
      ok: false,
      code: 'INVALID_DEFINITION',
    });

    const badRetry = definition();
    (badRetry.stages.prepare.operations![0] as { retry: { maxBackoffMs: number } }).retry.maxBackoffMs = 1;
    expect(validateDurableDefinition(badRetry)).toMatchObject({
      ok: false,
      code: 'INVALID_DEFINITION',
    });
  });

  test('rejects missing binding refs and unknown stage targets', () => {
    const missing = definition();
    (missing.stages.publish.operations![0] as { input: Record<string, unknown> }).input = {
      prepared: { ref: '$.activities.missing.result' },
    };
    expect(validateDurableDefinition(missing)).toMatchObject({
      ok: false,
      code: 'MISSING_BINDING_REF',
    });

    const badStage = definition();
    (badStage.stages.sleep.operations![0] as { next: string }).next = 'nowhere';
    expect(validateDurableDefinition(badStage)).toMatchObject({
      ok: false,
      code: 'UNKNOWN_STAGE_REF',
    });
  });

  test('negotiates capabilities and required operation capabilities', () => {
    const unsupported = {
      ...definition(),
      capabilities: [...PORTABLE_DURABLE_CAPABILITIES, 'synchronous-updates'],
    };
    expect(
      validateDurableDefinition(unsupported, {
        supportedCapabilities: PORTABLE_DURABLE_CAPABILITIES,
      }),
    ).toMatchObject({
      ok: false,
      code: 'UNSUPPORTED_CAPABILITY',
      capability: 'synchronous-updates',
    });

    const missing = definition();
    missing.capabilities = ['durable-activities', 'retries', 'events', 'status'];
    expect(validateDurableDefinition(missing)).toMatchObject({
      ok: false,
      code: 'MISSING_CAPABILITY',
      capability: 'waits',
    });
  });

  test('enforces selected limits and reject invalid limits', () => {
    expect(
      validateDurableDefinition(definition(), { limits: { maxInputBytes: 1 } }),
    ).toMatchObject({
      ok: false,
      code: 'INPUT_TOO_LARGE',
      limit: 'maxInputBytes',
      limitBytes: 1,
    });

    expect(
      validateDurableDefinition(definition(), { limits: { maxInputBytes: 0 } }),
    ).toMatchObject({ ok: false, code: 'INVALID_LIMITS' });

    expect(PORTABLE_DURABLE_LIMITS.maxInputBytes).toBe(1024 * 1024);
  });

  test('pins are strict and must match their definition snapshot', () => {
    const snapshot = definition();
    const pin = {
      workflowId: snapshot.workflowId,
      runId: 'run-1',
      definitionId: snapshot.definitionId,
      definitionVersion: snapshot.version,
      definitionFormat: snapshot.format,
      definitionHash: computeDurableDefinitionHash(snapshot),
      handlerRegistryVersion: 'handlers-v1',
      definitionSnapshot: snapshot,
    };

    expect(validateDurableRunPin(pin)).toEqual({ ok: true, pin });

    expect(
      validateDurableRunPin({ ...pin, definitionVersion: 2 }),
    ).toMatchObject({ ok: false, code: 'INVALID_ENVELOPE' });
  });

  test('events reject forged actors and commands reject stale revisions', () => {
    expect(
      validateDurableEventEnvelope({
        eventId: 'evt-1',
        runId: 'run-1',
        eventType: 'approval.received',
        correlation: 'run-1',
        actorId: 'forged',
      }),
    ).toMatchObject({ ok: false, code: 'FORGED_ACTOR' });

    expect(
      validateDurableCommandEnvelope(
        {
          operationId: 'op-1',
          runId: 'run-1',
          expectedRevision: 2,
          type: 'update',
          name: 'approve',
        },
        { runId: 'run-1', currentRevision: 3 },
      ),
    ).toMatchObject({ ok: false, code: 'STALE_REVISION' });
  });

  test('canonical JSON sorts keys by UTF-16 code unit', () => {
    expect(canonicalizeJson({ b: 1, a: [2], é: 'x', '😀': 'y' })).toBe(
      '{"a":[2],"b":1,"é":"x","😀":"y"}',
    );
  });
});
