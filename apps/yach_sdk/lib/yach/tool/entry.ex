defmodule Yach.Tool.Entry do
  @moduledoc """
  A registered tool as plain data: the provider-facing `spec` and the MFA the
  runtime applies to `[arguments, context]` to run it.

  The runtime never references the module behind a tool; `dispatch` is the only
  link, which is why it is an MFA and not a closure. The same shape describes an
  in-process built-in, a sandboxed snippet, an MCP client call, or a remote call
  into a plugin node.
  """

  @type t :: %__MODULE__{
          spec: Yach.Tool.specification(),
          dispatch: {module(), atom(), [term()]}
        }

  @enforce_keys [:spec, :dispatch]
  defstruct [:spec, :dispatch]

  @doc "Builds the entry for a module implementing `Yach.Tool`."
  @spec from_module(module()) :: t()
  def from_module(module) do
    %__MODULE__{spec: Yach.Tool.normalize_spec!(module.spec()), dispatch: {module, :call, []}}
  end

  @doc "Runs the tool by applying its dispatch MFA to the arguments and context."
  @spec call(t(), map(), map()) ::
          {:ok, String.t()} | {:ok, String.t(), [Yach.Tool.image()]} | {:error, term()}
  def call(%__MODULE__{dispatch: {module, function, args}}, arguments, context) do
    apply(module, function, args ++ [arguments, context])
  end
end
