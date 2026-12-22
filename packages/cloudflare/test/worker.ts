import { WorkflowEntrypoint } from 'cloudflare:workers';
import { createCloudflareWorkflowEntrypoint } from '../src/index';
import definition from '../../../test/conformance/fixtures/portable-approval.json';

const attempts: Record<string, number> = {};
const effects: Array<Record<string, unknown>> = [];

const ApprovalWorkflow = createCloudflareWorkflowEntrypoint(WorkflowEntrypoint, {
  definition,
  handlerRegistryVersion: 'registry-v1',
  handlers: {
    'prepare.v1': async (input, context) => {
      attempts[context.activityId] = (attempts[context.activityId] ?? 0) + 1;
      if (attempts[context.activityId] === 1) throw new Error('transient prepare failure');
      return { prepared: input.request, attempt: attempts[context.activityId] };
    },
    'publish.v1': async (input, context) => {
      if ((input.prepared as { prepared?: string } | undefined)?.prepared === 'publish-timeout') {
        const error = new Error('injected publication timeout');
        error.name = 'WorkflowTimeoutError';
        throw error;
      }
      effects.push({ key: `${context.runId}:${context.activityId}`, input });
      return { published: true };
    },
  },
});

const fastExpiryDefinition = {
  ...definition,
  stages: {
    ...definition.stages,
    prepare: {
      ...definition.stages.prepare,
      operations: definition.stages.prepare.operations?.map((operation) =>
        operation.kind === 'waitForEvent' ? { ...operation, deadlineMs: 1000 } : operation,
      ),
    },
  },
} as any;
const FastApprovalWorkflow = createCloudflareWorkflowEntrypoint(WorkflowEntrypoint, {
  definition: fastExpiryDefinition,
  handlerRegistryVersion: 'registry-v1',
  handlers: {
    'prepare.v1': async (input, context) => {
      attempts[context.activityId] = (attempts[context.activityId] ?? 0) + 1;
      return { prepared: input.request, attempt: attempts[context.activityId] };
    },
    'publish.v1': async (input, context) => {
      effects.push({ key: `${context.runId}:${context.activityId}`, input });
      return { published: true };
    },
  },
});

export { ApprovalWorkflow, FastApprovalWorkflow };

export default {
  async fetch(request: Request, _env: any, ctx: any) {
    const url = new URL(request.url);
    const workflow = url.pathname.includes('expiry') ? ctx.exports.FastApprovalWorkflow : ctx.exports.ApprovalWorkflow;
    if (url.pathname === '/create' || url.pathname === '/create-expiry') {
      const body = await request.json();
      const instance = await workflow.create({ id: body.id, params: body.params });
      return Response.json({ id: instance.id });
    }
    if (url.pathname === '/status' || url.pathname === '/status-expiry') {
      const instance = await workflow.get(url.searchParams.get('id')!);
      return Response.json(await instance.status());
    }
    if (url.pathname === '/event' || url.pathname === '/event-expiry') {
      const instance = await workflow.get(url.searchParams.get('id')!);
      try {
        await instance.sendEvent({ type: 'approval.received', payload: await request.json() });
        return Response.json({ ok: true, binding: url.pathname === '/event-expiry' ? 'FastApprovalWorkflow' : 'ApprovalWorkflow' });
      } catch (error) {
        return Response.json({ ok: false, terminal: true, error: error instanceof Error ? error.message : String(error) }, { status: 409 });
      }
    }
    if (url.pathname === '/effects') return Response.json({ attempts, effects });
    return new Response('not found', { status: 404 });
  },
};
