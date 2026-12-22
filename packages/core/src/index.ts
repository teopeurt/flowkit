export const FLOWKIT_CORE_VERSION = '1.2.0';

export { validateRegistryRefs, lintFlow, lintInterpreterFlow } from './lint';
export { defineFlow, FlowDefinitionError, flowSchema, formatIssues } from './schema';
export {
  AuthorizationRejectionError,
  buildInitialState,
  getActionDefinition,
  getActionSourceStages,
  getDeclaredActions,
  GuardRejectionError,
  InvalidTrackValueError,
  InvalidTransitionError,
  MissingGuardError,
  MissingPolicyError,
  transition,
  UnknownStageError,
  UnknownTrackError,
} from './transition';
export type {
  ActionDef,
  ActionName,
  AuthorizationPolicy,
  AuthorizationPolicyRegistry,
  EvaluationContext,
  FlowCommand,
  FlowDefinition,
  LintIssue,
  LintIssueCode,
  FlowState,
  Guard,
  GuardRegistry,
  PredicateContext,
  StageDef,
  StageName,
  StepDef,
  TrackDef,
} from './types';
export type { FlowStateOverrides, TransitionOutcome, TransitionRecord } from './transition';
export { CanonicalJsonError, canonicalizeJson, sha256Hex } from './canonical';
export {
  DURABLE_CAPABILITY_PROFILE_VERSION,
  DURABLE_DEFINITION_FORMAT,
  DURABLE_RETRY_DEFAULTS,
  KNOWN_DURABLE_CAPABILITIES,
  PORTABLE_DURABLE_CAPABILITIES,
  PORTABLE_DURABLE_LIMITS,
  RETENTION_PROFILES,
  computeDurableDefinitionHash,
  durableDefinitionSchema,
  resolveDurableLimits,
  validateDurableCommandEnvelope,
  validateDurableDefinition,
  validateDurableEventEnvelope,
  validateDurableRunPin,
} from './durable';
export type {
  DurableActivityOperation,
  DurableBindingRef,
  DurableBindingValue,
  DurableCapability,
  DurableCommandEnvelope,
  DurableCommandType,
  DurableDefinition,
  DurableLimitResolutionOptions,
  DurableEnvelopeOptions,
  DurableEventEnvelope,
  DurableLimits,
  DurableRetentionProfile,
  DurableOperation,
  DurableRetryPolicy,
  DurableRunPin,
  DurableSleepOperation,
  DurableSleepUntilOperation,
  DurableStage,
  DurableValidationErrorCode,
  DurableValidationFailure,
  DurableValidationOptions,
  DurableValidationResult,
  DurableValidationSuccess,
  DurableWaitForEventOperation,
} from './durable';

export * from './schema';
export * from './types';
