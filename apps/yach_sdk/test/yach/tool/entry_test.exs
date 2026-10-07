defmodule Yach.Tool.EntryTest do
  use ExUnit.Case, async: true

  alias Yach.Tool.Entry

  @spec_map %{
    name: "echo",
    description: "echoes",
    parameters: %{"type" => "object"},
    strict: false,
    function: nil
  }

  describe "Yach.Tool.normalize_spec/1" do
    test "accepts a Sycophant-shaped map and drops the function field" do
      assert Yach.Tool.normalize_spec(@spec_map) ==
               {:ok,
                %{
                  name: "echo",
                  description: "echoes",
                  parameters: %{"type" => "object"},
                  strict: false
                }}
    end

    test "accepts string keys and omits strict when absent" do
      assert Yach.Tool.normalize_spec(%{
               "name" => "echo",
               "description" => "echoes",
               "parameters" => %{},
               "extra" => 1
             }) == {:ok, %{name: "echo", description: "echoes", parameters: %{}}}
    end

    test "rejects a missing description" do
      assert {:error, _} = Yach.Tool.normalize_spec(%{name: "echo", parameters: %{}})
    end

    test "rejects a callable function field" do
      assert {:error, "spec has a callable function field"} =
               Yach.Tool.normalize_spec(%{@spec_map | function: fn -> :ok end})
    end
  end

  test "from_module/1 normalizes the module's spec" do
    defmodule Echo do
      @behaviour Yach.Tool
      def spec, do: %{"name" => "echo", "description" => "e", "parameters" => %{}, "x" => 1}
      def call(%{"t" => t}, _ctx), do: {:ok, t}
    end

    assert %Entry{spec: %{name: "echo", description: "e", parameters: %{}}} =
             entry = Entry.from_module(Echo)

    assert Entry.call(entry, %{"t" => "hi"}, %{}) == {:ok, "hi"}
  end
end
