defmodule Yach.Auth.LeaseTest do
  use Yach.DataCase, async: false

  alias Yach.Auth.Lease
  alias Yach.Repo

  test "uses distinct default owners for successive leases" do
    work = fn ->
      %{rows: [[owner]]} =
        Repo.query!("SELECT owner FROM auth_leases WHERE name = ?1", ["openai_chatgpt"])

      owner
    end

    first = Lease.with_lease("openai_chatgpt", work)
    second = Lease.with_lease("openai_chatgpt", work)

    assert first != second
  end

  test "releases the lease when the function raises and propagates the exception" do
    assert_raise RuntimeError, "lease work failed", fn ->
      Lease.with_lease("openai_chatgpt", fn -> raise "lease work failed" end, owner: "a")
    end

    assert %{rows: []} =
             Repo.query!("SELECT owner FROM auth_leases WHERE name = ?1", ["openai_chatgpt"])

    assert Lease.with_lease("openai_chatgpt", fn -> :acquired end, owner: "b", wait: 0) ==
             :acquired
  end

  test "takes over an expired lease immediately" do
    Repo.query!("INSERT INTO auth_leases (name, owner, expires_at) VALUES (?1, ?2, ?3)", [
      "openai_chatgpt",
      "a",
      System.system_time(:millisecond) - 1
    ])

    work = fn ->
      assert %{rows: [["b"]]} =
               Repo.query!("SELECT owner FROM auth_leases WHERE name = ?1", ["openai_chatgpt"])

      :acquired
    end

    assert Lease.with_lease("openai_chatgpt", work, owner: "b", wait: 0) == :acquired
  end

  test "release by b preserves a row taken over by a" do
    work = fn ->
      Repo.query!("UPDATE auth_leases SET owner = ?1 WHERE name = ?2", ["a", "openai_chatgpt"])
      :result
    end

    assert Lease.with_lease("openai_chatgpt", work, owner: "b") == :result

    assert %{rows: [["a"]]} =
             Repo.query!("SELECT owner FROM auth_leases WHERE name = ?1", ["openai_chatgpt"])
  end

  test "serializes concurrent owners and releases after returning" do
    parent = self()

    work = fn ->
      send(parent, :holding)

      receive do
        :release -> :result
      end
    end

    holder = Task.async(fn -> Lease.with_lease("openai_chatgpt", work, owner: "a") end)

    assert_receive :holding, 1_000

    assert Lease.with_lease("openai_chatgpt", fn -> flunk("called while held") end,
             owner: "b",
             wait: 300
           ) == {:error, :lease_timeout}

    send(holder.pid, :release)
    assert Task.await(holder) == :result
    assert Lease.with_lease("openai_chatgpt", fn -> :acquired end, owner: "b") == :acquired
  end
end
