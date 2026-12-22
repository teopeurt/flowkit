import { describe, expect, test } from 'bun:test';

import {
  DURABLE_DEFINITION_FORMAT,
  PORTABLE_DURABLE_LIMITS,
  RETENTION_PROFILES,
  canonicalizeJson,
  computeDurableDefinitionHash,
  resolveDurableLimits,
  validateDurableCommandEnvelope,
  validateDurableDefinition,
  validateDurableEventEnvelope,
  validateDurableRunPin,
  type DurableDefinition,
} from '@teopeurt/flowkit-core';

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
          onSuccess: 'done',
          onExpiry: 'expired',
        },
      ],
    },
    done: { terminal: true },
    expired: { terminal: true },
  },
  capabilities: ['durable-activities', 'retries', 'events', 'waits', 'timers', 'status'],
});

describe('phase 1b durable corrections', () => {
  test('uses Cloudflare-safe retention defaults and explicit paid overrides', () => {
    expect(PORTABLE_DURABLE_LIMITS.dedupeRetentionMs).toBe(3 * 24 * 60 * 60 * 1000);
    expect(PORTABLE_DURABLE_LIMITS.terminalRetentionMs).toBe(3 * 24 * 60 * 60 * 1000);
    expect(RETENTION_PROFILES.cloudflareFree.terminalRetentionMs).toBe(3 * 24 * 60 * 60 * 1000);
    expect(RETENTION_PROFILES.cloudflarePaid.terminalRetentionMs).toBe(7 * 24 * 60 * 60 * 1000);
    expect(resolveDurableLimits({ profile: 'cloudflarePaid', retentionDays: 30 })).toMatchObject({
      terminalRetentionMs: 30 * 24 * 60 * 60 * 1000,
      dedupeRetentionMs: 30 * 24 * 60 * 60 * 1000,
    });
    expect(() => resolveDurableLimits({ profile: 'cloudflareFree', retentionDays: 4 })).toThrow();
  });

  test('checks complete encoded envelope size including metadata', () => {
    const event = {
      eventId: 'evt-1',
      runId: 'run-1',
      eventType: 'approval.received',
      correlation: 'run-1',
      payload: { value: 'x'.repeat(200) },
    };
    const encodedEventBytes = new TextEncoder().encode(canonicalizeJson(event)).byteLength;
    expect(validateDurableEventEnvelope(event, { limits: { maxEventBytes: encodedEventBytes } })).toMatchObject({ ok: true });
    expect(validateDurableEventEnvelope(event, { limits: { maxEventBytes: encodedEventBytes - 1 } })).toMatchObject({
      ok: false,
      code: 'EVENT_TOO_LARGE',
    });
    const result = validateDurableEventEnvelope(event, { limits: { maxEventBytes: 200 } });
    expect(result).toMatchObject({ ok: false, code: 'EVENT_TOO_LARGE', limit: 'maxEventBytes' });
    expect('actualBytes' in result).toBe(true);

    const command = {
      operationId: 'op-1',
      runId: 'run-1',
      expectedRevision: 3,
      type: 'update' as const,
      name: 'approve',
      payload: { value: 'x'.repeat(200) },
    };
    expect(validateDurableCommandEnvelope(command, { limits: { maxCommandBytes: 200 } })).toMatchObject({
      ok: false,
      code: 'COMMAND_TOO_LARGE',
    });
  });

  test('verifies run pin hash against the canonical snapshot', () => {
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
    expect(validateDurableRunPin(pin)).toMatchObject({ ok: true, pin });
    expect(validateDurableRunPin({
      ...pin,
      definitionSnapshot: { ...snapshot, stages: { ...snapshot.stages, changed: { terminal: true } } },
    })).toMatchObject({
      ok: false,
      code: 'DEFINITION_HASH_MISMATCH',
    });
  });

  test('rejects binding paths that escape a declared result', () => {
    const invalid = definition();
    (invalid.stages.prepare.operations![0] as { input: Record<string, unknown> }).input = {
      request: { ref: '$.activities.prepare.result.unvalidated' },
    };
    expect(validateDurableDefinition(invalid)).toMatchObject({
      ok: false,
      code: 'INVALID_BINDING_REF',
    });
  });
});
