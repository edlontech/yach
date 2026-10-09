defmodule Yach.Hooks.CompactTest do
  use ExUnit.Case, async: true

  alias Yach.Hooks
  alias Yach.Plugin.Payload

  test "without hooks compaction preserves instructions and serializes history" do
    rows = [%Yach.Store.Message{message: Sycophant.Message.user("hello")}]
    payload = Payload.compact_payload(:manual, "m", rows, "kept", "focus")

    assert payload == %{
             "reason" => "manual",
             "model" => "m",
             "history" => [
               %{
                 "role" => "user",
                 "content" => "hello",
                 "tool_calls" => nil,
                 "tool_call_id" => nil
               }
             ],
             "first_kept_id" => "kept",
             "instructions" => "focus",
             "summary" => nil
           }

    assert Hooks.before_compact(snapshot([]), payload, %{}) ==
             {:ok, %{instructions: "focus", summary: nil}}
  end

  defmodule Rewrite do
    @behaviour Yach.Hook
    def call("before_compact", payload, %{changes: changes}),
      do: {:continue, Map.merge(payload, changes)}
  end

  test "invalid summary or instructions fail closed" do
    payload = Payload.compact_payload(:auto, "m", [], nil, nil)

    for changes <- [
          %{"summary" => ""},
          %{"summary" => 1},
          %{"instructions" => 1}
        ] do
      assert {:error, %Yach.Error.Hook.Failed{hook_id: "rewrite"}} =
               Hooks.before_compact(snapshot([local("rewrite", Rewrite)]), payload, %{
                 changes: changes
               })
    end
  end

  defmodule Summary do
    @behaviour Yach.Hook
    def call("before_compact", payload, _context),
      do: {:continue, %{payload | "summary" => "S"}}
  end

  defmodule Deny do
    @behaviour Yach.Hook
    def call("before_compact", _payload, _context), do: {:deny, "no"}
  end

  test "hooks may replace summary and rewrite or clear instructions in order" do
    payload = Payload.compact_payload(:overflow, "m", [], nil, "original")
    hooks = [local("summary", Summary), local("instructions", Rewrite)]

    assert Hooks.before_compact(snapshot(hooks), payload, %{
             changes: %{"instructions" => "new"}
           }) == {:ok, %{instructions: "new", summary: "S"}}

    assert Hooks.before_compact(snapshot(hooks), payload, %{
             changes: %{"instructions" => nil, "summary" => nil}
           }) == {:ok, %{instructions: nil, summary: nil}}
  end

  test "denial skips compaction before subsequent hooks run" do
    payload = Payload.compact_payload(:manual, "m", [], nil, nil)
    hooks = [local("deny", Deny), local("rewrite", Rewrite)]

    assert {:error, %Yach.Error.Hook.Denied{hook_id: "deny", reason: "no"}} =
             Hooks.before_compact(snapshot(hooks), payload, %{changes: %{"summary" => ""}})
  end

  test "history and reason cannot be changed" do
    payload = Payload.compact_payload(:auto, "m", [], nil, nil)

    for changes <- [%{"history" => [%{"role" => "user"}]}, %{"reason" => "manual"}] do
      assert {:error,
              %Yach.Error.Hook.Failed{hook_id: "rewrite", reason: "changed immutable field"}} =
               Hooks.before_compact(snapshot([local("rewrite", Rewrite)]), payload, %{
                 changes: changes
               })
    end
  end

  test "nothing to compact is an invalid error identifying the session" do
    error = struct(Yach.Error.Invalid.NothingToCompact, session_id: "session-1")
    assert error.class == :invalid
    assert Exception.message(error) == "Session session-1 has nothing to compact"
  end

  defp local(id, module) do
    %{
      plugin_id: "test",
      hook_id: id,
      event: "before_compact",
      timeout: 1_000,
      node: :local,
      module: module
    }
  end

  defp snapshot(hooks),
    do: %{scope_keys: ["global"], safety: false, hooks: hooks, tools: [], commands: []}
end
