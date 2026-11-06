"""Runs the unit suite once per mutant on a scratch copy of HEAD.

    python3 test/mutants.py <scratch-dir> <log-file>

Each mutant replaces one exact, unique snippet; a mutant whose snippet is not
found exactly once is reported as INVALID, not run. Sources are restored from
a backup copy after each mutant. The project itself is never modified.
"""

import os
import shutil
import subprocess
import sys
from pathlib import Path

R = "lib/skeg/resp.ex"
C = "lib/skeg/command.ex"
N = "lib/skeg/connection.ex"

MUTANTS = [
    ("resp:line-short-consume", R,
     '<<line::binary-size(^at), "\\r\\n", rest::binary>> = s.buffer',
     '<<line::binary-size(^at), "\\r", rest::binary>> = s.buffer'),
    ("resp:payload-crlf-ignored", R,
     '<<payload::binary-size(^length), "\\r\\n", rest::binary>> ->',
     '<<payload::binary-size(^length), rest::binary>> ->'),
    ("resp:payload-terminator-never-checked", R,
     "buffer when byte_size(buffer) >= length + 2 ->",
     "buffer when false ->"),
    ("resp:array-empty", R,
     "defp close(:array, items), do: items",
     "defp close(:array, _items), do: []"),
    ("resp:i64-unbounded", R,
     "n when n in @min_i64..@max_i64 <- String.to_integer(text) do",
     "n <- String.to_integer(text) do"),
    ("resp:depth-off-by-one", R,
     "when depth > @max_depth,",
     "when depth >= @max_depth,"),
    ("resp:state-not-reset", R,
     "{:ok, value, s.buffer, new()}",
     "{:ok, value, s.buffer, s}"),
    ("resp:trailing-cr-scanned", R,
     "do: size - 1, else: size",
     "do: size, else: size"),
    ("resp:map-counts-pairs-once", R,
     "open(s, {:map, 2 * n, []})",
     "open(s, {:map, n, []})"),
    ("resp:null-any-aggregate", R,
     "defp start_aggregate(s, :array, -1), do: emit(s, nil)",
     "defp start_aggregate(s, _kind, -1), do: emit(s, nil)"),
    ("resp:bulk-limit-lenient", R,
     "when n > @max_bulk_bytes,",
     "when n > @max_bulk_bytes + 1,"),
    ("resp:aggregate-limit-lenient", R,
     "when n > @max_aggregate_count,",
     "when n > @max_aggregate_count + 1,"),
    ("resp:verbatim-short-lenient", R,
     "when n in 0..3,",
     "when n in 0..2,"),
    ("resp:blob-error-utf8-unchecked", R,
     "if String.valid?(payload),",
     "if true,"),
    ("resp:line-limit-unchecked", R,
     "size > limit and :binary.at(s.buffer, limit) != ?\\r ->",
     "false ->"),
    ("resp:double-empty-mantissa", R,
     'with true <- whole != "" or fraction != "",',
     "with true <- true,"),
    ("resp:double-sign-dropped", R,
     '"-" <> rest -> {"-", rest}',
     '"-" <> rest -> {"", rest}'),
    ("resp:depth-not-restored", R,
     "depth: s.depth - 1}",
     "depth: s.depth}"),
    ("resp:encode-stringifies", R,
     'defp bulk(_), do: raise(ArgumentError, "command arguments must be binaries")',
     "defp bulk(other), do: bulk(to_string(other))"),
    ("command:id-via-float", C,
     "def id(n) when is_integer(n) and n >= 0 and n <= @max_u64, do: Integer.to_string(n)",
     "def id(n) when is_number(n) and n >= 0 and n <= @max_u64, do: n |> trunc() |> Integer.to_string()"),
    ("command:overflow-to-infinity", C,
     "    check_finite(bytes)\n",
     ""),
    ("command:packed-not-checked", C,
     "  def vector(packed) when is_binary(packed) do\n    check_finite(packed)\n",
     "  def vector(packed) when is_binary(packed) do\n"),
    ("command:trailing-bytes-accepted", C,
     "  defp check_finite(<<>>), do: :ok\n",
     "  defp check_finite(<<>>), do: :ok\n  defp check_finite(<<_::binary-size(n)>>) when n < 4, do: :ok\n"),
    ("conn:queued-deadline-ignored", N,
     "      deadline <= now() ->",
     "      false ->"),
    ("conn:trailing-data-accepted", N,
     "      {:ok, _value, _rest, _} when count == 1 ->\n        {:error, error(:outcome_unknown, :trailing_data)}",
     "      {:ok, value, _rest, _} when count == 1 ->\n        {:ok, Enum.reverse([value | acc])}"),
    ("conn:no-poll-before-send", N,
     "case poll(state.socket) do",
     "case :idle do"),
    ("conn:lost-socket-left-open", N,
     "  defp drop(state) do\n    :gen_tcp.close(state.socket)\n",
     "  defp drop(state) do\n"),
    ("conn:always-reconnect", N,
     "defp exchange(%{socket: nil, reconnect: false} = state",
     "defp exchange(%{socket: nil, reconnect: :never} = state"),
    ("conn:reply-size-unchecked", N,
     "if received > max_bytes,",
     "if false,"),
    ("conn:deadline-renewed-per-recv", N,
     ":gen_tcp.recv(socket, 0, max(deadline - now(), 0))",
     ":gen_tcp.recv(socket, 0, 5_000)"),
    ("conn:top-level-error-as-ok", N,
     "  defp result(:command, [%Error{} = error]), do: {:error, error}\n",
     ""),
    ("conn:queued-behind-close-unknown", N,
     "when reason in [:noproc, :normal] -> {:error, error(:not_sent, :closed)}",
     "when reason in [:noproc] -> {:error, error(:not_sent, :closed)}"),
    ("conn:init-stop-crashes-caller", N,
     "      {:error, error} -> {:error, error}\n    end\n  end\n\n  @impl true\n  def handle_call(:close",
     "      {:error, error} -> {:stop, error}\n    end\n  end\n\n  @impl true\n  def handle_call(:close"),
    ("conn:pipeline-limit-unchecked", N,
     "      count > state.max_pipeline ->",
     "      false ->"),
    ("conn:request-size-unchecked", N,
     "      size > state.max_request_bytes ->",
     "      false ->"),
    ("conn:handshake-any-reply", N,
     "other -> {:error, error(:unexpected_reply, other)}",
     "_other -> :ok"),
]


def test(work: Path) -> subprocess.CompletedProcess:
    # Mix compares mtimes at one-second resolution: a mutant written in the
    # same second as the previous compile can be skipped. Force it.
    env = {**os.environ, "MIX_ENV": "test"}
    compiled = subprocess.run(["mix", "compile", "--force"], cwd=work, capture_output=True, text=True, env=env)
    if compiled.returncode != 0:
        return compiled
    return subprocess.run(["mix", "test"], cwd=work, capture_output=True, text=True, env=env)


def main() -> int:
    scratch, log_path = Path(sys.argv[1]), Path(sys.argv[2])
    project = Path(__file__).resolve().parent.parent
    work = scratch / "project"
    if work.exists():
        shutil.rmtree(work)
    # The committed tree, not the working tree: uncommitted edits must not
    # decide the result recorded against a commit.
    work.mkdir(parents=True)
    archive = subprocess.run(["git", "archive", "HEAD"], cwd=project, capture_output=True, check=True)
    subprocess.run(["tar", "-x", "-C", str(work)], input=archive.stdout, check=True)
    backup = scratch / "lib-backup"
    if backup.exists():
        shutil.rmtree(backup)
    shutil.copytree(work / "lib", backup)

    survivors = 0
    with log_path.open("a") as log:
        baseline = test(work)
        log.write(f"baseline exit={baseline.returncode}\n")
        if baseline.returncode != 0:
            log.write(baseline.stdout[-2000:])
            return 2
        for name, rel, old, new in MUTANTS:
            path = work / rel
            source = path.read_text()
            if source.count(old) != 1:
                log.write(f"INVALID  {name} (snippet found {source.count(old)} times)\n")
                survivors += 1
                continue
            path.write_text(source.replace(old, new))
            run = test(work)
            shutil.rmtree(work / "lib")
            shutil.copytree(backup, work / "lib", copy_function=shutil.copy)
            failed = [line for line in run.stdout.splitlines() if line.startswith("  ") and ") test " in line]
            if run.returncode == 0:
                survivors += 1
                log.write(f"SURVIVED {name}\n")
            else:
                log.write(f"killed   {name} exit={run.returncode} first={failed[:1]}\n")
            log.flush()
    return 1 if survivors else 0


if __name__ == "__main__":
    sys.exit(main())
