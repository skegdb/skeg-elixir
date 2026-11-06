defmodule Skeg.KV do
  @moduledoc """
  Key-value commands. Keys and values are binaries, sent and returned as is.

  Every function takes `:timeout` in ms as an option. Errors are
  `%Skeg.Error{}`; see it for what each kind proves about the request.
  """

  alias Skeg.Reply

  @type conn :: Skeg.conn()
  @type error :: {:error, Skeg.Error.t()}

  @doc "The value under `key`, or `nil` when there is none. An empty value is `\"\"`."
  @spec get(conn(), binary(), keyword()) :: {:ok, binary() | nil} | error()
  def get(conn, key, opts \\ []) do
    Skeg.command(conn, ["GET", key], opts)
    |> Reply.decode(fn value -> if is_binary(value) or is_nil(value), do: {:ok, value} end)
  end

  @doc "Stores `value` under `key`, replacing any previous value."
  @spec set(conn(), binary(), binary(), keyword()) :: :ok | error()
  def set(conn, key, value, opts \\ []) do
    Skeg.command(conn, ["SET", key, value], opts) |> Reply.ok()
  end

  @doc "Deletes `keys` and returns how many existed."
  @spec delete(conn(), [binary(), ...], keyword()) :: {:ok, non_neg_integer()} | error()
  def delete(conn, keys, opts \\ []) do
    non_empty!(keys, "DEL")
    Skeg.command(conn, ["DEL" | keys], opts) |> Reply.integer()
  end

  @doc "The values of `keys` in the same order, `nil` where a key is missing."
  @spec mget(conn(), [binary(), ...], keyword()) :: {:ok, [binary() | nil]} | error()
  def mget(conn, keys, opts \\ []) do
    non_empty!(keys, "MGET")

    Skeg.command(conn, ["MGET" | keys], opts)
    |> Reply.decode(fn
      values when is_list(values) and length(values) == length(keys) ->
        if Enum.all?(values, &(is_binary(&1) or is_nil(&1))), do: {:ok, values}

      _ ->
        :error
    end)
  end

  @doc "Adds one to the integer under `key` and returns the new value."
  @spec incr(conn(), binary(), keyword()) :: {:ok, integer()} | error()
  def incr(conn, key, opts \\ []) do
    Skeg.command(conn, ["INCR", key], opts) |> Reply.integer()
  end

  @doc "Adds `delta` to the integer under `key` and returns the new value."
  @spec incr_by(conn(), binary(), integer(), keyword()) :: {:ok, integer()} | error()
  def incr_by(conn, key, delta, opts \\ []) when is_integer(delta) do
    Skeg.command(conn, ["INCRBY", key, Integer.to_string(delta)], opts) |> Reply.integer()
  end

  defp non_empty!([_ | _], _command), do: :ok
  defp non_empty!(_, command), do: raise(ArgumentError, "#{command} needs a list of keys")
end
