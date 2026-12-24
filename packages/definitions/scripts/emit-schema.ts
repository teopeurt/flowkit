import { mkdir, writeFile } from 'node:fs/promises';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  FLOW_DEFINITION_SCHEMA_RELATIVE_PATH,
  FLOW_DURABLE_DEFINITION_SCHEMA_RELATIVE_PATH,
  serializeDurableDefinitionSchema,
  serializeFlowDefinitionSchema,
} from './build-schema';

const packageRoot = resolve(dirname(fileURLToPath(import.meta.url)), '..');

const writeSchema = async (relativePath: string, document: string): Promise<void> => {
  const target = resolve(packageRoot, relativePath);
  await mkdir(dirname(target), { recursive: true });
  await writeFile(target, document, 'utf8');
  process.stdout.write(`${relativePath} written (${document.length} bytes)\n`);
};

await writeSchema(FLOW_DEFINITION_SCHEMA_RELATIVE_PATH, serializeFlowDefinitionSchema());
await writeSchema(
  FLOW_DURABLE_DEFINITION_SCHEMA_RELATIVE_PATH,
  serializeDurableDefinitionSchema(),
);
