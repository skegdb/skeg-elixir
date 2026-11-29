# Skeg Elixir client guide

Use [Skeg](https://github.com/skegdb/skeg) from Elixir over RESP3. The
client supports authentication, key-value operations, vector indexes,
batch writes and filtered search. It has no runtime dependencies beyond OTP.

## Install

Use Elixir 1.20 or later and the Skeg 0.8 executable. Create a Mix project
for the exercise:

```sh
mix new skeg_demo
cd skeg_demo
```

In `mix.exs`, replace `deps/0` with the following and point `path:` to
your Elixir client checkout:

```elixir
defp deps do
  [{:skeg, path: "/path/to/skeg-elixir"}]
end
```

## Start Skeg

Start a local RESP3 listener in another terminal. This exercise uses a
fresh store that allows connections without a login.

```sh
data_dir=$(mktemp -d "${TMPDIR:-/tmp}/skeg-elixir.XXXXXX")
printf 'Exercise store: %s\n' "$data_dir"
SKEG_SHARDS=1 skeg --data-dir "$data_dir" --addr 127.0.0.1:6379 --protocol resp3
```

If the port is in use, choose another port and pass it to `Skeg.start_link/1`.

## Run a filtered search

Save the following as `search.exs` inside the Mix project. It checks the
connection, writes two vectors with different payloads, and searches only
for rows whose `lang` field is `it`.

```elixir
{:ok, conn} = Skeg.start_link(host: "127.0.0.1", port: 6379)

try do
  :ok = Skeg.Server.ping(conn)
  :ok = Skeg.Vector.create(conn, "docs", 4, if_not_exists: true)
  :ok = Skeg.Vector.set(conn, "docs", 1, [1.0, 0.0, 0.0, 0.0], payload: "lang=it")
  :ok = Skeg.Vector.set(conn, "docs", 2, [0.0, 1.0, 0.0, 0.0], payload: "lang=en")

  {:ok, [hit]} =
    Skeg.Vector.search(conn, "docs", [0.0, 1.0, 0.0, 0.0], 1,
      with_payload: true,
      filter: "lang = it"
    )

  IO.puts("#{hit.id} #{hit.payload}")
after
  Skeg.close(conn)
end
```

Run the example from the Mix project:

```sh
mix run search.exs
```

The program prints `1 lang=it`. The query matches vector `2`, and the
filter excludes it. Stop Skeg with Ctrl+C after the exercise. You can
then remove its temporary store.

## Connect with an account

For an authenticated server, use an existing Skeg user and obtain its
password from your application's secret store. A supervised connection
holds one login and tenant identity.

```elixir
children = [
  {Skeg,
   name: MyApp.Skeg,
   host: "127.0.0.1",
   port: 6379,
   auth: {"alice", fn -> MyApp.Secrets.fetch!("skeg") end}}
]
```

If the connection fails, check the address and make sure `HELLO 3` is
accepted by that server. On a server that requires a login, check the
username and password provider.

After the connection starts, use `Skeg.Server.whoami/1` to check the
active identity. In tenant mode, the result includes the tenant ID.

## Client modules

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
