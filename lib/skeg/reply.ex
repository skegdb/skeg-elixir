defmodule Skeg.Reply do
  @moduledoc false
  # Turns replies into typed results. A reply of the wrong shape becomes an
  # `:unexpected_reply` error holding the whole reply, so the caller sees
  # what the server sent.

  alias Skeg.Error

  @max_u64 18_446_744_073_709_551_615

  def unexpected(value), do: {:error, %Error{kind: :unexpected_reply, reason: value}}

  @doc "Expects OK."
  def ok({:ok, "OK"}), do: :ok
  def ok({:ok, other}), do: unexpected(other)
  def ok(error), do: error

  def integer({:ok, n}) when is_integer(n), do: {:ok, n}
  def integer({:ok, other}), do: unexpected(other)
  def integer(error), do: error

  @doc "Runs `decode` on the value; any result but `{:ok, _}` is unexpected."
  def decode({:ok, value}, decode) do
    case decode.(value) do
      {:ok, result} -> {:ok, result}
      _ -> unexpected(value)
    end
  end

  def decode(error, _decode), do: error

  # ── Field access on a map reply ──────────────────────────────────────

  def fields({:map, pairs}), do: {:ok, Map.new(pairs)}
  def fields(_), do: :error

  def int(fields, key), do: fetch(fields, key, &is_integer/1)
  def text(fields, key), do: fetch(fields, key, &is_binary/1)
  def bool(fields, key), do: fetch(fields, key, &is_boolean/1)
  def optional_int(fields, key), do: fetch(fields, key, &(is_nil(&1) or is_integer(&1)))
  def optional_text(fields, key), do: fetch(fields, key, &(is_nil(&1) or is_binary(&1)))

  def texts(fields, key) do
    case Map.fetch(fields, key) do
      {:ok, {:set, items}} -> all_text(items)
      {:ok, items} when is_list(items) -> all_text(items)
      _ -> :error
    end
  end

  defp all_text(items), do: if(Enum.all?(items, &is_binary/1), do: {:ok, items}, else: :error)

  defp fetch(fields, key, valid?) do
    with {:ok, value} <- Map.fetch(fields, key),
         true <- valid?.(value),
         do: {:ok, value},
         else: (_ -> :error)
  end

  @doc "An unsigned 64-bit integer written in canonical decimal."
  def u64(text) when is_binary(text) do
    case Integer.parse(text) do
      {n, ""} when n >= 0 and n <= @max_u64 ->
        if Integer.to_string(n) == text, do: {:ok, n}, else: :error

      _ ->
        :error
    end
  end

  def u64(_), do: :error
end
