defmodule FlowkitLive.Follow do
  @moduledoc """
  Coalesced read-only polling for live run views.

  Watchers register a `{namespace, run_id}` interest. A single interval timer
  calls `FlowkitLive.Reader.watch/3` at most once per watched run regardless of
  how many viewers are watching, and broadcasts observed durable state through
  `Phoenix.PubSub` (including the first observed snapshot). Terminal runs
  broadcast once and are evicted. Watcher pids are monitored and dropped on
  `:DOWN`; the process never writes to the database.
  """

  use GenServer

  alias FlowkitLive.Reader

  @default_interval_ms 700
  @default_pubsub FlowkitLive.TestPubSub
  @terminal_statuses ["Completed", "Failed", "Cancelled"]

  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  def watch(server \\ __MODULE__, namespace, run_id, watcher_pid) do
    GenServer.call(server, {:watch, namespace, run_id, watcher_pid})
  end

  def unwatch(server \\ __MODULE__, namespace, run_id, watcher_pid) do
    GenServer.call(server, {:unwatch, namespace, run_id, watcher_pid})
  end

  def watchers(server \\ __MODULE__, namespace, run_id) do
    GenServer.call(server, {:watchers, namespace, run_id})
  end

  def topic(namespace, run_id) when is_binary(namespace) and is_binary(run_id) do
    "flowkit_follow:" <> encode_component(namespace) <> ":" <> encode_component(run_id)
  end

  defp encode_component(value), do: Base.url_encode64(value, padding: false)

  @impl true
  def init(opts) do
    state = %{
      reader: Keyword.get(opts, :reader, &default_reader/0),
      watch_reader: Keyword.get(opts, :watch_reader, &Reader.watch/3),
      pubsub: Keyword.get(opts, :pubsub, default_pubsub()),
      interval_ms: Keyword.get(opts, :interval_ms, @default_interval_ms),
      entries: %{},
      timer_ref: nil
    }

    if valid_interval?(state.interval_ms), do: {:ok, state}, else: {:error, :invalid}
  end

  @impl true
  def handle_call({:watch, namespace, run_id, watcher_pid}, _from, state) do
    if valid_key?(namespace, run_id) and is_pid(watcher_pid) do
      key = {namespace, run_id}
      entry = Map.get(state.entries, key, new_entry())

      entry =
        if Map.has_key?(entry.watchers, watcher_pid) do
          entry
        else
          ref = Process.monitor(watcher_pid)
          %{entry | watchers: Map.put(entry.watchers, watcher_pid, ref)}
        end

      state = %{state | entries: Map.put(state.entries, key, entry)}
      {:reply, :ok, maybe_schedule(state)}
    else
      {:reply, {:error, :invalid}, state}
    end
  end

  def handle_call({:unwatch, namespace, run_id, watcher_pid}, _from, state) do
    if valid_key?(namespace, run_id) and is_pid(watcher_pid) do
      key = {namespace, run_id}
      state = remove_watcher(state, key, watcher_pid)
      {:reply, :ok, maybe_schedule(state)}
    else
      {:reply, {:error, :invalid}, state}
    end
  end

  def handle_call({:watchers, namespace, run_id}, _from, state) do
    watchers =
      case Map.get(state.entries, {namespace, run_id}) do
        nil -> []
        entry -> Map.keys(entry.watchers)
      end

    {:reply, watchers, state}
  end

  @impl true
  def handle_info(:tick, state) do
    state = %{state | timer_ref: nil}

    {entries, evicted} =
      Enum.reduce(state.entries, {%{}, []}, fn {key, entry}, {acc, evicted} ->
        case poll_entry(key, entry, state) do
          {:keep, updated} ->
            {Map.put(acc, key, updated), evicted}

          {:evict, _updated} ->
            demonitor_watchers(entry)
            {acc, [key | evicted]}
        end
      end)

    entries = Map.drop(entries, evicted)
    state = %{state | entries: entries}
    {:noreply, maybe_schedule(state)}
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    entries =
      Enum.reduce(state.entries, %{}, fn {key, entry}, acc ->
        drop_down_entry(acc, key, entry, pid, ref)
      end)

    state = %{state | entries: entries}
    {:noreply, maybe_schedule(state)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if is_reference(state.timer_ref), do: Process.cancel_timer(state.timer_ref)
    :ok
  end

  defp poll_entry({namespace, run_id} = key, entry, state) do
    case read_watch(state, namespace, run_id) do
      {:ok, %{revision: revision, status: status, lease_signature: signature} = snapshot}
      when is_integer(revision) and is_binary(status) and is_binary(signature) ->
        handle_snapshot(key, entry, snapshot, state.pubsub)

      _failure ->
        {:keep, entry}
    end
  end

  defp handle_snapshot({namespace, run_id}, entry, snapshot, pubsub) do
    terminal? = snapshot.status in @terminal_statuses
    changed? = entry.last == nil or entry.last != snapshot

    if changed? do
      broadcast(pubsub, namespace, run_id, snapshot)

      if terminal? do
        {:evict, %{entry | last: snapshot}}
      else
        {:keep, %{entry | last: snapshot}}
      end
    else
      {:keep, entry}
    end
  end

  defp broadcast(pubsub, namespace, run_id, snapshot) do
    payload = %{
      namespace: namespace,
      run_id: run_id,
      revision: snapshot.revision,
      status: snapshot.status,
      lease_signature: snapshot.lease_signature
    }

    _ =
      try do
        Phoenix.PubSub.broadcast(pubsub, topic(namespace, run_id), {:flowkit_follow, payload})
      rescue
        _ -> :error
      catch
        _kind, _reason -> :error
      end

    :ok
  end

  defp read_watch(state, namespace, run_id) do
    case resolve_conn(state.reader) do
      {:ok, conn} -> safe_watch(state.watch_reader, conn, namespace, run_id)
      :error -> {:error, :unavailable}
    end
  end

  defp safe_watch(watch_reader, conn, namespace, run_id) do
    watch_reader.(conn, namespace, run_id)
  rescue
    _ -> {:error, :unavailable}
  catch
    _kind, _reason -> {:error, :unavailable}
  end

  defp resolve_conn(reader) when is_pid(reader) do
    if Process.alive?(reader), do: {:ok, reader}, else: :error
  end

  defp resolve_conn(reader) when is_function(reader, 0) do
    try do
      case reader.() do
        {:ok, conn} -> {:ok, conn}
        {:error, _reason} -> :error
        conn when is_pid(conn) -> {:ok, conn}
        _other -> :error
      end
    rescue
      _ -> :error
    catch
      _kind, _reason -> :error
    end
  end

  defp resolve_conn(_other), do: :error

  defp default_reader do
    case Application.get_env(:flowkit_live, :reader) do
      conn when is_pid(conn) -> {:ok, conn}
      _other -> :error
    end
  end

  defp default_pubsub do
    Application.get_env(:flowkit_live, :pubsub, @default_pubsub)
  end

  defp new_entry do
    %{watchers: %{}, last: nil}
  end

  defp remove_watcher(state, key, watcher_pid) do
    case Map.get(state.entries, key) do
      nil ->
        state

      entry ->
        remove_entry_watcher(state, key, entry, watcher_pid)
    end
  end

  defp remove_entry_watcher(state, key, entry, watcher_pid) do
    case Map.fetch(entry.watchers, watcher_pid) do
      :error ->
        state

      {:ok, ref} ->
        _ = Process.demonitor(ref, [:flush])
        watchers = Map.delete(entry.watchers, watcher_pid)
        put_entry_watchers(state, key, entry, watchers)
    end
  end

  defp put_entry_watchers(state, key, entry, watchers) do
    if map_size(watchers) == 0 do
      %{state | entries: Map.delete(state.entries, key)}
    else
      %{state | entries: Map.put(state.entries, key, %{entry | watchers: watchers})}
    end
  end

  defp drop_down_entry(acc, key, entry, pid, ref) do
    case Map.fetch(entry.watchers, pid) do
      {:ok, ^ref} ->
        watchers = Map.delete(entry.watchers, pid)

        if map_size(watchers) == 0 do
          acc
        else
          Map.put(acc, key, %{entry | watchers: watchers})
        end

      _other ->
        Map.put(acc, key, entry)
    end
  end

  defp demonitor_watchers(entry) do
    Enum.each(Map.values(entry.watchers), fn ref ->
      _ = Process.demonitor(ref, [:flush])
    end)
  end

  defp maybe_schedule(state) do
    cond do
      map_size(state.entries) == 0 ->
        cancel_timer(state)

      state.timer_ref == nil ->
        %{state | timer_ref: Process.send_after(self(), :tick, state.interval_ms)}

      true ->
        state
    end
  end

  defp cancel_timer(%{timer_ref: nil} = state), do: state

  defp cancel_timer(state) do
    Process.cancel_timer(state.timer_ref)
    %{state | timer_ref: nil}
  end

  defp valid_interval?(interval) when is_integer(interval) and interval > 0, do: true
  defp valid_interval?(_interval), do: false

  defp valid_key?(namespace, run_id), do: valid_text?(namespace) and valid_text?(run_id)

  defp valid_text?(value) when is_binary(value) do
    byte_size(value) in 1..255 and String.valid?(value) and
      :binary.match(value, <<0>>) == :nomatch
  end

  defp valid_text?(_value), do: false
end
