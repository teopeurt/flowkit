import { describe, expect, test } from 'bun:test';
import { readFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { createHash } from 'node:crypto';

import {
  buildInitialState,
  canonicalizeJson,
  transition,
  type EvaluationContext,
  type FlowDefinition,
  type FlowState,
  type GuardRegistry,
  type AuthorizationPolicyRegistry,
} from '@teopeurt/flowkit-core';

interface ContextVector {
  subject?: Record<string, unknown>;
  facts?: Record<string, unknown>;
  actor?: { id: string; roles: string[]; organizationId?: string };
  guards?: Record<string, boolean>;
  policies?: Record<string, boolean>;
}

interface VectorCase {
  id: string;
  kind: 'canonical-json' | 'initial-state' | 'transition' | 'snapshot-hash' | 'snapshot-tamper';
  input?: unknown;
  definition?: FlowDefinition;
  state?: FlowState;
  command?: { action: string; actorId?: string; payload?: Record<string, unknown> };
  context?: ContextVector;
  altered?: unknown;
  expect: unknown;
}

const vectors = JSON.parse(
  await readFile(resolve(import.meta.dir, 'fixtures/kernel-vectors.json'), 'utf8'),
) as { format: string; cases: VectorCase[] };

const toRegistries = (context: ContextVector = {}): EvaluationContext => {
  const guards: GuardRegistry = {};
  for (const [name, result] of Object.entries(context.guards ?? {})) {
    guards[name] = () => result;
  }
  const policies: AuthorizationPolicyRegistry = {};
  for (const [name, result] of Object.entries(context.policies ?? {})) {
    policies[name] = () => result;
  }

  return {
    ...(context.subject ? { subject: context.subject } : {}),
    ...(context.facts ? { facts: context.facts } : {}),
    ...(context.actor ? { actor: context.actor } : {}),
    guards,
    policies,
  };
};

const snapshotHash = (input: unknown): string =>
  `sha256:${createHash('sha256').update(canonicalizeJson(input)).digest('hex')}`;

describe('shared JSON kernel vectors', () => {
  test('vector file is frozen at format v1', () => {
    expect(vectors.format).toBe('flowkit.kernel-vector/v1');
    expect(vectors.cases.length).toBeGreaterThan(0);
  });

  for (const vector of vectors.cases) {
    test(vector.id, () => {
      if (vector.kind === 'canonical-json') {
        expect(canonicalizeJson(vector.input)).toBe(vector.expect);
        return;
      }

      if (vector.kind === 'snapshot-hash') {
        expect(snapshotHash(vector.input)).toBe(vector.expect);
        return;
      }

      if (vector.kind === 'snapshot-tamper') {
        expect(snapshotHash(vector.altered)).not.toBe(snapshotHash(vector.input));
        return;
      }

      if (vector.kind === 'initial-state') {
        expect(buildInitialState(vector.definition as FlowDefinition)).toEqual(vector.expect);
        return;
      }

      try {
        const outcome = transition(
          vector.definition as FlowDefinition,
          vector.state as FlowState,
          vector.command as { action: string },
          toRegistries(vector.context),
        );
        expect({ ok: true, ...outcome }).toEqual(vector.expect);
      } catch (error) {
        expect({
          ok: false,
          error: error instanceof Error ? error.name : String(error),
        }).toEqual(vector.expect);
      }
    });
  }

  test('the shared transition assertion rejects an altered expectation', () => {
    const vector = vectors.cases.find((candidate) => candidate.id === 'legal-submit')!;
    const outcome = transition(
      vector.definition as FlowDefinition,
      vector.state as FlowState,
      vector.command as { action: string },
      toRegistries(vector.context),
    );
    const actual = { ok: true, ...outcome };
    expect(actual).toEqual(vector.expect);
    const altered = structuredClone(vector.expect) as { state: { stage: string } };
    altered.state.stage = 'tampered';
    expect(() => expect(actual).toEqual(altered)).toThrow();
  });
});
