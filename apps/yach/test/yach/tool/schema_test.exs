defmodule Yach.Tool.SchemaTest do
  use ExUnit.Case, async: true

  alias Yach.Tool.Schema
  alias Yach.Tools.Write

  test "validates arguments against a built-in tool schema" do
    assert {:ok, root} = Schema.resolve(Write.spec().parameters)
    assert Schema.validate(root, %{"path" => "a", "content" => "b"}) == :ok
    assert {:error, errors} = Schema.validate(root, %{"path" => 1})
    assert length(errors) == 2
    assert Enum.any?(errors, &(&1 =~ "content"))
  end

  test "rejects remote references and invalid schemas without network access" do
    assert {:error, _} = Schema.resolve(%{"$ref" => "http://example.com/x"})
    assert {:error, _} = Schema.resolve(%{"type" => "nonsense"})
  end
end
