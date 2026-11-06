"""Runs the unit suite once per mutant on a scratch copy of a given revision.

    python3 test/mutants.py <scratch-dir> <log-file> <revision>

Each mutant replaces one exact, unique snippet and names the tests expected
to catch it. Every run is classified:

    killed          a test expected for this mutant failed
    KILLED-OTHER    only tests not expected for this mutant failed
    SURVIVED        the suite passed
    NOT-COMPILED    the mutated sources do not compile
    INVALID         the snippet is not found exactly once
    HARNESS-ERROR   the suite neither passed nor reported failed tests
                    (crash, timeout, unexpected exit status)

Only `killed` counts. Before any mutant, three control mutants must land in
the class they are built for, or the run stops: this checks the
classification itself. The project's working tree is never modified.
"""

import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

R = "lib/skeg/resp.ex"
C = "lib/skeg/command.ex"
N = "lib/skeg/connection.ex"
V = "lib/skeg/vector.ex"
K = "lib/skeg/kv.ex"
S = "lib/skeg/server.ex"
P = "lib/skeg/reply.ex"

SUITE_TIMEOUT_S = 600
FAILED_TEST = re.compile(r"^\s+\d+\) test (.+) \(([\w.]+)\)$")

# (name, file, snippet, replacement, expected class, expected tests)
CONTROLS = [
    ("control:does-not-compile", C,
     "  def id(_), do:",
     "  def id(_), do: )",
     "NOT-COMPILED", []),
    ("control:no-effect", C,
     "# Encoding rounds values beyond the f32 range to infinity.",
     "# (control) Encoding rounds values beyond the f32 range to infinity.",
     "SURVIVED", []),
    ("control:caught-by-another-test", C,
     "def id(n) when is_integer(n) and n >= 0 and n <= @max_u64, do: Integer.to_string(n)",
     "def id(n) when is_integer(n) and n >= 0 and n <= @max_u64, do: Integer.to_string(n + 1)",
     "KILLED-OTHER", ["a packed binary is passed through when it holds finite f32 values"]),
]

MUTANTS = [
    ('resp:line-short-consume', R,
     '<<line::binary-size(^at), "\\r\\n", rest::binary>> = s.buffer',
     '<<line::binary-size(^at), "\\r", rest::binary>> = s.buffer',
     ['a non-empty array keeps its elements', 'bytes after a frame are returned untouched']),
    ('resp:payload-crlf-ignored', R,
     '<<payload::binary-size(^length), "\\r\\n", rest::binary>> ->',
     '<<payload::binary-size(^length), rest::binary>> ->',
     ['bulk without terminator is rejected once the bytes arrive', 'bytes after a frame are returned untouched']),
    ('resp:payload-terminator-never-checked', R,
     'buffer when byte_size(buffer) >= length + 2 ->',
     'buffer when false ->',
     ['bulk without terminator is rejected once the bytes arrive']),
    ('resp:array-empty', R,
     'defp close(:array, items), do: items',
     'defp close(:array, _items), do: []',
     ['a non-empty array keeps its elements']),
    ('resp:i64-unbounded', R,
     'n when n in @min_i64..@max_i64 <- String.to_integer(text) do',
     'n <- String.to_integer(text) do',
     ['integers outside signed 64 bits are rejected']),
    ('resp:depth-off-by-one', R,
     'when depth > @max_depth,',
     'when depth >= @max_depth,',
     ['nesting at the limit is accepted']),
    ('resp:state-not-reset', R,
     '{:ok, value, s.buffer, new()}',
     '{:ok, value, s.buffer, s}',
     ['the state returned with a frame decodes the next one']),
    ('resp:trailing-cr-scanned', R,
     'do: size - 1, else: size',
     'do: size, else: size',
     ['a line split at its carriage return is examined once', 'fed fragments decode like the whole buffer']),
    ('resp:map-counts-pairs-once', R,
     'open(s, {:map, 2 * n, []})',
     'open(s, {:map, n, []})',
     ['a map preserves pair order and duplicate keys']),
    ('resp:null-any-aggregate', R,
     'defp start_aggregate(s, :array, -1), do: emit(s, nil)',
     'defp start_aggregate(s, _kind, -1), do: emit(s, nil)',
     ['-1 is null only for array and bulk']),
    ('resp:bulk-limit-lenient', R,
     'when n > @max_bulk_bytes,',
     'when n > @max_bulk_bytes + 1,',
     ['bulk over the limit is rejected before the body']),
    ('resp:aggregate-limit-lenient', R,
     'when n > @max_aggregate_count,',
     'when n > @max_aggregate_count + 1,',
     ['aggregate over the limit is rejected']),
    ('resp:verbatim-short-lenient', R,
     'when n in 0..3,',
     'when n in 0..2,',
     ['malformed verbatim strings are rejected']),
    ('resp:blob-error-utf8-unchecked', R,
     'if String.valid?(payload),',
     'if true,',
     ['non-UTF-8 lines are rejected']),
    ('resp:line-limit-unchecked', R,
     'size > limit and :binary.at(s.buffer, limit) != ?\\r ->',
     'false ->',
     ['length header without terminator is bounded', 'integer line is bounded']),
    ('resp:double-empty-mantissa', R,
     'with true <- whole != "" or fraction != "",',
     'with true <- true,',
     ['malformed doubles are rejected']),
    ('resp:double-sign-dropped', R,
     '"-" <> rest -> {"-", rest}',
     '"-" <> rest -> {"", rest}',
     ['negative zero keeps its sign']),
    ('resp:depth-not-restored', R,
     'depth: s.depth - 1}',
     'depth: s.depth}',
     ['closed aggregates do not count towards the depth of their siblings']),
    ('resp:encode-stringifies', R,
     'defp bulk(_), do: raise(ArgumentError, "command arguments must be binaries")',
     'defp bulk(other), do: bulk(to_string(other))',
     ['non-binary arguments are refused, not stringified']),
    ('command:id-via-float', C,
     'def id(n) when is_integer(n) and n >= 0 and n <= @max_u64, do: Integer.to_string(n)',
     'def id(n) when is_number(n) and n >= 0 and n <= @max_u64, do: n |> trunc() |> Integer.to_string()',
     ['values outside u64 or not integers are refused']),
    ('command:overflow-to-infinity', C,
     '    check_finite(bytes)\n',
     '',
     ['components that overflow f32 are refused']),
    ('command:packed-not-checked', C,
     '  def vector(packed) when is_binary(packed) do\n    check_finite(packed)\n',
     '  def vector(packed) when is_binary(packed) do\n',
     ['a packed binary holding infinity or NaN is refused', 'is not a multiple of four is refused']),
    ('command:trailing-bytes-accepted', C,
     '  defp check_finite(<<>>), do: :ok\n',
     '  defp check_finite(<<>>), do: :ok\n  defp check_finite(rest) when byte_size(rest) < 4, do: :ok\n',
     ['is not a multiple of four is refused']),
    ('conn:queued-deadline-ignored', N,
     '      deadline <= now() ->',
     '      false ->',
     ['a request whose deadline passes in the queue is never sent']),
    ('conn:trailing-data-accepted', N,
     '      {:ok, _value, _rest, _} when count == 1 ->\n        {:error, error(:outcome_unknown, :trailing_data)}',
     '      {:ok, value, _rest, _} when count == 1 ->\n        {:ok, Enum.reverse([value | acc])}',
     ['a second frame after a reply closes the connection']),
    ('conn:no-poll-before-send', N,
     'case poll(state.socket) do',
     'case :idle do',
     ['unsolicited bytes stop the next request before it is sent']),
    ('conn:lost-socket-left-open', N,
     '  defp drop(state) do\n    :gen_tcp.close(state.socket)\n',
     '  defp drop(state) do\n',
     ['a late reply never reaches the next request', 'a malformed reply closes the connection', 'a second frame after a reply closes the connection']),
    ('conn:always-reconnect', N,
     'defp exchange(%{socket: nil, reconnect: false} = state',
     'defp exchange(%{socket: nil, reconnect: :never} = state',
     ['the peer closing mid-reply closes the connection', 'a late reply never reaches the next request']),
    ('conn:reply-size-unchecked', N,
     'if received > max_bytes,',
     'if false,',
     ['a reply larger than the limit is rejected', 'a reply over the limit in small fragments is rejected']),
    ('conn:deadline-renewed-per-recv', N,
     ':gen_tcp.recv(socket, 0, max(deadline - now(), 0))',
     ':gen_tcp.recv(socket, 0, 5_000)',
     ['a slow peer is bounded by one deadline for the whole reply', 'a late reply never reaches the next request']),
    ('conn:top-level-error-as-ok', N,
     '  defp result(:command, [%Error{} = error]), do: {:error, error}\n',
     '',
     ['a server error leaves the connection usable', 'a blob error is a server error']),
    ('conn:queued-behind-close-unknown', N,
     'when reason in [:noproc, :normal] -> {:error, error(:not_sent, :closed)}',
     'when reason in [:noproc] -> {:error, error(:not_sent, :closed)}',
     ['a request queued behind a close is reported as not sent']),
    ('conn:init-stop-crashes-caller', N,
     '      {:error, error} -> {:error, error}\n    end\n  end\n\n  @impl true\n  def handle_call(:close',
     '      {:error, error} -> {:stop, error}\n    end\n  end\n\n  @impl true\n  def handle_call(:close',
     ['refused credentials fail the start']),
    ('conn:pipeline-limit-unchecked', N,
     '      count > state.max_pipeline ->',
     '      false ->',
     ['a pipeline over the configured limit is refused before sending']),
    ('conn:request-size-unchecked', N,
     '      size > state.max_request_bytes ->',
     '      false ->',
     ['a request over the configured size is refused before sending']),
    ('conn:handshake-any-reply', N,
     'other -> {:error, error(:unexpected_reply, other)}',
     '_other -> :ok',
     ['a handshake reply that is not a map is refused']),
    ("conn:auth-kept-without-reconnect", N,
     "{:ok, socket} -> {:ok, %{config | socket: socket, auth: nil}}",
     "{:ok, socket} -> {:ok, %{config | socket: socket}}",
     ["without reconnection the password is dropped after the handshake"]),
    ("conn:idle-close-not-reopened", N,
     ":closed when state.reconnect ->",
     ":closed when false ->",
     ["with reconnection, a connection closed while idle is reopened for the same request"]),
    ("vector:batch-count-unchecked", V,
     "results when is_list(results) and length(results) == count ->",
     "results when is_list(results) ->",
     ["a reply that is not one result per item is an unexpected reply"]),
    ("vector:batch-item-shape-unchecked", V,
     'if Enum.all?(results, &(&1 == "OK" or match?(%Error{kind: :server}, &1))),',
     "if true,",
     ["a reply that is not one result per item is an unexpected reply"]),
    ("vector:batch-item-error-as-ok", V,
     "defp item_result(%Error{} = error), do: {:error, error}",
     "defp item_result(%Error{}), do: :ok",
     ["each item keeps its own result, in its position", "a batch where every item failed is still a list of failures"]),
    ("vector:batch-empty-payload-sent", V,
     '  defp item!({_id, _vector, ""}),\n    do: raise(ArgumentError, "a batch cannot carry an empty payload; use {id, vector}")\n',
     "",
     ["empty, oversized and empty-payload batches are refused before sending"]),
    ("vector:create-default-in-memory", V,
     'else: {"disk", "durable"}',
     'else: {"flat", "ephemeral"}',
     ["defaults to a durable disk tq2 index"]),
    ("vector:info-null-refused", V,
     'Reply.optional_int(f, "bytes_disk")',
     'Reply.int(f, "bytes_disk")',
     ["info decodes the map, nulls included"]),
    ("vector:hit-score-unchecked", V,
     "defp hit(id, score) when is_float(score) do",
     "defp hit(id, score) do",
     ["malformed hits are an unexpected reply"]),
    ("vector:hit-payload-dropped", V,
     "[%{hit | payload: payload} | acc]",
     "[hit | acc]",
     ["search list, payloads and filter are options"]),
    ("vector:get-trailing-bytes-dropped", V,
     "defp unpack(_, _), do: :error",
     "defp unpack(_, acc), do: {:ok, Enum.reverse(acc)}",
     ["get decodes the vector, nil when missing"]),
    ("vector:delete-any-count-true", V,
     "      1 -> {:ok, true}",
     "      n when is_integer(n) and n > 0 -> {:ok, true}",
     ["delete reports whether a row was removed"]),
    ("vector:kind-atom-from-wire", V,
     "def kind_from_wire(name), do: Map.get(@kind_names, name, name)",
     "def kind_from_wire(name), do: String.to_atom(name)",
     ["capabilities are decoded, unknown kinds kept as text"]),
    ("vector:timeout-dropped", V,
     "defp timeout(opts), do: Keyword.take(opts, [:timeout])",
     "defp timeout(_opts), do: []",
     ["wrappers pass the timeout option to the request"]),
    ("reply:u64-non-canonical", P,
     "if Integer.to_string(n) == text, do: {:ok, n}, else: :error",
     "if true, do: {:ok, n}, else: :error",
     ["malformed hits are an unexpected reply"]),
    ("reply:ok-any-reply", P,
     "def ok({:ok, other}), do: unexpected(other)",
     "def ok({:ok, _other}), do: :ok",
     ["set returns :ok only for OK"]),
    ("kv:mget-count-unchecked", K,
     "values when is_list(values) and length(values) == length(keys) ->",
     "values when is_list(values) ->",
     ["mget refuses a reply with another number of values"]),
    ("server:read-only-ignored", S,
     'read_only: access_mode == "read-only",',
     "read_only: false,",
     ["a read-only server is reported as read-only"]),
]


def suite(work: Path):
    """(status, failed test names, output tail)."""
    # Mix compares mtimes at one-second resolution: a mutant written in the
    # same second as the previous compile can be skipped. Force it.
    env = {**os.environ, "MIX_ENV": "test"}
    try:
        compiled = subprocess.run(["mix", "compile", "--force"],
                                  cwd=work, capture_output=True, text=True, env=env,
                                  timeout=SUITE_TIMEOUT_S)
        if compiled.returncode != 0:
            return "NOT-COMPILED", [], (compiled.stdout + compiled.stderr)[-1500:]
        run = subprocess.run(["mix", "test"], cwd=work, capture_output=True, text=True,
                             env=env, timeout=SUITE_TIMEOUT_S)
    except subprocess.TimeoutExpired:
        return "HARNESS-ERROR", [], f"timed out after {SUITE_TIMEOUT_S} s"
    output = run.stdout + run.stderr
    failed = [m.group(1) for m in map(FAILED_TEST.match, output.splitlines()) if m]
    if run.returncode == 0 and not failed:
        return "passed", [], ""
    if run.returncode == 2 and failed:
        return "failed", failed, ""
    return "HARNESS-ERROR", failed, f"exit {run.returncode}\n" + output[-1500:]


def classify(status, failed, expected):
    if status == "passed":
        return "SURVIVED"
    if status != "failed":
        return status
    if any(e in name for name in failed for e in expected):
        return "killed"
    return "KILLED-OTHER"


def run_one(work, backup, log, name, rel, old, new, expected):
    path = work / rel
    source = path.read_text()
    if source.count(old) != 1:
        log.write(f"INVALID       {name} (snippet found {source.count(old)} times)\n")
        return "INVALID"
    path.write_text(source.replace(old, new))
    status, failed, detail = suite(work)
    shutil.rmtree(work / "lib")
    shutil.copytree(backup, work / "lib", copy_function=shutil.copy)
    verdict = classify(status, failed, expected)
    log.write(f"{verdict:<13} {name} failed={failed}\n")
    if detail:
        log.write("    " + detail.replace("\n", "\n    ") + "\n")
    log.flush()
    return verdict


def main() -> int:
    scratch, log_path, revision = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
    project = Path(__file__).resolve().parent.parent
    work = scratch / "project"
    if work.exists():
        shutil.rmtree(work)
    # The named commit, not HEAD or the working tree: commits made while the
    # run waits for the host must not change what it measures.
    sources = subprocess.run(["git", "rev-parse", "--verify", revision + "^{commit}"],
                             cwd=project, capture_output=True, text=True, check=True).stdout.strip()
    runner = subprocess.run(["git", "hash-object", __file__], cwd=project,
                            capture_output=True, text=True, check=True).stdout.strip()
    work.mkdir(parents=True)
    archive = subprocess.run(["git", "archive", sources], cwd=project, capture_output=True, check=True)
    subprocess.run(["tar", "-x", "-C", str(work)], input=archive.stdout, check=True)
    backup = scratch / "lib-backup"
    if backup.exists():
        shutil.rmtree(backup)
    shutil.copytree(work / "lib", backup)

    with log_path.open("a") as log:
        log.write(f"sources {sources}\nrunner blob {runner}\n")
        status, failed, detail = suite(work)
        log.write(f"baseline {status} failed={failed}\n")
        if status != "passed":
            log.write(detail + "\n")
            return 2
        for name, rel, old, new, want, expected in CONTROLS:
            got = run_one(work, backup, log, name, rel, old, new, expected)
            if got != want:
                log.write(f"control {name}: expected {want}, got {got}; classification untrusted, stopping\n")
                return 2
        verdicts = [run_one(work, backup, log, *m) for m in MUTANTS]
        counts = {v: verdicts.count(v) for v in sorted(set(verdicts))}
        log.write(f"summary {counts} of {len(verdicts)}\n")
    return 0 if all(v == "killed" for v in verdicts) else 1


if __name__ == "__main__":
    sys.exit(main())
