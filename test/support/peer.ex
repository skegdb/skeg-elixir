defmodule Skeg.Test.Peer do
  @moduledoc """
  A scripted TCP server for connection tests.

  `start/1` accepts one client and runs its steps in order; `start_many/1`
  accepts one client per script, one after the other. `outcome/1` returns
  `:ok` or the first step that failed.

  Steps:

    * `{:expect, bytes}` - read exactly `bytes`
    * `{:send, bytes}`
    * `{:pause, ms}`
    * `{:respond, length, fun}` - read `length` bytes, send `fun.(request)`
    * `{:expect_silence, ms}` - no byte arrives for `ms`
    * `:expect_closed` - the client closes its end
    * `:close`
  """

  def start(steps), do: start_many([steps])

  def start_many(scripts) do
    parent = self()
    ref = make_ref()

    pid =
      spawn(fn ->
        {:ok, listen} =
          :gen_tcp.listen(0, [
            :binary,
            active: false,
            packet: :raw,
            reuseaddr: true,
            ip: {127, 0, 0, 1}
          ])

        {:ok, port} = :inet.port(listen)
        send(parent, {ref, port})
        result = run_scripts(listen, scripts)

        receive do
          {:outcome, from, tag} -> send(from, {tag, result})
        end
      end)

    receive do
      {^ref, port} -> {port, pid}
    after
      5000 -> raise "peer did not start"
    end
  end

  def outcome(pid, timeout \\ 5000) do
    tag = make_ref()
    send(pid, {:outcome, self(), tag})

    receive do
      {^tag, result} -> result
    after
      timeout -> {:error, :peer_did_not_finish}
    end
  end

  @doc "A local port with nothing listening on it."
  def closed_port do
    {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)
    port
  end

  defp run_scripts(_listen, []), do: :ok

  defp run_scripts(listen, [steps | rest]) do
    with {:ok, socket} <- tag(:gen_tcp.accept(listen, 5000), :accept),
         :ok <- run(socket, steps) do
      run_scripts(listen, rest)
    end
  end

  defp run(_socket, []), do: :ok

  defp run(socket, [step | rest]) do
    case step(socket, step) do
      :ok -> run(socket, rest)
      error -> error
    end
  end

  defp step(socket, {:expect, bytes}) do
    case :gen_tcp.recv(socket, byte_size(bytes), 5000) do
      {:ok, ^bytes} -> :ok
      {:ok, other} -> {:error, {:expected, bytes, :got, other}}
      error -> tag(error, :expect)
    end
  end

  defp step(socket, {:send, bytes}), do: tag(:gen_tcp.send(socket, bytes), :send)

  defp step(_socket, {:pause, ms}), do: Process.sleep(ms)

  defp step(socket, {:respond, length, fun}) do
    case :gen_tcp.recv(socket, length, 5000) do
      {:ok, request} -> step(socket, {:send, fun.(request)})
      error -> tag(error, :respond)
    end
  end

  defp step(socket, {:expect_silence, ms}) do
    case :gen_tcp.recv(socket, 0, ms) do
      {:error, :timeout} -> :ok
      {:ok, data} -> {:error, {:expected_silence, :got, data}}
      error -> tag(error, :expect_silence)
    end
  end

  defp step(socket, :expect_closed) do
    case :gen_tcp.recv(socket, 0, 5000) do
      {:error, :closed} -> :ok
      {:ok, data} -> {:error, {:expected_close, :got, data}}
      error -> tag(error, :expect_closed)
    end
  end

  defp step(socket, :close), do: :gen_tcp.close(socket)

  defp tag(:ok, _step), do: :ok
  defp tag({:ok, _} = ok, _step), do: ok
  defp tag({:error, reason}, step), do: {:error, {step, reason}}
end
