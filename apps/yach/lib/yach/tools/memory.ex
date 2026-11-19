defmodule Yach.Tools.Memory do
  @moduledoc """
  Saves, reads and deletes the project's memories through `Yach.Memory`.
  The tool only touches the project's memory folder; the index of saved
  memories reaches the model through the system prompt.
  """
  @behaviour Yach.Tool

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "memory",
      description:
        "Project memory kept across sessions: one small fact per memory. Save one, without " <>
          "being asked, when the user states a preference, a decision is made, or you learn " <>
          "a specific detail worth keeping (a command, a quirk, a convention); also when the " <>
          "user asks you to remember something. Skip what the code, git history or AGENTS.md " <>
          "already say. Saving an existing name replaces it. Actions: save (name, " <>
          "description, type, content), read (name), delete (name).",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "action" => %{"type" => "string", "enum" => ~w(save read delete)},
          "name" => %{
            "type" => "string",
            "description" => "Lowercase slug, e.g. commit-style"
          },
          "description" => %{
            "type" => "string",
            "description" => "One line shown in the memory index"
          },
          "type" => %{"type" => "string", "enum" => Yach.Memory.types()},
          "content" => %{"type" => "string", "description" => "Markdown body: the fact and why"}
        },
        "required" => ["action", "name"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(%{"action" => "save", "name" => name} = args, context) do
    with {:ok, path} <-
           Yach.Memory.save(
             context.cwd,
             name,
             to_string(args["description"]),
             to_string(args["type"]),
             to_string(args["content"])
           ),
         do: {:ok, "saved memory #{name} to #{path}"}
  end

  def call(%{"action" => "read", "name" => name}, context),
    do: Yach.Memory.read(context.cwd, name)

  def call(%{"action" => "delete", "name" => name}, context) do
    with :ok <- Yach.Memory.delete(context.cwd, name), do: {:ok, "deleted memory #{name}"}
  end

  def call(_arguments, _context), do: {:error, "expected action save, read or delete with a name"}
end
