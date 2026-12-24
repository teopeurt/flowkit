/**
 * E9/E14 parity-vector generator.
 *
 * Runs the real TypeScript reference kernel (`createFlowkitWorkflow` from
 * flowkit-hardening/packages/temporal over the pure flowkit-core transition
 * kernel) under a Temporal TestWorkflowEnvironment, drives representative
 * FlowDefinition scenarios, and records the ordered observable outcomes
 * (stage-ready arming, entry steps, resolved commands, transitions with
 * notification intents, SLA notification intents, applied/rejected updates,
 * orchestration summaries, final state views) as the JSON fixture
 * `parity-outcomes.json` consumed by the Elixir executor's parity tests.
 *
 * Every scenario runs twice:
 * - scripted mode, the Temporal workflow running continuously in the test
 *   environment (the E12 scripted harness contract), recorded as the
 *   scenario's top-level `events`/`intents`/`orchestration`;
 * - durable mode (E14), the same scenario script against a `durable*` twin
 *   workflow configured with the kernel's own durable-state mechanism:
 *   Continue-As-New after every drained command turn, resuming from the
 *   serialized interpreter execution state (`resume.execution`). The driver
 *   synchronizes each persistence boundary (waiting for a resumed activation
 *   to serve the state query before the next op) and records the durable
 *   section's ordered events, orchestration summary and whether the kernel's
 *   resume path was exercised (`resumed`). The durable outcomes must equal the
 *   scripted ones — that equality is the E14 oracle.
 *
 * Run read-only against the reference worktree:
 *   cd /home/appadmin/workspace/flowkit-hardening/packages/temporal
 *   mise exec -- bun /home/appadmin/workspace/flowkit-elixir-plan/test/conformance/fixtures/generate-parity.ts
 */
import { TestWorkflowEnvironment } from '/home/appadmin/workspace/flowkit-hardening/packages/temporal/node_modules/@temporalio/testing';
import { Worker } from '/home/appadmin/workspace/flowkit-hardening/packages/temporal/node_modules/@temporalio/worker';

import { testActivities } from '/home/appadmin/workspace/flowkit-hardening/packages/temporal/src/testing/test-activities';

import {
  autoGateDefinition,
  continueAsNewDefinition,
  entryDefinition,
  legacyReviewDefinition,
  orchestrateDefinition,
  signalDefinition,
  slaDefinition,
  type RegistriesSpec,
  type OrchestrationConfig,
} from './parity-specs';
import {
  actionSlaWorkflow,
  autoGateDeclineWorkflow,
  autoGateReleaseWorkflow,
  buildPublished,
  continueAsNewWorkflow,
  durableActionSlaWorkflow,
  durableAutoGateDeclineWorkflow,
  durableAutoGateReleaseWorkflow,
  durableContinueAsNewWorkflow,
  durableEntryGuardDeniedWorkflow,
  durableEntryRuleKindMismatchWorkflow,
  durableEntryRuleWorkflow,
  durableLegacyReviewWorkflow,
  durableNotifySlaWorkflow,
  durableOrchestrateFailFastWorkflow,
  durableOrchestrateWorkflow,
  durableProfileEntrySlaWorkflow,
  durableProfileSlaFireWorkflow,
  durableSignalWorkflow,
  entryGuardDeniedWorkflow,
  entryRuleKindMismatchWorkflow,
  entryRuleWorkflow,
  legacyReviewWorkflow,
  notifySlaWorkflow,
  orchestrateFailFastWorkflow,
  orchestrateWorkflow,
  profileEntrySlaWorkflow,
  profileSlaFireWorkflow,
  signalWorkflow,
} from './parity-workflows';
import * as parityWorkflows from './parity-workflows';
import type { FlowkitWorkflowInput, OrchestrationTask } from '/home/appadmin/workspace/flowkit-hardening/packages/temporal/src/contracts';

const KERNEL_PROFILES = JSON.parse(
  await Bun.file('/home/appadmin/workspace/flowkit-elixir-plan/test/conformance/fixtures/kernel-profiles.json').text(),
);

const TASK_QUEUE = 'flowkit-parity';

interface CompactView {
  state: unknown;
  sequence: number;
  completed: boolean;
  nextActions: string[];
  slaArmed: boolean;
  stepResults: Record<string, unknown>;
}

const compactView = (view: any): CompactView => ({
  state: view.state,
  sequence: view.sequence,
  completed: view.completed,
  nextActions: view.nextActions,
  slaArmed: typeof view.slaDeadline === 'number',
  stepResults: view.stepResults,
});

const slaMs = (slaDeadline: number, envNow: number) => Math.round((slaDeadline - envNow) / 500) * 500;

interface Ctx {
  handle: any;
  env: any;
  events: Array<Record<string, unknown>>;
  ops: Array<Record<string, unknown>>;
  intents: Array<Record<string, unknown>>;
  /** Durable mode: the workflow persists its interpreter state via Continue-As-New. */
  durable: boolean;
  /** Durable mode: observed a resumed activation serving the workflow. */
  sawResume: boolean;
  /** Returned update views by update id (the prior-result replay source). */
  views: Record<string, CompactView & { state: any }>;
}

async function pollView(ctx: Ctx, pred: (view: any) => boolean): Promise<any> {
  const deadline = Date.now() + 15_000;
  for (;;) {
    const view = await ctx.handle.query('getState');
    if (pred(view) || Date.now() > deadline) return view;
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
}

/**
 * Durable-mode boundary synchronization: after a driver op, wait until a
 * resumed activation serves the state query (or the run closed), so the next
 * op cannot race the Continue-As-New draining window. In scripted mode this
 * is a no-op.
 */
async function syncResume(ctx: Ctx): Promise<void> {
  if (!ctx.durable) return;
  const deadline = Date.now() + 1_000;
  for (;;) {
    if (Date.now() > deadline) return;
    try {
      const view = await ctx.handle.query('getState');
      if (view.durableResumed === true) {
        ctx.sawResume = true;
        return;
      }
    } catch {
      // The run may be draining or already closed: keep polling until the
      // deadline, then let the next op proceed.
    }
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
}

/**
 * One command delivery (human update or signal): records the op, resolves or
 * rejects through the workflow's update handler and records the applied view.
 */
async function postCommand(
  ctx: Ctx,
  op: Record<string, unknown>,
  handler: string,
  command: Record<string, unknown>,
) {
  ctx.ops.push(op);
  try {
    const view = await ctx.handle.executeUpdate(handler, { updateId: op.updateId, args: [command] });
    const compact = compactView(view);
    ctx.views[op.updateId as string] = compact as CompactView & { state: any };
    ctx.events.push({ t: 'applied', updateId: op.updateId, view: compact });
    return view;
  } catch (error) {
    const cause = (error as { cause?: unknown }).cause;
    const message = cause instanceof Error ? cause.message : String(cause ?? (error as Error).message);
    ctx.events.push({ t: 'rejected', updateId: op.updateId, action: command.action, message });
    return undefined;
  } finally {
    await syncResume(ctx);
  }
}

async function apply(ctx: Ctx, updateId: string, action: string, comment?: string) {
  const op = comment === undefined ? { op: 'apply', updateId, action } : { op: 'apply', updateId, action, comment };
  const command = comment === undefined ? { action } : { action, comment };
  return await postCommand(ctx, op, 'applyAction', command);
}

/** A signal-origin command delivery (`applySignal`). */
async function signal(ctx: Ctx, updateId: string, action: string, extra?: { comment?: string; actorId?: string }) {
  const op = {
    op: 'signal',
    updateId,
    action,
    ...(extra?.comment === undefined ? {} : { comment: extra.comment }),
    ...(extra?.actorId === undefined ? {} : { actorId: extra.actorId }),
  };
  const command = {
    action,
    ...(extra?.comment === undefined ? {} : { comment: extra.comment }),
    // A caller-supplied actor id is an ingress hint only: the kernel strips it
    // before the context resolution for signal-origin envelopes.
    ...(extra?.actorId === undefined ? {} : { actorId: extra.actorId }),
  };
  return await postCommand(ctx, op, 'applySignal', command);
}

/** The consumer's idempotent replay: this operation ID already committed. */
const setPriorResult = (ctx: Ctx, fromUpdateId: string) => {
  ctx.ops.push({ op: 'set_prior_result', fromUpdateId });
  const view = ctx.views[fromUpdateId];
  if (!view) throw new Error(`no recorded view for prior result source "${fromUpdateId}"`);
  testActivities.priorResult = { state: view.state };
};

const clearPriorResult = (ctx: Ctx) => {
  ctx.ops.push({ op: 'clear_prior_result' });
  testActivities.priorResult = undefined;
};

/** Script marker: the SLA deadline fires (the reference timer escalates here). */
const slaExpire = (ctx: Ctx) => {
  ctx.ops.push({ op: 'sla_expire' });
};

/** Advances the test-environment clock so the armed SLA deadline fires (after arming settled). */
const fireSla = async (ctx: Ctx, epoch: number, milliseconds: number) => {
  ctx.ops.push({ op: 'sla_expire' });
  // Time-skipping only fires timers armed before the skip; wait for the epoch's arming first.
  await awaitArmed(ctx, epoch);
  await ctx.env.sleep(milliseconds);
  await syncResume(ctx);
};

const awaitArmed = async (ctx: Ctx, epoch: number) => {
  const deadline = Date.now() + 15_000;
  for (;;) {
    if (ctx.events.some((event) => event.t === 'stage_ready' && event.entryEpoch === epoch)) return;
    if (Date.now() > deadline) return;
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
};

/** Script marker: detached orchestrations run to completion (parked in the Elixir engine). */
const tickOrchestrations = async (ctx: Ctx, label: string) => {
  ctx.ops.push({ op: 'tick_orchestrations', label });
  await pollView(
    ctx,
    (view) =>
      Object.values(view.stepResults ?? {}).every(
        (step: any) => step.kind !== 'orchestrate' || step.status !== 'running',
      ),
  );
  await syncResume(ctx);
};

const waitPlanned = async (ctx: Ctx, key: string, taskCount: number) => {
  ctx.ops.push({ op: 'wait_planned', key });
  await pollView(ctx, (view) => ((view.stepResults ?? {})[key] as any)?.tasks?.length === taskCount);
  await syncResume(ctx);
};

/** The final state view, recorded after the durable persistence boundary settled. */
const finalView = async (ctx: Ctx) => {
  await syncResume(ctx);
  return compactView(await pollView(ctx, () => true));
};

const finish = async (ctx: Ctx, id: string) => {
  await syncResume(ctx);
  let outcome = await Promise.race([
    ctx.handle.result().then(() => 'completed'),
    new Promise((resolve) => setTimeout(() => resolve('timeout'), 500)),
  ]);
  if (outcome === 'timeout') {
    await ctx.handle.cancel();
    outcome = await ctx.handle.result().then(() => 'completed').catch(() => 'cancelled');
  }
  ctx.events.push({ t: outcome, id });
  const view = await ctx.handle.query('getState').catch(() => undefined);
  if (view) ctx.events.push({ t: 'final_view', view: compactView(view) });
};

interface Scenario {
  id: string;
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  workflow: any;
  /** The same interpreter configured to persist state via Continue-As-New. */
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  durableWorkflow: any;
  buildInput: () => any;
  registries: RegistriesSpec;
  orchestrationConfig?: OrchestrationConfig;
  orchestration?: Record<string, unknown>;
  /**
   * Run against the time-skipping test server (deterministic clock skips of
   * any size) instead of the dev server, whose `env.sleep` is a real sleep.
   * Required to fire long deadlines such as the profile vector's 72h SLA.
   */
  timeSkipping?: boolean;
  script: (ctx: Ctx) => Promise<void>;
}

const TASKS: OrchestrationTask[] = [
  { id: 't1', agent: 'coder', input: { n: 1 } },
  { id: 't2', agent: 'tester', input: { n: 2 } },
];

const input = (definition: any) => {
  const published = buildPublished(definition);
  return { published, subject: { id: 'parity-1', organizationId: 'org-1' } };
};

const buildPublished = (definition: any) => parityWorkflows.buildPublished(definition);
const profileEntrySlaDefinition: any = (
  KERNEL_PROFILES.cases as Array<{ id: string; input: { definition: any } }>
).find((entry) => entry.id === 'full-entry-and-sla')!.input.definition;

/** Registry DSL + orchestration controls, serialized verbatim into the fixture. */
const REG = {
  legacyReview: {
    policies: { allowSubmit: true, allowReturn: true, denyApprove: false },
    guards: { guardOpen: { factsEquals: ['commentAllowed', true] }, guardClosed: false },
  },
  entryDecline: {
    policies: { employeeOnly: { rolesInclude: 'employee' } },
    guards: { commentAllowed: { factsEquals: ['commentAllowed', true] }, autoAllowed: true },
    rules: { auto: { actions: ['auto'] } },
  },
  entryRelease: {
    policies: { employeeOnly: { rolesInclude: 'employee' } },
    guards: { commentAllowed: { factsEquals: ['commentAllowed', true] }, autoAllowed: true },
    rules: { auto: { actions: ['auto'], return: 'auto' } },
  },
  entryMismatch: {
    policies: { employeeOnly: { rolesInclude: 'employee' } },
    guards: { commentAllowed: { factsEquals: ['commentAllowed', true] }, autoAllowed: true },
    rules: { auto: { actions: ['auto'], return: 'self' } },
  },
  autoGateRelease: {
    policies: { reviewerOnly: { rolesInclude: 'reviewer' } },
    rules: { lowRisk: { actions: ['proceed'], whenGatedOutput: 'ai:assess', then: 'proceed' } },
  },
  autoGateDecline: {
    policies: { reviewerOnly: { rolesInclude: 'reviewer' } },
    rules: { lowRisk: { actions: ['proceed'], whenGatedOutput: 'never-matches', then: 'proceed' } },
  },
  sla: { policies: { employeeOnly: { rolesInclude: 'employee' } } },
  orchestrate: {
    policies: { managerOnly: { rolesInclude: 'manager' }, anyone: true },
    guards: { released: true },
    rules: { allClean: { actions: ['proceed'], allTasksCompleted: true, then: 'proceed' } },
    orchestrators: { build: { agents: ['coder', 'tester'], maxTasks: 3, maxConcurrency: 2 } },
  },
  orchestrateFailFast: {
    policies: { managerOnly: { rolesInclude: 'manager' }, anyone: true },
    guards: { released: true },
    rules: { allClean: { actions: ['proceed'], allTasksCompleted: true, then: 'proceed' } },
    orchestrators: {
      build: { agents: ['coder', 'tester'], maxTasks: 3, maxConcurrency: 2, failFast: true },
    },
  },
  signal: {
    policies: {
      reviewerOnly: { rolesInclude: 'reviewer' },
      schedulerOnly: { rolesInclude: 'scheduler' },
    },
  },
  can: {
    policies: { employeeOnly: { rolesInclude: 'employee' } },
    guards: { guardOpen: { factsEquals: ['commentAllowed', true] } },
  },
  profile: {
    policies: { authorOnly: { rolesInclude: 'employee' } },
    guards: { hasContent: { factsEquals: ['commentAllowed', true] } },
    rules: {
      approveRule: { actions: ['submit', 'publish'] },
      classifyRule: { actions: ['submit', 'publish'] },
    },
    orchestrators: { fanOut: { agents: ['coder', 'tester'], maxTasks: 3, maxConcurrency: 2 } },
  },
  // The SLA-firing profile scenario: one concurrent subagent so the recorded
  // task launch order is deterministic (the shared profile registration's
  // two-worker fan-out races, which made `started` ordering nondeterministic).
  profileFire: {
    policies: { authorOnly: { rolesInclude: 'employee' } },
    guards: { hasContent: { factsEquals: ['commentAllowed', true] } },
    rules: {
      approveRule: { actions: ['submit', 'publish'] },
      classifyRule: { actions: ['submit', 'publish'] },
    },
    orchestrators: { fanOut: { agents: ['coder', 'tester'], maxTasks: 3, maxConcurrency: 1 } },
  },
} satisfies Record<string, RegistriesSpec>;

const ORCH = { plan: TASKS, taskMs: { t1: 30, t2: 30 } } satisfies OrchestrationConfig;
const ORCH_SLOW = { plan: TASKS, taskMs: { t1: 2000, t2: 2000 } } satisfies OrchestrationConfig;
// Fail-fast: t1 fails at 30ms while t2 is in flight; failFast cancels t2.
const ORCH_FAIL = { plan: TASKS, taskMs: { t1: 30, t2: 2000 }, failTasks: ['t1'] } satisfies OrchestrationConfig;

const scenarios: Scenario[] = [
  {
    id: 'legacy-review-flow',
    workflow: legacyReviewWorkflow,
    durableWorkflow: durableLegacyReviewWorkflow,
    buildInput: () => input(legacyReviewDefinition),
    registries: REG.legacyReview,
    async script(ctx) {
      await apply(ctx, 'op-submit', 'submit', 'ok');
      await apply(ctx, 'op-return', 'return', 'ok');
      await apply(ctx, 'op-submit-2', 'submit', 'blocked');
      await apply(ctx, 'op-submit-3', 'submit', 'ok');
      await apply(ctx, 'op-approve', 'approve', 'unauthorized');
      await apply(ctx, 'op-cancel', 'cancel');
      await finish(ctx, 'legacy-review-flow');
    },
  },
  {
    id: 'profile-entry-sla',
    workflow: profileEntrySlaWorkflow,
    durableWorkflow: durableProfileEntrySlaWorkflow,
    buildInput: () => input(profileEntrySlaDefinition),
    registries: REG.profile,
    orchestrationConfig: ORCH,
    orchestration: ORCH,
    async script(ctx) {
      await waitPlanned(ctx, '0:3', TASKS.length);
      await tickOrchestrations(ctx, 'initial');
      await apply(ctx, 'op-submit', 'submit', 'ok');
      // The vector's 72h SLA is armed here (stage_ready) and asserted; firing an
      // escalation for it would need a 72h test-server clock skip, which the
      // ephemeral server cannot advance. SLA firing is covered by the dedicated
      // 1s sla-notify / sla-action scenarios below.
      await finish(ctx, 'profile-entry-sla');
    },
  },
  {
    id: 'entry-guard-denied',
    workflow: entryGuardDeniedWorkflow,
    durableWorkflow: durableEntryGuardDeniedWorkflow,
    buildInput: () => input(entryDefinition),
    registries: REG.entryDecline,
    async script(ctx) {
      await pollView(ctx, (view) => Object.keys(view.stepResults ?? {}).length >= 4);
      await apply(ctx, 'op-self-blocked', 'self', 'blocked');
      await apply(ctx, 'op-self-ok', 'self', 'ok');
      await finish(ctx, 'entry-guard-denied');
    },
  },
  {
    id: 'entry-rule-release',
    workflow: entryRuleWorkflow,
    durableWorkflow: durableEntryRuleWorkflow,
    buildInput: () => input(entryDefinition),
    registries: REG.entryRelease,
    async script(ctx) {
      await finish(ctx, 'entry-rule-release');
    },
  },
  {
    id: 'entry-rule-kind-mismatch',
    workflow: entryRuleKindMismatchWorkflow,
    durableWorkflow: durableEntryRuleKindMismatchWorkflow,
    buildInput: () => input(entryDefinition),
    registries: REG.entryMismatch,
    async script(ctx) {
      await pollView(ctx, (view) => Object.keys(view.stepResults ?? {}).length >= 4);
      ctx.events.push({ t: 'final_view', view: await finalView(ctx) });
      await ctx.handle.cancel();
    },
  },
  {
    id: 'auto-gate-release',
    workflow: autoGateReleaseWorkflow,
    durableWorkflow: durableAutoGateReleaseWorkflow,
    buildInput: () => input(autoGateDefinition),
    registries: REG.autoGateRelease,
    async script(ctx) {
      await finish(ctx, 'auto-gate-release');
    },
  },
  {
    id: 'auto-gate-decline',
    workflow: autoGateDeclineWorkflow,
    durableWorkflow: durableAutoGateDeclineWorkflow,
    buildInput: () => input(autoGateDefinition),
    registries: REG.autoGateDecline,
    async script(ctx) {
      await pollView(ctx, (view) => (view.stepResults?.['0:0'] as any)?.status === 'completed');
      ctx.events.push({ t: 'final_view', view: await finalView(ctx) });
      await ctx.handle.cancel();
    },
  },
  {
    id: 'sla-notify',
    workflow: notifySlaWorkflow,
    durableWorkflow: durableNotifySlaWorkflow,
    buildInput: () => input(slaDefinition({ notify: 'reminder' })),
    registries: REG.sla,
    async script(ctx) {
      const notified = (epoch: number) =>
        pollView(ctx, () => ctx.intents.some((n) => n.operationKey === `sla:${epoch}`));
      await fireSla(ctx, 0, 2000);
      await notified(0);
      await apply(ctx, 'op-advance', 'advance', 'ok');
      await fireSla(ctx, 1, 2000);
      await notified(1);
      await apply(ctx, 'op-self', 'self', 'ok');
      await fireSla(ctx, 2, 2000);
      await notified(2);
      await ctx.handle.cancel();
    },
  },
  {
    id: 'sla-action',
    workflow: actionSlaWorkflow,
    durableWorkflow: durableActionSlaWorkflow,
    buildInput: () => input(slaDefinition({ action: 'expire' })),
    registries: REG.sla,
    async script(ctx) {
      await fireSla(ctx, 0, 2000);
      await finish(ctx, 'sla-action');
    },
  },
  {
    id: 'orchestrate-auto',
    workflow: orchestrateWorkflow,
    durableWorkflow: durableOrchestrateWorkflow,
    buildInput: () => input(orchestrateDefinition),
    registries: REG.orchestrate,
    orchestrationConfig: ORCH,
    orchestration: ORCH,
    async script(ctx) {
      await tickOrchestrations(ctx, 'initial');
      await finish(ctx, 'orchestrate-auto');
    },
  },
  {
    id: 'orchestrate-superseded',
    workflow: orchestrateWorkflow,
    durableWorkflow: durableOrchestrateWorkflow,
    buildInput: () => input(orchestrateDefinition),
    registries: REG.orchestrate,
    orchestrationConfig: ORCH_SLOW,
    orchestration: ORCH_SLOW,
    async script(ctx) {
      await waitPlanned(ctx, '0:0', TASKS.length);
      await apply(ctx, 'op-revisit', 'revisit', 'ok');
      await tickOrchestrations(ctx, 'second');
      await finish(ctx, 'orchestrate-superseded');
    },
  },
  {
    id: 'signal-commands',
    workflow: signalWorkflow,
    durableWorkflow: durableSignalWorkflow,
    buildInput: () => input(signalDefinition),
    registries: REG.signal,
    async script(ctx) {
      await apply(ctx, 'op-submit', 'submit', 'ok');
      // An untrusted signal resolves no actor: the organization fence rejects.
      await signal(ctx, 'op-untrusted-signal', 'ping');
      // A trusted signal whose actor resolves to the wrong organization
      // (the consumer trusts the literal "cross-org-signal" operation id).
      await signal(ctx, 'cross-org-signal', 'ping');
      // A trusted signal targeting a human-kind action fails the kind gate.
      await signal(ctx, 'op-signal-approve', 'approve');
      // A trusted signal (literal "trusted-signal" operation id): the
      // caller-supplied actor id is stripped (ingress hint only), the context
      // actor authorizes the signal-kind action and the transition completes
      // the run.
      await signal(ctx, 'trusted-signal', 'ping', { actorId: 'impersonator' });
      await finish(ctx, 'signal-commands');
    },
  },
  {
    id: 'prior-result-replay',
    workflow: legacyReviewWorkflow,
    durableWorkflow: durableLegacyReviewWorkflow,
    buildInput: () => input(legacyReviewDefinition),
    registries: REG.legacyReview,
    async script(ctx) {
      await apply(ctx, 'op-submit', 'submit', 'ok');
      // The consumer reports this operation ID already committed: the
      // interpreter restores the recorded state and resolves the update
      // without re-evaluating policy or transition. The replay delivery
      // carries an action that is valid for the recorded state, so the kind
      // gate passes and the short-circuit is what skips the transition.
      setPriorResult(ctx, 'op-submit');
      await apply(ctx, 'op-return-replay', 'return', 'ok');
      clearPriorResult(ctx);
      // A live command from the restored state transitions normally.
      await apply(ctx, 'op-return', 'return', 'ok');
      await apply(ctx, 'op-submit-2', 'submit', 'blocked');
      await finish(ctx, 'prior-result-replay');
    },
  },
  {
    id: 'continue-as-new',
    workflow: continueAsNewWorkflow,
    durableWorkflow: durableContinueAsNewWorkflow,
    buildInput: () => input(continueAsNewDefinition),
    registries: REG.can,
    async script(ctx) {
      await pollView(ctx, (view) => Object.keys(view.stepResults ?? {}).length >= 2);
      await apply(ctx, 'op-submit', 'submit', 'ok');
      await pollView(ctx, (view) => ((view.stepResults ?? {})['1:0'] as any)?.status === 'completed');
      await apply(ctx, 'op-approve', 'approve', 'ok');
      await finish(ctx, 'continue-as-new');
    },
  },
  {
    id: 'orchestrate-fail-fast',
    workflow: orchestrateFailFastWorkflow,
    durableWorkflow: durableOrchestrateFailFastWorkflow,
    buildInput: () => input(orchestrateDefinition),
    registries: REG.orchestrateFailFast,
    orchestrationConfig: ORCH_FAIL,
    orchestration: ORCH_FAIL,
    async script(ctx) {
      await waitPlanned(ctx, '0:0', TASKS.length);
      // t1 fails while t2 is in flight: failFast cancels t2, the synthesis
      // still runs over the degraded statuses and the gate leaves the stage
      // to a human.
      await tickOrchestrations(ctx, 'initial');
      await finish(ctx, 'orchestrate-fail-fast');
    },
  },
  {
    id: 'profile-sla-fire',
    workflow: profileSlaFireWorkflow,
    durableWorkflow: durableProfileSlaFireWorkflow,
    buildInput: () => input(profileEntrySlaDefinition),
    registries: REG.profileFire,
    orchestrationConfig: ORCH,
    orchestration: ORCH,
    // The 72h deadline fires through the time-skipping test server; the dev
    // server's env.sleep is a real sleep (probed E9: skips ≥30s never fire).
    timeSkipping: true,
    async script(ctx) {
      await waitPlanned(ctx, '0:3', TASKS.length);
      await tickOrchestrations(ctx, 'initial');
      await apply(ctx, 'op-submit', 'submit', 'ok');
      // Fire the review stage's armed 72h SLA deterministically: the
      // notification intent lands and the escalation publishes the run.
      await fireSla(ctx, 1, 259_200_000);
      await finish(ctx, 'profile-sla-fire');
    },
  },
];

/* ------------------------------------------------------------------------ */
/* Execution                                                                  */
/* ------------------------------------------------------------------------ */

interface ScenarioRecord {
  id: string;
  definition: unknown;
  subject: unknown;
  registries: unknown;
  orchestrationConfig: unknown;
  ops: Array<Record<string, unknown>>;
  events: Array<Record<string, unknown>>;
  intents: Array<Record<string, unknown>>;
  orchestration: Record<string, unknown>;
  durable: {
    /** The kernel's durable-state path (Continue-As-New) was exercised. */
    resumed: boolean;
    events: Array<Record<string, unknown>>;
    orchestration: Record<string, unknown>;
  };
}

const results: ScenarioRecord[] = [];
const workflowsPath = new URL('./parity-workflows.ts', import.meta.url).pathname;

/**
 * One full kernel run of a scenario against the given workflow (scripted or
 * durable twin). Observation wrappers record every observable event in the
 * exact order the reference interpreter produced it.
 */
async function runScenario(scenario: Scenario, workflow: any, durable: boolean) {
  testActivities.reset();
  if (scenario.orchestration) Object.assign(testActivities.orchestration, scenario.orchestration);

  const events: Array<Record<string, unknown>> = [];
  const ops: Array<Record<string, unknown>> = [];
  const intents: Array<Record<string, unknown>> = [];

  const original = {
    recordStageReady: testActivities.recordStageReady,
    executeSystemStep: testActivities.executeSystemStep,
    executeAiStep: testActivities.executeAiStep,
    resolveActionContext: testActivities.resolveActionContext,
    recordTransition: testActivities.recordTransition,
    dispatchNotification: testActivities.dispatchNotification,
  };
  testActivities.recordStageReady = async (inputParameter) => {
    events.push({
      t: 'stage_ready',
      entryEpoch: inputParameter.entryEpoch,
      slaMs: slaMs(inputParameter.slaDeadline ?? Date.now(), Date.now()),
    });
    await original.recordStageReady(inputParameter);
  };
  testActivities.executeSystemStep = async (inputParameter) => {
    events.push({
      t: 'system_step',
      entryEpoch: inputParameter.entryEpoch,
      stepIndex: inputParameter.stepIndex,
      ref: inputParameter.ref,
    });
    return await original.executeSystemStep(inputParameter);
  };
  testActivities.executeAiStep = async (inputParameter) => {
    events.push({
      t: 'ai_step',
      entryEpoch: inputParameter.entryEpoch,
      stepIndex: inputParameter.stepIndex,
      ref: inputParameter.ref,
    });
    return await original.executeAiStep(inputParameter);
  };
  testActivities.resolveActionContext = async (inputParameter) => {
    const resolution: Record<string, unknown> = { origin: inputParameter.origin };
    if (inputParameter.command.actorId !== undefined) resolution.actorId = inputParameter.command.actorId;
    events.push({ t: 'command_resolved', ...resolution });
    return await original.resolveActionContext(inputParameter);
  };
  testActivities.recordTransition = async (inputParameter) => {
    events.push({
      t: 'transition',
      operationId: inputParameter.operationId,
      origin: inputParameter.origin,
      sequence: inputParameter.sequence,
      command: { action: inputParameter.command.action, actorId: inputParameter.command.actorId },
      previousState: inputParameter.previousState,
      nextState: inputParameter.nextState,
      transition: inputParameter.transition,
      notifications: inputParameter.notifications ?? [],
    });
    return await original.recordTransition(inputParameter);
  };
  testActivities.dispatchNotification = async (inputParameter) => {
    intents.push({
      operationKey: inputParameter.operationKey,
      template: inputParameter.notification.template,
      channels: inputParameter.notification.channels,
      ...(inputParameter.notification.to === undefined ? {} : { to: inputParameter.notification.to }),
    });
    events.push({
      t: 'sla_notification',
      operationKey: inputParameter.operationKey,
      template: inputParameter.notification.template,
      channels: inputParameter.notification.channels,
    });
    await original.dispatchNotification(inputParameter);
  };

  const env = await (scenario.timeSkipping
    ? TestWorkflowEnvironment.createTimeSkipping()
    : TestWorkflowEnvironment.createLocal());
  const published = scenario.buildInput();
  const views: Record<string, CompactView & { state: any }> = {};
  let summary: Record<string, unknown>;
  let resumed = false;
  try {
    const worker = await Worker.create({
      connection: env.nativeConnection,
      taskQueue: TASK_QUEUE,
      workflowsPath,
      activities: testActivities,
    });
    const runPromise = worker.run();
    try {
      const handle = await env.client.workflow.start(workflow, {
        taskQueue: TASK_QUEUE,
        workflowId: `flowkit-parity-${scenario.id}${durable ? '-durable' : ''}`,
        args: [published],
      });
      const ctx: Ctx = { handle, env, events, ops, intents, durable, sawResume: false, views };
      await scenario.script(ctx);
      resumed = ctx.sawResume;
      summary = {
        planCalls: testActivities.orchestration.planCalls,
        started: [...testActivities.orchestration.started],
        synthesized: testActivities.orchestration.synthesized.map((list) => [...list]),
      };
    } finally {
      try {
        await worker.shutdown();
      } catch {
        // The worker may have already stopped.
      }
      await runPromise.catch(() => undefined);
    }
  } finally {
    await env.teardown();
    Object.assign(testActivities, original);
  }

  return { published, events, ops, intents, summary: summary!, resumed };
}

for (const scenario of scenarios) {
  const scripted = await runScenario(scenario, scenario.workflow, false);
  const durable = await runScenario(scenario, scenario.durableWorkflow, true);

  results.push({
    id: scenario.id,
    definition: scripted.published.published.definitionSnapshot,
    subject: scripted.published.subject,
    registries: scenario.registries,
    orchestrationConfig: scenario.orchestrationConfig ?? null,
    ops: scripted.ops,
    events: scripted.events,
    intents: scripted.intents,
    orchestration: scripted.summary,
    durable: {
      resumed: durable.resumed,
      events: durable.events,
      orchestration: durable.summary,
    },
  });
}

const fixture = {
  format: 'flowkit.parity-vector/v1',
  generatedFrom:
    'flowkit-hardening packages/temporal createFlowkitWorkflow (interpreter) + packages/core transition kernel, Temporal TestWorkflowEnvironment; per-scenario `durable` section through the kernel Continue-As-New resume path (E14)',
  /** The consumer activity the reference resolves every command context through. */
  resolveActionContext: {
    actorIdByCommand: { 'comment:unauthorized': 'manager-1', 'action:approve': 'manager-1' },
    actorRoles: { 'manager-1': ['manager'], 'employee-1': ['employee'] },
    actorOrganizationId: 'org-1',
    wrongTenantOrganizationId: 'org-2',
    wrongTenantComment: 'wrong-tenant',
    facts: { commentAllowedUnlessComment: 'blocked' },
  },
  /** Consumer activity output conventions (mirrored by the Elixir handlers). */
  activityOutputs: { systemPrefix: 'system:', aiPrefix: 'ai:', synthesize: { mergedCount: true } },
  scenarios: results,
};

const outPath = '/home/appadmin/workspace/flowkit-elixir-plan/test/conformance/fixtures/parity-outcomes.json';
await Bun.write(outPath, `${JSON.stringify(fixture, null, 1)}\n`);
console.log(`wrote ${outPath} with ${results.length} scenarios`);
for (const scenario of results) {
  console.log(
    `  ${scenario.id}: ${scenario.events.length} events, ${scenario.ops.length} ops, durable ${scenario.durable.events.length} events (resumed: ${scenario.durable.resumed})`,
  );
}
