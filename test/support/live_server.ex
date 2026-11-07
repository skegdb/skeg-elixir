defmodule Skeg.Test.LiveServer do
  @moduledoc """
  Owns one skeg server process named by a manifest.

  The binary is identified by path and SHA-256 and verified before every
  launch. The server gets a private data directory under `root`, binds
  127.0.0.1:0 and reports its port through `SKEG_LISTEN_FILE`. It is ready
  once it answers PING, after logging in with `login`.

  A stop is clean only when the server exits with status 0 within 5 s of
  SIGTERM; otherwise it is SIGKILLed and the error says what happened.
  """

  use GenServer

  @start_deadline 30_000
  @grace 5_000

  # ── Manifests and files ──────────────────────────────────────────────

  @doc "Reads the schema 1 manifest named by environment variable `var` and checks the binary."
  def manifest!(var) do
    path = System.get_env(var) || raise "#{var} is not set"

    %{
      "schema" => 1,
      "binary_path" => binary,
      "binary_sha256" => sha256,
      "source_commit" => commit,
      "source_dirty" => dirty
    } = JSON.decode!(File.read!(path))

    true = is_boolean(dirty)
    manifest = %{path: path, binary: binary, sha256: sha256, commit: commit, dirty: dirty}
    verify!(manifest)
    manifest
  end

  def describe(m), do: "#{m.binary} sha256=#{m.sha256} commit=#{m.commit} dirty=#{m.dirty}"

  defp verify!(manifest) do
    actual = :crypto.hash(:sha256, File.read!(manifest.binary)) |> Base.encode16(case: :lower)

    if actual != manifest.sha256,
      do: raise("#{manifest.binary}: sha256 #{actual}, manifest says #{manifest.sha256}")
  end

  @doc "A new directory readable only by its owner."
  def private_dir(prefix) do
    name = "#{prefix}#{System.system_time(:microsecond)}-#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), name)
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    dir
  end

  @doc "Writes a file readable only by its owner, as the CLI requires for password files."
  def write_private(path, bytes) do
    File.write!(path, "")
    File.chmod!(path, 0o600)
    File.write!(path, bytes)
    path
  end

  @doc "Runs the CLI of `manifest` to completion; a non-zero exit raises."
  def cli!(manifest, args) do
    verify!(manifest)

    {output, status} =
      System.cmd(manifest.binary, args, stderr_to_stdout: true, cd: "/", env: unset_skeg())

    if status != 0,
      do: raise("skeg-cli #{Enum.join(Enum.take(args, 3), " ")} exited #{status}: #{output}")

    :ok
  end

  defp unset_skeg do
    for {name, _} <- System.get_env(), String.starts_with?(name, "SKEG_"), do: {name, nil}
  end

  def log_tail(root) do
    case File.read(Path.join(root, "server.log")) do
      {:ok, bytes} ->
        binary_part(bytes, max(byte_size(bytes) - 4000, 0), min(byte_size(bytes), 4000))

      {:error, _} ->
        "<no server output>"
    end
  end

  # ── Server process ───────────────────────────────────────────────────

  @doc "Starts the server; raises with the log tail when it is not ready."
  def start!(manifest, root, args, login) do
    case GenServer.start(__MODULE__, {manifest, root, args, login},
           timeout: @start_deadline + 2 * @grace
         ) do
      {:ok, pid} -> pid
      {:error, reason} -> raise reason
    end
  end

  def port(pid), do: GenServer.call(pid, :port)

  @doc "`:ok` for a clean stop, `{:error, reason}` otherwise. The process ends either way."
  def stop(pid) do
    GenServer.call(pid, :stop, 3 * @grace)
  catch
    :exit, reason -> {:error, "server owner exited: #{inspect(reason)}"}
  end

  @doc "Stops cleanly and starts the same binary and flags on the same data directory."
  def restart(pid), do: GenServer.call(pid, :restart, @start_deadline + 3 * @grace)

  @impl true
  def init({manifest, root, args, login}) do
    state = %{manifest: manifest, root: root, args: args, login: login, os: nil, port: nil}

    case launch(state) do
      {:ok, state} -> {:ok, state}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}

  def handle_call(:stop, _from, state), do: {:stop, :normal, terminate_server(state), state}

  def handle_call(:restart, _from, state) do
    with :ok <- terminate_server(state),
         {:ok, state} <- launch(state) do
      {:reply, {:ok, state.port}, state}
    else
      # No server runs any more; `stop/1` reports this error.
      {:error, reason} -> {:reply, {:error, reason}, %{state | os: {:failed, reason}}}
    end
  end

  # Output goes to the log file; an exit before a stop is kept for `stop/1`.
  @impl true
  def handle_info({os, {:exit_status, status}}, %{os: {os, _}} = state),
    do: {:noreply, %{state | os: {:exited, status}}}

  def handle_info(_message, state), do: {:noreply, state}

  defp launch(state) do
    verify!(state.manifest)
    listen = Path.join(state.root, "listen")
    File.rm(listen)
    script = ~S(exec "$0" "$@" >>"$SKEG_RUNNER_LOG" 2>&1)

    env =
      for({name, nil} <- unset_skeg(), do: {String.to_charlist(name), false}) ++
        [
          {~c"SKEG_RUNNER_LOG", String.to_charlist(Path.join(state.root, "server.log"))},
          {~c"SKEG_LISTEN_FILE", String.to_charlist(listen)},
          {~c"SKEG_SHARDS", ~c"4"}
        ]

    args =
      [state.manifest.binary, "--data-dir", Path.join(state.root, "data")] ++
        ["--addr", "127.0.0.1:0", "--protocol", "resp3" | state.args]

    os =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :exit_status,
        :binary,
        args: ["-c", script | args],
        env: env
      ])

    {:os_pid, pid} = Port.info(os, :os_pid)
    state = %{state | os: {os, pid}}
    deadline = now() + @start_deadline

    with {:ok, port} <- wait_listen(listen, deadline),
         :ok <- wait_ready(port, state.login, deadline) do
      {:ok, %{state | port: port}}
    else
      {:error, reason} ->
        terminate_server(state)
        {:error, "#{reason}\n#{log_tail(state.root)}"}
    end
  end

  defp wait_listen(path, deadline) do
    text =
      File.read(path)
      |> then(fn
        {:ok, t} -> t
        _ -> ""
      end)

    with true <- String.ends_with?(text, "\n"),
         [_host, port] <- String.split(String.trim(text), " "),
         {port, ""} <- Integer.parse(port) do
      {:ok, port}
    else
      _ ->
        if now() >= deadline do
          {:error, "server not ready: no listen file by the deadline"}
        else
          Process.sleep(20)
          wait_listen(path, deadline)
        end
    end
  end

  defp wait_ready(port, login, deadline) do
    left = max(deadline - now(), 1)

    case Skeg.start_link(port: port, auth: login, timeout: left, connect_timeout: left) do
      {:ok, conn} ->
        result = Skeg.Server.ping(conn)
        Skeg.close(conn)
        if result == :ok, do: :ok, else: {:error, "PING: #{inspect(result)}"}

      {:error, error} ->
        {:error, "server not ready: #{inspect(error)}"}
    end
  end

  defp terminate_server(%{os: {:exited, status}}),
    do: {:error, "server had already exited with status #{status}"}

  defp terminate_server(%{os: {:failed, reason}}),
    do: {:error, "restart failed: #{reason}"}

  defp terminate_server(%{os: {os, pid}}) do
    System.cmd("kill", ["-TERM", Integer.to_string(pid)])

    receive do
      {^os, {:exit_status, 0}} ->
        :ok

      {^os, {:exit_status, status}} ->
        {:error, "server exited with status #{status} after SIGTERM"}
    after
      @grace ->
        System.cmd("kill", ["-KILL", Integer.to_string(pid)])

        receive do
          {^os, {:exit_status, _}} -> :ok
        after
          @grace -> :ok
        end

        {:error, "server still running #{@grace} ms after SIGTERM; SIGKILLed"}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
