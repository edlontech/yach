defmodule Yach.StoreTest do
  use Yach.DataCase

  alias Yach.Store

  defp create_session(id \\ Ecto.UUID.generate()) do
    Store.insert_session(%{id: id, root_session_id: id, model: "fake:m", cwd: File.cwd!()})
  end

  test "appends messages atomically to the session head" do
    assert {:ok, session} = create_session()

    assert {:ok, first} =
             Store.insert_message(%{
               session_id: session.id,
               message: Sycophant.Message.user("hi")
             })

    assert {:ok, second} =
             Store.insert_message(%{
               session_id: session.id,
               parent_id: first.id,
               message: Sycophant.Message.assistant("hello")
             })

    assert {:ok, updated} = Store.fetch_session(session.id)
    assert updated.head_message_id == second.id
    assert DateTime.compare(updated.updated_at, session.updated_at) == :gt
    assert {:ok, ^first} = Store.fetch_message(first.id)
  end

  test "rejects messages for nonexistent sessions without changing existing heads" do
    assert {:ok, existing} = create_session()

    assert {:error, :session_not_found} =
             Store.insert_message(%{session_id: "missing", message: Sycophant.Message.user("hi")})

    assert {:ok, ^existing} = Store.fetch_session(existing.id)
  end

  test "lists newest sessions first and returns error for unknown ids" do
    assert :error = Store.fetch_session("missing")
    assert :error = Store.fetch_message("missing")
    assert {:ok, first} = create_session()
    Process.sleep(2)
    assert {:ok, second} = create_session()
    assert Enum.map(Store.list_sessions(), & &1.id) == [second.id, first.id]
  end

  test "stores only disabled skills, by name" do
    assert Store.list_disabled_skills() == []

    assert :ok = Store.set_skill_enabled("demo", false)
    assert :ok = Store.set_skill_enabled("demo", false)
    assert Store.list_disabled_skills() == ["demo"]

    assert :ok = Store.set_skill_enabled("demo", true)
    assert Store.list_disabled_skills() == []
  end
end
