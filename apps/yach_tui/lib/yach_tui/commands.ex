defmodule YachTui.Commands do
  @moduledoc "Parses prompt input into slash commands or plain text."

  @commands %{
    "/new" => :new,
    "/resume" => :resume,
    "/fork" => :fork,
    "/models" => :models,
    "/quit" => :quit
  }

  @doc "Input starting with `/` is a command named by its first word; anything else is text."
  @spec parse(String.t()) ::
          {:command, :new | :resume | :fork | :models | :quit} | {:unknown, String.t()} | :text
  def parse(input) do
    case input |> String.trim() |> String.split(~r/\s+/, parts: 2) do
      ["/" <> _ = word | _] ->
        case Map.fetch(@commands, word) do
          {:ok, command} -> {:command, command}
          :error -> {:unknown, word}
        end

      _ ->
        :text
    end
  end
end
