import { describe, expect, test } from 'bun:test';
import { readFile } from 'node:fs/promises';
import { resolve } from 'node:path';

import Ajv from 'ajv';

import {
  DurableDefinitionYamlError,
  FLOW_DURABLE_DEFINITION_SCHEMA_PATH,
  parseDurableFlowYaml,
} from '../src/index';
import {
  serializeDurableDefinitionSchema,
  serializeFlowDefinitionSchema,
} from '../scripts/build-schema';

const packageRoot = resolve(import.meta.dir, '..');
const repoRoot = resolve(import.meta.dir, '../../..');
const approvalJsonPath = resolve(
  repoRoot,
  'test/conformance/fixtures/portable-approval.json',
);
const approvalYamlPath = resolve(
  repoRoot,
  'test/conformance/fixtures/portable-approval.yaml',
);

const readJson = async (path: string): Promise<unknown> =>
  JSON.parse(await readFile(path, 'utf8'));

describe('durable definition schema and YAML binding', () => {
  test('generated durable schema is committed exactly as generated', async () => {
    const committed = await readFile(
      resolve(packageRoot, FLOW_DURABLE_DEFINITION_SCHEMA_PATH),
      'utf8',
    );
    expect(committed).toBe(serializeDurableDefinitionSchema());
    expect(serializeDurableDefinitionSchema()).toBe(serializeDurableDefinitionSchema());
  });

  test('legacy flow definition schema remains byte-identical', async () => {
    const committed = await readFile(
      resolve(packageRoot, 'schema/flowdefinition.schema.json'),
      'utf8',
    );
    expect(committed).toBe(serializeFlowDefinitionSchema());
  });

  test('durable schema is strict and accepts the portable approval example', async () => {
    const schema = JSON.parse(serializeDurableDefinitionSchema()) as Record<string, unknown>;
    expect(schema.title).toBe('DurableDefinition');
    expect(schema.additionalProperties).toBe(false);

    const validate = new Ajv({ allErrors: true, strict: false }).compile(schema);
    const approval = await readJson(approvalJsonPath);

    expect({ errors: validate(approval) ? [] : validate.errors }).toEqual({ errors: [] });

    const unknown = { ...(approval as Record<string, unknown>), unexpected: true };
    expect(validate(unknown)).toBe(false);
  });

  test('YAML binding parses the portable approval example and rejects unknown fields', async () => {
    const approval = await readJson(approvalJsonPath);
    const source = await readFile(approvalYamlPath, 'utf8');

    expect(parseDurableFlowYaml(source)).toEqual(approval);

    expect(() =>
      parseDurableFlowYaml(source.replace('workflowId: approval', 'workflowId: approval\nunknownField: true')),
    ).toThrow(DurableDefinitionYamlError);
  });

  test('YAML binding rejects duplicate mapping keys at any depth', async () => {
    const source = await readFile(approvalYamlPath, 'utf8');

    expect(() =>
      parseDurableFlowYaml(source.replace('version: 1', 'version: 1\nversion: 2')),
    ).toThrow(/Duplicate mapping key "version"/);
    expect(() =>
      parseDurableFlowYaml(source.replace('deadlineMs: 60000', 'deadlineMs: 60000\n        deadlineMs: 60001')),
    ).toThrow(/Duplicate mapping key "deadlineMs"/);
  });
});
