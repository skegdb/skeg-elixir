defmodule Skeg.RESPTest do
  use ExUnit.Case, async: true

  alias Skeg.RESP

  defp decode(bytes), do: RESP.decode(bytes, RESP.new())

  defp complete(value, rest \\ ""), do: {:ok, value, rest, RESP.new()}

  defp server_error(code, message), do: %Skeg.Error{kind: :server, code: code, message: message}

  # ── Malformed input ──────────────────────────────────────────────────

  test "unknown marker is rejected" do
    assert decode("X1\r\n") == {:error, {:unknown_marker, ?X}}
  end

  test "attribute marker is rejected" do
    assert decode("|1\r\n+a\r\n+b\r\n") == {:error, {:unknown_marker, ?|}}
  end

  test "streamed bulk length is rejected" do
    assert decode("$?\r\n") == {:error, {:invalid_integer, "?"}}
  end

  test "bulk without terminator is rejected once the bytes arrive" do
    assert decode("$3\r\nabcXY") == {:error, :missing_terminator}
    assert decode("$3\r\nabc\rX") == {:error, :missing_terminator}
  end

  test "bulk with negative length is rejected" do
    assert decode("$-2\r\n") == {:error, {:invalid_length, -2}}
  end

  test "bulk over the limit is rejected before the body" do
    over = RESP.max_bulk_bytes() + 1
    assert decode("$#{over}\r\n") == {:error, {:bulk_too_large, over}}
  end

  test "bulk at the limit waits for the body" do
    assert {:incomplete, _} = decode("$#{RESP.max_bulk_bytes()}\r\n")
  end

  test "aggregate over the limit is rejected" do
    over = RESP.max_aggregate_count() + 1

    for marker <- ["*", "%", "~", ">"] do
      assert decode("#{marker}#{over}\r\n") == {:error, {:aggregate_too_large, over}}
    end
  end

  test "aggregate at the limit waits for its elements" do
    assert {:incomplete, _} = decode("*#{RESP.max_aggregate_count()}\r\n")
  end

  test "-1 is null only for array and bulk" do
    assert decode("*-1\r\n") == complete(nil)
    assert decode("$-1\r\n") == complete(nil)

    for marker <- ["%", "~", ">", "!", "="] do
      assert decode("#{marker}-1\r\n") == {:error, {:invalid_length, -1}}
    end
  end

  test "nesting beyond the limit is rejected" do
    frame = nested_arrays(RESP.max_depth() + 1, ":1\r\n")
    assert decode(frame) == {:error, :nesting_too_deep}
  end

  test "nesting at the limit is accepted" do
    frame = nested_arrays(RESP.max_depth(), ":1\r\n")
    assert {:ok, value, "", _} = decode(frame)
    assert depth_of(value) == RESP.max_depth()
  end

  test "closed aggregates do not count towards the depth of their siblings" do
    siblings = RESP.max_depth() + 10
    frame = "*#{siblings}\r\n" <> String.duplicate("*1\r\n:1\r\n", siblings)
    assert decode(frame) == complete(List.duplicate([1], siblings))
  end

  test "length header without terminator is bounded" do
    limit = RESP.max_header_bytes()
    assert {:incomplete, _} = decode("$" <> String.duplicate("1", limit))
    over = "$" <> String.duplicate("1", limit + 1)
    assert decode(over) == {:error, :header_too_long}
    assert decode(over <> "\r\n") == {:error, :header_too_long}
  end

  test "header ending in a lone carriage return waits" do
    frame = "*" <> String.duplicate("1", RESP.max_header_bytes()) <> "\r"
    assert {:incomplete, _} = decode(frame)
  end

  test "integer line is bounded" do
    assert decode(":" <> String.duplicate("9", 64)) == {:error, :header_too_long}
  end

  test "malformed integers are rejected" do
    for text <- ["abc", "", " 1", "1_000", "1.0", "-", "+-1", "١"] do
      assert decode(":#{text}\r\n") == {:error, {:invalid_integer, text}}
    end
  end

  test "integers outside signed 64 bits are rejected" do
    for text <- ["9223372036854775808", "-9223372036854775809"] do
      assert decode(":#{text}\r\n") == {:error, {:invalid_integer, text}}
    end
  end

  test "non-UTF-8 lines are rejected" do
    assert decode(<<"+", 0xFF, "\r\n">>) == {:error, :invalid_utf8}
    assert decode(<<"-", 0xC3, "\r\n">>) == {:error, :invalid_utf8}
    assert decode(<<":", 0xFF, "\r\n">>) == {:error, :invalid_utf8}
    assert decode(<<"!3\r\n", 0xFF, "ab\r\n">>) == {:error, :invalid_utf8}
  end

  test "malformed booleans are rejected" do
    for frame <- ["#x\r\n", "#\r\n", "#T\r\n", "#tt"] do
      assert decode(frame) == {:error, :invalid_boolean}
    end
  end

  test "null with a payload is rejected" do
    assert decode("_x\r\n") == {:error, :unexpected_payload}
    assert decode("_x") == {:error, :unexpected_payload}
  end

  test "malformed doubles are rejected" do
    for text <- ["abc", "", "1.2.3", "1e", "e5", ".", "-", "1e+", "--1", "0x10", "1 ", "infx"] do
      assert decode(",#{text}\r\n") == {:error, {:invalid_double, text}}
    end
  end

  test "doubles beyond the float range are rejected" do
    assert decode(",1e309\r\n") == {:error, {:invalid_double, "1e309"}}
  end

  test "malformed verbatim strings are rejected" do
    assert decode("=3\r\n") == {:error, :invalid_verbatim}
    assert decode("=5\r\ntxt-x\r\n") == {:error, :invalid_verbatim}
    assert decode("=5\r\ntxt:xYZ") == {:error, :missing_terminator}
    assert decode(<<"=5\r\n", 0xFF, "xt:x\r\n">>) == {:error, :invalid_utf8}
  end

  test "blob error without terminator is rejected" do
    assert decode("!3\r\nERRxy") == {:error, :missing_terminator}
  end

  test "malformed big numbers are rejected" do
    for text <- ["12a", "", "-"] do
      assert decode("(#{text}\r\n") == {:error, {:invalid_integer, text}}
    end
  end

  test "a malformed element inside an aggregate fails the frame" do
    assert decode("*2\r\n:1\r\n#x\r\n") == {:error, :invalid_boolean}
    assert decode("%1\r\n+k\r\nX\r\n") == {:error, {:unknown_marker, ?X}}
  end

  # ── Incomplete input ─────────────────────────────────────────────────

  test "empty input is incomplete" do
    assert {:incomplete, _} = decode("")
  end

  test "every strict prefix of a frame is incomplete" do
    frame = composite_frame()

    for cut <- 0..(byte_size(frame) - 1) do
      assert {:incomplete, _} = decode(binary_part(frame, 0, cut))
    end

    assert decode(frame) == complete(composite_value())
  end

  test "a map missing its last value is incomplete" do
    assert {:incomplete, _} = decode("%2\r\n+a\r\n:1\r\n+b\r\n")
  end

  # ── Frame boundaries ─────────────────────────────────────────────────

  test "one frame leaves the next reply untouched" do
    assert {:ok, ["OK", %Skeg.Error{kind: :server}], "+PONG\r\n", _} =
             RESP.decode("*2\r\n+OK\r\n-ERR item\r\n+PONG\r\n", RESP.new())
  end

  test "bytes after a frame are returned untouched" do
    second = "$3\r\nxyz\r\n"
    assert {:ok, ["a", 7], ^second, _} = decode("*2\r\n+a\r\n:7\r\n" <> second)
    assert decode(second) == complete("xyz")
  end

  test "a partial second frame is kept as rest" do
    assert decode("+OK\r\n$5\r\nab") == complete("OK", "$5\r\nab")
  end

  test "every split of two frames decodes both" do
    stream = composite_frame() <> "*2\r\n$1\r\n\r\r\n_\r\n"

    for cut <- 0..byte_size(stream) do
      <<head::binary-size(^cut), tail::binary>> = stream
      assert drain(head, tail) == [composite_value(), ["\r", nil]]
    end
  end

  test "the state returned with a frame decodes the next one" do
    assert {:ok, "a", rest, state} = decode("+a\r\n+b\r\n")
    assert RESP.decode(rest, state) == complete("b")
  end

  # ── Well-formed values ───────────────────────────────────────────────

  test "a non-empty array keeps its elements" do
    assert decode("*3\r\n:1\r\n:2\r\n:3\r\n") == complete([1, 2, 3])
  end

  test "empty aggregates" do
    assert decode("*0\r\n") == complete([])
    assert decode("%0\r\n") == complete({:map, []})
    assert decode("~0\r\n") == complete({:set, []})
    assert decode(">0\r\n") == complete({:push, []})
  end

  test "errors inside an array stay values" do
    assert decode("*3\r\n+OK\r\n-ERR bad vector\r\n+OK\r\n") ==
             complete(["OK", server_error("ERR", "bad vector"), "OK"])
  end

  test "a top-level error is a value" do
    assert decode("-BACKPRESSURE ingress full\r\n") ==
             complete(server_error("BACKPRESSURE", "ingress full"))

    assert decode("-NOAUTH\r\n") == complete(server_error("NOAUTH", ""))
  end

  test "a map preserves pair order and duplicate keys" do
    assert decode("%3\r\n+z\r\n:1\r\n+a\r\n:2\r\n+z\r\n:3\r\n") ==
             complete({:map, [{"z", 1}, {"a", 2}, {"z", 3}]})
  end

  test "set and push are distinct from array" do
    assert decode("~2\r\n:1\r\n:2\r\n") == complete({:set, [1, 2]})
    assert decode(">2\r\n+invalidate\r\n_\r\n") == complete({:push, ["invalidate", nil]})
  end

  test "null and empty bulk differ" do
    assert decode("$0\r\n\r\n") == complete("")
    assert decode("_\r\n") == complete(nil)
    assert decode("+\r\n") == complete("")
  end

  test "bulk is binary safe" do
    assert decode("$4\r\n\r\n\r\n\r\n") == complete("\r\n\r\n")
    assert decode(<<"$3\r\n", 0, 0xFF, 0x80, "\r\n">>) == complete(<<0, 0xFF, 0x80>>)
  end

  test "bulk keeps little-endian float bits" do
    vector = <<-0.0::float-little-32, 1.5::float-little-32>>
    assert {:ok, bytes, "", _} = decode("$8\r\n" <> vector <> "\r\n")
    assert bytes == <<0, 0, 0, 0x80, 0, 0, 0xC0, 0x3F>>
  end

  test "signed 64-bit integer bounds" do
    assert decode(":9223372036854775807\r\n") == complete(9_223_372_036_854_775_807)
    assert decode(":-9223372036854775808\r\n") == complete(-9_223_372_036_854_775_808)
    assert decode(":+5\r\n") == complete(5)
    assert decode(":0\r\n") == complete(0)
  end

  test "booleans" do
    assert decode("#t\r\n") == complete(true)
    assert decode("#f\r\n") == complete(false)
  end

  test "doubles" do
    assert decode(",1\r\n") == complete(1.0)
    assert decode(",0.25\r\n") == complete(0.25)
    assert decode(",-1.5e3\r\n") == complete(-1500.0)
    assert decode(",2E-2\r\n") == complete(0.02)
    assert decode(",.5\r\n") == complete(0.5)
    assert decode(",5.\r\n") == complete(5.0)
    assert decode(",+3\r\n") == complete(3.0)
    assert decode(",1.7976931348623157e308\r\n") == complete(1.7976931348623157e308)
  end

  test "negative zero keeps its sign" do
    assert {:ok, value, "", _} = decode(",-0\r\n")
    assert <<value::float>> == <<0x80, 0, 0, 0, 0, 0, 0, 0>>
  end

  test "non-finite doubles" do
    assert decode(",inf\r\n") == complete(:infinity)
    assert decode(",+INF\r\n") == complete(:infinity)
    assert decode(",-inf\r\n") == complete(:neg_infinity)
    assert decode(",-Infinity\r\n") == complete(:neg_infinity)
    assert decode(",nan\r\n") == complete(:nan)
  end

  test "big numbers are exact" do
    assert decode("(3492890328409238509324850943850943825024385\r\n") ==
             complete(3_492_890_328_409_238_509_324_850_943_850_943_825_024_385)

    assert decode("(-18446744073709551616\r\n") == complete(-18_446_744_073_709_551_616)
  end

  test "blob errors split code and message" do
    assert decode("!21\r\nSYNTAX invalid syntax\r\n") ==
             complete(server_error("SYNTAX", "invalid syntax"))

    assert decode("!6\r\nNOAUTH\r\n") == complete(server_error("NOAUTH", ""))
  end

  test "verbatim strings" do
    assert decode("=15\r\ntxt:Some string\r\n") == complete({:verbatim, "txt", "Some string"})
    assert decode("=4\r\nmkd:\r\n") == complete({:verbatim, "mkd", ""})
  end

  # ── Fragmented input ─────────────────────────────────────────────────

  test "fed fragments decode like the whole buffer" do
    for size <- [1, 3, 7] do
      assert feed_in_fragments(composite_frame(), size) == {composite_value(), ""}
    end
  end

  test "fed fragments keep the bytes after the frame" do
    assert feed_in_fragments("*2\r\n:1\r\n:2\r\n+next\r\n", 1) == {[1, 2], "+next\r\n"}
  end

  test "each byte is examined once when fed one at a time" do
    # A decoder that restarts from the frame's first byte on every fragment
    # examines far more bytes than it has received.
    element = "+" <> String.duplicate("x", 200) <> "\r\n"
    payload = "$300\r\n" <> :binary.copy(<<0>>, 300) <> "\r\n"
    frame = "*1000\r\n" <> String.duplicate(element <> payload, 500)
    assert examined_while_feeding(frame) <= byte_size(frame)
  end

  test "a line split at its carriage return is examined once" do
    frame = "+" <> String.duplicate("y", 1000) <> "\r\n"
    assert examined_while_feeding(frame) <= byte_size(frame)
  end

  test "examined bytes account for every complete element" do
    assert {:incomplete, state} = decode("*3\r\n+ab\r\n$2\r\nxy\r\n:4")
    # Three complete elements, then the marker and digit of `:4`.
    assert RESP.examined_bytes(state) == 4 + 5 + 8 + 2
  end

  test "invalid bytes in a later fragment are rejected" do
    assert {:incomplete, state} = decode("*2\r\n:1\r\n")
    assert RESP.decode("#x\r\n", state) == {:error, :invalid_boolean}
    assert {:incomplete, state} = decode("$3\r\nab")
    assert RESP.decode("cXY", state) == {:error, :missing_terminator}
  end

  test "limits hold across fragments" do
    assert {:incomplete, state} = decode("$1")
    header = String.duplicate("1", RESP.max_header_bytes())
    assert RESP.decode(header, state) == {:error, :header_too_long}

    assert {:incomplete, state} = decode(nested_arrays(RESP.max_depth(), ""))
    assert RESP.decode("*1\r\n:1\r\n", state) == {:error, :nesting_too_deep}
  end

  # ── Encoding ─────────────────────────────────────────────────────────

  test "a command is encoded as an array of bulk strings" do
    assert IO.iodata_to_binary(RESP.encode(["SET", "k", <<0, 13, 10>>])) ==
             <<"*3\r\n$3\r\nSET\r\n$1\r\nk\r\n$3\r\n", 0, 13, 10, "\r\n">>
  end

  test "an empty argument is encoded with zero length" do
    assert IO.iodata_to_binary(RESP.encode(["GET", ""])) == "*2\r\n$3\r\nGET\r\n$0\r\n\r\n"
  end

  test "an encoded command decodes to the same arguments" do
    parts = ["SKEG.VSET", "idx", <<1.0::float-little-32>>, ""]
    assert decode(IO.iodata_to_binary(RESP.encode(parts))) == complete(parts)
  end

  test "non-binary arguments are refused, not stringified" do
    for bad <- [[1], [1.5], [:atom], ["ok", ~c"chars"], [nil]] do
      assert_raise ArgumentError, fn -> RESP.encode(bad) end
    end
  end

  # ── Helpers ──────────────────────────────────────────────────────────

  defp nested_arrays(0, leaf), do: leaf
  defp nested_arrays(levels, leaf), do: "*1\r\n" <> nested_arrays(levels - 1, leaf)

  defp depth_of([inner]), do: 1 + depth_of(inner)
  defp depth_of(_), do: 0

  defp composite_frame do
    "%3\r\n" <>
      "+ids\r\n" <>
      "*2\r\n:1\r\n:-2\r\n" <>
      "$4\r\nmeta\r\n" <>
      "~2\r\n#t\r\n,0.5\r\n" <>
      "+results\r\n" <>
      "*3\r\n+OK\r\n-ERR dim\r\n!6\r\nNOAUTH\r\n"
  end

  defp composite_value do
    {:map,
     [
       {"ids", [1, -2]},
       {"meta", {:set, [true, 0.5]}},
       {"results", ["OK", server_error("ERR", "dim"), server_error("NOAUTH", "")]}
     ]}
  end

  # Decodes what is buffered and appends `pending` when the buffer runs out,
  # the way a socket reader does.
  defp drain(buffer, pending) do
    case RESP.decode(buffer, RESP.new()) do
      {:ok, value, rest, _} ->
        [value | drain(rest, pending)]

      {:incomplete, _} when pending == "" ->
        assert buffer == ""
        []

      {:incomplete, _} ->
        drain(buffer <> pending, "")
    end
  end

  defp feed_in_fragments(frame, size) do
    [first | rest] = chunks(frame, size)
    feed_all(RESP.decode(first, RESP.new()), rest)
  end

  defp feed_all({:ok, value, rest, _}, fragments),
    do: {value, IO.iodata_to_binary([rest | fragments])}

  defp feed_all({:incomplete, state}, [next | others]),
    do: feed_all(RESP.decode(next, state), others)

  # Bytes examined up to the last fragment before the frame completes,
  # feeding one byte at a time.
  defp examined_while_feeding(frame) do
    [first | rest] = chunks(frame, 1)
    examined_loop(RESP.decode(first, RESP.new()), rest, 0)
  end

  defp examined_loop({:incomplete, state}, [next | others], _last),
    do: examined_loop(RESP.decode(next, state), others, RESP.examined_bytes(state))

  defp examined_loop({:ok, _, "", _}, [], last), do: last

  defp chunks(bytes, size) when byte_size(bytes) > size do
    <<chunk::binary-size(^size), rest::binary>> = bytes
    [chunk | chunks(rest, size)]
  end

  defp chunks(bytes, _size), do: [bytes]
end
