defmodule Skeg.ConnectionTest do
  use ExUnit.Case, async: true

  alias Skeg.{Error, RESP}
  alias Skeg.Test.Peer

  @hello_reply "%1\r\n+server\r\n+skeg\r\n"

  defp cmd(args), do: IO.iodata_to_binary(RESP.encode(args))

  defp handshake(auth \\ []), do: [{:expect, cmd(["HELLO", "3" | auth])}, {:send, @hello_reply}]

  defp start(port, opts \\ []), do: Skeg.start_link([host: "127.0.0.1", port: port] ++ opts)

  defp connected(steps, opts \\ []) do
    {port, peer} = Peer.start(handshake() ++ steps)
    {:ok, conn} = start(port, opts)
    {conn, peer}
  end

  defp unknown(reason), do: %Error{kind: :outcome_unknown, reason: reason}
  defp not_sent(reason), do: %Error{kind: :not_sent, reason: reason}

  # ── Handshake ────────────────────────────────────────────────────────

  test "connecting to a closed port fails" do
    assert {:error, %Error{kind: :connect_failed}} = start(Peer.closed_port())
  end

  test "unknown options are refused" do
    assert_raise ArgumentError, fn -> start(1, bogus: 1) end
  end

  test "the default handshake is a bare HELLO 3" do
    {conn, peer} = connected([{:expect, cmd(["PING"])}, {:send, "+PONG\r\n"}])
    assert Skeg.command(conn, ["PING"]) == {:ok, "PONG"}
    assert Peer.outcome(peer) == :ok
  end

  test "credentials are sent in the handshake" do
    {port, peer} = Peer.start(handshake(["AUTH", "alice", "s3cret"]))
    assert {:ok, _conn} = start(port, auth: {"alice", "s3cret"})
    assert Peer.outcome(peer) == :ok
  end

  test "a password given as a function is read for the handshake" do
    {port, peer} = Peer.start(handshake(["AUTH", "alice", "s3cret"]))
    assert {:ok, _conn} = start(port, auth: {"alice", fn -> "s3cret" end})
    assert Peer.outcome(peer) == :ok
  end

  test "refused credentials fail the start, close the socket and spare the caller" do
    {port, peer} =
      Peer.start([
        {:expect, cmd(["HELLO", "3", "AUTH", "alice", "bad"])},
        {:send, "-WRONGPASS invalid username-password pair\r\n"},
        :expect_closed
      ])

    assert {:error, %Error{kind: :server, code: "WRONGPASS"}} =
             start(port, auth: {"alice", "bad"})

    assert Peer.outcome(peer) == :ok
    # The test process is linked to the failed owner and does not trap exits:
    # an abnormal exit of the owner would kill it here.
    Process.sleep(100)
  end

  test "a handshake reply that is not a map is refused" do
    {port, _peer} = Peer.start([{:expect, cmd(["HELLO", "3"])}, {:send, "+OK\r\n"}])
    assert {:error, %Error{kind: :unexpected_reply, reason: "OK"}} = start(port)
  end

  test "a silent handshake times out and closes" do
    {port, peer} = Peer.start([{:expect, cmd(["HELLO", "3"])}, :expect_closed])
    assert start(port, timeout: 200) == {:error, unknown(:timeout)}
    assert Peer.outcome(peer) == :ok
  end

  test "the password does not appear when the state or status is printed" do
    {port, _peer} = Peer.start(handshake(["AUTH", "alice", "s3cret-pw"]))
    {:ok, conn} = start(port, auth: {"alice", "s3cret-pw"}, reconnect: true)
    refute inspect(:sys.get_state(conn)) =~ "s3cret-pw"
    refute inspect(:sys.get_status(conn)) =~ "s3cret-pw"
  end

  test "without reconnection the password is dropped after the handshake" do
    {port, _peer} = Peer.start(handshake(["AUTH", "alice", "s3cret-pw"]))
    {:ok, conn} = start(port, auth: {"alice", "s3cret-pw"})
    refute reachable?(:sys.get_state(conn), "s3cret-pw")
  end

  test "with reconnection a password given as text stays reachable in the state" do
    # Documented limit: the owner needs it to authenticate again.
    {port, _peer} = Peer.start(handshake(["AUTH", "alice", "s3cret-pw"]))
    {:ok, conn} = start(port, auth: {"alice", "s3cret-pw"}, reconnect: true)
    assert reachable?(:sys.get_state(conn), "s3cret-pw")
  end

  test "with reconnection a password source keeps only the source in the state" do
    {:ok, vault} = Agent.start_link(fn -> "s3cret-pw" end)
    {port, _peer} = Peer.start(handshake(["AUTH", "alice", "s3cret-pw"]))

    {:ok, conn} =
      start(port, auth: {"alice", fn -> Agent.get(vault, & &1) end}, reconnect: true)

    refute reachable?(:sys.get_state(conn), "s3cret-pw")
  end

  # ── Replies and deadlines ────────────────────────────────────────────

  test "a short reply returns without waiting for the deadline" do
    {conn, _peer} = connected([{:expect, cmd(["GET", "k"])}, {:send, "$1\r\nv\r\n"}])
    {micros, result} = :timer.tc(fn -> Skeg.command(conn, ["GET", "k"], timeout: 5000) end)
    assert result == {:ok, "v"}
    assert micros < 1_000_000
  end

  test "a reply arriving one byte at a time is assembled" do
    reply = "*2\r\n$3\r\nabc\r\n:42\r\n"
    trickle = for <<byte <- reply>>, step <- [{:send, <<byte>>}, {:pause, 1}], do: step
    {conn, peer} = connected([{:expect, cmd(["X"])} | trickle])
    assert Skeg.command(conn, ["X"]) == {:ok, ["abc", 42]}
    assert Peer.outcome(peer) == :ok
  end

  test "a slow peer is bounded by one deadline for the whole reply" do
    trickle =
      for <<byte <- "$10\r\n0123456789\r\n">>, step <- [{:send, <<byte>>}, {:pause, 50}], do: step

    {conn, _peer} = connected([{:expect, cmd(["X"])} | trickle])
    {micros, result} = :timer.tc(fn -> Skeg.command(conn, ["X"], timeout: 300) end)
    assert result == {:error, unknown(:timeout)}
    assert micros < 600_000
  end

  test "a reply larger than the limit is rejected" do
    {conn, _peer} =
      connected([{:expect, cmd(["X"])}, {:send, "$100\r\n" <> String.duplicate("a", 100)}],
        max_reply_bytes: 64
      )

    assert Skeg.command(conn, ["X"]) == {:error, unknown(:reply_too_large)}
  end

  test "a reply over the limit in small fragments is rejected" do
    chunks = for _ <- 1..20, step <- [{:send, "aaaaaaaa"}, {:pause, 2}], do: step

    {conn, _peer} =
      connected([{:expect, cmd(["X"])}, {:send, "$160\r\n"} | chunks], max_reply_bytes: 64)

    assert Skeg.command(conn, ["X"]) == {:error, unknown(:reply_too_large)}
  end

  test "a server error leaves the connection usable" do
    {conn, peer} =
      connected([
        {:expect, cmd(["GET", "k"])},
        {:send, "-ERR wrong type\r\n"},
        {:expect, cmd(["PING"])},
        {:send, "+PONG\r\n"}
      ])

    assert Skeg.command(conn, ["GET", "k"]) ==
             {:error, %Error{kind: :server, code: "ERR", message: "wrong type"}}

    assert Skeg.command(conn, ["PING"]) == {:ok, "PONG"}
    assert Peer.outcome(peer) == :ok
  end

  test "a blob error is a server error" do
    {conn, _peer} = connected([{:expect, cmd(["X"])}, {:send, "!10\r\nNOAUTH abc\r\n"}])

    assert Skeg.command(conn, ["X"]) ==
             {:error, %Error{kind: :server, code: "NOAUTH", message: "abc"}}
  end

  test "errors inside an aggregate stay values" do
    {conn, _peer} = connected([{:expect, cmd(["X"])}, {:send, "*2\r\n+OK\r\n-ERR dim\r\n"}])

    assert Skeg.command(conn, ["X"]) ==
             {:ok, ["OK", %Error{kind: :server, code: "ERR", message: "dim"}]}
  end

  # ── Failures that close the connection ───────────────────────────────

  test "the peer closing mid-reply closes the connection" do
    {conn, _peer} = connected([{:expect, cmd(["X"])}, {:send, "$5\r\nab"}, :close])
    assert Skeg.command(conn, ["X"]) == {:error, unknown(:peer_closed)}
    assert Skeg.command(conn, ["X"]) == {:error, not_sent(:closed)}
  end

  test "a late reply never reaches the next request" do
    {conn, peer} =
      connected([
        {:expect, cmd(["GET", "a"])},
        {:pause, 300},
        {:send, "$1\r\na\r\n"},
        :expect_closed
      ])

    assert Skeg.command(conn, ["GET", "a"], timeout: 100) == {:error, unknown(:timeout)}
    assert Skeg.command(conn, ["GET", "b"]) == {:error, not_sent(:closed)}
    assert Peer.outcome(peer) == :ok
  end

  test "a malformed reply closes the connection" do
    {conn, peer} = connected([{:expect, cmd(["X"])}, {:send, "X\r\n"}, :expect_closed])
    assert Skeg.command(conn, ["X"]) == {:error, unknown({:protocol, {:unknown_marker, ?X}})}
    assert Peer.outcome(peer) == :ok
  end

  test "a second frame after a reply closes the connection" do
    {conn, peer} =
      connected([{:expect, cmd(["X"])}, {:send, "+OK\r\n+EXTRA\r\n"}, :expect_closed])

    assert Skeg.command(conn, ["X"]) == {:error, unknown(:trailing_data)}
    assert Peer.outcome(peer) == :ok
  end

  test "unsolicited bytes stop the next request before it is sent" do
    {conn, peer} =
      connected([
        {:expect, cmd(["PING"])},
        {:send, "+PONG\r\n"},
        {:pause, 50},
        {:send, "+JUNK\r\n"},
        :expect_closed
      ])

    assert Skeg.command(conn, ["PING"]) == {:ok, "PONG"}
    Process.sleep(150)
    assert Skeg.command(conn, ["PING"]) == {:error, not_sent(:unsolicited_data)}
    assert Peer.outcome(peer) == :ok
  end

  # ── Concurrency and the request queue ────────────────────────────────

  test "a request whose deadline passes in the queue is never sent" do
    {conn, peer} =
      connected([
        {:expect, cmd(["GET", "slow"])},
        {:pause, 300},
        {:send, "+1\r\n"},
        # The queued request must not arrive, not even after the slow one.
        {:expect_silence, 300},
        {:expect, cmd(["PING"])},
        {:send, "+PONG\r\n"}
      ])

    slow = Task.async(fn -> Skeg.command(conn, ["GET", "slow"], timeout: 2000) end)
    Process.sleep(50)

    assert Skeg.command(conn, ["GET", "queued"], timeout: 100) ==
             {:error, not_sent(:deadline_exceeded)}

    assert Task.await(slow) == {:ok, "1"}
    Process.sleep(400)
    assert Skeg.command(conn, ["PING"]) == {:ok, "PONG"}
    assert Peer.outcome(peer) == :ok
  end

  test "concurrent callers each get their own reply" do
    callers = 20
    request_size = byte_size(cmd(["ECHO", "id-00"]))

    echo = fn request ->
      {:ok, ["ECHO", id], "", _} = RESP.decode(request, RESP.new())
      "$#{byte_size(id)}\r\n#{id}\r\n"
    end

    {conn, peer} = connected(List.duplicate({:respond, request_size, echo}, callers))

    results =
      1..callers
      |> Enum.map(fn n ->
        id = "id-" <> String.pad_leading(Integer.to_string(n), 2, "0")
        Task.async(fn -> {id, Skeg.command(conn, ["ECHO", id])} end)
      end)
      |> Task.await_many()

    for {id, result} <- results, do: assert(result == {:ok, id})
    assert Peer.outcome(peer) == :ok
  end

  test "a caller that dies mid-request does not shift the replies" do
    {conn, peer} =
      connected([
        {:expect, cmd(["GET", "a"])},
        {:pause, 200},
        {:send, "$1\r\na\r\n"},
        {:expect, cmd(["GET", "b"])},
        {:send, "$1\r\nb\r\n"}
      ])

    caller = spawn(fn -> Skeg.command(conn, ["GET", "a"]) end)
    Process.sleep(50)
    Process.exit(caller, :kill)
    assert Skeg.command(conn, ["GET", "b"]) == {:ok, "b"}
    assert Peer.outcome(peer) == :ok
  end

  test "a closed connection refuses requests without sending" do
    {conn, peer} = connected([:expect_closed])
    assert Skeg.close(conn) == :ok
    assert Skeg.command(conn, ["PING"]) == {:error, not_sent(:closed)}
    assert Skeg.close(conn) == :ok
    assert Peer.outcome(peer) == :ok
  end

  test "a request queued behind a close is reported as not sent" do
    {conn, peer} =
      connected([
        {:expect, cmd(["GET", "slow"])},
        {:pause, 200},
        {:send, "+1\r\n"},
        :expect_closed
      ])

    slow = Task.async(fn -> Skeg.command(conn, ["GET", "slow"]) end)
    Process.sleep(50)
    closing = Task.async(fn -> Skeg.close(conn) end)
    Process.sleep(50)
    assert Skeg.command(conn, ["GET", "late"]) == {:error, not_sent(:closed)}
    assert Task.await(slow) == {:ok, "1"}
    assert Task.await(closing) == :ok
    assert Peer.outcome(peer) == :ok
  end

  # ── Reconnection and supervision ─────────────────────────────────────

  test "reconnection is opt-in, authenticates again and never replays" do
    auth = ["AUTH", "alice", "pw"]

    {port, peer} =
      Peer.start_many([
        handshake(auth) ++ [{:expect, cmd(["SET", "k", "1"])}, :close],
        # The lost SET must not be sent again: GET comes right after HELLO.
        handshake(auth) ++ [{:expect, cmd(["GET", "k"])}, {:send, "$1\r\n1\r\n"}]
      ])

    {:ok, conn} = start(port, auth: {"alice", "pw"}, reconnect: true)
    assert Skeg.command(conn, ["SET", "k", "1"]) == {:error, unknown(:peer_closed)}
    assert Skeg.command(conn, ["GET", "k"]) == {:ok, "1"}
    assert Peer.outcome(peer) == :ok
  end

  test "with reconnection, a connection closed while idle is reopened for the same request" do
    {port, peer} =
      Peer.start_many([
        handshake() ++ [:close],
        handshake() ++ [{:expect, cmd(["GET", "k"])}, {:send, "$1\r\n1\r\n"}]
      ])

    {:ok, conn} = start(port, reconnect: true)
    Process.sleep(100)
    assert Skeg.command(conn, ["GET", "k"]) == {:ok, "1"}
    assert Peer.outcome(peer) == :ok
  end

  test "without reconnection, a connection closed while idle refuses the request unsent" do
    {conn, peer} = connected([:close])
    Process.sleep(100)
    assert Skeg.command(conn, ["GET", "k"]) == {:error, not_sent(:closed)}
    assert Peer.outcome(peer) == :ok
  end

  test "a failed reconnection reports the request as not sent" do
    {conn, _peer} = connected([{:expect, cmd(["X"])}, :close], reconnect: true)
    assert Skeg.command(conn, ["X"]) == {:error, unknown(:peer_closed)}

    assert {:error, %Error{kind: :not_sent, reason: {:reconnect, %Error{}}} = error} =
             Skeg.command(conn, ["X"], timeout: 200)

    assert Error.nothing_applied?(error)
  end

  test "an owner restarted by its supervisor serves the next request" do
    name = :"skeg_restart_#{System.unique_integer([:positive])}"
    ping = [{:expect, cmd(["PING"])}, {:send, "+PONG\r\n"}]
    {port, peer} = Peer.start_many([handshake() ++ ping, handshake() ++ ping])

    start_supervised!({Skeg, host: "127.0.0.1", port: port, name: name})
    assert Skeg.command(name, ["PING"]) == {:ok, "PONG"}

    first = Process.whereis(name)
    Process.exit(first, :kill)
    wait_until(fn -> Process.whereis(name) not in [nil, first] end)

    assert Skeg.command(name, ["PING"]) == {:ok, "PONG"}
    assert Peer.outcome(peer) == :ok
  end

  # ── Pipelines and request limits ─────────────────────────────────────

  test "a pipeline returns replies in order with errors in place" do
    commands = [["SET", "a", "1"], ["INCR", "a"], ["GET", "b"]]

    {conn, peer} =
      connected([
        {:expect, Enum.map_join(commands, &cmd/1)},
        {:send, "+OK\r\n-ERR not an integer\r\n_\r\n"}
      ])

    assert Skeg.pipeline(conn, commands) ==
             {:ok, ["OK", %Error{kind: :server, code: "ERR", message: "not an integer"}, nil]}

    assert Peer.outcome(peer) == :ok
  end

  test "an empty pipeline sends nothing" do
    {conn, peer} = connected([{:expect_silence, 100}])
    assert Skeg.pipeline(conn, []) == {:ok, []}
    assert Peer.outcome(peer) == :ok
  end

  test "a pipeline cut short leaves its outcome unknown" do
    commands = [["SET", "a", "1"], ["SET", "b", "2"]]

    {conn, _peer} =
      connected([{:expect, Enum.map_join(commands, &cmd/1)}, {:send, "+OK\r\n"}, :close])

    assert Skeg.pipeline(conn, commands) == {:error, unknown(:peer_closed)}
  end

  test "a pipeline over the configured limit is refused before sending" do
    {conn, peer} =
      connected([{:expect_silence, 200}, {:expect, cmd(["PING"])}, {:send, "+PONG\r\n"}],
        max_pipeline: 2
      )

    assert {:error, %Error{kind: :invalid_argument} = error} =
             Skeg.pipeline(conn, [["PING"], ["PING"], ["PING"]])

    assert Error.nothing_applied?(error)
    # After the peer's silence window: the refused request never arrived.
    Process.sleep(300)
    assert Skeg.command(conn, ["PING"]) == {:ok, "PONG"}
    assert Peer.outcome(peer) == :ok
  end

  test "a request over the configured size is refused before sending" do
    {conn, peer} =
      connected([{:expect_silence, 200}, {:expect, cmd(["PING"])}, {:send, "+PONG\r\n"}],
        max_request_bytes: 64
      )

    assert {:error, %Error{kind: :invalid_argument}} =
             Skeg.command(conn, ["SET", "k", String.duplicate("v", 100)])

    Process.sleep(300)
    assert Skeg.command(conn, ["PING"]) == {:ok, "PONG"}
    assert Peer.outcome(peer) == :ok
  end

  # ── Error classification ─────────────────────────────────────────────

  test "only errors before sending prove nothing was applied" do
    for kind <- [:not_sent, :connect_failed, :invalid_argument] do
      assert Error.nothing_applied?(%Error{kind: kind})
    end

    for kind <- [:server, :outcome_unknown, :unexpected_reply] do
      refute Error.nothing_applied?(%Error{kind: kind})
    end
  end

  test "temporary refusals are named by the server's whole first word" do
    assert Error.temporary?(%Error{kind: :server, code: "BACKPRESSURE"})
    assert Error.temporary?(%Error{kind: :server, code: "RATELIMITED"})
    refute Error.temporary?(%Error{kind: :server, code: "BACKPRESSUREX"})
    refute Error.temporary?(%Error{kind: :server, code: "ERR", message: "BACKPRESSURE"})
    refute Error.temporary?(%Error{kind: :not_sent, reason: :deadline_exceeded})
  end

  # Whether `secret` occurs anywhere in `term`, closure environments included.
  defp reachable?(term, secret) when is_binary(term), do: :binary.match(term, secret) != :nomatch

  defp reachable?(term, secret) when is_function(term) do
    {:env, env} = :erlang.fun_info(term, :env)
    reachable?(env, secret)
  end

  defp reachable?(term, secret) when is_tuple(term), do: reachable?(Tuple.to_list(term), secret)
  defp reachable?(%{} = term, secret), do: reachable?(Map.to_list(term), secret)
  defp reachable?([head | tail], secret), do: reachable?(head, secret) or reachable?(tail, secret)
  defp reachable?(_term, _secret), do: false

  defp wait_until(check, attempts \\ 100) do
    cond do
      check.() ->
        :ok

      attempts == 0 ->
        flunk("condition not reached")

      true ->
        Process.sleep(10)
        wait_until(check, attempts - 1)
    end
  end
end
