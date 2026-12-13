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
    {"/sessions", :sessions, "pick a saved session of this project to resume"},
    {"/resume", :resume, "pick a session to resume"},
    {"/fork", :fork, "fork from an earlier message"},
    {"/models", :models, "switch the model (or /models refresh)"},
    {"/usage", :usage, "show token and cost history"},
    {"/settings", :settings, "view or change settings (or /settings <key> <value>)"},
    {"/thinking", :thinking, "show or hide reasoning (Ctrl-T)"},
    {"/agents", :agents, "view or stop the team's agents (Ctrl-O)"},
    {"/agents-view", :agents_view, "watch and prompt every running agent side by side"},
    {"/jobs", :jobs, "view the output of background jobs or kill them"},
    {"/panels", :panels, "view, activate or deactivate panels"},
    {"/diff", :diff, "show or hide the diff panel"},
    {"/login", :login, "sign in to a provider (or /login <ChatGPT redirect url>)"},
    {"/logout", :logout, "sign out of a provider"},
    {"/quit", :quit, "exit"},
    {"/help", :help, "list commands"}
  ]

  @type local ::
          :new
          | :sessions
          | :resume
          | :fork
          | :models
          | :refresh_models
          | :usage
          | {:settings, String.t()}
          | :thinking
          | :agents
          | :agents_view
          | :jobs
          | :panels
          | :diff
          | {:login, String.t()}
          | :logout
          | :quit
          | :help

  @doc """
  Input starting with `/` is a command named by its first word; anything else
  is text. A first word with another `/` in it, such as a pasted absolute
  path, is text too, since command names never contain a slash. For runtime commands `name` is the word without its slash and `args`
  the trimmed remainder of the line. `/login` and `/settings` keep their
  trimmed remainder too, as `{:login, args}` and `{:settings, args}`, so a
  pasted redirect URL or a setting's new value reaches the Model.
  `/models refresh` is `:refresh_models`.
  """
  @spec parse(String.t()) :: {:command, local()} | {:runtime, String.t(), String.t()} | :text
  def parse(input) do
    case input |> String.trim() |> String.split(~r/\s+/, parts: 2) do
      ["/" <> name = word | rest] ->
        if String.contains?(name, "/"), do: :text, else: command(word, name, rest)

      _ ->
        :text
    end
  end

  defp command(word, name, rest) do
    args = rest |> List.first("") |> String.trim()

    case List.keyfind(@commands, word, 0) do
      {_word, command, _description} when command in [:login, :settings] ->
        {:command, {command, args}}

      {_word, :models, _description} when args == "refresh" ->
        {:command, :refresh_models}

      {_word, command, _description} ->
        {:command, command}

      nil ->
        {:runtime, name, args}
    end
  end

  @doc "Client-local commands as `{word, description}` pairs, in display order."
  @spec list() :: [{String.t(), String.t()}]
  def list, do: for({word, _command, description} <- @commands, do: {word, description})
end
