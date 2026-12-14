defmodule Yach.Tool.RegistryTest do
  use ExUnit.Case, async: false

  alias Yach.Tool.Entry
  alias Yach.Tool.Registry

  setup do
    start_supervised!({Registry, name: :test_registry})
    :ok
  end

  test "registers entries by their string names without duplicates" do
    read = Entry.from_module(Yach.Tools.Read)
    bash = Entry.from_module(Yach.Tools.Bash)

    assert :ok = Registry.register(read, :test_registry)
    assert {:error, {:duplicate_name, "read"}} = Registry.register(read, :test_registry)
    assert :ok = Registry.register(bash, :test_registry)

    assert {:ok, ^read} = Registry.lookup("read", :test_registry)
    assert :error = Registry.lookup("nope", :test_registry)
    assert Enum.sort(Registry.list(:test_registry)) == Enum.sort([read, bash])
  end

  test "entries vanish when the registering process exits" do
    entry = Entry.from_module(Yach.Tools.Read)
    parent = self()

    owner =
      spawn(fn ->
        :ok = Registry.register(entry, :test_registry)
        send(parent, :registered)
        receive do: (:stop -> :ok)
      end)

    assert_receive :registered
    assert {:ok, ^entry} = Registry.lookup("read", :test_registry)

    ref = Process.monitor(owner)
    send(owner, :stop)
    assert_receive {:DOWN, ^ref, :process, ^owner, _}

    assert eventually(fn -> Registry.lookup("read", :test_registry) == :error end)
  end

  defp eventually(check, attempts \\ 50) do
    cond do
      check.() -> true
      attempts == 0 -> false
      true -> Process.sleep(10) && eventually(check, attempts - 1)
    end
  end

  test "dispatches through the entry MFA, not the module" do
    entry = %Entry{
      spec: %Sycophant.Tool{name: "echo", description: "", parameters: %{}, function: nil},
      dispatch: {__MODULE__, :echo, [:tagged]}
    }

    assert Entry.call(entry, %{"a" => 1}, %{cwd: "/"}) ==
             {:ok, {:tagged, %{"a" => 1}, %{cwd: "/"}}}
  end

  def echo(tag, arguments, context), do: {:ok, {tag, arguments, context}}

  test "application registers discovered built-ins at startup" do
    assert Yach.Tools.builtins() ==
             [
               Yach.Tools.Agents,
               Yach.Tools.AskUserQuestion,
               Yach.Tools.Bash,
               Yach.Tools.Compact,
               Yach.Tools.Edit,
               Yach.Tools.Jobs,
               Yach.Tools.Memory,
               Yach.Tools.Panel,
               Yach.Tools.Read,
               Yach.Tools.Search,
               Yach.Tools.Skill,
               Yach.Tools.Todo,
               Yach.Tools.Write
             ]

    assert {:ok, %Entry{dispatch: {Yach.Tools.Bash, :call, []}}} = Registry.lookup("bash")

    assert Enum.map(Registry.list(), & &1.spec.name) |> Enum.sort() ==
             ~w(agents ask_user_question bash compact edit jobs memory panel read search skill todo write)
  end
end
