defmodule Skeg.Error do
  @moduledoc """
  An error from the server or from the client.

  `kind` says where it came from:

    * `:server` - the server replied with an error. `code` is the first word
      of the reply (`"ERR"`, `"NOAUTH"`, `"BACKPRESSURE"`...) and `message`
      the rest. Inside a batch reply an error is one element among results.
  """

  @type kind :: :server

  @type t :: %__MODULE__{kind: kind(), code: String.t(), message: String.t()}

  defexception [:kind, :code, message: ""]

  @impl true
  def message(%__MODULE__{code: code, message: ""}), do: code
  def message(%__MODULE__{code: code, message: message}), do: code <> " " <> message

  @doc false
  @spec server(String.t()) :: t()
  def server(text) do
    case String.split(text, " ", parts: 2) do
      [code, message] -> %__MODULE__{kind: :server, code: code, message: message}
      [code] -> %__MODULE__{kind: :server, code: code, message: ""}
    end
  end
end
