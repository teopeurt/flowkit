import { describe, expect, test } from 'bun:test';
import { readFile } from 'node:fs/promises';
import { resolve } from 'node:path';

import {
  PORTABLE_DURABLE_CAPABILITIES,
  validateDurableCommandEnvelope,
  validateDurableDefinition,
  validateDurableEventEnvelope,
} from '@teopeurt/flowkit-core';
import { parseDurableFlowYaml } from '@teopeurt/flowkit-definitions';

const fixture = async (name: string): Promise<unknown> =>
  JSON.parse(await readFile(resolve(import.meta.dir, 'fixtures', name), 'utf8'));

describe('phase 1 durable fixtures', () => {
  test('portable approval example is valid in JSON and YAML', async () => {
    const json = await fixture('portable-approval.json');
    const yamlSource = await readFile(
      resolve(import.meta.dir, 'fixtures/portable-approval.yaml'),
      'utf8',
    );
    const parsedYaml = parseDurableFlowYaml(yamlSource);

    expect(parsedYaml).toEqual(json);
    expect(validateDurableDefinition(json)).toEqual({ ok: true, definition: json });
    expect(validateDurableDefinition(parsedYaml)).toEqual({ ok: true, definition: json });
  });

  test('missing binding ref is rejected before run creation', async () => {
    expect(validateDurableDefinition(await fixture('negative/missing-ref.json'))).toMatchObject({
      ok: false,
      code: 'MISSING_BINDING_REF',
    });
  });

  test('unsupported capability names the missing capability', async () => {
    const result = validateDurableDefinition(
      await fixture('negative/unsupported-capability.json'),
      { supportedCapabilities: PORTABLE_DURABLE_CAPABILITIES },
    );

    expect(result).toMatchObject({
      ok: false,
      code: 'UNSUPPORTED_CAPABILITY',
      capability: 'synchronous-updates',
    });
  });

  test('oversize input is rejected under selected limits', async () => {
    expect(
      validateDurableDefinition(await fixture('negative/oversize-input.json'), {
        limits: { maxInputBytes: 1024 },
      }),
    ).toMatchObject({
      ok: false,
      code: 'INPUT_TOO_LARGE',
      limit: 'maxInputBytes',
      limitBytes: 1024,
    });
  });

  test('event envelopes reject forged actor fields', async () => {
    expect(validateDurableEventEnvelope(await fixture('negative/forged-actor.event.json'))).toMatchObject({
      ok: false,
      code: 'FORGED_ACTOR',
    });
  });

  test('command envelopes reject stale revisions', async () => {
    expect(
      validateDurableCommandEnvelope(await fixture('negative/stale-command.json'), {
        runId: 'run-1',
        currentRevision: 3,
      }),
    ).toMatchObject({
      ok: false,
      code: 'STALE_REVISION',
    });
  });

  test('valid command and event envelopes are accepted', async () => {
    expect(
      validateDurableCommandEnvelope(
        {
          operationId: 'op-2',
          runId: 'run-1',
          expectedRevision: 3,
          type: 'update',
          name: 'approve',
          payload: { approved: true },
        },
        { runId: 'run-1', currentRevision: 3 },
      ),
    ).toEqual({
      ok: true,
      command: {
        operationId: 'op-2',
        runId: 'run-1',
        expectedRevision: 3,
        type: 'update',
        name: 'approve',
        payload: { approved: true },
      },
    });

    expect(
      validateDurableEventEnvelope(
        {
          eventId: 'evt-2',
          runId: 'run-1',
          eventType: 'approval.received',
          correlation: 'run-1',
          payload: { approved: true },
        },
        { runId: 'run-1', eventType: 'approval.received' },
      ),
    ).toEqual({
      ok: true,
      event: {
        eventId: 'evt-2',
        runId: 'run-1',
        eventType: 'approval.received',
        correlation: 'run-1',
        payload: { approved: true },
      },
    });
  });
});
