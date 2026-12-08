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

  test "lists only the requested team in insertion order" do
    {:ok, first} = create_session()
    {:ok, other} = create_session()
    Process.sleep(2)

    {:ok, child} =
      Store.insert_session(%{
        id: Ecto.UUID.generate(),
        root_session_id: first.id,
        team_id: first.id,
        parent_session_id: first.id,
        model: "fake:m",
        cwd: File.cwd!()
      })

    assert Store.list_team(first.id) == [first, child]
    assert Store.list_team(other.id) == [other]
    assert Store.list_team("missing") == []
  end

  test "enforces team handles while allowing unnamed sessions" do
    {:ok, root} = create_session()

    attrs = %{
      root_session_id: root.id,
      team_id: root.id,
      model: "fake:m",
      cwd: File.cwd!(),
      handle: "worker"
    }

    assert {:ok, named} = Store.insert_session(Map.put(attrs, :id, Ecto.UUID.generate()))
    assert named.permission_mode == nil
    assert {:error, changeset} = Store.insert_session(Map.put(attrs, :id, Ecto.UUID.generate()))

    assert Enum.any?(changeset.errors, fn {_field, {_message, opts}} ->
             opts[:constraint] == :unique
           end)

    assert {:ok, _} =
             Store.insert_session(Map.merge(attrs, %{id: Ecto.UUID.generate(), handle: nil}))

    assert {:ok, _} =
             Store.insert_session(Map.merge(attrs, %{id: Ecto.UUID.generate(), handle: nil}))

    assert {:ok, _} =
             Store.insert_session(
               Map.merge(attrs, %{id: Ecto.UUID.generate(), team_id: "another-team"})
             )

    assert {:ok, default_team} =
             Store.insert_session(
               attrs
               |> Map.put(:id, Ecto.UUID.generate())
               |> Map.delete(:team_id)
             )

    assert default_team.team_id == default_team.id

    assert {:ok, nil_team} =
             Store.insert_session(Map.merge(attrs, %{id: Ecto.UUID.generate(), team_id: nil}))

    assert nil_team.team_id == nil_team.id
  end

  test "stores only disabled skills, by name" do
    assert Store.list_disabled_skills() == []

    assert :ok = Store.set_skill_enabled("demo", false)
    assert :ok = Store.set_skill_enabled("demo", false)
    assert Store.list_disabled_skills() == ["demo"]

    assert :ok = Store.set_skill_enabled("demo", true)
    assert Store.list_disabled_skills() == []
  end

  test "skill_load_stats groups loads by name and source" do
    assert Store.skill_load_stats() == %{}

    before = DateTime.utc_now()

    for {name, source} <- [{"a", "model"}, {"a", "model"}, {"a", "user"}, {"b", "model"}] do
      assert :ok =
               Store.insert_skill_load(%{name: name, source: source, session_id: "s", cwd: "/p"})
    end

    assert %{
             "a" => %{model: 2, user: 1, last_at: %DateTime{} = last},
             "b" => %{model: 1, user: 0}
           } =
             Store.skill_load_stats()

    assert DateTime.compare(last, before) != :lt
  end
end
