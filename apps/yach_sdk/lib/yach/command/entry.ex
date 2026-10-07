defmodule Yach.Command.Entry do
  @moduledoc """
  A registered command as plain data: its name, a description for listings, and
  the MFA the runtime applies to `[args, context]` to run it.

  The runtime never references the module behind a command; `dispatch` is the
  only link, which is why it is an MFA and not a closure. The same shape
  describes an in-process built-in or a remote call into a plugin node.
  """

  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t(),
          dispatch: {module(), atom(), [term()]}
        }

  @enforce_keys [:name, :description, :dispatch]
  defstruct [:name, :description, :dispatch]

  @doc "Builds the entry for a module implementing `Yach.Command`."
  @spec from_module(module()) :: t()
  def from_module(module) do
    %__MODULE__{
      name: module.name(),
      description: module.description(),
      dispatch: {module, :call, []}
    }
  end

  @doc "Runs the command by applying its dispatch MFA to the args and context."
  @spec call(t(), String.t(), Yach.Command.context()) :: term()
  def call(%__MODULE__{dispatch: {module, function, extra}}, args, context) do
    apply(module, function, extra ++ [args, context])
  end
end
