defmodule FlowkitExec do
  @moduledoc """
  Durable execution runtime over a `FlowkitStore.ExecutionStore`.

  E4 scope mirrors the Rust `run_lease_fencing` harness
  (`crates/flowkit-runtime/src/lib.rs`): `Runtime` owns claims, bounded attempt
  budgets and lease-fenced completions; `FlowkitExec.Recovery` re-pumps
  stranded Running runs from committed state; a `ManualClock` drives test time.
  Full FlowDefinition parity, binding execution and worker pools land in E5-E6
  and E9.
  """

  defdelegate start(runtime, definition, run_id, input, namespace), to: FlowkitExec.Runtime
  defdelegate poll_and_execute_in(runtime, namespace, queue, worker), to: FlowkitExec.Runtime
  defdelegate cleanup(runtime), to: FlowkitExec.Runtime
  defdelegate recover_in(runtime, namespace), to: FlowkitExec.Recovery
end
