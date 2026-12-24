import { describe, expect, it } from 'bun:test';

import { createFlowkitTemporalRuntime } from './consumer-runtime';
import { publishDefinition } from './snapshot';
import type { FlowkitStateView } from './contracts';

const legacyDefinition = {
  id: 'legacy-phase6',
  version: 1,
  roles: ['employee'],
  initialStage: 'draft',
  stages: {
    draft: { actions: { submit: { to: 'done', policy: 'employeeOnly' } } },
    done: { final: true },
  },
};

const legacyPublished = publishDefinition({ definition: legacyDefinition });
const state: FlowkitStateView = {
  state: { stage: 'draft', status: 'draft', pendingRole: 'employee', tracks: {} },
  sequence: 0,
  stepResults: {},
  completed: false,
  nextActions: ['submit'],
};

function fakeWorkflowClient() {
  const starts: Array<Record<string, unknown>> = [];
  const updates: Array<{ name: string; updateId?: string; args?: unknown[] }> = [];
  const handle = {
    query: async () => state,
    executeUpdate: async (name: string, options: { updateId?: string; args?: unknown[] }) => {
      updates.push({ name, ...options });
      return state;
    },
  };

  return {
    starts,
    updates,
    workflow: {
      start: async (_type: unknown, options: Record<string, unknown>) => {
        starts.push(options);
        return handle;
      },
      getHandle: (_flowId: string) => handle,
    },
  };
}

describe('Phase 6 Temporal compatibility', () => {
  it('keeps the legacy published snapshot identity stable', () => {
    expect(legacyPublished.definitionHash).toBe(
      'sha256:bcb00927e8d862281a227c4c05f722008fc1fa3d8ec1d23e21921d179614a50d',
    );
    expect(Object.isFrozen(legacyPublished.definitionSnapshot)).toBe(true);
  });

  it('preserves legacy start, human action, and signal envelopes', async () => {
    const client = fakeWorkflowClient();
    const runtime = createFlowkitTemporalRuntime({
      client,
      taskQueue: 'legacy-task-queue',
      workflowType: 'legacyFlowkitWorkflow',
      healthProbe: async () => ({ ready: true, checkedAt: '2026-12-22T00:00:00.000Z' }),
    });

    await runtime.start({
      flowId: 'legacy-flow-1',
      published: legacyPublished,
      subject: { id: 'subject-1', organizationId: 'org-1' },
      operationId: 'start-1',
    });
    await runtime.act({ flowId: 'legacy-flow-1', action: 'submit', actorId: 'employee-1', operationId: 'act-1' });
    await runtime.signal({ flowId: 'legacy-flow-1', action: 'refresh', operationId: 'signal-1' });

    expect(client.starts).toEqual([{
      taskQueue: 'legacy-task-queue',
      workflowId: 'legacy-flow-1',
      args: [{ published: legacyPublished, subject: { id: 'subject-1', organizationId: 'org-1' } }],
    }]);
    expect(client.updates).toEqual([
      { name: 'applyAction', updateId: 'act-1', args: [{ action: 'submit', actorId: 'employee-1', comment: undefined }] },
      { name: 'applySignal', updateId: 'signal-1', args: [{ action: 'refresh', comment: undefined }] },
    ]);
  });

  it('rejects a durable extension that is outside the Temporal definition contract', () => {
    expect(() => publishDefinition({
      definition: {
        ...legacyDefinition,
        durable: { waitForEvent: { name: 'approval', deadline: '1h' } },
      } as never,
    })).toThrow();
  });

  it('does not claim portable wait, timer, cancellation, or capability-negotiation APIs', () => {
    const client = fakeWorkflowClient();
    const runtime = createFlowkitTemporalRuntime({
      client,
      taskQueue: 'legacy-task-queue',
      workflowType: 'legacyFlowkitWorkflow',
      healthProbe: async () => ({ ready: true, checkedAt: '2026-12-22T00:00:00.000Z' }),
    });

    expect('waitForEvent' in runtime).toBe(false);
    expect('sleepUntil' in runtime).toBe(false);
    expect('cancel' in runtime).toBe(false);
    expect('capabilities' in runtime).toBe(false);
  });
});