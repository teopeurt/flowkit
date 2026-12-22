import { constants } from 'node:fs';
import { open } from 'node:fs/promises';

import {
  validateDurableDefinition,
  type DurableDefinition,
} from '@teopeurt/flowkit-core';
import { isScalar, parseAllDocuments, visit } from 'yaml';

import { MAX_DEFINITION_BYTES } from './yaml';

export interface DurableDefinitionYamlIssue {
  path: string;
  message: string;
}

export class DurableDefinitionYamlError extends Error {
  constructor(
    readonly issues: readonly DurableDefinitionYamlIssue[],
    readonly sourceName?: string,
  ) {
    const header = sourceName === undefined ? '' : `${sourceName}: `;
    super(
      issues
        .map((issue) => `${header}${issue.path === '' ? '<root>' : issue.path} ${issue.message}`)
        .join('\n'),
    );
    this.name = 'DurableDefinitionYamlError';
  }
}

export class DurableDefinitionFileError extends Error {
  constructor(
    readonly path: string,
    readonly cause: unknown,
  ) {
    const detail = cause instanceof Error ? cause.message : String(cause);
    super(`Cannot read durable definition file "${path}": ${detail}`);
    this.name = 'DurableDefinitionFileError';
  }
}

const PARSE_OPTIONS = {
  merge: false,
  schema: 'yaml-1.1',
  uniqueKeys: false,
} as const;

const auditValue = (value: unknown, path: string): DurableDefinitionYamlIssue[] => {
  if (Array.isArray(value)) {
    return value.flatMap((item, index) => auditValue(item, `${path}[${index}]`));
  }

  if (typeof value !== 'object' || value === null) {
    return [];
  }

  const issues: DurableDefinitionYamlIssue[] = [];
  for (const [key, child] of Object.entries(value as Record<string, unknown>)) {
    const childPath = path === '' ? key : `${path}.${key}`;
    if (key === '<<') {
      issues.push({
        path: childPath,
        message: 'Merge keys (`<<`) are not allowed; declare every field explicitly.',
      });
      continue;
    }
    if (key === '__proto__') {
      issues.push({
        path: childPath,
        message: 'Key "__proto__" is not allowed; rename this key.',
      });
      continue;
    }
    issues.push(...auditValue(child, childPath));
  }
  return issues;
};

const duplicateKeyIssues = (
  document: ReturnType<typeof parseAllDocuments>[number],
): DurableDefinitionYamlIssue[] => {
  const issues: DurableDefinitionYamlIssue[] = [];
  visit(document, {
    Map(_key, node) {
      const seen = new Set<string>();
      for (const pair of node.items) {
        if (!isScalar(pair.key)) continue;
        const representation = pair.key.source ?? String(pair.key.value);
        if (seen.has(representation)) {
          issues.push({
            path: '<document>',
            message: `Duplicate mapping key "${representation}" is not allowed.`,
          });
        }
        seen.add(representation);
      }
    },
  });
  return issues;
};

export function parseDurableFlowYaml(
  source: string,
  options: { sourceName?: string } = {},
): DurableDefinition {
  const bytes = new TextEncoder().encode(source).byteLength;
  if (bytes > MAX_DEFINITION_BYTES) {
    throw new DurableDefinitionYamlError(
      [
        {
          path: '<document>',
          message: `Definitions are limited to 2 MiB (${MAX_DEFINITION_BYTES} bytes); this source is ${bytes} bytes.`,
        },
      ],
      options.sourceName,
    );
  }

  const documents = parseAllDocuments(source, PARSE_OPTIONS);
  const parseIssues: DurableDefinitionYamlIssue[] = [];
  for (const document of documents) {
    for (const error of document.errors) {
      parseIssues.push({ path: '<document>', message: error.message });
    }
  }
  if (parseIssues.length > 0) {
    throw new DurableDefinitionYamlError(parseIssues, options.sourceName);
  }

  const duplicateIssues = documents.flatMap(duplicateKeyIssues);
  if (duplicateIssues.length > 0) {
    throw new DurableDefinitionYamlError(duplicateIssues, options.sourceName);
  }

  if (documents.length === 0 || documents[0].contents === null) {
    throw new DurableDefinitionYamlError(
      [{ path: '<document>', message: 'The file contains no YAML document; a definition is required.' }],
      options.sourceName,
    );
  }

  if (documents.length > 1) {
    throw new DurableDefinitionYamlError(
      [{ path: '<document>', message: 'Multiple YAML documents are not allowed.' }],
      options.sourceName,
    );
  }

  let value: unknown;
  try {
    value = documents[0].toJS();
  } catch (error) {
    throw new DurableDefinitionYamlError(
      [
        {
          path: '<document>',
          message: error instanceof Error ? error.message : String(error),
        },
      ],
      options.sourceName,
    );
  }

  const structureIssues = auditValue(value, '');
  if (structureIssues.length > 0) {
    throw new DurableDefinitionYamlError(structureIssues, options.sourceName);
  }

  const result = validateDurableDefinition(value);
  if (!result.ok) {
    throw new DurableDefinitionYamlError(
      [
        {
          path: result.path ?? '<root>',
          message: `[${result.code}] ${result.message}`,
        },
      ],
      options.sourceName,
    );
  }

  return result.definition;
}

export async function loadDurableFlowFile(path: string): Promise<DurableDefinition> {
  let handle;
  try {
    handle = await open(path, constants.O_RDONLY | (constants.O_NONBLOCK ?? 0));
    const info = await handle.stat();
    if (!info.isFile()) {
      throw new DurableDefinitionFileError(path, new Error('not a regular file'));
    }
    if (info.size > MAX_DEFINITION_BYTES) {
      throw new DurableDefinitionYamlError(
        [
          {
            path: '<document>',
            message: `Definitions are limited to 2 MiB (${MAX_DEFINITION_BYTES} bytes).`,
          },
        ],
        path,
      );
    }
    return parseDurableFlowYaml(await handle.readFile({ encoding: 'utf8' }), {
      sourceName: path,
    });
  } catch (error) {
    if (error instanceof DurableDefinitionFileError || error instanceof DurableDefinitionYamlError) {
      throw error;
    }
    throw new DurableDefinitionFileError(path, error);
  } finally {
    await handle?.close();
  }
}
