defmodule FlowkitExec.Cancellation do
  @moduledoc """
  Durable-first cancellation and termination with local handler notification
  (E7; Rust hardening B4, `Runtime::cancel` / `Runtime::terminate`).

  `cancel/4` and `terminate/4` fence the run in the store FIRST: one
  transactional commit flips the status to `Cancelled` / `Terminated`
  (clearing wait and timer and appending `WORKFLOW_CANCELLED` /
  `WORKFLOW_TERMINATED` history). From that commit on, the store fences every
  later advance: claims skip non-Running runs, lease renewal fails
  `:lease_lost`, and run commits are rejected ("terminal run is fenced") — so
  a cancelled run cannot advance or commit.

  Only after the fence is persisted does the local notification fan out:
  processes registered through `register/4` (monitor-based; a dead process
  drops out through its own :DOWN) receive
  `{:flowkit_cancelled, namespace, run_id}` /
  `{:flowkit_terminated, namespace, run_id}` exactly once. Remote workers
  observe cancellation through renewal instead.

  Cancel is idempotent on an already-terminal run (Rust parity). Terminate
  mirrors Rust `terminate` (no early return on terminal runs — the store
  fence rejects them) and reports `reconciliation_required` when an
  outstanding activity may already have produced external effects.
  """

  use GenServer

  alias FlowkitExec.{Recovery, Runtime}
  alias FlowkitStore.{Error, RunKey}

  @terminal_statuses ["Completed", "Failed", "Cancelled", "Terminated"]
  @max_conflict_retries 3

  defstruct [:entries]

  ## Local notification registry

  @doc "Starts the notification registry; optional `:name` registers it."
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name))
  end

  @impl true
  def init(_opts), do: {:ok, %__MODULE__{entries: %{}}}

  @doc """
  Registers a local process (usually a claimant worker) for cancellation
  notifications of one run. Monitor-based: when the process dies the
  registration is dropped, and `cancel/4` notifies each live registration
  exactly once.
  """
  def register(cancellation, namespace, run_id, pid) do
    GenServer.call(cancellation, {:register, namespace, run_id, pid})
  end

  @impl true
  def handle_call({:register, namespace, run_id, pid}, _from, state) do
    ref = Process.monitor(pid)
    entries = Map.update(state.entries, {namespace, run_id}, [{pid, ref}], &[{pid, ref} | &1])
    {:reply, :ok, %__MODULE__{state | entries: entries}}
  end

  def handle_call({:notify, namespace, run_id, event}, _from, state) do
    {targets, entries} = Map.pop(state.entries, {namespace, run_id}, [])

    Enum.each(targets, fn {pid, ref} ->
      Process.demonitor(ref, [:flush])
      send(pid, event)
    end)

    {:reply, :ok, %__MODULE__{state | entries: entries}}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    entries =
      state.entries
      |> Enum.map(fn {key, targets} ->
        {key, Enum.reject(targets, fn {p, r} -> r == ref or p == pid end)}
      end)
      |> Enum.reject(fn {_key, targets} -> targets == [] end)
      |> Map.new()

    {:noreply, %__MODULE__{state | entries: entries}}
  end

  ## Durable-first cancel / terminate

  @doc """
  Cancels a run: the store fence is committed first, then local registered
  processes are notified. Idempotent on an already-terminal run.
  `cancellation` (an optional registry name or pid) receives the local
  notifications.
  """
  def cancel(runtime, namespace, run_id, cancellation \\ nil) do
    with {:ok, run} <- read_run(runtime, namespace, run_id) do
      if terminal?(run) do
        {:ok, run}
      else
        with {:ok, committed} <-
               commit_cancel(runtime, run, rebuild_cancelled(runtime, run), 0) do
          notify(cancellation, namespace, run_id, {:flowkit_cancelled, namespace, run_id})
          {:ok, committed}
        end
      end
    end
  end

  @doc """
  Terminates a run durably (status `Terminated`, `reconciliation_required`
  when an outstanding activity may have effects) and then notifies local
  registered processes. Mirrors Rust `terminate`: on an already-terminal run
  the store fence rejects the commit.
  """
  def terminate(runtime, namespace, run_id, cancellation \\ nil) do
    with {:ok, run} <- read_run(runtime, namespace, run_id),
         {:ok, committed} <- commit_terminate(runtime, run, rebuild_terminated(runtime, run), 0) do
      notify(cancellation, namespace, run_id, {:flowkit_terminated, namespace, run_id})
      {:ok, committed}
    end
  end

  defp commit_cancel(runtime, run, cancelled, conflicts) do
    case Runtime.commit_run(runtime, cancelled, "cancel", %{"status" => "cancelled"}, []) do
      {:ok, committed} ->
        {:ok, committed}

      {:error, %Error{kind: :conflict}} when conflicts < @max_conflict_retries ->
        with {:ok, fresh} <- read_run(runtime, run["pin"]["namespace"], run["pin"]["run_id"]) do
          if terminal?(fresh) do
            # a concurrent cancel/terminal commit already fenced the run
            {:ok, fresh}
          else
            commit_cancel(runtime, fresh, rebuild_cancelled(runtime, fresh), conflicts + 1)
          end
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp commit_terminate(runtime, run, terminated, conflicts) do
    case Runtime.commit_run(runtime, terminated, "terminate", %{"status" => "terminated"}, []) do
      {:ok, committed} ->
        {:ok, committed}

      {:error, %Error{kind: :conflict}} when conflicts < @max_conflict_retries ->
        with {:ok, fresh} <- read_run(runtime, run["pin"]["namespace"], run["pin"]["run_id"]) do
          commit_terminate(runtime, fresh, rebuild_terminated(runtime, fresh), conflicts + 1)
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp rebuild_cancelled(runtime, run) do
    run = Map.merge(run, %{"status" => "Cancelled", "wait" => nil, "timer" => nil})
    Recovery.push_history(runtime, run, "WORKFLOW_CANCELLED", nil)
  end

  defp rebuild_terminated(runtime, run) do
    run =
      Map.merge(run, %{
        "status" => "Terminated",
        "reconciliation_required" => unsettled_activities?(run),
        "wait" => nil,
        "timer" => nil
      })

    Recovery.push_history(runtime, run, "WORKFLOW_TERMINATED", nil)
  end

  defp unsettled_activities?(run) do
    Enum.any?(run["activities"] || %{}, fn {_id, activity} -> activity["result"] == nil end)
  end

  defp read_run(runtime, namespace, run_id) do
    FlowkitStore.read_run(runtime.store, %RunKey{namespace: namespace, run_id: run_id})
  end

  defp terminal?(%{"status" => status}), do: status in @terminal_statuses

  defp notify(nil, _namespace, _run_id, _event), do: :ok

  defp notify(cancellation, namespace, run_id, event) do
    case GenServer.whereis(cancellation) do
      nil -> :ok
      _pid -> :ok = GenServer.call(cancellation, {:notify, namespace, run_id, event})
    end
  end
end
