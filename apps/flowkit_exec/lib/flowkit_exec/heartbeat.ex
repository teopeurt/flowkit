defmodule FlowkitExec.Heartbeat do
  @moduledoc """
  Per-claim lease heartbeat (E7; Rust hardening B3): renews one live claim
  before its authoritative expiry with bounded retries and backoff.

  The heartbeat is a control-plane process owned by one claimant worker. It
  renews the claim through `FlowkitStore.renew_task/4` (owner + one-time
  token + occurrence + attempt + namespace + run, against the authoritative
  stored expiry; renewal never shortens the expiry, rotates the token or
  trusts a caller timestamp) and notifies its worker about every renewal.

  The moment the store confirms ownership loss — `:lease_lost`, which also
  covers a terminal/cancelled run, a taken-over attempt or an expired lease —
  the worker is notified and the heartbeat stops: a defunct claimant never
  renews again. Renewal failures that do not confirm loss (contention,
  storage) are retried with linear backoff up to `:max_retries`, then
  reported and stopped; completion remains fenced by the store regardless.

  The heartbeat monitors its worker and stops when the worker dies, so a
  killed or completed worker never leaves an orphan renewal loop.
  """

  use GenServer

  alias FlowkitStore.{Error, Lease, Task}

  defstruct [
    :runtime,
    :task,
    :worker,
    :worker_ref,
    :margin_ms,
    :max_retries,
    :backoff_ms,
    :retries
  ]

  @default_max_retries 3
  @default_backoff_ms 25

  ## Client API

  @doc """
  Starts a heartbeat for one claimed task. Requires `:runtime` (a
  `FlowkitExec.Runtime` supplying store, clock and lease length) and `:task`
  (a claimed `FlowkitStore.Task` with a lease). Options: `:worker` (default
  `self()`), `:margin_ms` (renew this long before the stored expiry; default
  a third of the lease), `:max_retries` (extra renewal attempts after the
  first failure; default 3) and `:backoff_ms` (linear backoff between them;
  default 25).
  """
  def start_link(opts) when is_list(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Stops the heartbeat: no renewal is attempted once this returns."
  def stop(nil), do: :ok

  def stop(pid) when is_pid(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal), else: :ok
  end

  ## Callbacks

  @impl true
  def init(opts) do
    runtime = Keyword.fetch!(opts, :runtime)
    task = claimed_task!(Keyword.fetch!(opts, :task))
    worker = Keyword.get(opts, :worker, self())
    lease_ms = runtime.lease_ms

    margin_ms =
      opts
      |> Keyword.get(:margin_ms, default_margin(lease_ms))
      |> then(&min(&1, max(lease_ms - 1, 1)))

    state = %__MODULE__{
      runtime: runtime,
      task: task,
      worker: worker,
      worker_ref: Process.monitor(worker),
      margin_ms: margin_ms,
      max_retries: Keyword.get(opts, :max_retries, @default_max_retries),
      backoff_ms: Keyword.get(opts, :backoff_ms, @default_backoff_ms),
      retries: 0
    }

    {:ok, schedule_renew(state)}
  end

  defp claimed_task!(%Task{lease: %Lease{}} = task), do: task

  defp claimed_task!(task) do
    raise ArgumentError,
          "heartbeat task must be a claimed FlowkitStore.Task with a lease, got: #{inspect(task)}"
  end

  defp default_margin(lease_ms), do: max(div(lease_ms, 3), 1)

  @impl true
  def handle_info(:renew, %__MODULE__{} = state) do
    now = state.runtime.clock.()

    case FlowkitStore.renew_task(state.runtime.store, state.task, now, state.runtime.lease_ms) do
      {:ok, renewed} ->
        send(
          state.worker,
          {:heartbeat_renewed, state.task.occurrence_id, renewed.lease.expires_at}
        )

        state
        |> Map.put(:task, renewed)
        |> Map.put(:retries, 0)
        |> schedule_renew()
        |> then(&{:noreply, &1})

      {:error, %Error{kind: :lease_lost}} ->
        # confirmed ownership loss (takeover, expiry, or a terminal/cancelled
        # run): the defunct claimant never renews again
        send(state.worker, {:heartbeat_lease_lost, state.task.occurrence_id})
        {:stop, :normal, state}

      {:error, error} when state.retries >= state.max_retries ->
        # renewal keeps failing without confirmed loss: report after the
        # bounded budget and stop; the store still fences the completion
        send(state.worker, {:heartbeat_stopped, state.task.occurrence_id, error})
        {:stop, :normal, state}

      {:error, _error} ->
        Process.send_after(self(), :renew, state.backoff_ms * (state.retries + 1))
        {:noreply, %{state | retries: state.retries + 1}}
    end
  end

  def handle_info({:DOWN, _ref, :process, worker, _reason}, %__MODULE__{worker: worker} = state) do
    {:stop, :normal, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp schedule_renew(%__MODULE__{} = state) do
    delay = max(state.task.lease.expires_at - state.margin_ms - state.runtime.clock.(), 1)
    Process.send_after(self(), :renew, delay)
    state
  end
end
