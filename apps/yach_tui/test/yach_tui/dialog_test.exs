defmodule YachTui.DialogTest do
  use ExUnit.Case, async: true

  alias YachTui.Dialog

  defp request(id), do: %{request_id: id, kind: :confirm, prompt: "p#{inspect(id)}", source: "s"}

  test "requests are shown first in, first out" do
    dialog = %Dialog{} |> Dialog.push(request(1)) |> Dialog.push(request(2))
    assert Dialog.current(dialog).request_id == 1
    assert dialog |> Dialog.close(1) |> Dialog.current() |> Map.fetch!(:request_id) == 2
  end

  test "closing a queued request keeps the current one" do
    dialog = %Dialog{} |> Dialog.push(request(1)) |> Dialog.push(request(2)) |> Dialog.close(2)
    assert Dialog.current(dialog).request_id == 1
    assert dialog |> Dialog.close(1) |> Dialog.current() == nil
  end

  test "an empty dialog has no current request" do
    assert Dialog.current(%Dialog{}) == nil
  end
end
