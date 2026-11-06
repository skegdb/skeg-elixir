defmodule Skeg.CommandsTest do
  use ExUnit.Case, async: true

  alias Skeg.{Error, KV, RESP, Server, Vector}
  alias Skeg.Test.Peer

  # ── Wire helpers ─────────────────────────────────────────────────────

  defp cmd(args), do: IO.iodata_to_binary(RESP.encode(args))
  defp bulk(s), do: "$#{byte_size(s)}\r\n#{s}\r\n"
  defp simple(s), do: "+#{s}\r\n"
  defp int(n), do: ":#{n}\r\n"
  defp dbl(x), do: ",#{x}\r\n"
  defp bool(true), do: "#t\r\n"
  defp bool(false), do: "#f\r\n"
  defp null, do: "_\r\n"
  defp arr(items), do: "*#{length(items)}\r\n" <> Enum.join(items)

  defp map(pairs),
    do: "%#{length(pairs)}\r\n" <> Enum.map_join(pairs, fn {k, v} -> simple(k) <> v end)

  defp f32(xs), do: for(x <- xs, into: <<>>, do: <<x::float-little-32>>)

  # A connection whose peer expects `args` and answers `reply`.
  defp answering(args, reply) do
    {port, peer} =
      Peer.start([
        {:expect, cmd(["HELLO", "3"])},
        {:send, "%1\r\n+server\r\n+skeg\r\n"},
        {:expect, cmd(args)},
        {:send, reply}
      ])

    {:ok, conn} = Skeg.start_link(port: port)
    {conn, peer}
  end

  # A connection that must send nothing after the handshake.
  defp silent do
    {port, _peer} =
      Peer.start([
        {:expect, cmd(["HELLO", "3"])},
        {:send, "%1\r\n+server\r\n+skeg\r\n"},
        {:expect_silence, 200}
      ])

    {:ok, conn} = Skeg.start_link(port: port)
    conn
  end

  defp unexpected(value), do: {:error, %Error{kind: :unexpected_reply, reason: value}}

  # ── KV ───────────────────────────────────────────────────────────────

  describe "KV" do
    test "get returns the value, nil when missing, and keeps an empty value" do
      {conn, _} = answering(["GET", "k"], bulk("v\r\n"))
      assert KV.get(conn, "k") == {:ok, "v\r\n"}

      {conn, _} = answering(["GET", "k"], null())
      assert KV.get(conn, "k") == {:ok, nil}

      {conn, _} = answering(["GET", "k"], "$-1\r\n")
      assert KV.get(conn, "k") == {:ok, nil}

      {conn, _} = answering(["GET", "k"], bulk(""))
      assert KV.get(conn, "k") == {:ok, ""}
    end

    test "set returns :ok only for OK" do
      {conn, peer} = answering(["SET", "k", <<0, 255>>], simple("OK"))
      assert KV.set(conn, "k", <<0, 255>>) == :ok
      assert Peer.outcome(peer) == :ok

      {conn, _} = answering(["SET", "k", "v"], simple("QUEUED"))
      assert KV.set(conn, "k", "v") == unexpected("QUEUED")
    end

    test "a server refusal is a server error" do
      {conn, _} = answering(["SET", "k", "v"], "-READONLY server is read-only\r\n")
      assert {:error, %Error{kind: :server, code: "READONLY"}} = KV.set(conn, "k", "v")
    end

    test "delete counts the keys removed and needs one key" do
      {conn, _} = answering(["DEL", "a", "b"], int(1))
      assert KV.delete(conn, ["a", "b"]) == {:ok, 1}
      assert_raise ArgumentError, fn -> KV.delete(silent(), []) end
    end

    test "mget keeps the order and the gaps" do
      {conn, _} = answering(["MGET", "a", "b", "c"], arr([bulk("1"), null(), bulk("")]))
      assert KV.mget(conn, ["a", "b", "c"]) == {:ok, ["1", nil, ""]}
      assert_raise ArgumentError, fn -> KV.mget(silent(), []) end
    end

    test "mget refuses a reply with another number of values" do
      {conn, _} = answering(["MGET", "a", "b"], arr([bulk("1")]))
      assert KV.mget(conn, ["a", "b"]) == unexpected(["1"])
    end

    test "incr and incr_by return the new value" do
      {conn, _} = answering(["INCR", "n"], int(4))
      assert KV.incr(conn, "n") == {:ok, 4}

      {conn, _} = answering(["INCRBY", "n", "-3"], int(1))
      assert KV.incr_by(conn, "n", -3) == {:ok, 1}

      {conn, _} = answering(["INCR", "n"], bulk("4"))
      assert KV.incr(conn, "n") == unexpected("4")
    end
  end

  # ── Server ───────────────────────────────────────────────────────────

  defp capabilities do
    map([
      {"version", bulk("0.8.0")},
      {"kinds", arr([simple("tq2"), simple("f32"), simple("tq9")])},
      {"create_default_kind", simple("tq2")},
      {"features", arr([simple("vsearch.filter")])},
      {"limits", map([{"max_dim", int(4096)}, {"max_k", int(1000)}, {"max_l", int(512)}])},
      {"access_mode", simple("read-write")},
      {"auth", map([{"supported", bool(true)}, {"required", bool(false)}])},
      {"extra", int(1)}
    ])
  end

  describe "Server" do
    test "ping expects PONG" do
      {conn, _} = answering(["PING"], simple("PONG"))
      assert Server.ping(conn) == :ok

      {conn, _} = answering(["PING"], simple("OK"))
      assert Server.ping(conn) == unexpected("OK")
    end

    test "capabilities are decoded, unknown kinds kept as text" do
      {conn, _} = answering(["SKEG.CAPABILITIES"], capabilities())
      assert {:ok, caps} = Server.capabilities(conn)
      assert caps.version == "0.8.0"
      assert caps.kinds == [:tq2, :f32, "tq9"]
      assert caps.default_kind == :tq2
      assert caps.features == ["vsearch.filter"]
      assert caps.limits == %{max_dim: 4096, max_k: 1000, max_l: 512}
      refute caps.read_only
      assert caps.auth_supported
      refute caps.auth_required
      assert {:map, _} = caps.raw
    end

    test "a read-only server is reported as read-only" do
      reply =
        String.replace(
          capabilities(),
          "+access_mode\r\n+read-write",
          "+access_mode\r\n+read-only"
        )

      {conn, _} = answering(["SKEG.CAPABILITIES"], reply)
      assert {:ok, %{read_only: true}} = Server.capabilities(conn)
    end

    test "capabilities missing a field are an unexpected reply" do
      reply = map([{"version", bulk("0.8.0")}])
      {conn, _} = answering(["SKEG.CAPABILITIES"], reply)
      assert {:error, %Error{kind: :unexpected_reply}} = Server.capabilities(conn)
    end

    test "whoami splits tenant and mode" do
      {conn, _} = answering(["SKEG.WHOAMI"], bulk("tenant=alice mode=rw"))
      assert Server.whoami(conn) == {:ok, %{tenant: "alice", mode: "rw"}}

      {conn, _} = answering(["SKEG.WHOAMI"], bulk("alice"))
      assert Server.whoami(conn) == unexpected("alice")
    end
  end

  # ── Index lifecycle ──────────────────────────────────────────────────

  @create ["SKEG.VINDEX.CREATE", "docs", "4", "KIND"]

  describe "Vector.create" do
    test "defaults to a durable disk tq2 index, every setting explicit" do
      args = @create ++ ["tq2", "BACKEND", "disk", "PERSISTENCE", "durable"]
      {conn, peer} = answering(args, simple("OK"))
      assert Vector.create(conn, "docs", 4) == :ok
      assert Peer.outcome(peer) == :ok
    end

    test "in-memory, kind, search list and if-not-exists are explicit options" do
      args =
        @create ++
          ["f32", "BACKEND", "flat", "PERSISTENCE", "ephemeral", "L", "64", "IFNOTEXISTS"]

      {conn, peer} = answering(args, simple("OK"))

      assert Vector.create(conn, "docs", 4,
               kind: :f32,
               in_memory: true,
               search_list: 64,
               if_not_exists: true
             ) == :ok

      assert Peer.outcome(peer) == :ok
    end

    test "an unknown kind or option is refused before sending" do
      conn = silent()
      assert_raise ArgumentError, fn -> Vector.create(conn, "docs", 4, kind: :tq3) end
      assert_raise ArgumentError, fn -> Vector.create(conn, "docs", 4, backend: :flat) end
      assert_raise ArgumentError, fn -> Vector.create(conn, "docs", 0) end
    end

    test "drop expects OK" do
      {conn, _} = answering(["SKEG.VINDEX.DROP", "docs"], simple("OK"))
      assert Vector.drop(conn, "docs") == :ok
    end
  end

  defp info do
    [
      {"dim", int(4)},
      {"kind", simple("tq2")},
      {"backend", simple("disk")},
      {"persistence", simple("durable")},
      {"l", int(64)},
      {"r", int(32)},
      {"count", int(3)},
      {"bytes_disk", null()},
      {"bytes_ram", int(1024)},
      {"created_at", int(1_700_000_000_000)},
      {"incarnation", bulk("abc")},
      {"dirty", bool(true)}
    ]
  end

  describe "Vector.info and list" do
    test "info decodes the map, nulls included" do
      {conn, _} = answering(["SKEG.VINDEX.INFO", "docs"], map(info()))
      assert {:ok, info} = Vector.info(conn, "docs")

      assert %Vector.Info{
               dim: 4,
               kind: :tq2,
               backend: :disk,
               persistence: :durable,
               search_list: 64,
               degree: 32,
               count: 3,
               bytes_disk: nil,
               bytes_ram: 1024,
               created_at: 1_700_000_000_000,
               incarnation: "abc",
               dirty: true
             } = info
    end

    test "info keeps names it does not know as text" do
      pairs = List.keyreplace(info(), "backend", 0, {"backend", simple("ring")})
      {conn, _} = answering(["SKEG.VINDEX.INFO", "docs"], map(pairs))
      assert {:ok, %Vector.Info{backend: "ring"}} = Vector.info(conn, "docs")
    end

    test "info with a field of the wrong type is an unexpected reply" do
      pairs = List.keyreplace(info(), "count", 0, {"count", bulk("3")})
      {conn, _} = answering(["SKEG.VINDEX.INFO", "docs"], map(pairs))
      assert {:error, %Error{kind: :unexpected_reply}} = Vector.info(conn, "docs")
    end

    test "list parses one index per line" do
      text =
        "name=docs dim=4 kind=tq2 backend=disk n_vectors=3 resident=1/2\n" <>
          "name=tmp dim=8 kind=f32 backend=flat n_vectors=0 resident=1/1\n"

      {conn, _} = answering(["SKEG.VINDEX.LIST"], bulk(text))

      assert Vector.list(conn) ==
               {:ok,
                [
                  %Vector.Summary{
                    name: "docs",
                    dim: 4,
                    kind: :tq2,
                    backend: :disk,
                    vectors: 3,
                    shards_resident: 1,
                    shards_total: 2
                  },
                  %Vector.Summary{
                    name: "tmp",
                    dim: 8,
                    kind: :f32,
                    backend: :flat,
                    vectors: 0,
                    shards_resident: 1,
                    shards_total: 1
                  }
                ]}
    end

    test "an empty list is no index; a malformed line is an unexpected reply" do
      {conn, _} = answering(["SKEG.VINDEX.LIST"], bulk(""))
      assert Vector.list(conn) == {:ok, []}

      {conn, _} = answering(["SKEG.VINDEX.LIST"], bulk("name=docs dim=x\n"))
      assert Vector.list(conn) == unexpected("name=docs dim=x\n")
    end
  end

  # ── Rows ─────────────────────────────────────────────────────────────

  describe "Vector rows" do
    test "set sends the id in decimal and the vector as f32 LE" do
      args = ["SKEG.VSET", "docs", "18446744073709551615", f32([1.0, -0.5])]
      {conn, peer} = answering(args, simple("OK"))
      assert Vector.set(conn, "docs", 18_446_744_073_709_551_615, [1.0, -0.5]) == :ok
      assert Peer.outcome(peer) == :ok
    end

    test "set with a payload, empty included" do
      args = ["SKEG.VSET", "docs", "1", f32([1.0]), "PAYLOAD", ""]
      {conn, peer} = answering(args, simple("OK"))
      assert Vector.set(conn, "docs", 1, [1.0], payload: "") == :ok
      assert Peer.outcome(peer) == :ok
    end

    test "invalid ids, vectors and payloads are refused before sending" do
      conn = silent()
      assert_raise ArgumentError, fn -> Vector.set(conn, "docs", -1, [1.0]) end
      assert_raise ArgumentError, fn -> Vector.set(conn, "docs", 1.0, [1.0]) end
      assert_raise ArgumentError, fn -> Vector.set(conn, "docs", 1, []) end
      assert_raise ArgumentError, fn -> Vector.set(conn, "docs", 1, [1.0e39]) end

      payload = :binary.copy("x", Vector.max_payload_bytes() + 1)
      assert_raise ArgumentError, fn -> Vector.set(conn, "docs", 1, [1.0], payload: payload) end
    end

    test "get decodes the vector, nil when missing" do
      {conn, _} = answering(["SKEG.VGET", "docs", "7"], bulk(f32([0.25, -2.0])))
      assert Vector.get(conn, "docs", 7) == {:ok, [0.25, -2.0]}

      {conn, _} = answering(["SKEG.VGET", "docs", "7"], null())
      assert Vector.get(conn, "docs", 7) == {:ok, nil}

      {conn, _} = answering(["SKEG.VGET", "docs", "7"], bulk("abc"))
      assert Vector.get(conn, "docs", 7) == unexpected("abc")
    end

    test "delete reports whether a row was removed" do
      {conn, _} = answering(["SKEG.VDEL", "docs", "7"], int(1))
      assert Vector.delete(conn, "docs", 7) == {:ok, true}

      {conn, _} = answering(["SKEG.VDEL", "docs", "7"], int(0))
      assert Vector.delete(conn, "docs", 7) == {:ok, false}

      {conn, _} = answering(["SKEG.VDEL", "docs", "7"], int(2))
      assert Vector.delete(conn, "docs", 7) == unexpected(2)
    end
  end

  describe "Vector.set_many" do
    @vmset ["SKEG.VMSET", "docs"]

    test "sends id, vector, payload triples; no payload is empty" do
      args = @vmset ++ ["1", f32([1.0]), "", "2", f32([2.0]), "p"]
      {conn, peer} = answering(args, arr([simple("OK"), simple("OK")]))
      assert Vector.set_many(conn, "docs", [{1, [1.0]}, {2, [2.0], "p"}]) == {:ok, [:ok, :ok]}
      assert Peer.outcome(peer) == :ok
    end

    test "each item keeps its own result, in its position" do
      args = @vmset ++ ["1", f32([1.0]), "", "2", f32([2.0]), "", "3", f32([3.0]), ""]
      reply = arr([simple("OK"), "-ERR dim mismatch\r\n", simple("OK")])
      {conn, _} = answering(args, reply)

      assert {:ok, [:ok, {:error, %Error{kind: :server, code: "ERR"}}, :ok]} =
               Vector.set_many(conn, "docs", [{1, [1.0]}, {2, [2.0]}, {3, [3.0]}])
    end

    test "a batch where every item failed is still a list of failures" do
      args = @vmset ++ ["1", f32([1.0]), ""]
      {conn, _} = answering(args, arr(["-ERR no\r\n"]))

      assert {:ok, [{:error, %Error{kind: :server}}]} =
               Vector.set_many(conn, "docs", [{1, [1.0]}])
    end

    test "a reply that is not one result per item is an unexpected reply" do
      args = @vmset ++ ["1", f32([1.0]), "", "2", f32([2.0]), ""]

      {conn, _} = answering(args, int(2))
      assert Vector.set_many(conn, "docs", [{1, [1.0]}, {2, [2.0]}]) == unexpected(2)

      {conn, _} = answering(args, arr([simple("OK")]))
      assert Vector.set_many(conn, "docs", [{1, [1.0]}, {2, [2.0]}]) == unexpected(["OK"])

      {conn, _} = answering(args, arr([simple("OK"), int(1)]))
      assert Vector.set_many(conn, "docs", [{1, [1.0]}, {2, [2.0]}]) == unexpected(["OK", 1])
    end

    test "a refusal of the whole batch is a server error" do
      args = @vmset ++ ["1", f32([1.0]), ""]
      {conn, _} = answering(args, "-BACKPRESSURE try later\r\n")

      assert {:error, %Error{code: "BACKPRESSURE"} = e} =
               Vector.set_many(conn, "docs", [{1, [1.0]}])

      refute Error.nothing_applied?(e)
    end

    test "empty, oversized and empty-payload batches are refused before sending" do
      conn = silent()
      assert_raise ArgumentError, fn -> Vector.set_many(conn, "docs", []) end
      assert_raise ArgumentError, fn -> Vector.set_many(conn, "docs", [{1, [1.0], ""}]) end
      assert_raise ArgumentError, fn -> Vector.set_many(conn, "docs", [{1, [1.0], 7}]) end

      too_many = for id <- 0..Vector.max_batch_items(), do: {id, [1.0]}
      assert_raise ArgumentError, fn -> Vector.set_many(conn, "docs", too_many) end
    end
  end

  # ── Search ───────────────────────────────────────────────────────────

  describe "Vector.search" do
    test "sends k and the default search list; hits come best first" do
      args = ["SKEG.VSEARCH", "docs", "2", "0", f32([1.0, 0.0])]
      reply = arr([bulk("7"), dbl(0.5), bulk("18446744073709551615"), dbl(0.25)])
      {conn, peer} = answering(args, reply)

      assert Vector.search(conn, "docs", [1.0, 0.0], 2) ==
               {:ok,
                [
                  %Vector.Hit{id: 7, score: 0.5, payload: nil},
                  %Vector.Hit{id: 18_446_744_073_709_551_615, score: 0.25, payload: nil}
                ]}

      assert Peer.outcome(peer) == :ok
    end

    test "search list, payloads and filter are options" do
      args =
        ["SKEG.VSEARCH", "docs", "3", "64", f32([1.0]), "WITHPAYLOAD", "FILTER", "lang = it"]

      reply = arr([bulk("1"), dbl(1.0), bulk("lang=it"), bulk("2"), dbl(0.5), null()])
      {conn, _} = answering(args, reply)

      assert Vector.search(conn, "docs", [1.0], 3,
               search_list: 64,
               with_payload: true,
               filter: "lang = it"
             ) ==
               {:ok,
                [
                  %Vector.Hit{id: 1, score: 1.0, payload: "lang=it"},
                  %Vector.Hit{id: 2, score: 0.5, payload: nil}
                ]}
    end

    test "malformed hits are an unexpected reply" do
      args = ["SKEG.VSEARCH", "docs", "1", "0", f32([1.0])]

      for reply <- [
            arr([bulk("01"), dbl(1.0)]),
            arr([bulk("-1"), dbl(1.0)]),
            arr([bulk("18446744073709551616"), dbl(1.0)]),
            arr([bulk("1"), dbl("inf")]),
            arr([bulk("1"), int(1)]),
            arr([bulk("1")])
          ] do
        {conn, _} = answering(args, reply)
        assert {:error, %Error{kind: :unexpected_reply}} = Vector.search(conn, "docs", [1.0], 1)
      end
    end

    test "invalid k or search list is refused before sending" do
      conn = silent()
      assert_raise ArgumentError, fn -> Vector.search(conn, "docs", [1.0], 0) end
      assert_raise ArgumentError, fn -> Vector.search(conn, "docs", [1.0], 1, search_list: -1) end
      assert_raise ArgumentError, fn -> Vector.search(conn, "docs", [1.0], 1, filter: 1) end
    end
  end

  # ── Per-call timeout ─────────────────────────────────────────────────

  # A connection whose peer receives `args` and answers `reply` after
  # 500 ms: a call with a shorter timeout gets the timeout, not the reply.
  defp late(args, reply) do
    {port, _peer} =
      Peer.start([
        {:expect, cmd(["HELLO", "3"])},
        {:send, "%1\r\n+server\r\n+skeg\r\n"},
        {:expect, cmd(args)},
        {:pause, 500},
        {:send, reply}
      ])

    {:ok, conn} = Skeg.start_link(port: port)
    conn
  end

  @timed_out {:error, %Error{kind: :outcome_unknown, reason: :timeout}}

  test "wrappers pass the timeout option to the request" do
    assert KV.get(late(["GET", "k"], bulk("v")), "k", timeout: 50) == @timed_out

    conn = late(["SKEG.VSEARCH", "docs", "1", "0", f32([1.0])], arr([]))
    assert Vector.search(conn, "docs", [1.0], 1, timeout: 50) == @timed_out

    args = @create ++ ["tq2", "BACKEND", "disk", "PERSISTENCE", "durable"]
    assert Vector.create(late(args, simple("OK")), "docs", 4, timeout: 50) == @timed_out

    conn = late(["SKEG.VSET", "docs", "1", f32([1.0])], simple("OK"))
    assert Vector.set(conn, "docs", 1, [1.0], timeout: 50) == @timed_out
  end
end
