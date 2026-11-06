defmodule Skeg.Connection do
  @moduledoc false
  # The process that owns one socket. Requests are handled one at a time, in
  # arrival order; each carries one deadline covering the wait in the queue,
  # the send and the whole reply. The socket is passive: bytes are read only
  # while a request waits for its reply, so a late or unsolicited reply is
  # never taken as the answer to a later request.

  use GenServer

  alias Skeg.{Error, RESP}

  @default_timeout 5_000
  # Extra time a caller waits beyond its deadline for the owner to report,
  # which it always does by the deadline itself.
  @reply_grace 1_000

  @options [
    :name,
    host: "127.0.0.1",
    port: 6379,
    auth: nil,
    timeout: @default_timeout,
    connect_timeout: @default_timeout,
    max_reply_bytes: 268_435_456,
    max_request_bytes: 67_108_864,
    max_pipeline: 1_000,
    reconnect: false
  ]

  defstruct [
    :host,
    :port,
    :auth,
    :timeout,
    :connect_timeout,
    :max_reply_bytes,
    :max_request_bytes,
    :max_pipeline,
    :reconnect,
    socket: nil
  ]

  def default_timeout, do: @default_timeout

  # ── Caller side ──────────────────────────────────────────────────────

  def start_link(opts) do
    opts = Keyword.validate!(opts, @options)
    {name, opts} = Keyword.pop(opts, :name)
    config = struct!(__MODULE__, Keyword.update!(opts, :auth, &auth/1))
    gen_opts = [timeout: config.connect_timeout + config.timeout + @reply_grace]
    gen_opts = if name, do: [{:name, name} | gen_opts], else: gen_opts
    GenServer.start_link(__MODULE__, config, gen_opts)
  end

  # The password is wrapped in a function so that printing the state or the
  # status does not show it. The function still holds it: anyone who can
  # inspect the process can recover it. Without reconnection it is dropped
  # after the handshake; with reconnection it stays, unless the caller gives
  # a function that fetches it from elsewhere.
  defp auth(nil), do: nil

  defp auth({user, password}) when is_binary(user) and is_binary(password),
    do: {user, fn -> password end}

  defp auth({user, password}) when is_binary(user) and is_function(password, 0),
    do: {user, password}

  defp auth(_),
    do: raise(ArgumentError, ":auth must be {username, password} or {username, fun/0}")

  # Encoding happens here, in the caller: an invalid argument raises in the
  # caller and never reaches the owner.
  def request(conn, {kind, commands}, timeout) do
    request = {kind, length(commands), Enum.map(commands, &RESP.encode/1)}
    deadline = now() + timeout

    try do
      GenServer.call(conn, {request, deadline}, timeout + @reply_grace)
    catch
      # The owner never stops in the middle of a request on its own: a
      # normal exit means this request was never taken from the queue.
      :exit, {reason, _} when reason in [:noproc, :normal] -> {:error, error(:not_sent, :closed)}
      :exit, {:timeout, _} -> {:error, error(:outcome_unknown, :timeout)}
      :exit, {reason, _} -> {:error, error(:outcome_unknown, {:owner_exit, reason})}
    end
  end

  def close(conn) do
    GenServer.call(conn, :close)
  catch
    :exit, {reason, _} when reason in [:noproc, :normal] -> :ok
  end

  # ── Owner process ────────────────────────────────────────────────────

  @impl true
  def init(config) do
    case open(config, now() + config.timeout) do
      {:ok, socket} when config.reconnect -> {:ok, %{config | socket: socket}}
      {:ok, socket} -> {:ok, %{config | socket: socket, auth: nil}}
      {:error, error} -> {:error, error}
    end
  end

  @impl true
  def handle_call(:close, _from, state) do
    if state.socket, do: :gen_tcp.close(state.socket)
    {:stop, :normal, :ok, %{state | socket: nil}}
  end

  def handle_call({request, deadline}, _from, state) do
    {reply, state} = handle_request(request, deadline, state)
    {:reply, reply, state}
  end

  defp handle_request({:pipeline, 0, _payload}, _deadline, state), do: {{:ok, []}, state}

  defp handle_request({kind, count, payload}, deadline, state) do
    size = IO.iodata_length(payload)

    cond do
      count > state.max_pipeline ->
        {{:error, error(:invalid_argument, {:max_pipeline, state.max_pipeline})}, state}

      size > state.max_request_bytes ->
        {{:error, error(:invalid_argument, {:max_request_bytes, state.max_request_bytes})}, state}

      deadline <= now() ->
        {{:error, error(:not_sent, :deadline_exceeded)}, state}

      true ->
        case exchange(state, payload, count, deadline) do
          {:ok, replies, state} -> {result(kind, replies), state}
          {:error, error, state} -> {{:error, error}, state}
        end
    end
  end

  defp result(:command, [%Error{} = error]), do: {:error, error}
  defp result(:command, [value]), do: {:ok, value}
  defp result(:pipeline, values), do: {:ok, values}

  # ── Wire exchange ────────────────────────────────────────────────────

  defp exchange(%{socket: nil, reconnect: false} = state, _payload, _count, _deadline),
    do: {:error, error(:not_sent, :closed), state}

  defp exchange(%{socket: nil} = state, payload, count, deadline) do
    case open(state, deadline) do
      {:ok, socket} -> exchange(%{state | socket: socket}, payload, count, deadline)
      {:error, cause} -> {:error, error(:not_sent, {:reconnect, cause}), state}
    end
  end

  defp exchange(state, payload, count, deadline) do
    case poll(state.socket) do
      :idle ->
        with :ok <- send_request(state.socket, payload, deadline),
             {:ok, replies} <- read(state.socket, count, state.max_reply_bytes, deadline) do
          {:ok, replies, state}
        else
          {:error, error} -> {:error, error, drop(state)}
        end

      # Nothing was sent yet, so this request may open the new connection.
      :closed when state.reconnect ->
        exchange(drop(state), payload, count, deadline)

      reason ->
        {:error, error(:not_sent, reason), drop(state)}
    end
  end

  defp drop(state) do
    :gen_tcp.close(state.socket)
    %{state | socket: nil}
  end

  defp open(config, deadline) do
    connect_timeout = min(config.connect_timeout, max(deadline - now(), 0))

    tcp_options = [
      :binary,
      active: false,
      packet: :raw,
      nodelay: true,
      send_timeout_close: true
    ]

    case :gen_tcp.connect(to_charlist(config.host), config.port, tcp_options, connect_timeout) do
      {:ok, socket} ->
        case handshake(socket, config, deadline) do
          :ok ->
            {:ok, socket}

          {:error, error} ->
            :gen_tcp.close(socket)
            {:error, error}
        end

      {:error, reason} ->
        {:error, error(:connect_failed, reason)}
    end
  end

  defp handshake(socket, config, deadline) do
    auth =
      case config.auth do
        nil -> []
        {user, password} -> ["AUTH", user, password.()]
      end

    with :ok <- send_request(socket, RESP.encode(["HELLO", "3" | auth]), deadline),
         {:ok, [reply]} <- read(socket, 1, config.max_reply_bytes, deadline) do
      case reply do
        {:map, _} -> :ok
        %Error{} = error -> {:error, error}
        other -> {:error, error(:unexpected_reply, other)}
      end
    end
  end

  # Whether the server sent bytes or closed while no request was pending.
  defp poll(socket) do
    case :gen_tcp.recv(socket, 0, 0) do
      {:error, :timeout} -> :idle
      {:ok, _} -> :unsolicited_data
      {:error, _} -> :closed
    end
  end

  defp send_request(socket, payload, deadline) do
    with :ok <- :inet.setopts(socket, send_timeout: max(deadline - now(), 0)),
         :ok <- :gen_tcp.send(socket, payload) do
      :ok
    else
      {:error, reason} -> {:error, unknown(reason)}
    end
  end

  # Reads exactly `count` replies, and nothing after them.
  defp read(socket, count, max_bytes, deadline),
    do: collect(socket, count, "", RESP.new(), 0, max_bytes, deadline, [])

  defp collect(socket, count, bytes, decoder, received, max_bytes, deadline, acc) do
    case RESP.decode(bytes, decoder) do
      {:ok, value, "", _} when count == 1 ->
        {:ok, Enum.reverse([value | acc])}

      {:ok, _value, _rest, _} when count == 1 ->
        {:error, error(:outcome_unknown, :trailing_data)}

      {:ok, value, rest, decoder} ->
        collect(socket, count - 1, rest, decoder, received, max_bytes, deadline, [value | acc])

      {:error, reason} ->
        {:error, error(:outcome_unknown, {:protocol, reason})}

      {:incomplete, decoder} ->
        with {:ok, chunk} <- recv(socket, deadline) do
          received = received + byte_size(chunk)

          if received > max_bytes,
            do: {:error, error(:outcome_unknown, :reply_too_large)},
            else: collect(socket, count, chunk, decoder, received, max_bytes, deadline, acc)
        end
    end
  end

  defp recv(socket, deadline) do
    case :gen_tcp.recv(socket, 0, max(deadline - now(), 0)) do
      {:ok, chunk} -> {:ok, chunk}
      {:error, reason} -> {:error, unknown(reason)}
    end
  end

  defp unknown(:timeout), do: error(:outcome_unknown, :timeout)
  defp unknown(:closed), do: error(:outcome_unknown, :peer_closed)
  defp unknown(reason), do: error(:outcome_unknown, {:transport, reason})

  defp error(kind, reason), do: %Error{kind: kind, reason: reason}

  defp now, do: System.monotonic_time(:millisecond)
end
