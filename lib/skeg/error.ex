defmodule Skeg.Error do
  @moduledoc """
  An error from the server or from the client.

  What an error proves about the request decides what the caller may do
  next. `kind` says it:

    * `:connect_failed`, `:invalid_argument`, `:not_sent` - no byte of the
      request reached the server, so nothing was applied.
      `nothing_applied?/1` is true only for these.
    * `:server` - the server answered with an error. It may have applied
      part of the request before failing. `code` is the first word of the
      reply (`"ERR"`, `"WRONGPASS"`, `"BACKPRESSURE"`...), `message` the rest.
      Inside a batch reply an error is one element among the results.
    * `:outcome_unknown` - no complete answer arrived. The request may have
      been applied in full, in part, or not at all. The connection is closed.
    * `:unexpected_reply` - the server answered with a reply of a shape the
      call does not expect; `reason` holds it.

  Send a write again only when `nothing_applied?/1` is true, or after reading
  back what the server holds. Commands are never retried automatically.

  `reason` details the client-side kinds:

    * `:not_sent` - `:closed`, `:deadline_exceeded` (the deadline passed
      while the request waited behind others), `:unsolicited_data` (the
      server sent bytes nobody asked for, so the connection was closed), or
      `{:reconnect, error}`
    * `:outcome_unknown` - `:timeout`, `:peer_closed`, `{:transport, posix}`,
      `{:protocol, decode_reason}`, `:trailing_data` (more replies than
      requests), `:reply_too_large`, or `{:owner_exit, reason}`
    * `:connect_failed` - the `:gen_tcp` reason
    * `:invalid_argument` - a description of the limit exceeded
  """

  @type kind ::
          :server
          | :connect_failed
          | :invalid_argument
          | :not_sent
          | :outcome_unknown
          | :unexpected_reply

  @type t :: %__MODULE__{
          kind: kind(),
          code: String.t() | nil,
          message: String.t(),
          reason: term()
        }

  defexception [:kind, :code, :reason, message: ""]

  @impl true
  def message(%__MODULE__{kind: :server, code: code, message: ""}), do: code

  def message(%__MODULE__{kind: :server, code: code, message: message}),
    do: code <> " " <> message

  def message(%__MODULE__{kind: :unexpected_reply}), do: "unexpected reply"
  def message(%__MODULE__{kind: kind, reason: reason}), do: "#{kind}: #{inspect(reason)}"

  @doc """
  Whether the error proves that the server applied nothing: the connection
  was never opened, or the request was refused or dropped before sending.
  """
  @spec nothing_applied?(t()) :: boolean()
  def nothing_applied?(%__MODULE__{kind: kind}),
    do: kind in [:connect_failed, :invalid_argument, :not_sent]

  @doc """
  Whether the server described its refusal as temporary (`BACKPRESSURE`, or
  `RATELIMITED` from a tenant backend), so the same request may succeed
  later. This says nothing about effects already applied: combine it with
  `nothing_applied?/1`, or with a request that is safe to repeat.
  """
  @spec temporary?(t()) :: boolean()
  def temporary?(%__MODULE__{kind: :server, code: code}),
    do: code in ["BACKPRESSURE", "RATELIMITED"]

  def temporary?(%__MODULE__{}), do: false

  @doc false
  @spec server(String.t()) :: t()
  def server(text) do
    case String.split(text, " ", parts: 2) do
      [code, message] -> %__MODULE__{kind: :server, code: code, message: message}
      [code] -> %__MODULE__{kind: :server, code: code, message: ""}
    end
  end
end
