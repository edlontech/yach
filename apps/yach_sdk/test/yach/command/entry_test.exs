defmodule Yach.Command.EntryTest do
  use ExUnit.Case, async: true

  alias Yach.Command.Entry

  defmodule Capture do
    @behaviour Yach.Command
    def name, do: "capture"
    def description, do: "returns what it was given"

    def call(args, ctx) do
      send(self(), {:called, args, ctx})
      :ok
    end
  end

  test "from_module/1 reads the name and description and dispatches to call/2" do
    assert Entry.from_module(Capture) == %Entry{
             name: "capture",
             description: "returns what it was given",
             dispatch: {Capture, :call, []}
           }
  end

  test "call/3 passes args and context through the dispatch MFA unchanged" do
    ctx = %{session_id: "s", cwd: "/tmp", model: "fake:m"}
    assert Entry.call(Entry.from_module(Capture), "a b", ctx) == :ok
    assert_received {:called, "a b", ^ctx}
  end
end
