defmodule YachTui.Vim do
  @moduledoc """
  The vim keymaps of `tui.vim_mode`, as pure lookups.

  `press/3` folds one key into the pending sequence (`"g"` waits for a second
  `g`, `"<c-w>"` for a pane key) and answers whether to wait for more keys,
  run a command, or leave the key to the regular bindings. Visual mode in the
  transcript has its own keymap, `:visual`. A key that breaks
  a pending sequence starts a new one on its own, so `g` then `j` still moves
  down.

  Keys are written as typed (`"G"`, `"$"`), with Ctrl as `"<c-x>"`. Every
  focus shares the `Ctrl-w` pane keys; `{:key, code}` commands replay a key the
  regular bindings already handle.

  `edit/3` runs the input's `{:edit, command}` commands through the textarea's
  own keys (Alt-f/Alt-b words, Shift-selection cut with Ctrl-x, Ctrl-u undo,
  Ctrl-r redo), so each command is one step in its undo history. Like vim, the
  normal-mode cursor stays on the line: `h` and `l` do not wrap.
  """

  alias ExRatatui.Event.Key

  @type command ::
          {:focus, :left | :down | :up | :right}
          | :cycle
          | {:dock, String.t()}
          | {:key, String.t()}
          | {:edit, edit()}
          | :top
          | :bottom
          | :yank
          | {:visual_mode, :visual | :visual_line}
          | {:visual, :left | :right | :up | :down | :home | :end | :top | :bottom}
          | :yank_visual

  @panes %{
    "<c-w>h" => {:focus, :left},
    "<c-w>j" => {:focus, :down},
    "<c-w>k" => {:focus, :up},
    "<c-w>l" => {:focus, :right},
    "<c-w>w" => :cycle,
    "<c-w><c-w>" => :cycle,
    "<c-w>H" => {:dock, "left"},
    "<c-w>J" => {:dock, "bottom"},
    "<c-w>K" => {:dock, "top"},
    "<c-w>L" => {:dock, "right"}
  }

  @scroll %{
    "j" => {:key, "down"},
    "k" => {:key, "up"},
    "<c-d>" => {:key, "page_down"},
    "<c-u>" => {:key, "page_up"},
    "gg" => :top,
    "G" => :bottom
  }

  @type edit ::
          :insert
          | :append
          | :append_end
          | :insert_first
          | :open_below
          | :open_above
          | :left
          | :right
          | :word
          | :back
          | :word_end
          | :home
          | :first
          | :end
          | :delete
          | :delete_line
          | :delete_end
          | :change_line
          | :change_end
          | :paste_after
          | :paste
          | :undo
          | :redo

  @input %{
    "i" => :insert,
    "a" => :append,
    "A" => :append_end,
    "I" => :insert_first,
    "o" => :open_below,
    "O" => :open_above,
    "h" => :left,
    "l" => :right,
    "w" => :word,
    "b" => :back,
    "e" => :word_end,
    "0" => :home,
    "^" => :first,
    "$" => :end,
    "x" => :delete,
    "dd" => :delete_line,
    "D" => :delete_end,
    "cc" => :change_line,
    "C" => :change_end,
    "p" => :paste_after,
    "P" => :paste,
    "u" => :undo,
    "<c-r>" => :redo
  }

  @keymaps %{
    input:
      @input
      |> Map.new(fn {sequence, edit} -> {sequence, {:edit, edit}} end)
      |> Map.merge(%{"j" => {:key, "down"}, "k" => {:key, "up"}}),
    transcript:
      Map.merge(@scroll, %{
        "yy" => :yank,
        "v" => {:visual_mode, :visual},
        "V" => {:visual_mode, :visual_line}
      }),
    visual: %{
      "h" => {:visual, :left},
      "j" => {:visual, :down},
      "k" => {:visual, :up},
      "l" => {:visual, :right},
      "0" => {:visual, :home},
      "$" => {:visual, :end},
      "gg" => {:visual, :top},
      "G" => {:visual, :bottom},
      "y" => :yank_visual,
      "v" => {:visual_mode, :visual},
      "V" => {:visual_mode, :visual_line}
    },
    diff: @scroll,
    queue: %{"j" => {:key, "down"}, "k" => {:key, "up"}, "dd" => {:key, "delete"}}
  }

  @doc """
  Folds `key` into `pending` for the bindings of `focus`. Returns
  `{:pending, sequence}` while a longer binding still matches,
  `{:command, command}` when one is complete and `:unmapped` otherwise.
  """
  @spec press(String.t(), :input | :transcript | :visual | :diff | :queue, Key.t()) ::
          {:pending, String.t()} | {:command, command()} | :unmapped
  def press(pending, focus, %Key{} = key) do
    case token(key) do
      nil -> :unmapped
      token -> lookup(pending, token, Map.merge(@panes, @keymaps[focus]))
    end
  end

  defp lookup(pending, token, keymap) do
    sequence = pending <> token

    cond do
      Map.has_key?(keymap, sequence) -> {:command, keymap[sequence]}
      Enum.any?(Map.keys(keymap), &String.starts_with?(&1, sequence)) -> {:pending, sequence}
      pending != "" -> lookup("", token, keymap)
      true -> :unmapped
    end
  end

  @doc "The key as written in a binding, or `nil` for keys no binding uses."
  @spec token(Key.t()) :: String.t() | nil
  def token(%Key{code: code, modifiers: ["ctrl"]}) do
    if String.length(code) == 1, do: "<c-#{code}>"
  end

  def token(%Key{code: code, modifiers: modifiers}) when modifiers in [[], ["shift"]] do
    if String.length(code) == 1, do: code
  end

  def token(_key), do: nil

  @doc """
  Runs `edit` on the textarea, pasting `register` for `:paste_after` and
  `:paste`, and returns the mode the input is left in.
  """
  @spec edit(reference(), edit(), String.t() | nil) :: :insert | :normal
  def edit(textarea, edit, register) do
    {row, col} = ExRatatui.textarea_cursor(textarea)
    lines = String.split(ExRatatui.textarea_get_value(textarea), "\n")
    chars = lines |> Enum.at(row) |> String.codepoints()

    run(edit, %{
      textarea: textarea,
      row: row,
      col: col,
      chars: chars,
      last?: row == length(lines) - 1,
      register: register
    })
  end

  defp run(:insert, _c), do: :insert
  defp run(:append, c), do: insert_after(c, if(c.col < length(c.chars), do: ["right"], else: []))
  defp run(:append_end, c), do: insert_after(c, ["end"])
  defp run(:insert_first, c), do: insert_after(c, to_col(c, first(c.chars)))
  defp run(:open_below, c), do: insert_after(c, ["end", "enter"])
  defp run(:open_above, c), do: insert_after(c, ["home", "enter", "up"])
  defp run(:left, c), do: normal_after(c, if(c.col > 0, do: ["left"], else: []))

  defp run(:right, c),
    do: normal_after(c, if(c.col < length(c.chars) - 1, do: ["right"], else: []))

  defp run(:word, c), do: normal_after(c, [{"f", ["alt"]}])
  defp run(:back, c), do: normal_after(c, [{"b", ["alt"]}])
  defp run(:word_end, c), do: normal_after(c, to_col(c, word_end(c.chars, c.col)))
  defp run(:home, c), do: normal_after(c, ["home"])
  defp run(:first, c), do: normal_after(c, to_col(c, first(c.chars)))
  defp run(:end, c), do: normal_after(c, ["end"])
  defp run(:delete, %{chars: []} = c), do: normal_after(c, [])

  # Past the last character, as after `$` or leaving insert mode at the end.
  defp run(:delete, c),
    do: normal_after(c, if(c.col >= length(c.chars), do: ["backspace"], else: ["delete"]))

  defp run(:delete_line, %{last?: false} = c), do: normal_after(c, ["home", shift("down"), cut()])

  defp run(:delete_line, %{row: 0} = c), do: normal_after(c, ["home", shift("end"), cut()])

  # The last line goes with the line break before it.
  defp run(:delete_line, c),
    do: normal_after(c, ["up", "end", shift("down"), shift("end"), cut()])

  defp run(:delete_end, c), do: normal_after(c, cut_to_end(c))
  defp run(:change_line, c), do: insert_after(c, ["home", shift("end"), cut()])
  defp run(:change_end, c), do: insert_after(c, cut_to_end(c))
  defp run(:paste, c), do: paste(c)

  defp run(:paste_after, c) do
    if c.col < length(c.chars), do: keys(c, ["right"])
    paste(c)
  end

  defp run(:undo, c), do: normal_after(c, [{"u", ["ctrl"]}])
  defp run(:redo, c), do: normal_after(c, [{"r", ["ctrl"]}])

  defp paste(%{register: nil}), do: :normal

  defp paste(c) do
    ExRatatui.textarea_insert_str(c.textarea, c.register)
    :normal
  end

  defp cut_to_end(c), do: if(c.col < length(c.chars), do: [shift("end"), cut()], else: [])

  defp insert_after(c, keys) do
    keys(c, keys)
    :insert
  end

  defp normal_after(c, keys) do
    keys(c, keys)
    :normal
  end

  defp keys(c, keys) do
    Enum.each(keys, fn
      {code, modifiers} -> ExRatatui.textarea_handle_key(c.textarea, code, modifiers)
      code -> ExRatatui.textarea_handle_key(c.textarea, code, [])
    end)
  end

  defp shift(code), do: {code, ["shift"]}
  defp cut, do: {"x", ["ctrl"]}
  defp to_col(%{col: col}, col), do: []
  defp to_col(_c, col), do: ["home" | List.duplicate("right", col)]

  defp first(chars), do: Enum.find_index(chars, &(class(&1) != :space)) || 0

  # The last character of the word after `col`, where a word is a run of
  # word characters or of other non-blank ones; `col` when none follows.
  defp word_end(chars, col) do
    rest = Enum.drop(chars, col + 1)

    case Enum.find_index(rest, &(class(&1) != :space)) do
      nil ->
        col

      skip ->
        [char | after_start] = Enum.drop(rest, skip)
        col + 1 + skip + length(Enum.take_while(after_start, &(class(&1) == class(char))))
    end
  end

  defp class(char) do
    cond do
      char =~ ~r/^\s$/u -> :space
      char =~ ~r/^\w$/u -> :word
      true -> :punct
    end
  end
end
