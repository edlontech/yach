defmodule Yach.ModelsTest do
  use ExUnit.Case

  alias Yach.Models

  @key "ANTHROPIC_API_KEY"

  setup do
    saved = System.get_env(@key)
    on_exit(fn -> if saved, do: System.put_env(@key, saved), else: System.delete_env(@key) end)
    :ok
  end

  test "ignores a provider whose credential variable is exported but empty" do
    System.put_env(@key, "")
    refute Enum.any?(Models.available(), &String.starts_with?(&1.spec, "anthropic:"))
  end

  test "any_configured? is true when a provider key is set" do
    System.put_env(@key, "x")
    assert Models.any_configured?()
  end

  test "lists tool-capable chat models only for providers with credentials" do
    System.delete_env(@key)
    refute Enum.any?(Models.available(), &String.starts_with?(&1.spec, "anthropic:"))

    System.put_env(@key, "x")
    anthropic = Models.available() |> Enum.filter(&String.starts_with?(&1.spec, "anthropic:"))

    assert Enum.any?(anthropic, &(&1.spec == "anthropic:claude-haiku-4-5-20251001"))
    assert Enum.all?(anthropic, &(is_binary(&1.name) and &1.name != ""))

    for %{spec: spec} <- anthropic do
      assert %{chat: true, tools: %{enabled: true}} = LLMDB.capabilities(spec)
    end
  end
end
