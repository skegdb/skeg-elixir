defmodule Skeg.LiveTest do
  @moduledoc """
  Cases against a real server: strict multi-tenant RESP3 with two tenant
  logins, `alice` and `bob`.

  Run with `test/live.sh`. Requires `SKEG_SERVER_MANIFEST` and
  `SKEG_CLI_MANIFEST` (schema 1: binary path, SHA-256, source commit); a
  missing or mismatched manifest fails every case. The suite fails unless
  exactly 18 cases ran, none failed, and the server exited with status
  0 after SIGTERM. `SKEG_TEST_EVIDENCE_DIR`, when set, receives the server
  log.
  """

  use ExUnit.Case, async: false

  alias Skeg.{Error, KV, Server, Vector}
  alias Skeg.Test.{LiveServer, Proxy}

  @moduletag :live
  @cases 18
  @dim 8
  @alice {"alice", "alice-live-pw-1"}
  @bob {"bob", "bob-live-pw-2"}

  # ── Server for the module ────────────────────────────────────────────

  setup_all do
    started = :atomics.new(1, [])
    stopped = :atomics.new(1, [])
    ExUnit.after_suite(&verdict(&1, started, stopped))

    server_manifest = LiveServer.manifest!("SKEG_SERVER_MANIFEST")
    cli_manifest = LiveServer.manifest!("SKEG_CLI_MANIFEST")
    IO.puts("\nserver #{LiveServer.describe(server_manifest)}")
    IO.puts("cli    #{LiveServer.describe(cli_manifest)}")

    root = LiveServer.private_dir("skeg-elixir-live-")
    File.mkdir!(Path.join(root, "data"))
    store = Path.join(root, "auth.kdb")
    create_logins(cli_manifest, root, store)

    server =
      LiveServer.start!(
        server_manifest,
        root,
        ["--tenant-auth", store, "--tenant-strict"],
        @alice
      )

    on_exit(fn ->
      stop = LiveServer.stop(server)

      IO.puts(
        "\n#{if stop == :ok, do: "ok  ", else: "FAIL"} server exits with status 0 after SIGTERM"
      )

      if stop != :ok, do: IO.puts("     #{inspect(stop)}")
      if stop == :ok, do: :atomics.put(stopped, 1, 1)
      release(root)
    end)

    %{server: server, started: started}
  end

  setup %{server: server, started: started} do
    :atomics.add(started, 1, 1)
    %{port: LiveServer.port(server)}
  end

  defp verdict(%{failures: failures}, started, stopped) do
    ran = :atomics.get(started, 1)
    clean_stop = :atomics.get(stopped, 1) == 1

    IO.puts(
      "live: #{ran} of #{@cases} cases started, #{failures} failures, clean stop: #{clean_stop}"
    )

    if ran != @cases or failures != 0 or not clean_stop do
      IO.puts("live: FAILED")
      System.halt(1)
    end
  end

  defp create_logins(cli, root, store) do
    pw = fn name, password ->
      LiveServer.write_private(Path.join(root, "#{name}.pw"), password)
    end

    {alice, alice_pw} = @alice
    {bob, bob_pw} = @bob

    LiveServer.cli!(cli, [
      "auth",
      "init",
      "--store",
      store,
      "--admin-user",
      "root",
      "--admin-tenant",
      "ops",
      "--password-file",
      pw.("root", "root-live-pw-0")
    ])

    for {user, password, tenant} <- [{alice, alice_pw, "acme"}, {bob, bob_pw, "beta"}] do
      LiveServer.cli!(cli, [
        "auth",
        "user",
        "create",
        "--store",
        store,
        "--user",
        user,
        "--tenant",
        tenant,
        "--password-file",
        pw.(user, password)
      ])
    end
  end

  # Keeps the server log in SKEG_TEST_EVIDENCE_DIR, when set, then deletes
  # the root with its data directory.
  defp release(root) do
    case System.get_env("SKEG_TEST_EVIDENCE_DIR") do
      nil -> :ok
      dir -> File.cp(Path.join(root, "server.log"), Path.join(dir, "resp3-server.log"))
    end

    File.rm_rf!(root)
  end

  # ── Helpers ──────────────────────────────────────────────────────────

  defp open(port, login, opts \\ []) do
    {:ok, conn} = Skeg.start_link([port: port, auth: login] ++ opts)
    conn
  end

  # Components are multiples of 1/32, exact in f32, so a vector read back
  # equals the one written. Seeds that differ modulo 64 give different
  # vectors.
  defp embedding(seed) do
    for i <- 0..(@dim - 1), do: rem(seed * 31 + i * 17 + seed * i * 7, 64) / 32 - 1.0
  end

  defp payload(id), do: "lang=#{if rem(id, 2) == 0, do: "it", else: "en"} year=#{2000 + id}"

  # ── Authentication ───────────────────────────────────────────────────

  test "anonymous connection is refused", %{port: port} do
    assert {:error, %Error{kind: :server, code: "NOAUTH"}} = Skeg.start_link(port: port)
  end

  test "wrong password is refused", %{port: port} do
    assert {:error, %Error{kind: :server, code: "WRONGPASS"}} =
             Skeg.start_link(port: port, auth: {"alice", "not-the-password"})
  end

  test "whoami names a distinct tenant per login", %{port: port} do
    assert {:ok, a} = Server.whoami(open(port, @alice))
    assert {:ok, b} = Server.whoami(open(port, @bob))
    assert a.mode == "tenant-aware"
    assert a.tenant != b.tenant
  end

  test "capabilities describe a strict writable server", %{port: port} do
    assert {:ok, caps} = Server.capabilities(open(port, @alice))
    assert caps.auth_supported
    assert caps.auth_required
    refute caps.read_only
    assert :tq2 in caps.kinds
    assert Server.has_feature?(caps, "vsearch.filter")
    assert Server.has_feature?(caps, "vindex.create.persistence")
    assert caps.limits.max_dim >= @dim
    assert caps.limits.max_k > 0
  end

  # ── Key-value ────────────────────────────────────────────────────────

  test "kv round trip", %{port: port} do
    conn = open(port, @alice)
    value = <<0, "\r\n", 255, "value">>
    assert KV.set(conn, "k1", value) == :ok
    assert KV.set(conn, "empty", "") == :ok
    assert KV.get(conn, "k1") == {:ok, value}
    assert KV.get(conn, "empty") == {:ok, ""}
    assert KV.get(conn, "missing") == {:ok, nil}
    assert KV.mget(conn, ["missing", "k1", "empty"]) == {:ok, [nil, value, ""]}
    assert KV.incr(conn, "counter") == {:ok, 1}
    assert KV.incr_by(conn, "counter", 41) == {:ok, 42}
    assert KV.delete(conn, ["k1", "missing"]) == {:ok, 1}
    assert KV.get(conn, "k1") == {:ok, nil}
  end

  test "a pipeline keeps each command's reply, errors included", %{port: port} do
    conn = open(port, @alice)

    assert {:ok, ["OK", %Error{kind: :server}, "v"]} =
             Skeg.pipeline(conn, [["SET", "p", "v"], ["INCR", "p"], ["GET", "p"]])
  end

  # ── Vectors ──────────────────────────────────────────────────────────

  test "durable index lifecycle", %{port: port} do
    conn = open(port, @alice)
    assert Vector.create(conn, "life", @dim) == :ok
    assert {:ok, info} = Vector.info(conn, "life")
    assert %Vector.Info{dim: @dim, kind: :tq2, backend: :disk, persistence: :durable} = info
    assert is_binary(info.incarnation)

    for id <- 1..20,
        do: assert(Vector.set(conn, "life", id, embedding(id), payload: payload(id)) == :ok)

    max_id = 18_446_744_073_709_551_615
    assert Vector.set(conn, "life", max_id, embedding(99)) == :ok

    assert Vector.get(conn, "life", 7) == {:ok, embedding(7)}
    assert Vector.get(conn, "life", 12_345) == {:ok, nil}

    assert {:ok, [%Vector.Hit{id: 7} | _]} = Vector.search(conn, "life", embedding(7), 3)

    assert {:ok, italian} =
             Vector.search(conn, "life", embedding(7), 20,
               search_list: 64,
               with_payload: true,
               filter: "lang = it"
             )

    assert italian != []

    for hit <- italian do
      assert rem(hit.id, 2) == 0
      assert hit.payload == payload(hit.id)
    end

    assert {:ok, [%Vector.Hit{id: ^max_id}]} = Vector.search(conn, "life", embedding(99), 1)

    assert Vector.delete(conn, "life", 20) == {:ok, true}
    assert Vector.delete(conn, "life", 20) == {:ok, false}
    assert {:ok, indexes} = Vector.list(conn)
    assert %Vector.Summary{dim: @dim} = Enum.find(indexes, &(&1.name == "life"))
  end

  test "batch reports each item", %{port: port} do
    conn = open(port, @alice)
    assert Vector.create(conn, "batch", @dim) == :ok

    assert {:ok, [:ok, {:error, %Error{kind: :server, code: "ERR"}}, :ok]} =
             Vector.set_many(conn, "batch", [
               {1, embedding(1), "lang=it"},
               {2, [1.0, 2.0]},
               {3, embedding(3)}
             ])

    assert {:ok, [_ | _]} = Vector.get(conn, "batch", 1)
    assert Vector.get(conn, "batch", 2) == {:ok, nil}
    assert {:ok, [_ | _]} = Vector.get(conn, "batch", 3)
  end

  test "in-memory index is flat and ephemeral", %{port: port} do
    conn = open(port, @alice)
    assert Vector.create(conn, "scratch", @dim, in_memory: true) == :ok

    assert {:ok, %Vector.Info{backend: :flat, persistence: :ephemeral}} =
             Vector.info(conn, "scratch")

    assert Vector.drop(conn, "scratch") == :ok
    assert {:error, %Error{kind: :server}} = Vector.info(conn, "scratch")
  end

  test "if_not_exists accepts only identical settings", %{port: port} do
    conn = open(port, @alice)
    assert Vector.create(conn, "idem", @dim, if_not_exists: true) == :ok
    assert Vector.create(conn, "idem", @dim, if_not_exists: true) == :ok

    assert {:error, %Error{kind: :server}} =
             Vector.create(conn, "idem", @dim * 2, if_not_exists: true)

    assert {:error, %Error{kind: :server}} = Vector.create(conn, "idem", @dim)
  end

  test "missing index is a server error", %{port: port} do
    conn = open(port, @alice)
    assert {:error, %Error{kind: :server}} = Vector.info(conn, "absent")
    assert {:error, %Error{kind: :server}} = Vector.search(conn, "absent", embedding(1), 1)
  end

  test "tenants do not see each other's data", %{port: port} do
    alice = open(port, @alice)
    bob = open(port, @bob)
    assert Vector.create(alice, "mine", @dim) == :ok
    assert Vector.set(alice, "mine", 7, embedding(7)) == :ok
    assert KV.set(alice, "shared-name", "alice") == :ok

    assert {:ok, indexes} = Vector.list(bob)
    refute Enum.any?(indexes, &(&1.name == "mine"))
    assert Vector.create(bob, "mine", 4) == :ok
    assert Vector.set(bob, "mine", 7, [1.0, 0.0, 0.0, 0.0]) == :ok
    assert KV.set(bob, "shared-name", "bob") == :ok

    assert {:ok, %Vector.Info{dim: @dim}} = Vector.info(alice, "mine")
    assert Vector.get(alice, "mine", 7) == {:ok, embedding(7)}
    assert KV.get(alice, "shared-name") == {:ok, "alice"}
  end

  test "concurrent callers share one connection", %{port: port} do
    conn = open(port, @alice)
    assert Vector.create(conn, "shared", @dim) == :ok

    1..16
    |> Enum.map(fn id -> Task.async(fn -> Vector.set(conn, "shared", id, embedding(id)) end) end)
    |> Task.await_many(10_000)
    |> Enum.each(&assert(&1 == :ok))

    for id <- 1..16, do: assert(Vector.get(conn, "shared", id) == {:ok, embedding(id)})
  end

  # ── Lost replies and connections ─────────────────────────────────────

  test "a write whose reply is lost has an unknown outcome and is not replayed", %{port: port} do
    proxy = Proxy.start(port)
    conn = open(proxy.port, @alice, reconnect: true)
    assert KV.incr(conn, "lost-reply") == {:ok, 1}

    Proxy.hold(proxy)

    assert {:error, %Error{kind: :outcome_unknown, reason: :timeout} = error} =
             KV.incr(conn, "lost-reply", timeout: 300)

    refute Error.nothing_applied?(error)
    Proxy.release(proxy)

    # The next request reconnects; the server applied the lost INCR once.
    assert KV.get(conn, "lost-reply") == {:ok, "2"}
    assert {:ok, %{tenant: tenant}} = Server.whoami(conn)
    assert {:ok, %{tenant: ^tenant}} = Server.whoami(open(port, @alice))
    Proxy.stop(proxy)
  end

  test "without reconnection a lost connection refuses requests unsent", %{port: port} do
    proxy = Proxy.start(port)
    conn = open(proxy.port, @alice)
    assert Server.ping(conn) == :ok
    Proxy.cut(proxy)
    Process.sleep(100)

    assert {:error, %Error{kind: :not_sent} = error} = KV.set(conn, "never-sent", "x")
    assert Error.nothing_applied?(error)
    assert KV.get(open(port, @alice), "never-sent") == {:ok, nil}
    Proxy.stop(proxy)
  end

  test "with reconnection a cut connection is reopened with the same identity", %{port: port} do
    proxy = Proxy.start(port)
    conn = open(proxy.port, @bob, reconnect: true)
    assert {:ok, before} = Server.whoami(conn)
    Proxy.cut(proxy)
    Process.sleep(100)

    assert KV.set(conn, "after-cut", "x") == :ok
    assert Server.whoami(conn) == {:ok, before}
    assert KV.get(open(port, @bob), "after-cut") == {:ok, "x"}
    Proxy.stop(proxy)
  end

  # ── README ───────────────────────────────────────────────────────────

  # Runs the filtered-search example of the guide that ships with the
  # package, pointed at this server and logged in as alice: the guide's
  # server takes no login, this one requires it.
  test "the guide example runs", %{port: port} do
    dir = Mix.Project.deps_paths()[:skeg] || File.cwd!()
    guide = File.read!(Path.join(dir, "docs/elixir-guide.md"))

    [code] =
      for [_, block] <- Regex.scan(~r/```elixir\n(.*?)```/s, guide),
          block =~ "Skeg.start_link(host:",
          do: block

    {alice, password} = @alice

    code =
      replace_once(
        code,
        ~s|Skeg.start_link(host: "127.0.0.1", port: 6379)|,
        ~s|Skeg.start_link(host: "127.0.0.1", port: #{port}, auth: #{inspect({alice, password})})|
      )

    {result, _binding} = Code.eval_string(code)
    assert result == :ok
  end

  defp replace_once(code, from, to) do
    assert [_, _] = String.split(code, from), "guide example no longer has #{from}"
    String.replace(code, from, to)
  end

  # ── Restart ──────────────────────────────────────────────────────────

  test "durable data survives a restart", %{server: server, port: port} do
    conn = open(port, @alice)
    assert Vector.create(conn, "kept", @dim) == :ok

    for id <- 1..10,
        do: assert(Vector.set(conn, "kept", id, embedding(id), payload: payload(id)) == :ok)

    assert Vector.delete(conn, "kept", 10) == {:ok, true}
    assert Vector.create(conn, "gone", @dim, in_memory: true) == :ok
    assert KV.set(conn, "durable-key", "kept") == :ok
    assert {:ok, info} = Vector.info(conn, "kept")
    assert {:ok, hits} = Vector.search(conn, "kept", embedding(7), 5, filter: "lang = it")
    Skeg.close(conn)

    assert {:ok, port} = LiveServer.restart(server)
    conn = open(port, @alice)
    assert {:ok, reopened} = Vector.info(conn, "kept")
    assert reopened.incarnation == info.incarnation
    assert %Vector.Info{dim: @dim, persistence: :durable} = reopened
    assert Vector.get(conn, "kept", 7) == {:ok, embedding(7)}
    assert Vector.get(conn, "kept", 10) == {:ok, nil}
    assert {:ok, hits_after} = Vector.search(conn, "kept", embedding(7), 5, filter: "lang = it")
    assert Enum.map(hits_after, & &1.id) == Enum.map(hits, & &1.id)
    assert KV.get(conn, "durable-key") == {:ok, "kept"}
    assert {:error, %Error{kind: :server}} = Vector.info(conn, "gone")
  end
end
