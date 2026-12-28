defmodule FlowkitExec.Service.GrpcServer do
  @moduledoc """
  Builds the concrete gRPC server module for one `FlowkitExec.Service`
  instance (the wire contract is `proto/flowkit_executor.proto`, compiled into
  the generated modules under `service/pb/`).

  One server module per service instance keeps each instance's configuration
  (runtime, stream bounds) in `:persistent_term` under the module's own key,
  so several services with different runtimes can coexist on one BEAM without
  sharing state. The generated handlers are pass-throughs: every call goes to
  `FlowkitExec.Service.Handler`, which owns the bounded, semantics-free
  delegation to `Runtime`/`Engine`/`Cancellation`.
  """

  @doc """
  Defines (at start time) and returns the server module for a service
  instance. Each handler dispatches to `FlowkitExec.Service.Handler` with the
  stream (which carries the server module used as the configuration key).
  """
  def build do
    module = Module.concat([FlowkitExec.Service, "GrpcServer", Integer.to_string(unique())])

    contents =
      quote do
        use GRPC.Server, service: FlowkitExecutor.Executor.Service

        alias FlowkitExec.Service.Handler

        def start_run(request, stream), do: Handler.start_run(stream, request)
        def signal(request, stream), do: Handler.signal(stream, request)
        def poll(request, stream), do: Handler.poll(stream, request)
        def tick(request, stream), do: Handler.tick(stream, request)
        def cancel(request, stream), do: Handler.cancel(stream, request)
        def status(request, stream), do: Handler.status(stream, request)
        def stream_events(request, stream), do: Handler.stream_events(stream, request)
        def start_kernel(request, stream), do: Handler.start_kernel(stream, request)
        def work(request, stream), do: Handler.work(stream, request)
        def update(request, stream), do: Handler.update(stream, request)
      end

    Module.create(module, contents, Macro.Env.location(__ENV__))

    module
  end

  defp unique, do: System.unique_integer([:positive])
end
