import { describe, expect, it } from 'bun:test';

import { createFlowkitConsumer } from './index.js';
import type { FlowkitActorRef, FlowkitStateView, PublishedFlowDefinition } from './index.js';

const definition: PublishedFlowDefinition = {
  definitionSnapshot: {
    id: 'legacy-phase6',
    version: 1,
    roles: ['employee'],
    initialStage: 'draft',
    stages: { draft: { actions: { submit: { to: 'done' } } }, done: { final: true } },
  },
  definitionHash: 'sha256:legacy-phase6',
};
const subject = { id: 'subject-1', organizationId: 'org-1' };
const actor: FlowkitActorRef = { id: 'browser-id', roles: ['employee'], organizationId: 'org-1' };
const state: FlowkitStateView = {
  state: { stage: 'draft', status: 'draft', pendingRole: 'employee', tracks: {} },
  sequence: 0,
  stepResults: {},
  completed: false,
  nextActions: ['submit'],
};

describe('Phase 6 consumer compatibility', () => {
  it('passes the configured snapshot unchanged and keeps the legacy facade narrow', async () => {
    let receivedDefinition: PublishedFlowDefinition | undefined;
    const consumer = createFlowkitConsumer({
      definition,
      runtime: {
        start: async (input) => { receivedDefinition = input.published; return state; },
        act: async () => state,
        signal: async () => state,
        get: async () => state,
        health: async () => ({ ready: true, checkedAt: '2026-12-22T00:00:00.000Z' }),
      },
      tasks: {} as never,
      actorResolver: { resolve: async () => actor },
      eligibility: { canWorkRole: async () => true },
      clock: { now: () => '2026-12-22T00:00:00.000Z' },
      views: { read: (view) => view, readByFlowId: async () => state },
    });

    await consumer.start({ flowId: 'legacy-flow', subject, actor, operationId: 'start-legacy' });

    expect(receivedDefinition).toBe(definition);
    expect('signal' in consumer).toBe(false);
    expect('waitForEvent' in consumer).toBe(false);
    expect('capabilities' in consumer).toBe(false);
  });
});