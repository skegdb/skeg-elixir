defmodule Skeg.Command do
  @moduledoc """
  Builds the binary arguments of skeg commands.

  Invalid input raises `ArgumentError`: a value that cannot be sent exactly
  is a bug in the caller, not a condition to retry.
  """

  @max_u64 18_446_744_073_709_551_615

  @doc """
  A vector ID, from 0 to 2^64-1, as the decimal text the server expects.
  Floats are refused: above 2^53 they no longer hold every integer.
  """
  @spec id(non_neg_integer()) :: binary()
  def id(n) when is_integer(n) and n >= 0 and n <= @max_u64, do: Integer.to_string(n)
  def id(_), do: raise(ArgumentError, "a vector ID must be an integer from 0 to 2^64-1")

  @doc """
  A vector as little-endian f32 bytes.

  Takes a list of numbers, or a binary already packed that way. Every
  component must be finite in f32: a number too large for f32 is refused
  rather than sent as infinity.
  """
  @spec vector([number()] | binary()) :: binary()
  def vector(packed) when is_binary(packed) do
    if rem(byte_size(packed), 4) != 0,
      do: raise(ArgumentError, "a packed vector must be a whole number of f32 values")

    check_finite(packed)
    packed
  end

  def vector(components) when is_list(components), do: pack(components, [])

  def vector(_), do: raise(ArgumentError, "a vector must be a list of numbers or a binary")

  defp pack([], acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp pack([x | rest], acc) when is_number(x) do
    bytes = <<x::float-little-32>>
    # Encoding rounds values beyond the f32 range to infinity.
    check_finite(bytes)
    pack(rest, [bytes | acc])
  end

  defp pack(_, _), do: raise(ArgumentError, "vector components must be numbers")

  # Infinity and NaN do not match a float segment on the BEAM.
  defp check_finite(<<_::float-little-32, rest::binary>>), do: check_finite(rest)
  defp check_finite(<<>>), do: :ok
  defp check_finite(_), do: raise(ArgumentError, "vector components must be finite f32 values")
end
