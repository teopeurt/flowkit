defmodule FlowkitExec.RemoteActivity do
  @moduledoc """
  The FlowKit → Deepkode remote activity bridge client: one newline-delimited
  JSON request over a private Unix socket per activity invocation, one response
  line back (Deepkode's activity callback server, Spec §5).

  The envelope carries the shared callback token, the bound run context, the
  handler name and the activity input:

      {"v":1,"token":"...","context":{"namespace":"deepkode","runId":"...",
       "subject":{}},"handler":"kernel.system_step","input":{}}

  A response is either `{"ok":true,"output":{}}` (the `kernel.rule:*`
  responses carry `{"action":"..."}` or `{"action":null}` inside `output`) or
  `{"ok":false,"error":"...","retryable":true|false}`. Every failure path
  returns a typed `%FlowkitExec.ActivityError{}`: the handler's own failure
  keeps its declared retryability, a malformed response fails permanent, and a
  transport failure (socket gone, connect refused, timeout) is always
  retryable — the run stays durable and the retried activity resolves to the
  same Deepkode operation key (Spec §5 crash/restart behavior). Both
  directions are bounded by the 1 MiB line cap and the caller's timeout; every
  opened socket is closed on every path. The token is never logged.
  """

  require Logger

  alias FlowkitExec.ActivityError

  @max_line 1_048_576
  @connect_timeout_ms 5_000
  @default_timeout_ms 1_800_000

  @doc """
  Sends one activity request to the Deepkode callback server on `socket_path`
  and returns `{:ok, output}` (the output map, or `nil` when the response
  carries none) or `{:error, %FlowkitExec.ActivityError{}}` (the handler's
  declared retryability is preserved; transport failures are retryable).
  `timeout_ms` bounds the wait for the response line only, not the connection.
  """
  def call(socket_path, token, context, handler, input, timeout_ms \\ @default_timeout_ms)

  def call(socket_path, token, context, handler, input, timeout_ms)
      when is_binary(socket_path) and is_binary(token) and is_map(context) and
             is_binary(handler) and is_integer(timeout_ms) and timeout_ms > 0 do
    payload =
      Jason.encode!(%{
        "v" => 1,
        "token" => token,
        "context" => context,
        "handler" => handler,
        "input" => input
      })

    with {:ok, sock} <- connect(socket_path, payload),
         {:ok, line} <- round_trip(sock, payload, timeout_ms) do
      decode_response(line)
    else
      # A transport failure (socket gone, connect refused, timeout) is always
      # retryable: the run stays durable and the retried activity resolves to
      # the same Deepkode operation key (Spec §5 crash/restart behavior).
      {:error, reason} ->
        {:error, ActivityError.failed("activity bridge error: #{inspect(reason)}", true)}
    end
  end

  # The connection exists only to carry one request/response line pair: an
  # oversized request never opens a socket, and the `after` closes the socket
  # on every open-socket path (send failure, timeout, response read, decode).
  # OTP can return a partial line when its receive buffer fills before LF.
  # Size that buffer to the protocol cap and still verify the delimiter.
  defp connect(socket_path, payload) when byte_size(payload) < @max_line do
    :gen_tcp.connect(
      {:local, socket_path},
      0,
      [:binary, packet: :line, active: false, packet_size: @max_line, buffer: @max_line],
      @connect_timeout_ms
    )
  end

  defp connect(_socket_path, _payload), do: {:error, :line_too_long}

  defp round_trip(sock, payload, timeout_ms) do
    try do
      with :ok <- :gen_tcp.send(sock, [payload, "\n"]) do
        recv_line(sock, timeout_ms)
      end
    after
      :gen_tcp.close(sock)
    end
  end

  defp recv_line(sock, timeout_ms) do
    case :gen_tcp.recv(sock, 0, timeout_ms) do
      # A `packet: :line` read filling the cap means the peer sent more than
      # the 1 MiB limit; the line is not a complete response.
      {:ok, line} when byte_size(line) >= @max_line ->
        {:error, :line_too_long}

      {:ok, <<>>} ->
        {:error, :incomplete_line}

      {:ok, line} ->
        if :binary.last(line) == ?\n, do: {:ok, line}, else: {:error, :incomplete_line}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp decode_response(line) do
    case Jason.decode(line) do
      {:ok, %{"ok" => true, "output" => output}} ->
        {:ok, output}

      # The handler's own failure keeps its declared retryability (Deepkode
      # marks provider/bridge outages retryable and invalid output permanent);
      # a missing flag fails closed as permanent.
      {:ok, %{"ok" => false, "error" => message} = response} when is_binary(message) ->
        {:error, ActivityError.failed(message, response["retryable"] == true)}

      _ ->
        Logger.warning("invalid activity response from Deepkode (#{byte_size(line)} bytes)")
        {:error, ActivityError.failed("invalid activity response from Deepkode")}
    end
  end
end
