defmodule Yach.FrontmatterTest do
  use ExUnit.Case, async: true

  test "parses a YAML map and preserves the markdown body" do
    assert {:ok, %{"other" => ["a", "b"]}, "# Body\r\n"} =
             Yach.Frontmatter.parse("---\r\nother: [a, b]\r\n---\r\n# Body\r\n")

    for text <- ["no fence", "---\nname: x\n", "---\n[bad\n---\nbody", "---\n- a\n---\nbody"] do
      assert :error = Yach.Frontmatter.parse(text)
    end
  end
end
