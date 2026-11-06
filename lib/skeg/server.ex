defmodule Skeg.Server do
  @moduledoc """
  What the connected server is and can do. Every function takes `:timeout`
  in ms as an option.
  """

  alias Skeg.{Reply, Vector}

  defmodule Capabilities do
    @moduledoc """
    What the server advertises. Limits can change between releases: read
    them from the server rather than hard-coding them.

      * `kinds` - index kinds the server accepts, in its order; a kind this
        client does not know stays a string
      * `default_kind` - the kind of a create that names none
      * `features` - optional features of this build, such as `"vsearch.filter"`
      * `limits` - `max_dim` (widest vector), `max_k` (a larger `k` is
        reduced to it), `max_l` (a larger search list is refused by create,
        reduced by search)
      * `read_only` - the server refuses every write
      * `raw` - the reply as received, fields this client does not read included
    """
    defstruct [
      :version,
      :kinds,
      :default_kind,
      :features,
      :limits,
      :read_only,
      :auth_supported,
      :auth_required,
      :raw
    ]

    @type t :: %__MODULE__{
            version: String.t(),
            kinds: [Vector.kind() | String.t()],
            default_kind: Vector.kind() | String.t(),
            features: [String.t()],
            limits: %{max_dim: pos_integer(), max_k: pos_integer(), max_l: pos_integer()},
            read_only: boolean(),
            auth_supported: boolean(),
            auth_required: boolean(),
            raw: Skeg.RESP.value()
          }
  end

  @doc "Checks that the server answers."
  @spec ping(Skeg.conn(), keyword()) :: :ok | {:error, Skeg.Error.t()}
  def ping(conn, opts \\ []) do
    case Skeg.command(conn, ["PING"], opts) do
      {:ok, "PONG"} -> :ok
      {:ok, other} -> Reply.unexpected(other)
      error -> error
    end
  end

  @spec capabilities(Skeg.conn(), keyword()) :: {:ok, Capabilities.t()} | {:error, Skeg.Error.t()}
  def capabilities(conn, opts \\ []) do
    Skeg.command(conn, ["SKEG.CAPABILITIES"], opts)
    |> Reply.decode(fn value ->
      with {:ok, f} <- Reply.fields(value),
           {:ok, version} <- Reply.text(f, "version"),
           {:ok, kinds} <- Reply.texts(f, "kinds"),
           {:ok, default_kind} <- Reply.text(f, "create_default_kind"),
           {:ok, features} <- Reply.texts(f, "features"),
           {:ok, limits} <- Map.fetch(f, "limits"),
           {:ok, limits} <- Reply.fields(limits),
           {:ok, max_dim} <- Reply.int(limits, "max_dim"),
           {:ok, max_k} <- Reply.int(limits, "max_k"),
           {:ok, max_l} <- Reply.int(limits, "max_l"),
           {:ok, access_mode} <- Reply.text(f, "access_mode"),
           {:ok, auth} <- Map.fetch(f, "auth"),
           {:ok, auth} <- Reply.fields(auth),
           {:ok, auth_supported} <- Reply.bool(auth, "supported"),
           {:ok, auth_required} <- Reply.bool(auth, "required") do
        {:ok,
         %Capabilities{
           version: version,
           kinds: Enum.map(kinds, &Vector.kind_from_wire/1),
           default_kind: Vector.kind_from_wire(default_kind),
           features: features,
           limits: %{max_dim: max_dim, max_k: max_k, max_l: max_l},
           read_only: access_mode == "read-only",
           auth_supported: auth_supported,
           auth_required: auth_required,
           raw: value
         }}
      end
    end)
  end

  @doc "Whether `capabilities` lists `feature`."
  @spec has_feature?(Capabilities.t(), String.t()) :: boolean()
  def has_feature?(%Capabilities{features: features}, feature), do: feature in features

  @doc "The tenant this connection acts as, and its access mode."
  @spec whoami(Skeg.conn(), keyword()) ::
          {:ok, %{tenant: String.t(), mode: String.t()}} | {:error, Skeg.Error.t()}
  def whoami(conn, opts \\ []) do
    Skeg.command(conn, ["SKEG.WHOAMI"], opts)
    |> Reply.decode(fn
      text when is_binary(text) ->
        case String.split(text, " ") do
          ["tenant=" <> tenant, "mode=" <> mode] -> {:ok, %{tenant: tenant, mode: mode}}
          _ -> :error
        end

      _ ->
        :error
    end)
  end
end
