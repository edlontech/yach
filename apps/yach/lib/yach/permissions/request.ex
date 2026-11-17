defmodule Yach.Permissions.Request do
  @moduledoc "Converts effective tool calls to string-only Cedar requests and resolves write targets."
  alias ExCedar.EntityUid
  alias Yach.MCP.Catalog
  @compound ~r/[;&|`<>\n]|\$\(/

  @doc "Builds a schema-compatible request from effective tool arguments and optional agent context."
  @spec build(String.t(), map(), map()) :: ExCedar.Request.t()
  def build(tool, arguments, %{cwd: cwd, session_id: session_id} = tool_context) do
    context = %{"project" => cwd, "arguments" => JSON.encode!(arguments)}
    context = Map.merge(context, classification(cwd, tool))
    context = Map.merge(context, attributes(tool, arguments, cwd))
    context = Map.merge(context, agent_attributes(tool_context))

    struct!(ExCedar.Request,
      principal: EntityUid.new("Yach::Session", session_id),
      action: EntityUid.new("Yach::Action", "call"),
      resource: EntityUid.new("Yach::Tool", tool),
      context: context
    )
  end

  @doc "True when a write targets one of Yach's control files."
  @spec protected?(ExCedar.Request.t()) :: boolean()
  def protected?(request), do: request.context["protected"] == true

  @doc "Conservatively detects command chaining, substitution and redirection."
  @spec compound?(String.t()) :: boolean()
  def compound?(command), do: Regex.match?(@compound, command)

  defp agent_attributes(context) do
    for key <- [:agent, :handle, :parent_agent, :isolated],
        value <- [Map.get(context, key)],
        not is_nil(value),
        key != :isolated or is_boolean(value),
        into: %{},
        do: {Atom.to_string(key), value}
  end

  defp classification(cwd, tool) do
    case Catalog.policy(cwd, tool) do
      :not_mcp ->
        %{
          "kind" =>
            if(match?({:ok, _}, Yach.Tool.Registry.lookup(tool)), do: "builtin", else: "plugin")
        }

      policy when policy in [:pass, :confirm] ->
        %{"kind" => "mcp", "mcp_pass" => policy == :pass}
    end
  end

  defp attributes("bash", %{"command" => command}, _) when is_binary(command),
    do: %{"command" => command, "compound" => compound?(command)}

  defp attributes(tool, %{"path" => path}, cwd)
       when tool in ["edit", "write"] and is_binary(path) do
    case Yach.Path.resolve(path, cwd) do
      {:ok, resolved} ->
        %{
          "path" => resolved,
          "inside_project" => Yach.Path.within?(resolved, resolved_root(cwd)),
          "protected" => protected_path?(resolved, cwd)
        }

      {:error, reason} ->
        %{"path_error" => inspect(reason)}
    end
  end

  defp attributes(_, _, _), do: %{}

  defp resolved_root(root) do
    case Yach.Path.resolve(root, root) do
      {:ok, resolved} -> resolved
      {:error, _} -> root
    end
  end

  defp protected_path?(resolved, cwd) do
    home = Application.get_env(:yach, :plugins_home) || System.user_home!()

    global =
      for name <- ["permissions.cedar", "plugins.exs", "mcp.exs", "auto_review.md", "AGENTS.md"],
          do: Path.join([home, ".yach", name])

    project =
      for name <- ["permissions.cedar", "plugins.exs", "mcp.exs", "auto_review.md", "AGENTS.md"],
          do: Path.join([cwd, ".yach", name])

    paths =
      global ++ project ++ [Path.join(home, ".config/mcp/mcp.json"), Path.join(cwd, ".mcp.json")]

    notes =
      case Yach.Path.resolve(Yach.Permissions.Notes.dir(), cwd) do
        {:ok, dir} -> Yach.Path.within?(String.downcase(resolved), String.downcase(dir))
        {:error, _} -> false
      end

    notes or
      Enum.any?(paths, fn path ->
        case Yach.Path.resolve(path, cwd) do
          {:ok, target} -> String.downcase(target) == String.downcase(resolved)
          {:error, _} -> false
        end
      end)
  end
end
