defmodule YachTui.Measure do
  @moduledoc """
  Measures how many rows a widget occupies at a given width.

  Draws the widget into a headless test terminal and counts rows up to the
  last non-blank one, so wrapping and markdown layout match real rendering.
  When the content fills the buffer, the buffer doubles and the draw repeats.
  """
  require Logger

  alias ExRatatui.Layout.Rect

  @doc """
  How many rows `widget` occupies when drawn at `width`.

  `rows` is the starting buffer height; the buffer doubles and the draw
  repeats until the content fits.
  """
  @spec height(ExRatatui.widget(), pos_integer(), pos_integer()) :: pos_integer()
  def height(widget, width, rows \\ 64) do
    with terminal when is_reference(terminal) <- ExRatatui.init_test_terminal(width, rows),
         :ok <-
           ExRatatui.draw(terminal, [{widget, %Rect{x: 0, y: 0, width: width, height: rows}}]),
         content when is_binary(content) <- ExRatatui.get_buffer_content(terminal) do
      used =
        content
        |> String.split("\n")
        |> Enum.reverse()
        |> Enum.drop_while(&(String.trim(&1) == ""))
        |> length()

      if used >= rows, do: height(widget, width, rows * 2), else: max(used, 1)
    else
      {:error, reason} ->
        Logger.warning("measure failed: #{inspect(reason)}")
        widget |> text_of() |> String.split("\n") |> length() |> max(1)
    end
  end

  defp text_of(%{text: text}) when is_binary(text), do: text
  defp text_of(%{content: content}) when is_binary(content), do: content
  defp text_of(_widget), do: ""
end
