defmodule YachTui.VimTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Event.Key
  alias Sycophant.Message
  alias YachTui.Model
  alias YachTui.Selection

  setup do
    {m, _effects} =
      Model.new("session-1", textarea: ExRatatui.textarea_new(), width: 80, height: 24, vim: true)

    {m, []} = Model.effect_result(m, :attach, attach_result())
    %{m: m}
  end

  test "Esc leaves insert mode and normal mode keeps letters out of the input", %{m: m} do
    m = press(m, "a")
    assert m.vim == :insert

    m = press(m, "esc")
    assert m.vim == :normal
    assert %{text: "NORMAL"} = hd(YachTui.StatusLine.items(m))
    m = m |> press("q") |> press("z") |> press("backspace")
    assert value(m) == "a"

    m = press(m, "i") |> press("b")
    assert m.vim == :insert
    assert value(m) == "ab"

    m = press(m, "esc")
    assert {:noreply, %{vim: :insert}, [{:prompt, "ab"}]} = Model.handle_key(m, key("enter", []))
  end

  test "Ctrl-w moves focus to the pane on that side and Ctrl-w H docks the diff", %{m: m} do
    files = [%{path: "a.ex", added: 1, removed: 0, lines: ["+x"]}]

    {m, []} =
      Model.apply_event(%{m | diff_side: :right}, %Yach.Event{
        session_id: "session-1",
        type: :vcs_changed,
        data: %{vcs: %Yach.VCS{files: files}}
      })

    m = press(m, "esc")
    # Up from the full-width input picks the pane above its middle.
    m = m |> ctrl_w("k")
    assert m.focus == :transcript
    assert ctrl_w(m, "h").focus == :transcript
    m = ctrl_w(m, "l")
    assert m.focus == :diff
    m = ctrl_w(m, "j")
    assert {m.focus, m.vim} == {:input, :normal}

    assert {:noreply, _m, [{:set_setting, "tui.diff_panel_position", "left"}]} =
             m |> press("w", ["ctrl"]) |> Model.handle_key(key("H", ["shift"]))
  end

  test "transcript motions select entries and yy yanks one to paste with p", %{m: m} do
    m = m |> press("esc") |> ctrl_w("k") |> press("k")
    assert m.transcript.selected == 1
    m = m |> press("g") |> press("g")
    assert m.transcript.selected == 0

    {:noreply, m, [{:copy, "hi"} = copy]} = m |> press("y") |> Model.handle_key(key("y", []))
    {m, []} = Model.effect_result(m, copy, {:ok, "hi"})

    m = press(m, "G", ["shift"])
    assert m.transcript.selected == 1
    # A broken sequence runs its last key alone.
    m = m |> press("g") |> press("k")
    assert m.transcript.selected == 0

    m = m |> ctrl_w("j") |> press("p")
    assert value(m) == "hi"
  end

  test "visual mode selects transcript cells or whole rows and y copies them", %{m: m} do
    m = m |> press("esc") |> ctrl_w("k") |> press("k")
    m = press(m, "v")
    assert %{vim: :visual, selection: %Selection{anchor: {0, y}}} = m
    assert hd(YachTui.StatusLine.items(m)).text == "VISUAL"

    m = m |> press("l") |> press("l") |> press("j")
    widgets = YachTui.View.render(m, %ExRatatui.Frame{width: 80, height: 24})
    cursor = %ExRatatui.Layout.Rect{x: 2, y: y + 1, width: 1, height: 1}

    assert Enum.any?(
             widgets,
             &match?({%ExRatatui.Widgets.Block{style: %{bg: :magenta}}, ^cursor}, &1)
           )

    assert {:noreply, %{vim: :normal, selection: nil}, [{:copy, copied}]} =
             Model.handle_key(m, key("y", []))

    assert {copied.anchor, copied.cursor} == {{0, y}, {2, y + 1}}

    m = m |> press("esc") |> press("V", ["shift"]) |> press("k")
    {:noreply, _m, [{:copy, copied}]} = Model.handle_key(m, key("y", []))
    # Rows run across the transcript, short of its scrollbar column.
    assert {copied.anchor, copied.cursor} == {{0, y - 1}, {78, y}}

    m = m |> press("esc") |> press("v") |> press("esc")
    assert {m.vim, m.selection, m.focus} == {:normal, nil, :transcript}
  end

  describe "input normal mode" do
    test "motions place the cursor for x", %{m: m} do
      m = m |> type("  foo bar.baz") |> press("esc")
      m = m |> press("0") |> press("h") |> press("w") |> press("x")
      assert value(m) == "  oo bar.baz"
      m = m |> press("^") |> press("e") |> press("x")
      assert value(m) == "  o bar.baz"
      m = m |> press("$") |> press("x") |> press("x")
      assert value(m) == "  o bar.b"
      m = m |> press("b") |> press("l") |> press("x")
      assert value(m) == "  o bar."
    end

    test "dd, D, cc and C delete lines, u and Ctrl-r undo and redo", %{m: m} do
      m = m |> type("one\ntwo\nthree") |> press("esc") |> press("k")
      m = m |> press("d") |> press("d")
      assert value(m) == "one\nthree"
      m = m |> press("j") |> press("d") |> press("d")
      assert value(m) == "one"
      m = press(m, "u")
      assert value(m) == "one\nthree"
      m = press(m, "r", ["ctrl"])
      assert value(m) == "one"

      m = m |> press("0") |> press("l") |> press("D", ["shift"])
      assert {value(m), m.vim} == {"o", :normal}
      m = m |> press("c") |> press("c") |> type("new")
      assert {value(m), m.vim} == {"new", :insert}
      m = m |> press("esc") |> press("0") |> press("l") |> press("C", ["shift"]) |> type("o")
      assert value(m) == "no"
    end

    test "insert commands enter insert mode at their spot", %{m: m} do
      m = m |> type("b") |> press("esc") |> press("0")
      m = m |> press("a") |> type("c") |> press("esc") |> press("I", ["shift"]) |> type("a")
      assert value(m) == "abc"
      m = m |> press("esc") |> press("0") |> press("A", ["shift"]) |> type("d")
      assert value(m) == "abcd"
      m = m |> press("esc") |> press("o") |> type("2") |> press("esc") |> press("O", ["shift"])
      m = type(m, "1")
      assert value(m) == "abcd\n1\n2"
    end

    test "p pastes the register after the cursor and P before it", %{m: m} do
      m = %{m | register: "X"} |> type("ab") |> press("esc") |> press("0")
      m = press(m, "p")
      assert value(m) == "aXb"
      m = m |> press("0") |> press("P", ["shift"])
      assert value(m) == "XaXb"
    end
  end

  defp type(m, text) do
    text
    |> String.graphemes()
    |> Enum.reduce(m, fn
      "\n", m -> press(m, "enter", ["shift"])
      char, m -> press(m, char)
    end)
  end

  defp ctrl_w(m, code), do: m |> press("w", ["ctrl"]) |> press(code)

  defp press(m, code, modifiers \\ []) do
    {:noreply, m, _effects} = Model.handle_key(m, key(code, modifiers))
    m
  end

  defp value(m), do: ExRatatui.textarea_get_value(m.textarea)

  defp key(code, modifiers), do: %Key{code: code, kind: "press", modifiers: modifiers}

  defp attach_result(overrides \\ []) do
    Map.merge(
      %{
        info: %{id: "session-1", root_session_id: "session-1", model: "fake:m", cwd: "/tmp"},
        status: :idle,
        history: [row("u1", Message.user("hi")), row("a1", Message.assistant("hello"))],
        queue: []
      },
      Map.new(overrides)
    )
  end

  defp row(id, message), do: %Yach.Store.Message{id: id, message: message}
end
