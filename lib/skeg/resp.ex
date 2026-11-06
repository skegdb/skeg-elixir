defmodule Skeg.RESP do
  @moduledoc """
  RESP2 and RESP3 wire codec.

  The codec is pure: it never touches a socket. `decode/2` reads one frame
  from the front of the bytes it is given, continuing from a decoder state.
  When the frame is not complete it returns the state holding its progress;
  pass that state the next bytes from the socket and it resumes where it
  stopped, so a reply arriving in many fragments is examined once, not once
  per fragment:

      case Skeg.RESP.decode(bytes, state) do
        {:ok, value, rest, state} -> # use value; rest starts the next frame
        {:incomplete, state} -> # read more bytes and decode them with state
        {:error, reason} -> # the stream is corrupt: close the connection
      end

  Values decode to:

    * simple and bulk strings: binaries
    * nulls (`_`, `$-1`, `*-1`): `nil`
    * integers and big numbers: integers
    * booleans: `true` and `false`
    * doubles: floats, or `:infinity`, `:neg_infinity`, `:nan`
    * arrays: lists
    * maps: `{:map, [{key, value}]}`, pairs in the order the server sent them
    * sets: `{:set, list}`; pushes: `{:push, list}`
    * verbatim strings: `{:verbatim, format, data}`
    * errors (`-` and `!`): `%Skeg.Error{kind: :server}`. They are values,
      not decode failures: a batch reply can hold an error next to results.

  No atom is ever created from remote input.

  The decoder enforces the same limits as the skeg server's own parser, so a
  misbehaving peer cannot make the client buffer or nest without bound.
  Streamed aggregates (`*?`), streamed strings (`$?`) and attributes (`|`)
  are not supported; skeg never sends them.
  """

  @max_bulk_bytes 67_108_864
  @max_aggregate_count 1_048_576
  @max_depth 128
  @max_header_bytes 20

  @min_i64 -9_223_372_036_854_775_808
  @max_i64 9_223_372_036_854_775_807

  @typedoc "Why a byte stream cannot be RESP. The connection must be closed."
  @type reason ::
          {:unknown_marker, byte()}
          | :invalid_utf8
          | {:invalid_integer, String.t()}
          | {:invalid_length, integer()}
          | :header_too_long
          | {:bulk_too_large, integer()}
          | {:aggregate_too_large, integer()}
          | :nesting_too_deep
          | :missing_terminator
          | :invalid_boolean
          | {:invalid_double, String.t()}
          | :invalid_verbatim
          | :unexpected_payload

  @type value ::
          binary()
          | nil
          | integer()
          | boolean()
          | float()
          | :infinity
          | :neg_infinity
          | :nan
          | [value()]
          | {:map, [{value(), value()}]}
          | {:set, [value()]}
          | {:push, [value()]}
          | {:verbatim, String.t(), binary()}
          | Skeg.Error.t()

  # buffer: bytes not yet consumed. element: what is being read at the front
  # of buffer. open: aggregates still open around it, innermost first.
  defstruct buffer: "", element: :marker, open: [], depth: 0, examined: 0

  @opaque t :: %__MODULE__{}

  @doc "Largest bulk string, blob error or verbatim payload, in bytes."
  def max_bulk_bytes, do: @max_bulk_bytes

  @doc "Largest number of elements in an aggregate, or of pairs in a map."
  def max_aggregate_count, do: @max_aggregate_count

  @doc "Deepest aggregate nesting. A top-level scalar is at depth 0."
  def max_depth, do: @max_depth

  @doc "Longest length, count or integer line, without its CRLF."
  def max_header_bytes, do: @max_header_bytes

  @doc "A decoder that has not read anything yet."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Bytes the decoder has examined since it was created. Every byte is
  examined at most once, however the input is fragmented.
  """
  @spec examined_bytes(t()) :: non_neg_integer()
  def examined_bytes(%__MODULE__{examined: examined}), do: examined

  @doc """
  Appends `bytes` to what `state` has buffered and decodes one frame.

  `{:incomplete, state}` is returned only while the bytes could still become
  a valid frame: oversized lengths and malformed headers are rejected as soon
  as they are visible, without waiting for the bytes they announce. The state
  returned with a complete frame is a fresh decoder.
  """
  @spec decode(binary(), t()) ::
          {:ok, value(), binary(), t()} | {:incomplete, t()} | {:error, reason()}
  def decode(bytes, %__MODULE__{} = state) when is_binary(bytes) do
    run(%{state | buffer: state.buffer <> bytes})
  end

  @doc """
  Encodes a command as an array of bulk strings, the only request form the
  server accepts. Every argument must be a binary and is sent byte for byte;
  anything else raises `ArgumentError` rather than being stringified.
  """
  @spec encode([binary()]) :: iodata()
  def encode(parts) when is_list(parts) do
    [?*, Integer.to_string(length(parts)), "\r\n" | Enum.map(parts, &bulk/1)]
  end

  defp bulk(part) when is_binary(part),
    do: [?$, Integer.to_string(byte_size(part)), "\r\n", part, "\r\n"]

  defp bulk(_), do: raise(ArgumentError, "command arguments must be binaries")

  # ── Decoding ─────────────────────────────────────────────────────────

  defp run(%{element: :marker} = s), do: at_marker(s)
  defp run(%{element: {:line, marker, scanned}} = s), do: in_line(s, marker, scanned)
  defp run(%{element: {:payload, marker, length}} = s), do: in_payload(s, marker, length)

  defp at_marker(%{buffer: ""} = s), do: {:incomplete, s}
  defp at_marker(%{depth: depth}) when depth > @max_depth, do: {:error, :nesting_too_deep}

  defp at_marker(%{buffer: <<marker, rest::binary>>} = s) do
    case line_limit(marker) do
      nil -> {:error, {:unknown_marker, marker}}
      _ -> run(%{s | buffer: rest, element: {:line, marker, 0}, examined: s.examined + 1})
    end
  end

  # The longest line each marker allows before its CRLF, and the error for a
  # longer one. `_` takes no payload and `#` one character, so extra bytes
  # there are rejected before any CRLF arrives.
  defp line_limit(m) when m in [?+, ?-, ?,, ?(], do: {@max_bulk_bytes, :header_too_long}

  defp line_limit(m) when m in [?:, ?$, ?*, ?%, ?~, ?>, ?!, ?=],
    do: {@max_header_bytes, :header_too_long}

  defp line_limit(?_), do: {0, :unexpected_payload}
  defp line_limit(?#), do: {1, :invalid_boolean}
  defp line_limit(_), do: nil

  # The first `scanned` bytes of the buffer are known to hold no CRLF. A CR
  # at the very end is left unscanned, since its LF may be in the next
  # fragment.
  defp in_line(s, marker, scanned) do
    {limit, too_long} = line_limit(marker)
    size = byte_size(s.buffer)
    window = min(size, limit + 2) - scanned

    case :binary.match(s.buffer, "\r\n", scope: {scanned, window}) do
      {at, 2} ->
        <<line::binary-size(^at), "\r\n", rest::binary>> = s.buffer
        s = %{s | buffer: rest, element: :marker, examined: s.examined + at - scanned + 2}
        line_value(s, marker, line)

      :nomatch ->
        cond do
          size > limit and :binary.at(s.buffer, limit) != ?\r ->
            {:error, too_long}

          size >= limit + 2 ->
            {:error, too_long}

          true ->
            resume = if size > scanned and :binary.last(s.buffer) == ?\r, do: size - 1, else: size

            {:incomplete,
             %{s | element: {:line, marker, resume}, examined: s.examined + resume - scanned}}
        end
    end
  end

  defp line_value(s, marker, line) do
    if String.valid?(line), do: line_value_utf8(s, marker, line), else: {:error, :invalid_utf8}
  end

  defp line_value_utf8(s, ?+, line), do: emit(s, line)
  defp line_value_utf8(s, ?-, line), do: emit(s, Skeg.Error.server(line))
  defp line_value_utf8(s, ?_, _line), do: emit(s, nil)
  defp line_value_utf8(s, ?#, "t"), do: emit(s, true)
  defp line_value_utf8(s, ?#, "f"), do: emit(s, false)
  defp line_value_utf8(_s, ?#, _line), do: {:error, :invalid_boolean}

  defp line_value_utf8(s, ?,, line) do
    case double(line) do
      {:ok, value} -> emit(s, value)
      :error -> {:error, {:invalid_double, line}}
    end
  end

  defp line_value_utf8(s, ?(, line) do
    if signed_digits?(line),
      do: emit(s, String.to_integer(line)),
      else: {:error, {:invalid_integer, line}}
  end

  defp line_value_utf8(s, marker, line) do
    with {:ok, n} <- i64(line), do: header_value(s, marker, n)
  end

  defp header_value(s, ?:, n), do: emit(s, n)
  defp header_value(s, ?$, -1), do: emit(s, nil)
  defp header_value(s, ?$, n), do: start_payload(s, ?$, n)
  defp header_value(s, ?!, n), do: start_payload(s, ?!, n)
  defp header_value(_s, ?=, n) when n in 0..3, do: {:error, :invalid_verbatim}
  defp header_value(s, ?=, n), do: start_payload(s, ?=, n)
  defp header_value(s, ?*, n), do: start_aggregate(s, :array, n)
  defp header_value(s, ?%, n), do: start_aggregate(s, :map, n)
  defp header_value(s, ?~, n), do: start_aggregate(s, :set, n)
  defp header_value(s, ?>, n), do: start_aggregate(s, :push, n)

  # ── Length-prefixed payloads ─────────────────────────────────────────

  defp start_payload(_s, _marker, n) when n < 0, do: {:error, {:invalid_length, n}}
  defp start_payload(_s, _marker, n) when n > @max_bulk_bytes, do: {:error, {:bulk_too_large, n}}
  defp start_payload(s, marker, n), do: run(%{s | element: {:payload, marker, n}})

  # A missing CRLF is reported only once the bytes where it belongs arrive.
  defp in_payload(s, marker, length) do
    case s.buffer do
      <<payload::binary-size(^length), "\r\n", rest::binary>> ->
        s = %{s | buffer: rest, element: :marker, examined: s.examined + length + 2}
        payload_value(s, marker, payload)

      buffer when byte_size(buffer) >= length + 2 ->
        {:error, :missing_terminator}

      _ ->
        {:incomplete, s}
    end
  end

  defp payload_value(s, ?$, payload), do: emit(s, payload)

  defp payload_value(s, ?!, payload) do
    if String.valid?(payload),
      do: emit(s, Skeg.Error.server(payload)),
      else: {:error, :invalid_utf8}
  end

  defp payload_value(s, ?=, <<format::binary-size(3), ":", data::binary>>) do
    if String.valid?(format),
      do: emit(s, {:verbatim, format, data}),
      else: {:error, :invalid_utf8}
  end

  defp payload_value(_s, ?=, _payload), do: {:error, :invalid_verbatim}

  # ── Aggregates ───────────────────────────────────────────────────────

  defp start_aggregate(s, :array, -1), do: emit(s, nil)
  defp start_aggregate(_s, _kind, n) when n < 0, do: {:error, {:invalid_length, n}}

  defp start_aggregate(_s, _kind, n) when n > @max_aggregate_count,
    do: {:error, {:aggregate_too_large, n}}

  defp start_aggregate(s, kind, 0), do: emit(s, close(kind, []))
  defp start_aggregate(s, :map, n), do: open(s, {:map, 2 * n, []})
  defp start_aggregate(s, kind, n), do: open(s, {kind, n, []})

  defp open(s, aggregate), do: run(%{s | open: [aggregate | s.open], depth: s.depth + 1})

  # Hands a finished value to the innermost open aggregate, closing every
  # aggregate it completes, or returns it when none is open.
  defp emit(%{open: []} = s, value), do: {:ok, value, s.buffer, new()}

  defp emit(%{open: [{kind, 1, items} | outer]} = s, value),
    do: emit(%{s | open: outer, depth: s.depth - 1}, close(kind, Enum.reverse([value | items])))

  defp emit(%{open: [{kind, remaining, items} | outer]} = s, value),
    do: run(%{s | open: [{kind, remaining - 1, [value | items]} | outer]})

  defp close(:array, items), do: items
  defp close(:map, items), do: {:map, pairs(items)}
  defp close(:set, items), do: {:set, items}
  defp close(:push, items), do: {:push, items}

  defp pairs([key, value | rest]), do: [{key, value} | pairs(rest)]
  defp pairs([]), do: []

  # ── Numbers ──────────────────────────────────────────────────────────

  defp i64(text) do
    with true <- signed_digits?(text),
         n when n in @min_i64..@max_i64 <- String.to_integer(text) do
      {:ok, n}
    else
      _ -> {:error, {:invalid_integer, text}}
    end
  end

  # An optional sign, digits with an optional fraction (either side of the
  # point may be empty, not both), an optional exponent; or `inf`,
  # `infinity`, `nan` in any case.
  defp double(text) do
    {sign, unsigned} =
      case text do
        "-" <> rest -> {"-", rest}
        "+" <> rest -> {"", rest}
        rest -> {"", rest}
      end

    case {String.downcase(unsigned, :ascii), sign} do
      {word, ""} when word in ["inf", "infinity"] -> {:ok, :infinity}
      {word, "-"} when word in ["inf", "infinity"] -> {:ok, :neg_infinity}
      {"nan", _} -> {:ok, :nan}
      {lowered, _} -> finite(sign, lowered)
    end
  end

  defp finite(sign, lowered) do
    {mantissa, exponent} =
      case String.split(lowered, "e", parts: 2) do
        [mantissa, exponent] -> {mantissa, exponent}
        [mantissa] -> {mantissa, "0"}
      end

    {whole, fraction} =
      case String.split(mantissa, ".", parts: 2) do
        [whole, fraction] -> {whole, fraction}
        [whole] -> {whole, ""}
      end

    exponent =
      case exponent do
        "-" <> digits -> {"-", digits}
        "+" <> digits -> {"", digits}
        digits -> {"", digits}
      end

    with true <- whole != "" or fraction != "",
         true <- digits_or_empty?(whole) and digits_or_empty?(fraction),
         {exponent_sign, exponent_digits} = exponent,
         true <- digits?(exponent_digits) do
      # Erlang parses only the full `D.DeN` form.
      canonical =
        sign <>
          or_zero(whole) <> "." <> or_zero(fraction) <> "e" <> exponent_sign <> exponent_digits

      try do
        {:ok, :erlang.binary_to_float(canonical)}
      rescue
        ArgumentError -> :error
      end
    else
      _ -> :error
    end
  end

  defp or_zero(""), do: "0"
  defp or_zero(digits), do: digits

  defp signed_digits?(<<sign, digits::binary>>) when sign in [?+, ?-], do: digits?(digits)
  defp signed_digits?(text), do: digits?(text)

  defp digits?(""), do: false
  defp digits?(text), do: digits_or_empty?(text)

  defp digits_or_empty?(<<c, rest::binary>>) when c in ?0..?9, do: digits_or_empty?(rest)
  defp digits_or_empty?(""), do: true
  defp digits_or_empty?(_), do: false
end
