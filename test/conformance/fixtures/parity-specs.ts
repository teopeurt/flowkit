/**
 * Shared scenario specification for the E9 parity generator. Workflow-safe
 * (no Temporal imports): imported both by the workflow module (to build the
 * real interpreters) and by the driver (to serialize the same specs into the
 * fixture so the Elixir parity test can mirror the registries exactly).
 */

export interface PolicySpec {
  rolesInclude?: string;
}
export type PolicyDsl = boolean | PolicySpec;

export interface GuardSpec {
  factsEquals?: [string, unknown];
}
export type GuardDsl = boolean | GuardSpec;

export interface RuleSpec {
  /** Constant action returned, when the rule always answers. */
  return?: string;
  /** Returns `then` when the gated output equals the given value (AI auto gates). */
  whenGatedOutput?: string;
  then?: string;
  /** Returns `then` when a non-empty task list is all-completed (orchestrate auto gates). */
  allTasksCompleted?: boolean;
  actions: string[];
}
export type RuleDsl = RuleSpec;

export interface OrchestratorSpec {
  agents: string[];
  maxTasks?: number;
  maxConcurrency?: number;
  /** Cancel in-flight and queued tasks when one fails (workflow.ts:317). */
  failFast?: boolean;
}

export interface RegistriesSpec {
  policies?: Record<string, PolicyDsl>;
  guards?: Record<string, GuardDsl>;
  rules?: Record<string, RuleDsl>;
  orchestrators?: Record<string, OrchestratorSpec>;
}

export interface OrchestrationConfig {
  plan: Array<{ id: string; agent: string; input?: unknown }>;
  taskMs: Record<string, number>;
  /** Task ids whose subagent activity fails (test-activities `failTasks`). */
  failTasks?: string[];
}

export interface ScenarioSpec {
  registries: RegistriesSpec;
  orchestration?: OrchestrationConfig;
}

/** Interprets the registry DSL into real predicate/rule functions (workflow side). */
export function interpretRegistries(spec: RegistriesSpec) {
  const policies: Record<string, (context: any) => boolean> = {};
  for (const [name, policy] of Object.entries(spec.policies ?? {})) {
    if (typeof policy === 'boolean') {
      policies[name] = () => policy;
    } else if (policy.rolesInclude !== undefined) {
      const role = policy.rolesInclude;
      policies[name] = (context) => context.actor?.roles.includes(role) ?? false;
    } else {
      throw new Error(`Unsupported policy spec for "${name}"`);
    }
  }

  const guards: Record<string, (context: any) => boolean> = {};
  for (const [name, guard] of Object.entries(spec.guards ?? {})) {
    if (typeof guard === 'boolean') {
      guards[name] = () => guard;
    } else if (guard.factsEquals !== undefined) {
      const [key, value] = guard.factsEquals;
      guards[name] = (context) => context.facts[key] === value;
    } else {
      throw new Error(`Unsupported guard spec for "${name}"`);
    }
  }

  const rules: Record<string, { actions: readonly string[]; run: (context: any) => string | undefined }> = {};
  for (const [name, rule] of Object.entries(spec.rules ?? {})) {
    rules[name] = {
      actions: rule.actions,
      run: (context) => {
        if (rule.allTasksCompleted !== undefined) {
          const tasks = context.tasks ?? [];
          return tasks.length > 0 && tasks.every((task: { status: string }) => task.status === 'completed')
            ? rule.then
            : undefined;
        }
        if (rule.whenGatedOutput !== undefined) {
          return context.gatedOutput === rule.whenGatedOutput ? rule.then : undefined;
        }
        return rule.return ?? undefined;
      },
    };
  }

  return { policies, guards, rules, orchestrators: spec.orchestrators ?? {} };
}

/* ------------------------------------------------------------------------ */
/* Definitions (workflow-safe data)                                           */
/* ------------------------------------------------------------------------ */

export const legacyReviewDefinition = {
  id: 'review-flow',
  version: 1,
  roles: ['author', 'reviewer'],
  initialStage: 'draft',
  stages: {
    draft: {
      pendingRole: 'author',
      actions: {
        submit: { to: 'review', kind: 'human', policy: 'allowSubmit', guards: ['guardOpen'] },
      },
    },
    review: {
      pendingRole: 'reviewer',
      actions: {
        return: { to: 'draft', kind: 'human', policy: 'allowReturn' },
        approve: { to: 'done', kind: 'human', policy: 'denyApprove', guards: ['guardClosed'] },
      },
    },
    done: { final: true },
  },
} as const;

export const entryDefinition = {
  id: 'entry-flow',
  version: 1,
  roles: ['employee'],
  initialStage: 'draft',
  stages: {
    draft: {
      pendingRole: 'employee',
      entry: [
        { kind: 'system', ref: 'prepare' },
        { kind: 'system', ref: 'notify' },
        { kind: 'ai', ref: 'summarize', gate: 'human' },
        { kind: 'rule', ref: 'auto' },
      ],
      actions: {
        self: { to: 'approved', policy: 'employeeOnly', guards: ['commentAllowed'] },
        auto: { to: 'approved', kind: 'system', guards: ['autoAllowed'] },
      },
    },
    approved: { final: true },
  },
} as const;

export const autoGateDefinition = {
  id: 'auto-gate-flow',
  version: 1,
  roles: ['reviewer'],
  initialStage: 'plan',
  stages: {
    plan: {
      pendingRole: 'reviewer',
      steady: true,
      entry: [{ kind: 'ai', ref: 'assess', gate: 'auto', decide: 'lowRisk' }],
      actions: {
        proceed: { to: 'done', kind: 'system' },
        approve: { to: 'done', policy: 'reviewerOnly' },
      },
    },
    done: { final: true },
  },
} as const;

export const slaDefinition = (escalate: { notify?: string; action?: string }) => ({
  id: 'sla-flow',
  version: 1,
  roles: ['employee', 'reminder'],
  initialStage: 'waiting',
  stages: {
    waiting: {
      pendingRole: 'employee',
      sla: { after: '1s', escalate },
      actions: {
        advance: { to: 'review', policy: 'employeeOnly' },
        self: { to: 'waiting', policy: 'employeeOnly' },
        expire: { to: 'expired', kind: 'system' },
      },
    },
    review: {
      sla: { after: '1s', escalate },
      actions: { self: { to: 'review', policy: 'employeeOnly' }, expire: { to: 'expired', kind: 'system' } },
    },
    expired: { final: true },
  },
});

export const orchestrateDefinition = {
  id: 'orchestrate-build',
  version: 1,
  roles: ['manager'],
  initialStage: 'work',
  stages: {
    work: {
      pendingRole: 'manager',
      steady: true,
      entry: [{ kind: 'orchestrate', ref: 'build', gate: 'auto', decide: 'allClean' }],
      actions: {
        proceed: { to: 'done', kind: 'system', guards: ['released'] },
        approve: { to: 'done', policy: 'managerOnly' },
        revisit: { to: 'work', policy: 'anyone' },
      },
    },
    done: { final: true },
  },
} as const;

/** Signal-origin commands: a `kind: 'signal'` action gated to the scheduler role. */
export const signalDefinition = {
  id: 'signal-flow',
  version: 1,
  roles: ['employee', 'scheduler', 'reviewer'],
  initialStage: 'draft',
  stages: {
    draft: {
      pendingRole: 'employee',
      actions: { submit: { to: 'review', kind: 'human' } },
    },
    review: {
      pendingRole: 'reviewer',
      actions: {
        approve: { to: 'done', kind: 'human', policy: 'reviewerOnly' },
        ping: { to: 'approved', kind: 'signal', policy: 'schedulerOnly' },
      },
    },
    approved: { final: true },
    done: { final: true },
  },
} as const;

/** Continue-As-New: entry steps and step results in two stages span one CAN boundary. */
export const continueAsNewDefinition = {
  id: 'can-flow',
  version: 1,
  roles: ['employee', 'reviewer'],
  initialStage: 'draft',
  stages: {
    draft: {
      pendingRole: 'employee',
      entry: [
        { kind: 'system', ref: 'prepare' },
        { kind: 'ai', ref: 'summarize', gate: 'human' },
      ],
      actions: { submit: { to: 'review', kind: 'human', guards: ['guardOpen'] } },
    },
    review: {
      pendingRole: 'reviewer',
      entry: [{ kind: 'system', ref: 'inspect' }],
      actions: { approve: { to: 'done', kind: 'human' } },
    },
    done: { final: true },
  },
} as const;
