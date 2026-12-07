defmodule Yach.Permissions.Rule do
  @moduledoc "Generates project-scoped exact-match permits and appends validated rules to the user policy."
  alias Yach.Permissions.Policies

  @doc "Returns a narrow permit, or none when persistent approval is unsafe or unnecessary."
  @spec for_request(ExCedar.Request.t()) :: {:ok, String.t()} | :none
  def for_request(%{context: %{"protected" => true}}), do: :none
  def for_request(%{context: %{"path_error" => _}}), do: :none
  def for_request(%{context: %{"compound" => true}}), do: :none

  def for_request(%{
        resource: %{id: "bash"},
        context: %{"command" => command, "compound" => false, "project" => project}
      }) do
    permit(
      "bash",
      project,
      "context has command && context.command == #{lit(command)} && context has compound && !context.compound"
    )
  end

  def for_request(%{resource: %{id: tool}, context: %{"path" => path, "project" => project}})
      when tool in ["edit", "write"],
      do: permit(tool, project, "context has path && context.path == #{lit(path)}")

  def for_request(%{resource: %{id: tool}, context: %{"kind" => kind, "project" => project}})
      when kind in ["mcp", "a2a"],
      do: permit(tool, project, "true")

  def for_request(_), do: :none

  @doc "Validates before making one append-only write, creating the user directory if needed."
  @spec append(String.t(), keyword()) :: :ok | {:error, term()}
  def append(rule, opts \\ []) do
    home =
      Keyword.get(opts, :home, Application.get_env(:yach, :plugins_home) || System.user_home!())

    path = Path.join([home, ".yach", "permissions.cedar"])

    with :ok <- Policies.validate(Keyword.get(opts, :policies, Policies), rule),
         :ok <- File.mkdir_p(Path.dirname(path)),
         do:
           File.write(path, "\n// added by yach #{Date.utc_today()}\n" <> rule <> "\n", [:append])
  end

  defp permit(tool, project, condition) do
    {:ok,
     "permit (principal, action == Yach::Action::\"call\", resource == Yach::Tool::#{lit(tool)}) when { context.project == #{lit(project)} && #{condition} };"}
  end

  defp lit(text),
    do:
      "\"" <>
        (text
         |> String.replace("\\", "\\\\")
         |> String.replace("\"", "\\\"")
         |> String.replace("\n", "\\n")) <> "\""
end
