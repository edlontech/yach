defmodule Yach.MCP.ElicitationTest do
  use Yach.DataCase, async: false
  use Yach.MCPCase

  @moduletag :tmp_dir

  alias Yach.MCP.Elicitation

  defmodule StubSession do
    @moduledoc "Answers every input request with a fixed reply."
    use GenServer

    def start_link(reply), do: GenServer.start_link(__MODULE__, reply)

    @impl true
    def init(reply), do: {:ok, reply}

    @impl true
    def handle_call({:ui, :input, _source, _prompt, _timeout, _extra}, _from, reply),
      do: {:reply, reply, reply}
  end

  @name_schema %{
    "type" => "object",
    "properties" => %{"name" => %{"type" => "string"}},
    "required" => ["name"]
  }

  setup do
    forward_telemetry([[:yach, :mcp, :elicitation]])
    server = start_owner!(fake_declaration())
    :ok = Yach.MCP.Server.checkout(server, %{server: self(), source: "core"})
    %{server: server}
  end

  defp answers(replies) do
    Process.put(:answers, replies)
    Mimic.stub(Yach.UI, :input, fn _ctx, prompt, _opts -> next_answer(prompt) end)
    Mimic.stub(Yach.UI, :confirm, fn _ctx, prompt, _opts -> next_answer(prompt) end)
  end

  defp next_answer(prompt) do
    send(self(), {:prompt, prompt})
    [reply | rest] = Process.get(:answers)
    Process.put(:answers, rest)
    reply
  end

  test "a string field is accepted and the prompt carries the message", %{server: server} do
    answers([{:ok, "Ada"}])
    assert Elicitation.handle(server, "Name?", @name_schema) == {:accept, %{"name" => "Ada"}}
    assert_received {:prompt, "Name?\nname"}
    assert_received {:telemetry, _, %{outcome: :accept, ambiguous: false, fields: 1}}
  end

  test "an empty required field declines; an empty optional field is left out", %{server: server} do
    answers([{:ok, ""}])
    assert Elicitation.handle(server, "Name?", @name_schema) == :decline

    answers([{:ok, ""}])

    assert Elicitation.handle(server, "Name?", Map.delete(@name_schema, "required")) ==
             {:accept, %{}}
  end

  test "booleans, enums and numbers are asked and parsed by type", %{server: server} do
    schema = %{
      "properties" => %{
        "color" => %{"type" => "string", "enum" => ["red", "blue"]},
        "count" => %{"type" => "integer"},
        "sure" => %{"type" => "boolean"}
      }
    }

    answers([{:ok, "green"}, {:ok, "blue"}, {:ok, "7"}, {:ok, true}])

    assert Elicitation.handle(server, "M", schema) ==
             {:accept, %{"color" => "blue", "count" => 7, "sure" => true}}

    assert_received {:prompt, "M\ncolor [red, blue]"}

    answers([{:ok, "green"}, {:ok, "pink"}, {:ok, "seven"}, {:ok, false}])
    assert Elicitation.handle(server, "M", schema) == {:accept, %{"sure" => false}}
  end

  test "a cancelled dialog cancels; a timeout is an error", %{server: server} do
    answers([{:error, :cancelled}])
    assert Elicitation.handle(server, "Name?", @name_schema) == :cancel

    answers([{:error, :timeout}])
    assert {:error, _} = Elicitation.handle(server, "Name?", @name_schema)
  end

  test "each dialog gets only what is left of the deadline, and none once it passed", %{
    server: server
  } do
    :ok = Yach.MCP.Server.checkin(server)
    deadline = System.monotonic_time(:millisecond) + 400
    :ok = Yach.MCP.Server.checkout(server, %{server: self(), deadline_ms: deadline})

    Mimic.stub(Yach.UI, :input, fn _ctx, prompt, opts ->
      send(self(), {:asked, prompt, opts[:timeout]})
      Process.sleep(500)
      {:ok, "x"}
    end)

    schema = %{"properties" => %{"a" => %{"type" => "string"}, "b" => %{"type" => "string"}}}
    assert {:error, _} = Elicitation.handle(server, "M", schema)
    assert_received {:asked, "M\na", timeout} when timeout <= 1_000
    refute_received {:asked, "M\nb", _}
  end

  test "no caller in flight cancels; several callers flag the request ambiguous", %{
    server: server
  } do
    :ok = Yach.MCP.Server.checkin(server)
    assert Elicitation.handle(server, "Name?", @name_schema) == :cancel

    :ok = Yach.MCP.Server.checkout(server, %{server: self()})
    test = self()

    spawn(fn ->
      :ok = Yach.MCP.Server.checkout(server, %{})
      send(test, :second)
      Process.sleep(:infinity)
    end)

    assert_receive :second

    answers([{:ok, "Ada"}])
    assert {:accept, _} = Elicitation.handle(server, "Name?", @name_schema)
    assert_received {:telemetry, _, %{outcome: :accept, ambiguous: true}}
  end

  describe "round trip through a real server" do
    setup %{tmp_dir: tmp} do
      home = Path.join(tmp, "home")
      start_catalog!(home)

      write_mcp_exs(
        home,
        ~s|fake: [transport: {:stdio, command: "elixir", args: #{inspect([fake_script()])}}]|
      )

      :ok = Yach.MCP.Catalog.reload(tmp)
      :ok
    end

    test "the user's answer reaches the server and a cancel is the server's to handle" do
      for {reply, expected} <- [{{:ok, "Ada"}, "hello Ada"}, {{:error, :cancelled}, "cancelled"}] do
        {:ok, session} = StubSession.start_link(reply)

        context = %{
          server: session,
          source: "core",
          deadline_ms: System.monotonic_time(:millisecond) + 10_000
        }

        assert Yach.MCP.call_tool("global", "fake", "ask", %{}, context) == {:ok, expected}
      end
    end
  end
end
