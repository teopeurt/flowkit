/**
 * Workflow module for the E9/E14 parity-vector generator. Workflow-safe imports
 * only (this file is the Temporal worker's `workflowsPath` bundle entry).
 *
 * Each exported `*Workflow` function wraps a `createFlowkitWorkflow` instance
 * built from the real TypeScript reference kernel in flowkit-hardening, with
 * registries interpreted from the shared scenario specs.
 *
 * E14 durable twins: every interpreter also has a `durable*` variant configured
 * with the kernel's own durable-state mechanism — Continue-As-New after every
 * drained command turn, resuming from the serialized interpreter execution
 * state (`resume.execution`, workflow.ts:122/632) — plus an `adaptState` marker
 * that tells the generator driver which activation is serving the current view
 * so persistence boundaries can be synchronized deterministically. The marker
 * is driver-only: it never reaches the recorded events (the driver's
 * `compactView` selects known fields).
 */
import { createFlowkitWorkflow, type FlowkitWorkflowConfig } from '/home/appadmin/workspace/flowkit-hardening/packages/temporal/src/workflow';
import { publishDefinition } from '/home/appadmin/workspace/flowkit-hardening/packages/temporal/src/snapshot';
import type { FlowkitWorkflowInput } from '/home/appadmin/workspace/flowkit-hardening/packages/temporal/src/contracts';

import { interpretRegistries } from './parity-specs';

/** Full-profile kernel vector `full-entry-and-sla` (entry, gates, SLA, notify). */
export const profileRegistries = interpretRegistries({
  policies: {
    // The test harness resolves human actors as employee-1 with role "employee".
    authorOnly: { rolesInclude: 'employee' },
  },
  guards: {
    hasContent: { factsEquals: ['commentAllowed', true] },
  },
  rules: {
    approveRule: { actions: ['submit', 'publish'] },
    classifyRule: { actions: ['submit', 'publish'] },
  },
  orchestrators: {
    fanOut: { agents: ['coder', 'tester'], maxTasks: 3, maxConcurrency: 2 },
  },
}) as any;

const durableOptions = (config: FlowkitWorkflowConfig): FlowkitWorkflowConfig => ({
  ...config,
  shouldContinueAsNew: () => true,
  adaptState: ({ state, input }) => ({ ...state, durableResumed: input.resume !== undefined }),
});

const queue = { activityTaskQueue: 'flowkit-parity' } as const;

const legacyReviewRegistries = interpretRegistries({
  policies: {
    allowSubmit: true,
    allowReturn: true,
    denyApprove: false,
  },
  guards: {
    guardOpen: { factsEquals: ['commentAllowed', true] },
    guardClosed: false,
  },
}) as any;

const legacyReviewInterpreter = createFlowkitWorkflow({ ...queue, registries: legacyReviewRegistries });
export async function legacyReviewWorkflow(input: FlowkitWorkflowInput) {
  return await legacyReviewInterpreter(input);
}

const durableLegacyReviewInterpreter = createFlowkitWorkflow(
  durableOptions({ ...queue, registries: legacyReviewRegistries }),
);
export async function durableLegacyReviewWorkflow(input: FlowkitWorkflowInput) {
  return await durableLegacyReviewInterpreter(input);
}

const entryRegistries = (ruleAction: string | undefined) =>
  interpretRegistries({
    policies: { employeeOnly: { rolesInclude: 'employee' } },
    guards: {
      commentAllowed: { factsEquals: ['commentAllowed', true] },
      autoAllowed: true,
    },
    rules: { auto: { actions: ['auto'], return: ruleAction } },
  }) as any;

const entryDeclineInterpreter = createFlowkitWorkflow({ ...queue, registries: entryRegistries(undefined) });
const entryReleaseInterpreter = createFlowkitWorkflow({ ...queue, registries: entryRegistries('auto') });
const entryMismatchInterpreter = createFlowkitWorkflow({ ...queue, registries: entryRegistries('self') });
export async function entryGuardDeniedWorkflow(input: FlowkitWorkflowInput) {
  return await entryDeclineInterpreter(input);
}
export async function entryRuleWorkflow(input: FlowkitWorkflowInput) {
  return await entryReleaseInterpreter(input);
}
export async function entryRuleKindMismatchWorkflow(input: FlowkitWorkflowInput) {
  return await entryMismatchInterpreter(input);
}

const durableEntryDeclineInterpreter = createFlowkitWorkflow(
  durableOptions({ ...queue, registries: entryRegistries(undefined) }),
);
const durableEntryReleaseInterpreter = createFlowkitWorkflow(
  durableOptions({ ...queue, registries: entryRegistries('auto') }),
);
const durableEntryMismatchInterpreter = createFlowkitWorkflow(
  durableOptions({ ...queue, registries: entryRegistries('self') }),
);
export async function durableEntryGuardDeniedWorkflow(input: FlowkitWorkflowInput) {
  return await durableEntryDeclineInterpreter(input);
}
export async function durableEntryRuleWorkflow(input: FlowkitWorkflowInput) {
  return await durableEntryReleaseInterpreter(input);
}
export async function durableEntryRuleKindMismatchWorkflow(input: FlowkitWorkflowInput) {
  return await durableEntryMismatchInterpreter(input);
}

const autoGatePolicies = interpretRegistries({
  policies: { reviewerOnly: { rolesInclude: 'reviewer' } },
}).policies;

const autoGateReleaseRegistries = {
  policies: autoGatePolicies,
  rules: {
    lowRisk: {
      actions: ['proceed'],
      run: (context: any) => (context.gatedOutput === 'ai:assess' ? 'proceed' : undefined),
    },
  },
} as any;

const autoGateDeclineRegistries = {
  policies: autoGatePolicies,
  rules: {
    lowRisk: {
      actions: ['proceed'],
      run: (context: any) => (context.gatedOutput === 'never-matches' ? 'proceed' : undefined),
    },
  },
} as any;

const autoGateReleaseInterpreter = createFlowkitWorkflow({ ...queue, registries: autoGateReleaseRegistries });
const autoGateDeclineInterpreter = createFlowkitWorkflow({ ...queue, registries: autoGateDeclineRegistries });
export async function autoGateReleaseWorkflow(input: FlowkitWorkflowInput) {
  return await autoGateReleaseInterpreter(input);
}
export async function autoGateDeclineWorkflow(input: FlowkitWorkflowInput) {
  return await autoGateDeclineInterpreter(input);
}

const durableAutoGateReleaseInterpreter = createFlowkitWorkflow(
  durableOptions({ ...queue, registries: autoGateReleaseRegistries }),
);
const durableAutoGateDeclineInterpreter = createFlowkitWorkflow(
  durableOptions({ ...queue, registries: autoGateDeclineRegistries }),
);
export async function durableAutoGateReleaseWorkflow(input: FlowkitWorkflowInput) {
  return await durableAutoGateReleaseInterpreter(input);
}
export async function durableAutoGateDeclineWorkflow(input: FlowkitWorkflowInput) {
  return await durableAutoGateDeclineInterpreter(input);
}

const slaRegistries = interpretRegistries({
  policies: { employeeOnly: { rolesInclude: 'employee' } },
}) as any;

const notifySlaInterpreter = createFlowkitWorkflow({ ...queue, registries: slaRegistries });
const actionSlaInterpreter = createFlowkitWorkflow({ ...queue, registries: slaRegistries });
export async function notifySlaWorkflow(input: FlowkitWorkflowInput) {
  return await notifySlaInterpreter(input);
}
export async function actionSlaWorkflow(input: FlowkitWorkflowInput) {
  return await actionSlaInterpreter(input);
}

const durableNotifySlaInterpreter = createFlowkitWorkflow(durableOptions({ ...queue, registries: slaRegistries }));
const durableActionSlaInterpreter = createFlowkitWorkflow(durableOptions({ ...queue, registries: slaRegistries }));
export async function durableNotifySlaWorkflow(input: FlowkitWorkflowInput) {
  return await durableNotifySlaInterpreter(input);
}
export async function durableActionSlaWorkflow(input: FlowkitWorkflowInput) {
  return await durableActionSlaInterpreter(input);
}

const orchestrateRegistries = interpretRegistries({
  policies: {
    managerOnly: { rolesInclude: 'manager' },
    anyone: true,
  },
  guards: { released: true },
  rules: {
    allClean: {
      actions: ['proceed'],
      allTasksCompleted: true,
      then: 'proceed',
    },
  },
  orchestrators: {
    build: { agents: ['coder', 'tester'], maxTasks: 3, maxConcurrency: 2 },
  },
}) as any;

const orchestrateInterpreter = createFlowkitWorkflow({ ...queue, registries: orchestrateRegistries });
export async function orchestrateWorkflow(input: FlowkitWorkflowInput) {
  return await orchestrateInterpreter(input);
}

const durableOrchestrateInterpreter = createFlowkitWorkflow(
  durableOptions({ ...queue, registries: orchestrateRegistries }),
);
export async function durableOrchestrateWorkflow(input: FlowkitWorkflowInput) {
  return await durableOrchestrateInterpreter(input);
}

// Same definition, fail-fast orchestrator registration: the first task failure
// cancels the in-flight sibling and no further task is launched.
const orchestrateFailFastRegistries = {
  ...orchestrateRegistries,
  orchestrators: {
    build: { agents: ['coder', 'tester'], maxTasks: 3, maxConcurrency: 2, failFast: true },
  },
} as any;

const orchestrateFailFastInterpreter = createFlowkitWorkflow({
  ...queue,
  registries: orchestrateFailFastRegistries,
});
export async function orchestrateFailFastWorkflow(input: FlowkitWorkflowInput) {
  return await orchestrateFailFastInterpreter(input);
}

const durableOrchestrateFailFastInterpreter = createFlowkitWorkflow(
  durableOptions({ ...queue, registries: orchestrateFailFastRegistries }),
);
export async function durableOrchestrateFailFastWorkflow(input: FlowkitWorkflowInput) {
  return await durableOrchestrateFailFastInterpreter(input);
}

const signalRegistries = interpretRegistries({
  policies: {
    reviewerOnly: { rolesInclude: 'reviewer' },
    schedulerOnly: { rolesInclude: 'scheduler' },
  },
}) as any;

const signalInterpreter = createFlowkitWorkflow({ ...queue, registries: signalRegistries });
export async function signalWorkflow(input: FlowkitWorkflowInput) {
  return await signalInterpreter(input);
}

const durableSignalInterpreter = createFlowkitWorkflow(durableOptions({ ...queue, registries: signalRegistries }));
export async function durableSignalWorkflow(input: FlowkitWorkflowInput) {
  return await durableSignalInterpreter(input);
}

const continueAsNewRegistries = interpretRegistries({
  policies: { employeeOnly: { rolesInclude: 'employee' } },
  guards: { guardOpen: { factsEquals: ['commentAllowed', true] } },
}) as any;

const continueAsNewInterpreter = createFlowkitWorkflow({
  ...queue,
  registries: continueAsNewRegistries,
});
export async function continueAsNewWorkflow(input: FlowkitWorkflowInput) {
  return await continueAsNewInterpreter(input);
}

const durableContinueAsNewInterpreter = createFlowkitWorkflow(
  durableOptions({ ...queue, registries: continueAsNewRegistries }),
);
export async function durableContinueAsNewWorkflow(input: FlowkitWorkflowInput) {
  return await durableContinueAsNewInterpreter(input);
}

const profileInterpreter = createFlowkitWorkflow({
  ...queue,
  registries: profileRegistries,
});
export async function profileEntrySlaWorkflow(input: FlowkitWorkflowInput) {
  return await profileInterpreter(input);
}

const durableProfileInterpreter = createFlowkitWorkflow(durableOptions({ ...queue, registries: profileRegistries }));
export async function durableProfileEntrySlaWorkflow(input: FlowkitWorkflowInput) {
  return await durableProfileInterpreter(input);
}

// The SLA-firing profile twin: the same definition, but the fan-out
// registration is limited to one concurrent subagent so the reference's task
// launch order (recorded in the orchestration summary) is deterministic.
const profileFireRegistries = {
  ...profileRegistries,
  orchestrators: { fanOut: { agents: ['coder', 'tester'], maxTasks: 3, maxConcurrency: 1 } },
} as any;

const profileFireInterpreter = createFlowkitWorkflow({ ...queue, registries: profileFireRegistries });
export async function profileSlaFireWorkflow(input: FlowkitWorkflowInput) {
  return await profileFireInterpreter(input);
}

const durableProfileFireInterpreter = createFlowkitWorkflow(
  durableOptions({ ...queue, registries: profileFireRegistries }),
);
export async function durableProfileSlaFireWorkflow(input: FlowkitWorkflowInput) {
  return await durableProfileFireInterpreter(input);
}

export const buildPublished = (definition: any) => publishDefinition({ definition });
