defmodule Yach.Tool do
  @moduledoc """
  A tool callable by the session runtime.

  `spec/0` returns a plain map with the provider-facing fields: `name`,
  `description`, JSON Schema `parameters` and an optional `strict` flag. A
  `%Sycophant.Tool{}` from a host built-in is such a map; a plugin returns an
  ordinary map and never depends on the host's LLM library. The runtime
  converts specs for its provider.

  `call/2` receives the arguments as the model sent them, decoded from JSON
  with string keys. Yach checks only hook-rewritten arguments against
  `parameters`, not the model's own, so match defensively.

  A host built-in may return `{:ok, text, images}` to also show the model
  pictures. Tool results are text only, so the pictures follow the turn's
  tool results in a message of their own. A picture that is not PNG, JPEG,
  GIF or WebP, or is over 5 MB, is dropped. A plugin tool returns text only.

  The `context` passed to `call/2` may carry `deadline_ms`, the
  `System.monotonic_time(:millisecond)` by which the call must return; a tool
  that sets its own timeouts keeps them inside it.
  """

  @type specification :: %{
          required(:name) => String.t(),
          required(:description) => String.t(),
          required(:parameters) => map(),
          optional(:strict) => boolean()
        }

  @type context :: %{
          required(:session_id) => String.t(),
          required(:cwd) => Path.t(),
          required(:tool_call_id) => String.t(),
          required(:server) => pid(),
          optional(:source) => String.t(),
          optional(:deadline_ms) => integer(),
          optional(atom()) => any()
        }

  @typedoc "A picture for the model: base64 `data` and its media type, such as `image/png`."
  @type image :: %{
          required(:media_type) => String.t(),
          required(:data) => String.t(),
          optional(atom()) => any()
        }

  @callback spec() :: map()
  @callback call(arguments :: map(), context()) ::
              {:ok, String.t()}
              | {:ok, String.t(), [image()]}
              | {:error, String.t() | Exception.t()}

  @doc """
  Extracts the fixed spec fields from `map`, accepting atom or string keys.

  Unknown fields are dropped. A callable `function` field is refused, since a
  tool runs only through its entry's dispatch.
  """
  @spec normalize_spec(map()) :: {:ok, specification()} | {:error, String.t()}
  def normalize_spec(map) when is_map(map) do
    name = field(map, :name)
    description = field(map, :description)
    parameters = field(map, :parameters)
    strict = field(map, :strict)

    cond do
      is_function(field(map, :function)) ->
        {:error, "spec has a callable function field"}

      not (is_binary(name) and name != "") ->
        {:error, "spec needs a non-empty name"}

      not (is_binary(description) and description != "") ->
        {:error, "spec needs a description"}

      not is_map(parameters) ->
        {:error, "spec needs a parameters map"}

      is_boolean(strict) ->
        {:ok, %{name: name, description: description, parameters: parameters, strict: strict}}

      true ->
        {:ok, %{name: name, description: description, parameters: parameters}}
    end
  end

  def normalize_spec(_other), do: {:error, "spec must be a map"}

  @doc "Same as `normalize_spec/1` but raises `ArgumentError` on an invalid spec."
  @spec normalize_spec!(map()) :: specification()
  def normalize_spec!(map) do
    case normalize_spec(map) do
      {:ok, spec} -> spec
      {:error, message} -> raise ArgumentError, message
    end
  end

  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
end
