import { describe, expect, test } from 'bun:test';
import {
  DURABLE_DEFINITION_FORMAT,
  validateDurableDefinition,
  type DurableDefinition,
} from '@teopeurt/flowkit-core';

const definition: DurableDefinition = {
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
  capabilities: ['durable-activities', 'retries', 'events', 'waits', 'timers', 'status'],
};

describe('phase 1 durable contract', () => {
  test('accepts the portable approval definition', () => {
    expect(validateDurableDefinition(definition)).toEqual({ ok: true, definition });
  });

  test('rejects unsupported capabilities before a run is created', () => {
    const result = validateDurableDefinition({
      ...definition,
      capabilities: [...definition.capabilities, 'synchronous-updates'],
    }, { supportedCapabilities: definition.capabilities });

    expect(result).toMatchObject({ ok: false, code: 'UNSUPPORTED_CAPABILITY' });
  });

  test('rejects an oversize input under the selected limits', () => {
    const result = validateDurableDefinition(definition, {
      limits: { maxInputBytes: 1 },
    });

    expect(result).toMatchObject({ ok: false, code: 'INPUT_TOO_LARGE' });
  });
});
