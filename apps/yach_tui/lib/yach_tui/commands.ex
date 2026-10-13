defmodule YachTui.Commands do
  @moduledoc """
  Parses prompt input into client-local slash commands, runtime commands or
  plain text.

  The TUI owns only the commands that change its own state or lifecycle. Any
  other slash word is forwarded to the runtime as `{:runtime, name, args}`, and
  the runtime decides whether it exists.
  """

  @commands [
    {"/new", :new, "start a fresh session"},
    {"/resume", :resume, "pick a session to resume"},
    {"/fork", :fork, "fork from an earlier message"},
    {"/models", :models, "switch the model"},
    {"/skills", :skills, "pick a skill for the next prompt"},
    {"/thinking", :thinking, "show or hide reasoning (Ctrl-T)"},
    {"/quit", :quit, "exit"},
    {"/help", :help, "list commands"}
  ]

  @type local :: :new | :resume | :fork | :models | :skills | :thinking | :quit | :help

  @doc """
  Input starting with `/` is a command named by its first word; anything else
  is text. For runtime commands `name` is the word without its slash and `args`
  the trimmed remainder of the line.
  """
  @spec parse(String.t()) :: {:command, local()} | {:runtime, String.t(), String.t()} | :text
  def parse(input) do
    case input |> String.trim() |> String.split(~r/\s+/, parts: 2) do
      ["/" <> name = word | rest] ->
        case List.keyfind(@commands, word, 0) do
          {_word, command, _description} -> {:command, command}
          nil -> {:runtime, name, rest |> List.first("") |> String.trim()}
        end

      _ ->
        :text
    end
  end

  @doc "Client-local commands as `{word, description}` pairs, in display order."
  @spec list() :: [{String.t(), String.t()}]
  def list, do: for({word, _command, description} <- @commands, do: {word, description})
end
