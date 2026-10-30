defmodule Yach.MCP.Proxy do
  @moduledoc """
  Resolves a model tool call to the entry that will run it.

  An `mcp` call with a `"call"` key becomes the inner tool call
  (`<server>__<tool>` with `"args"` as its arguments) and its catalog entry,
  so hooks, the safety prompt and the transcript see the real tool. Every
  other call, including the proxy's own `search`, `describe` and `servers`
  actions, resolves to its entry in the snapshot unchanged.
  """

  alias Yach.Error.Tool.Failed
  alias Yach.Error.Tool.UnknownTool
  alias Yach.MCP.Catalog

  @type call :: %{id: String.t(), name: String.t(), arguments: map()}

  @doc """
  Resolves `call` to the entry that runs it.

  Returns `{:ok, call, entry}` with the call rewritten to the inner tool when
  it goes through the `mcp` proxy, or an `UnknownTool`/`Failed` error.
  """
  @spec resolve(call(), Yach.Plugins.snapshot()) ::
          {:ok, call(), Yach.Tool.Entry.t()} | {:error, UnknownTool.t() | Failed.t()}
  def resolve(%{name: "mcp", arguments: %{"call" => name} = arguments} = call, snapshot) do
    case Map.get(arguments, "args") || %{} do
      args when is_map(args) and is_binary(name) ->
        case Catalog.entry(snapshot.scope_keys, name) do
          {:ok, entry} -> {:ok, %{call | name: name, arguments: args}, entry}
          :error -> {:error, %UnknownTool{name: name}}
        end

      _invalid ->
        {:error, %Failed{name: "mcp", reason: "call must be a tool name and args an object"}}
    end
  end

  def resolve(call, snapshot) do
    case Enum.find(snapshot.tools, &(&1.spec.name == call.name)) do
      nil -> {:error, %UnknownTool{name: call.name}}
      entry -> {:ok, call, entry}
    end
  end
end
