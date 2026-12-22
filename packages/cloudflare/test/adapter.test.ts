import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, test } from 'bun:test';
import { convertV4MiniflareOptions, Miniflare } from 'miniflare';
import {
  CLOUDFLARE_SUPPORTED_CAPABILITIES,
  CloudflareDuplicateEventError,
  CloudflareHandlerVersionError,
  CloudflareRunPinError,
  assertCloudflareDefinitionSupported,
  createCloudflareWorkflowEntrypoint,
  validateCloudflareEvent,
} from '../src/index';
import type { DurableDefinition } from '@teopeurt/flowkit-core';

const here = dirname(fileURLToPath(import.meta.url));
const fixturePath = resolve(here, '../../../test/conformance/fixtures/portable-approval.json');
const definition = JSON.parse(await readFile(fixturePath, 'utf8')) as DurableDefinition;
let bundledWorker: Uint8Array | undefined;

async function workerModule() {
  if (bundledWorker) return bundledWorker;
  const buildDir = await mkdtemp(resolve(tmpdir(), 'flowkit-cloudflare-build-'));
  try {
    const output = await Bun.build({
      entrypoints: [resolve(here, 'worker.ts')],
      outdir: buildDir,
      target: 'browser',
      format: 'esm',
      external: ['cloudflare:workers'],
    });
    if (!output.success) throw new Error(output.logs.map((log: { message: string }) => log.message).join('\n'));
    bundledWorker = await readFile(resolve(buildDir, 'worker.js'));
    return bundledWorker;
  } finally {
    await rm(buildDir, { recursive: true, force: true });
  }
}

const waitFor = async (fn: () => Promise<boolean>, timeoutMs = 10_000) => {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await fn()) return;
    await new Promise((resolvePromise) => setTimeout(resolvePromise, 50));
  }
  throw new Error('timed out waiting for workflow state');
};

async function makeMiniflare() {
  const dir = await mkdtemp(resolve(tmpdir(), 'flowkit-cloudflare-'));
  const worker = await workerModule();
  const mf = new Miniflare(convertV4MiniflareOptions({
    workers: [{
      name: 'flowkit-worker',
      modules: [{ type: 'ESModule', path: 'worker.js', contents: worker }],
      workflowExports: {
        ApprovalWorkflow: { name: 'approval' },
        FastApprovalWorkflow: { name: 'approval-fast' },
      },
      compatibilityDate: '2026-12-17',
    }],
    log: undefined,
  }));
  await mf.ready;
  return { dir, mf };
}

async function status(mf: Miniflare, id: string, expiry = false) {
  const response = await mf.dispatchFetch(new URL(`/${expiry ? 'status-expiry' : 'status'}?id=${encodeURIComponent(id)}`, await mf.ready));
  return response.json() as Promise<{ status: string; output?: unknown; error?: { name: string; message: string }; __LOCAL_DEV_STEP_OUTPUTS?: unknown[] }>;
}

async function fetchWorker(mf: Miniflare, path: string, init?: RequestInit) {
  return mf.dispatchFetch(new URL(path, await mf.ready), init);
}

async function effects(mf: Miniflare) {
  return (await (await fetchWorker(mf, '/effects')).json()) as { effects: { key: string }[] };
}

function controlledStep(events: unknown[], checkpoints = new Map<string, unknown>()) {
  return {
    checkpoints,
    async do<T>(name: string, _config: unknown, callback: (ctx: unknown) => Promise<T>) {
      if (checkpoints.has(name)) return checkpoints.get(name) as T;
      const value = await callback({ attempt: 1 });
      checkpoints.set(name, value);
      return value;
    },
    async waitForEvent() {
      const event = events.shift();
      if (event === undefined) throw Object.assign(new Error('suspended'), { name: 'Suspended' });
      return event;
    },
    async sleep() {},
    async sleepUntil() {},
  };
}

function repeatingTimerStep(names: string[]) {
  const checkpoints = new Map<string, unknown>();
  return {
    ...controlledStep([], checkpoints),
    async sleep(name: string) {
      names.push(name);
      if (names.length === 3) throw new Error('stop-loop');
    },
    async sleepUntil(name: string | number | Date) {
      names.push(String(name));
      if (names.length === 3) throw new Error('stop-loop');
    },
  };
}

describe('Cloudflare adapter preflight', () => {
  test('rejects unsupported requirements before a run is created', () => {
    expect(() => assertCloudflareDefinitionSupported({
      definition: { ...definition, capabilities: [...definition.capabilities, 'strict-deadline-ordering'] },
      handlerRegistryVersion: 'registry-v1',
      handlers: {},
      supportedCapabilities: CLOUDFLARE_SUPPORTED_CAPABILITIES,
    })).toThrow(/strict-deadline-ordering/);
    expect(() => assertCloudflareDefinitionSupported({
      definition,
      handlerRegistryVersion: 'registry-v1',
      handlers: {},
    })).toThrow(CloudflareHandlerVersionError);
    const inheritedHandlers = Object.create({ 'prepare.v1': () => ({}) }) as Record<string, never>;
    expect(() => assertCloudflareDefinitionSupported({
      definition,
      handlerRegistryVersion: 'registry-v1',
      handlers: inheritedHandlers,
    })).toThrow(CloudflareHandlerVersionError);
  });
});

describe('Cloudflare adapter controlled checkpoint semantics', () => {
  test('pins definition and handler registry across suspension and rejects upgrade replay', async () => {
    class Base {}
    const checkpoints = new Map<string, unknown>();
    const step = controlledStep([], checkpoints);
    const handlers = {
      'prepare.v1': async () => ({ prepared: true }),
      'publish.v1': async () => ({ published: true }),
    };
    const V1 = createCloudflareWorkflowEntrypoint(Base, {
      definition,
      handlerRegistryVersion: 'registry-v1',
      handlers,
      isWaitExpired: () => false,
    }) as any;
    await expect(new V1().run({ instanceId: 'upgrade-run', payload: { request: 'x' } }, step)).rejects.toThrow('suspended');

    const V2 = createCloudflareWorkflowEntrypoint(Base, {
      definition,
      handlerRegistryVersion: 'registry-v2',
      handlers,
      isWaitExpired: () => false,
    }) as any;
    await expect(new V2().run({ instanceId: 'upgrade-run', payload: { request: 'x' } }, controlledStep([], checkpoints))).rejects.toBeInstanceOf(CloudflareRunPinError);

    const Renamed = createCloudflareWorkflowEntrypoint(Base, {
      definition: { ...definition, definitionId: 'replacement' },
      handlerRegistryVersion: 'registry-v1',
      handlers,
      isWaitExpired: () => false,
    }) as any;
    await expect(new Renamed().run({ instanceId: 'upgrade-run', payload: { request: 'x' } }, controlledStep([], checkpoints))).rejects.toThrow(CloudflareRunPinError);
  });

  test('uses declared non-run correlation and rejects duplicate IDs across wait occurrences', async () => {
    class Base {}
    const nonRunIdDefinition = {
      ...definition,
      stages: {
        ...definition.stages,
        prepare: {
          ...definition.stages.prepare,
          operations: definition.stages.prepare.operations?.map((operation) =>
            operation.kind === 'waitForEvent'
              ? { ...operation, correlation: { ref: '$.input.correlation' } }
              : operation,
          ),
        },
      },
    } as DurableDefinition;
    const handlers = {
      'prepare.v1': async () => ({ prepared: true }),
      'publish.v1': async () => ({ published: true }),
    };
    const Workflow = createCloudflareWorkflowEntrypoint(Base, {
      definition: nonRunIdDefinition,
      handlerRegistryVersion: 'registry-v1',
      handlers,
    }) as any;
    const step = controlledStep([{
      eventId: 'event-non-run', runId: 'run-non-run', eventType: 'approval.received',
      correlation: 'customer-42', payload: { approved: true },
    }]);
    const result = await new Workflow().run({ instanceId: 'run-non-run', payload: { request: 'x', correlation: 'customer-42' } }, step);
    expect(result.status).toBe('complete');

    const duplicateDefinition = {
      ...definition,
      initialStage: 'first',
      stages: {
        first: { operations: [{ kind: 'waitForEvent', id: 'first-wait', eventType: 'approval.received', correlation: { ref: '$.input.correlation' }, deadlineMs: 1000, onSuccess: 'second', onExpiry: 'expired' }] },
        second: { operations: [{ kind: 'waitForEvent', id: 'second-wait', eventType: 'approval.received', correlation: { ref: '$.input.correlation' }, deadlineMs: 1000, onSuccess: 'done', onExpiry: 'expired' }] },
        done: { terminal: true },
        expired: { terminal: true },
      },
    } as DurableDefinition;
    const DuplicateWorkflow = createCloudflareWorkflowEntrypoint(Base, {
      definition: duplicateDefinition,
      handlerRegistryVersion: 'registry-v1',
      handlers: {},
    }) as any;
    const duplicate = {
      eventId: 'same-event', runId: 'duplicate-run', eventType: 'approval.received',
      correlation: 'customer-42', payload: { approved: true },
    };
    await expect(new DuplicateWorkflow().run(
      { instanceId: 'duplicate-run', payload: { correlation: 'customer-42' } },
      controlledStep([duplicate, duplicate]),
    )).rejects.toBeInstanceOf(CloudflareDuplicateEventError);
  });

  test('keeps repeated sleep and sleepUntil identities unique across a real loop', async () => {
    class Base {}
    const loopDefinition = {
      ...definition,
      initialStage: 'sleep-a',
      stages: {
        'sleep-a': { operations: [{ kind: 'sleep', id: 'timer-a', durationMs: 1, next: 'sleep-b' }] },
        'sleep-b': { operations: [{ kind: 'sleepUntil', id: 'timer-b', until: { ref: '$.input.until' }, next: 'sleep-a' }] },
      },
    } as DurableDefinition;
    const Workflow = createCloudflareWorkflowEntrypoint(Base, {
      definition: loopDefinition,
      handlerRegistryVersion: 'registry-v1',
      handlers: {},
    }) as any;
    const names: string[] = [];
    await expect(new Workflow().run(
      { instanceId: 'timer-loop', payload: { until: Date.now() + 1000 } },
      repeatingTimerStep(names),
    )).rejects.toThrow('stop-loop');
    expect(new Set(names).size).toBe(names.length);
  });
});

describe('Cloudflare adapter against real Miniflare Workflows', () => {
  test('retries with stable identity, reuses checkpoint, publishes once, and rejects wrong events', async () => {
    const { dir, mf } = await makeMiniflare();
    try {
      const id = 'approval-miniflare-1';
      const created = await fetchWorker(mf, '/create', {
        method: 'POST',
        body: JSON.stringify({ id, params: { request: 'portable-request' } }),
      });
      expect(created.status).toBe(200);
      await waitFor(async () => ((await status(mf, id)).__LOCAL_DEV_STEP_OUTPUTS?.length ?? 0) >= 2);

      expect(validateCloudflareEvent(
        { eventId: 'wrong', runId: id, eventType: 'approval.received', correlation: 'other', payload: {} },
        { runId: id, eventType: 'approval.received', correlation: id },
      )).toMatchObject({ ok: false, code: 'RUN_MISMATCH' });
      await fetchWorker(mf, `/event?id=${id}`, {
        method: 'POST',
        body: JSON.stringify({ eventId: 'approval-1', runId: id, eventType: 'approval.received', correlation: id, payload: { approved: true } }),
      });
      await waitFor(async () => (await status(mf, id)).status === 'complete');

      const completed = await status(mf, id);
      expect(completed.output).toMatchObject({ activities: { publish: { result: { published: true } } } });

      const competingId = 'approval-miniflare-competing';
      const effectsBeforeCompeting = (await effects(mf)).effects.length;
      await fetchWorker(mf, '/create-expiry', {
        method: 'POST',
        body: JSON.stringify({ id: competingId, params: { request: 'near-deadline' } }),
      });
      await waitFor(async () => ((await status(mf, competingId, true)).__LOCAL_DEV_STEP_OUTPUTS?.length ?? 0) >= 2);
      const preExpiryDelivery = await fetchWorker(mf, `/event-expiry?id=${competingId}`, {
        method: 'POST',
        body: JSON.stringify({ eventId: 'near-deadline-approval', runId: competingId, eventType: 'approval.received', correlation: competingId, payload: { approved: true } }),
      });
      expect(preExpiryDelivery.status).toBe(200);
      expect(await preExpiryDelivery.json()).toMatchObject({ ok: true, binding: 'FastApprovalWorkflow' });
      await waitFor(async () => (await status(mf, competingId, true)).status === 'complete');
      const competing = await status(mf, competingId, true);
      const competingStage = (competing.output as { stage?: string } | null)?.stage;
      expect(['publish', 'expired']).toContain(competingStage);
      const effectsAfterCompeting = (await effects(mf)).effects.length;
      expect(effectsAfterCompeting - effectsBeforeCompeting).toBe(competingStage === 'publish' ? 1 : 0);

      const expiryId = 'approval-miniflare-expiry';
      await fetchWorker(mf, '/create-expiry', {
        method: 'POST',
        body: JSON.stringify({ id: expiryId, params: { request: 'no-approval' } }),
      });
      await waitFor(async () => (await status(mf, expiryId, true)).status === 'complete');
      const expired = await status(mf, expiryId, true);
      expect(expired.output).toMatchObject({ status: 'complete', stage: 'expired' });
      expect((expired.output as any)?.activities?.publish).toBe(undefined);
      const lateDelivery = await fetchWorker(mf, `/event-expiry?id=${expiryId}`, {
        method: 'POST',
        body: JSON.stringify({ eventId: 'late-approval', runId: expiryId, eventType: 'approval.received', correlation: expiryId, payload: { approved: true } }),
      });
      expect([200, 409]).toContain(lateDelivery.status);
      if (lateDelivery.status === 200) {
        expect(await lateDelivery.json()).toMatchObject({ ok: true, binding: 'FastApprovalWorkflow' });
      } else {
        expect(await lateDelivery.json()).toMatchObject({ ok: false, terminal: true });
      }
      const afterLateApproval = await status(mf, expiryId, true);
      expect(afterLateApproval.status).toBe('complete');
      expect(afterLateApproval.output).toMatchObject({ status: 'complete', stage: 'expired' });

      const timeoutId = 'approval-miniflare-timeout';
      await fetchWorker(mf, '/create', {
        method: 'POST',
        body: JSON.stringify({ id: timeoutId, params: { request: 'publish-timeout' } }),
      });
      await waitFor(async () => ((await status(mf, timeoutId)).__LOCAL_DEV_STEP_OUTPUTS?.length ?? 0) >= 2);
      await fetchWorker(mf, `/event?id=${timeoutId}`, {
        method: 'POST',
        body: JSON.stringify({ eventId: 'approval-timeout', runId: timeoutId, eventType: 'approval.received', correlation: timeoutId, payload: { approved: true } }),
      });
      await waitFor(async () => (await status(mf, timeoutId)).status === 'errored');
      const publishTimeout = await status(mf, timeoutId);
      expect(publishTimeout.error).toMatchObject({
        name: 'Error',
        message: 'WorkflowTimeoutError: injected publication timeout',
      });
      expect(publishTimeout.output).toBe(null);
      const observed = await (await fetchWorker(mf, '/effects')).json() as {
        attempts: Record<string, number>;
        effects: { key: string }[];
      };
      expect(Object.entries(observed.attempts).filter(([key]) => key.startsWith(`${id}:`)).map(([, count]) => count)).toEqual([2]);
      const publishedByFirstRun = observed.effects.filter((effect) => effect.key.startsWith(`${id}:`));
      expect(publishedByFirstRun.length).toBe(1);

    } finally {
      await mf.dispose();
      await rm(dir, { recursive: true, force: true });
    }
  });
});
