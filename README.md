# Skeg

Elixir client for [skeg](https://github.com/skegdb/skeg), a key-value and
vector store. It speaks RESP3 to a skeg 0.8 server: authentication,
key-value commands, vector indexes, batches with a result per item, payload
filters and server capabilities. No dependencies beyond OTP.

## Install

The package is not yet published on Hex. Depend on it by path, or on a
tarball built with `mix hex.build`:

```elixir
def deps do
  [{:skeg, path: "../skeg-elixir"}]
end
```

Requires Elixir 1.20 or later; built and tested with Elixir 1.20 on OTP 29.

## Usage

```elixir
{:ok, conn} = Skeg.start_link(host: "127.0.0.1", port: 6379, auth: {"alice", "secret"})

:ok = Skeg.KV.set(conn, "greeting", "hello")
{:ok, "hello"} = Skeg.KV.get(conn, "greeting")

:ok = Skeg.Vector.create(conn, "docs", 4, if_not_exists: true)
:ok = Skeg.Vector.set(conn, "docs", 1, [0.1, 0.2, 0.3, 0.4], payload: "lang=it")

{:ok, hits} =
  Skeg.Vector.search(conn, "docs", [0.1, 0.2, 0.3, 0.4], 10,
    with_payload: true,
    filter: "lang = it"
  )

Skeg.close(conn)
```

Under a supervisor, one connection per tenant:

```elixir
children = [
  {Skeg, name: MyApp.Skeg, port: 6379, auth: {"alice", fn -> MyApp.Secrets.fetch!("skeg") end}}
]
```

| Module | Purpose |
|---|---|
| `Skeg` | Start, supervise and close a connection; raw `command` and `pipeline` |
| `Skeg.KV` | `get`, `set`, `delete`, `mget`, `incr`, `incr_by` |
| `Skeg.Vector` | `create`, `info`, `list`, `drop`, `set`, `set_many`, `get`, `delete`, `search` |
| `Skeg.Server` | `ping`, `capabilities`, `whoami` |
| `Skeg.Error` | Error struct and what each error proves about the request |
| `Skeg.RESP` | RESP2/RESP3 encoder and incremental decoder |
| `Skeg.Command` | Vector and ID arguments as the server expects them |

## Connections

`start_link/1` returns only after the server has accepted `HELLO 3`, with
`AUTH` when credentials are set. A connection is a process owning one socket
and one identity. Any number of processes can share it; their commands are
sent one at a time, in arrival order.

| Option | Default |
|---|---|
| `:connect_timeout` | 5000 ms |
| `:timeout` | 5000 ms, for the handshake; each call takes its own `:timeout` |
| `:max_reply_bytes` | 256 MiB |
| `:max_request_bytes` | 64 MiB |
| `:max_pipeline` | 1000 commands |
| `:reconnect` | `false` |

A call's deadline covers waiting behind other calls, sending, and reading
the whole reply; a call whose deadline passes while queued is never sent.
Waiting calls sit in the process mailbox, which has no size limit: bound the
number of concurrent callers in the application.

The password is not shown when the connection's state is printed. Without
`:reconnect` the connection drops it after the handshake. With `:reconnect`
it keeps it to authenticate again, where anyone able to inspect the process
can read it, unless the password is given as a function that fetches it.

## Errors and retries

Functions return `{:ok, value}`, `:ok` or `{:error, %Skeg.Error{}}`.
Arguments that cannot be sent exactly (an ID outside 0..2^64-1, a component
outside f32, an unknown option) raise `ArgumentError` before anything is
sent.

| `kind` | What it proves |
|---|---|
| `:connect_failed`, `:invalid_argument`, `:not_sent` | Nothing reached the server. |
| `:server` | The server answered with an error (`code`, `message`). It may have applied part of the request. |
| `:outcome_unknown` | No complete reply arrived. The request may have been applied. The connection is closed. |
| `:unexpected_reply` | The reply had a shape the call does not expect; `reason` holds it. |

The client never sends a command again on its own. `Skeg.Error.nothing_applied?/1`
tells whether a write can be sent again safely; `Skeg.Error.temporary?/1`
tells whether the server called its refusal temporary (`BACKPRESSURE`,
`RATELIMITED`), which says nothing about effects already applied.

With `reconnect: true`, the call after a lost connection opens a new one
and authenticates again first. The lost call is not replayed.

## Vectors

- Vectors are lists of numbers, or binaries of little-endian f32; each
  component must be finite in f32.
- IDs are integers from 0 to 2^64-1.
- `Skeg.Vector.create/4` makes a durable disk index of kind `:tq2` unless
  told otherwise; `in_memory: true` makes a flat index that does not survive
  a restart. Every setting is sent explicitly.
- `set_many/4` returns one result per item, in order. It accepts at most
  4096 items and 1 MiB per payload; the server refuses batches whose vectors
  exceed 64 MiB. An empty payload cannot be sent in a batch, because the
  server stores it as no payload.
- `Skeg.Server.capabilities/2` reports the server's limits (`max_dim`,
  `max_k`, `max_l`). The server reduces a larger `k` or search list to its
  limit.

## Development

```sh
mix test          # offline: codec, arguments, connection against a scripted peer
test/live.sh      # against a real server; needs SKEG_SERVER_MANIFEST and SKEG_CLI_MANIFEST
```
