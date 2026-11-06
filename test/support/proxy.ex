defmodule Skeg.Test.Proxy do
  @moduledoc """
  A TCP proxy in front of a live server, to lose replies and connections on
  demand.

    * `hold/1` - bytes from the server are dropped until `release/1`, as if
      the replies were lost on the way
    * `cut/1` - closes every connection open through the proxy; new ones
      are still accepted
  """

  def start(upstream) do
    parent = self()
    pid = spawn(fn -> init(parent, upstream) end)

    receive do
      {^pid, port, held} -> %{pid: pid, port: port, held: held}
    end
  end

  def hold(proxy), do: :atomics.put(proxy.held, 1, 1)
  def release(proxy), do: :atomics.put(proxy.held, 1, 0)

  def cut(proxy) do
    send(proxy.pid, {:cut, self()})

    receive do
      :cut -> :ok
    end
  end

  def stop(proxy), do: Process.exit(proxy.pid, :kill)

  defp init(parent, upstream) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)
    held = :atomics.new(1, [])
    registry = self()
    spawn_link(fn -> accept(listen, upstream, held, registry) end)
    send(parent, {self(), port, held})
    loop([])
  end

  defp loop(sockets) do
    receive do
      {:pair, client, server} ->
        loop([client, server | sockets])

      {:cut, from} ->
        Enum.each(sockets, &:gen_tcp.close/1)
        send(from, :cut)
        loop([])
    end
  end

  defp accept(listen, upstream, held, registry) do
    {:ok, client} = :gen_tcp.accept(listen)
    {:ok, server} = :gen_tcp.connect({127, 0, 0, 1}, upstream, [:binary, active: false])
    send(registry, {:pair, client, server})
    spawn(fn -> pump(client, server, nil) end)
    spawn(fn -> pump(server, client, held) end)
    accept(listen, upstream, held, registry)
  end

  defp pump(from, to, held) do
    case :gen_tcp.recv(from, 0) do
      {:ok, bytes} ->
        unless held && :atomics.get(held, 1) == 1, do: :gen_tcp.send(to, bytes)
        pump(from, to, held)

      {:error, _} ->
        :gen_tcp.close(from)
        :gen_tcp.close(to)
    end
  end
end
