defmodule Skeg.CommandTest do
  use ExUnit.Case, async: true

  alias Skeg.Command

  @max_u64 18_446_744_073_709_551_615

  describe "id/1" do
    test "integers from 0 to 2^64-1 become decimal text" do
      assert Command.id(0) == "0"
      assert Command.id(42) == "42"
      assert Command.id(@max_u64) == "18446744073709551615"
    end

    test "values outside u64 or not integers are refused" do
      for bad <- [-1, @max_u64 + 1, 1.0, 18_446_744_073_709_551_615.0, "1", nil, :one] do
        assert_raise ArgumentError, fn -> Command.id(bad) end
      end
    end
  end

  describe "vector/1" do
    test "components are packed as little-endian f32" do
      assert Command.vector([1.0, -0.0, 1.5]) ==
               <<0, 0, 0x80, 0x3F, 0, 0, 0, 0x80, 0, 0, 0xC0, 0x3F>>
    end

    test "integers are accepted as components" do
      assert Command.vector([1, -2]) == <<1.0::float-little-32, -2.0::float-little-32>>
    end

    test "components that overflow f32 are refused, not sent as infinity" do
      for bad <- [3.5e38, -3.5e38, 1.0e300] do
        assert_raise ArgumentError, fn -> Command.vector([0.0, bad]) end
      end
    end

    test "the largest finite f32 is accepted" do
      assert Command.vector([3.4028234663852886e38]) == <<0xFF, 0xFF, 0x7F, 0x7F>>
    end

    test "non-numeric components are refused" do
      for bad <- [[1.0, "2"], [nil], [:nan], [1.0 | 2.0]] do
        assert_raise ArgumentError, fn -> Command.vector(bad) end
      end
    end

    test "a packed binary is passed through when it holds finite f32 values" do
      packed = <<1.0::float-little-32, -0.0::float-little-32>>
      assert Command.vector(packed) == packed
    end

    test "a packed binary whose size is not a multiple of four is refused" do
      for size <- [1, 2, 3, 5, 7] do
        assert_raise ArgumentError, fn -> Command.vector(:binary.copy(<<0>>, size)) end
      end
    end

    test "a packed binary holding infinity or NaN is refused" do
      for bits <- [
            <<0, 0, 0x80, 0x7F>>,
            <<0, 0, 0x80, 0xFF>>,
            <<0, 0, 0xC0, 0x7F>>,
            <<1, 0, 0x80, 0x7F>>
          ] do
        assert_raise ArgumentError, fn -> Command.vector(<<0, 0, 0, 0>> <> bits) end
      end
    end
  end
end
