# Loopback-only test host for the FlowKit Inspector browser gate.
#
# Usage:
#   bash test/support/pg16.sh mix run --no-halt test/support/browser_host.exs
#
# Starts the real test router and LiveView socket on a free 127.0.0.1 port,
# prints only the local URL, and uses test-only CSRF-protected login/revoke
# controls. This is not a production authentication path.

defmodule FlowkitLive.BrowserHost do
  def main do
    port = free_port()

    endpoint_config =
      :flowkit_live
      |> Application.get_env(FlowkitLive.TestEndpoint, [])
      |> Keyword.put(:server, true)
      |> Keyword.put(:http, ip: {127, 0, 0, 1}, port: port)
      |> Keyword.put(:url, host: "127.0.0.1", port: port)
      |> Keyword.put(:check_origin, true)

    Application.put_env(:flowkit_live, FlowkitLive.TestEndpoint, endpoint_config)

    {:ok, _pubsub} = Phoenix.PubSub.Supervisor.start_link(name: FlowkitLive.TestPubSub)
    {:ok, _policy} = FlowkitLive.TestPolicy.start_link()
    FlowkitLive.TestPolicy.reset()

    {:ok, db} = Postgrex.start_link(FlowkitLive.TestHost.reader_opts())

    case Postgrex.query(db, "SELECT 1", [], timeout: 5_000) do
      {:ok, _result} -> :ok
      _ -> raise "reader connection is unavailable"
    end

    Application.put_env(:flowkit_live, :policy, &FlowkitLive.TestPolicy.authorize/1)
    Application.put_env(:flowkit_live, :reader, db)
    Application.put_env(:flowkit_live, :read_observer, &FlowkitLive.TestPolicy.record_read/0)
    Application.put_env(:flowkit_live, :definitions, &FlowkitLive.TestHost.definitions/0)

    {:ok, follow} = FlowkitLive.TestHost.start_follow(db)

    {:ok, _endpoint} = FlowkitLive.TestEndpoint.start_link()

    parent = self()

    _ =
      System.trap_signal(:sigterm, :flowkit_browser_host_term, fn -> send(parent, :shutdown) end)

    _ = System.trap_signal(:sighup, :flowkit_browser_host_hup, fn -> send(parent, :shutdown) end)

    IO.puts("http://127.0.0.1:#{port}/")

    receive do
      :shutdown -> shutdown(db, follow)
    end
  end

  defp free_port do
    {:ok, socket} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, reuseaddr: true, active: false])

    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  defp shutdown(db, follow) do
    stop_process(follow)

    if Process.alive?(db) do
      try do
        GenServer.stop(db, :normal, 5_000)
      catch
        :exit, _reason -> :ok
      end
    end

    System.halt(0)
  end

  defp stop_process(pid) do
    if Process.alive?(pid) do
      try do
        GenServer.stop(pid, :normal, 5_000)
      catch
        :exit, _reason -> :ok
      end
    end
  end
end

FlowkitLive.BrowserHost.main()
