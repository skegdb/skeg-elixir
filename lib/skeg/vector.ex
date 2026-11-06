defmodule Skeg.Vector do
  @moduledoc """
  Vector index commands.

      :ok = Skeg.Vector.create(conn, "docs", 768)
      :ok = Skeg.Vector.set(conn, "docs", 1, embedding, payload: "lang=it")
      {:ok, hits} = Skeg.Vector.search(conn, "docs", question, 10, filter: "lang = it")

  Vectors are lists of numbers, or binaries of little-endian f32, and every
  component must be finite in f32. IDs are integers from 0 to 2^64-1.
  Arguments outside those ranges raise `ArgumentError` before anything is
  sent. Every function takes `:timeout` in ms as an option.
  """

  alias Skeg.{Command, Error, Reply}

  @kinds [:f32, :int8, :binary, :tq1, :tq2, :tq4]
  @kind_names Map.new(@kinds, &{Atom.to_string(&1), &1})
  @backends %{"flat" => :flat, "disk" => :disk}
  @persistences %{"ephemeral" => :ephemeral, "durable" => :durable}

  @max_batch_items 4096
  @max_payload_bytes 1_048_576

  @typedoc "How an index stores its vectors."
  @type kind :: :f32 | :int8 | :binary | :tq1 | :tq2 | :tq4
  @type vector :: [number()] | binary()
  @type id :: non_neg_integer()
  @type error :: {:error, Error.t()}

  @typedoc """
  A row for `set_many/4`: `{id, vector}` stores no payload,
  `{id, vector, payload}` stores a non-empty payload.
  """
  @type item :: {id(), vector()} | {id(), vector(), binary()}

  defmodule Info do
    @moduledoc """
    The state of an index. Names this client does not know stay strings.

      * `search_list`, `degree` - default search list length and graph
        degree of a disk index
      * `count` - live vectors
      * `bytes_disk`, `created_at` (Unix ms), `incarnation` - `nil` when
        the server has no value
      * `incarnation` - changes when the index is dropped and created again
        under the same name
      * `dirty` - recent writes are not yet folded into the base index
      * `raw` - the reply as received
    """
    defstruct [
      :dim,
      :kind,
      :backend,
      :persistence,
      :search_list,
      :degree,
      :count,
      :bytes_disk,
      :bytes_ram,
      :created_at,
      :incarnation,
      :dirty,
      :raw
    ]

    @type t :: %__MODULE__{}
  end

  defmodule Summary do
    @moduledoc """
    One index as listed. Counts cover only the resident shards: when
    `shards_resident` is below `shards_total`, they are a partial reading.
    """
    defstruct [:name, :dim, :kind, :backend, :vectors, :shards_resident, :shards_total]
    @type t :: %__MODULE__{}
  end

  defmodule Hit do
    @moduledoc "A search result. `payload` is `nil` unless asked for and present."
    defstruct [:id, :score, :payload]

    @type t :: %__MODULE__{
            id: non_neg_integer(),
            score: float(),
            payload: binary() | nil
          }
  end

  @doc "Most items `set_many/4` sends in one request."
  def max_batch_items, do: @max_batch_items

  @doc "Largest payload stored with one vector."
  def max_payload_bytes, do: @max_payload_bytes

  # ── Index lifecycle ──────────────────────────────────────────────────

  @doc """
  Creates an index of `dim` dimensions: by default a durable disk index of
  kind `:tq2`. Every setting is sent explicitly, so the result does not
  depend on server defaults.

  Options:

    * `:kind` - one of #{inspect(@kinds)}, default `:tq2`
    * `:in_memory` - a flat in-memory index, removed when the server
      restarts. Default `false`.
    * `:search_list` - default search list length of a disk index
    * `:if_not_exists` - succeed without changes when an index with the
      same settings exists; one with other settings is still an error
  """
  @spec create(Skeg.conn(), String.t(), pos_integer(), keyword()) :: :ok | error()
  def create(conn, name, dim, opts \\ []) do
    opts =
      Keyword.validate!(opts, [
        :timeout,
        :search_list,
        kind: :tq2,
        in_memory: false,
        if_not_exists: false
      ])

    unless is_integer(dim) and dim > 0, do: raise(ArgumentError, "dim must be a positive integer")
    kind = opts[:kind]
    unless kind in @kinds, do: raise(ArgumentError, "unknown kind #{inspect(kind)}")

    {backend, persistence} =
      if bool!(opts, :in_memory), do: {"flat", "ephemeral"}, else: {"disk", "durable"}

    search_list =
      case opts[:search_list] do
        nil -> []
        n when is_integer(n) and n > 0 -> ["L", Integer.to_string(n)]
        n -> raise ArgumentError, "search_list must be a positive integer, got #{inspect(n)}"
      end

    if_not_exists = if bool!(opts, :if_not_exists), do: ["IFNOTEXISTS"], else: []

    args =
      ["SKEG.VINDEX.CREATE", name, Integer.to_string(dim), "KIND", Atom.to_string(kind)] ++
        ["BACKEND", backend, "PERSISTENCE", persistence] ++ search_list ++ if_not_exists

    Skeg.command(conn, args, timeout(opts)) |> Reply.ok()
  end

  @doc "Removes the index and every vector in it."
  @spec drop(Skeg.conn(), String.t(), keyword()) :: :ok | error()
  def drop(conn, name, opts \\ []) do
    Skeg.command(conn, ["SKEG.VINDEX.DROP", name], opts) |> Reply.ok()
  end

  @spec info(Skeg.conn(), String.t(), keyword()) :: {:ok, Info.t()} | error()
  def info(conn, name, opts \\ []) do
    Skeg.command(conn, ["SKEG.VINDEX.INFO", name], opts)
    |> Reply.decode(fn value ->
      with {:ok, f} <- Reply.fields(value),
           {:ok, dim} <- Reply.int(f, "dim"),
           {:ok, kind} <- Reply.text(f, "kind"),
           {:ok, backend} <- Reply.text(f, "backend"),
           {:ok, persistence} <- Reply.text(f, "persistence"),
           {:ok, search_list} <- Reply.int(f, "l"),
           {:ok, degree} <- Reply.int(f, "r"),
           {:ok, count} <- Reply.int(f, "count"),
           {:ok, bytes_disk} <- Reply.optional_int(f, "bytes_disk"),
           {:ok, bytes_ram} <- Reply.int(f, "bytes_ram"),
           {:ok, created_at} <- Reply.optional_int(f, "created_at"),
           {:ok, incarnation} <- Reply.optional_text(f, "incarnation"),
           {:ok, dirty} <- Reply.bool(f, "dirty") do
        {:ok,
         %Info{
           dim: dim,
           kind: kind_from_wire(kind),
           backend: Map.get(@backends, backend, backend),
           persistence: Map.get(@persistences, persistence, persistence),
           search_list: search_list,
           degree: degree,
           count: count,
           bytes_disk: bytes_disk,
           bytes_ram: bytes_ram,
           created_at: created_at,
           incarnation: incarnation,
           dirty: dirty,
           raw: value
         }}
      end
    end)
  end

  @doc "The indexes visible to this connection's tenant."
  @spec list(Skeg.conn(), keyword()) :: {:ok, [Summary.t()]} | error()
  def list(conn, opts \\ []) do
    Skeg.command(conn, ["SKEG.VINDEX.LIST"], opts)
    |> Reply.decode(fn
      text when is_binary(text) ->
        text
        |> String.split("\n", trim: true)
        |> Enum.reduce_while({:ok, []}, fn line, {:ok, acc} ->
          case summary(line) do
            {:ok, summary} -> {:cont, {:ok, [summary | acc]}}
            _ -> {:halt, :error}
          end
        end)
        |> case do
          {:ok, acc} -> {:ok, Enum.reverse(acc)}
          error -> error
        end

      _ ->
        :error
    end)
  end

  defp summary(line) do
    fields =
      for field <- String.split(line, " "),
          [key, value] <- [String.split(field, "=", parts: 2)],
          into: %{},
          do: {key, value}

    with {:ok, name} <- Map.fetch(fields, "name"),
         {:ok, dim} <- number(fields, "dim"),
         {:ok, kind} <- Map.fetch(fields, "kind"),
         {:ok, backend} <- Map.fetch(fields, "backend"),
         {:ok, vectors} <- number(fields, "n_vectors"),
         {:ok, resident} <- Map.fetch(fields, "resident"),
         [resident, total] <- String.split(resident, "/"),
         {:ok, resident} <- Reply.u64(resident),
         {:ok, total} <- Reply.u64(total) do
      {:ok,
       %Summary{
         name: name,
         dim: dim,
         kind: kind_from_wire(kind),
         backend: Map.get(@backends, backend, backend),
         vectors: vectors,
         shards_resident: resident,
         shards_total: total
       }}
    end
  end

  defp number(fields, key) do
    with {:ok, text} <- Map.fetch(fields, key), do: Reply.u64(text)
  end

  # ── Rows ─────────────────────────────────────────────────────────────

  @doc """
  Stores `vector` under `id`, replacing the row. Without `:payload` the row
  keeps no payload; a payload of `key=value` fields can be used in search
  filters.
  """
  @spec set(Skeg.conn(), String.t(), id(), vector(), keyword()) :: :ok | error()
  def set(conn, name, id, vector, opts \\ []) do
    opts = Keyword.validate!(opts, [:timeout, :payload])

    payload =
      case Keyword.fetch(opts, :payload) do
        {:ok, payload} -> ["PAYLOAD", payload!(payload)]
        :error -> []
      end

    args = ["SKEG.VSET", name, Command.id(id), vector!(vector)] ++ payload
    Skeg.command(conn, args, timeout(opts)) |> Reply.ok()
  end

  @doc """
  Stores many rows in one request. The result has one entry per item, in
  order: `:ok` for a stored row, `{:error, %Skeg.Error{kind: :server}}` for
  a row the server refused. A refusal of the whole request is the outer
  `{:error, _}`; like any server error, it does not prove that no row was
  stored.

  At most `max_batch_items/0` items, each payload at most
  `max_payload_bytes/0`; the server also refuses a batch whose vectors
  exceed 64 MiB in total. A batch cannot carry an empty payload, because
  the server stores it as no payload: use `{id, vector}`, or `set/5` with
  `payload: ""`.
  """
  @spec set_many(Skeg.conn(), String.t(), [item()], keyword()) ::
          {:ok, [:ok | {:error, Error.t()}]} | error()
  def set_many(conn, name, items, opts \\ []) do
    count = length(items)
    if count == 0, do: raise(ArgumentError, "a batch needs at least one item")

    if count > @max_batch_items,
      do: raise(ArgumentError, "a batch holds at most #{@max_batch_items} items")

    args = Enum.flat_map(items, &item!/1)

    Skeg.command(conn, ["SKEG.VMSET", name | args], opts)
    |> Reply.decode(fn
      results when is_list(results) and length(results) == count ->
        if Enum.all?(results, &(&1 == "OK" or match?(%Error{kind: :server}, &1))),
          do: {:ok, Enum.map(results, &item_result/1)}

      _ ->
        :error
    end)
  end

  defp item!({id, vector}), do: [Command.id(id), vector!(vector), ""]

  defp item!({_id, _vector, ""}),
    do: raise(ArgumentError, "a batch cannot carry an empty payload; use {id, vector}")

  defp item!({id, vector, payload}), do: [Command.id(id), vector!(vector), payload!(payload)]

  defp item!(other),
    do:
      raise(
        ArgumentError,
        "a batch item must be {id, vector} or {id, vector, payload}, got #{inspect(other)}"
      )

  defp item_result("OK"), do: :ok
  defp item_result(%Error{} = error), do: {:error, error}

  @doc "The stored vector as a list of floats, or `nil` when the row does not exist."
  @spec get(Skeg.conn(), String.t(), id(), keyword()) :: {:ok, [float()] | nil} | error()
  def get(conn, name, id, opts \\ []) do
    Skeg.command(conn, ["SKEG.VGET", name, Command.id(id)], opts)
    |> Reply.decode(fn
      nil -> {:ok, nil}
      bytes when is_binary(bytes) -> unpack(bytes, [])
      _ -> :error
    end)
  end

  # Infinity, NaN and a length that is not a multiple of four do not match.
  defp unpack(<<>>, acc), do: {:ok, Enum.reverse(acc)}
  defp unpack(<<x::float-little-32, rest::binary>>, acc), do: unpack(rest, [x | acc])
  defp unpack(_, _), do: :error

  @doc "Deletes the row and reports whether a live row was removed."
  @spec delete(Skeg.conn(), String.t(), id(), keyword()) :: {:ok, boolean()} | error()
  def delete(conn, name, id, opts \\ []) do
    Skeg.command(conn, ["SKEG.VDEL", name, Command.id(id)], opts)
    |> Reply.decode(fn
      1 -> {:ok, true}
      0 -> {:ok, false}
      _ -> :error
    end)
  end

  # ── Search ───────────────────────────────────────────────────────────

  @doc """
  The `k` rows nearest to `vector`, best first. The server reduces `k`
  above its `max_k` limit.

  Options:

    * `:search_list` - larger is slower and more accurate; `0`, the
      default, uses the index default. The server reduces values above
      its `max_l` limit.
    * `:with_payload` - return each hit's payload. Default `false`.
    * `:filter` - keep only rows whose payload matches, such as
      `"lang = it AND year >= 2020"`
  """
  @spec search(Skeg.conn(), String.t(), vector(), pos_integer(), keyword()) ::
          {:ok, [Hit.t()]} | error()
  def search(conn, name, vector, k, opts \\ []) do
    opts = Keyword.validate!(opts, [:timeout, :filter, search_list: 0, with_payload: false])
    unless is_integer(k) and k > 0, do: raise(ArgumentError, "k must be a positive integer")
    search_list = opts[:search_list]

    unless is_integer(search_list) and search_list >= 0,
      do: raise(ArgumentError, "search_list must be a non-negative integer")

    with_payload = bool!(opts, :with_payload)

    filter =
      case opts[:filter] do
        nil -> []
        expression when is_binary(expression) -> ["FILTER", expression]
        other -> raise ArgumentError, "filter must be a string, got #{inspect(other)}"
      end

    args =
      [
        "SKEG.VSEARCH",
        name,
        Integer.to_string(k),
        Integer.to_string(search_list),
        vector!(vector)
      ] ++
        if(with_payload, do: ["WITHPAYLOAD"], else: []) ++ filter

    Skeg.command(conn, args, timeout(opts))
    |> Reply.decode(fn
      items when is_list(items) -> hits(items, with_payload, [])
      _ -> :error
    end)
  end

  defp hits([], _with_payload, acc), do: {:ok, Enum.reverse(acc)}

  defp hits([id, score, payload | rest], true, acc) when is_binary(payload) or is_nil(payload) do
    with {:ok, hit} <- hit(id, score), do: hits(rest, true, [%{hit | payload: payload} | acc])
  end

  defp hits([id, score | rest], false, acc) do
    with {:ok, hit} <- hit(id, score), do: hits(rest, false, [hit | acc])
  end

  defp hits(_, _, _), do: :error

  defp hit(id, score) when is_float(score) do
    with {:ok, id} <- Reply.u64(id), do: {:ok, %Hit{id: id, score: score}}
  end

  defp hit(_, _), do: :error

  # ── Wire names and arguments ─────────────────────────────────────────

  @doc false
  # Known names become atoms from a fixed table; others stay strings, so a
  # remote reply never creates atoms.
  def kind_from_wire(name), do: Map.get(@kind_names, name, name)

  defp vector!(vector) do
    case Command.vector(vector) do
      "" -> raise ArgumentError, "a vector needs at least one component"
      packed -> packed
    end
  end

  defp payload!(payload) when is_binary(payload) and byte_size(payload) <= @max_payload_bytes,
    do: payload

  defp payload!(payload) when is_binary(payload),
    do: raise(ArgumentError, "payload exceeds #{@max_payload_bytes} bytes")

  defp payload!(other),
    do: raise(ArgumentError, "payload must be a binary, got #{inspect(other)}")

  defp bool!(opts, key) do
    case opts[key] do
      value when is_boolean(value) -> value
      other -> raise ArgumentError, "#{key} must be a boolean, got #{inspect(other)}"
    end
  end

  defp timeout(opts), do: Keyword.take(opts, [:timeout])
end
