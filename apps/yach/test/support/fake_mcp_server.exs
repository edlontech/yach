defmodule FakeMCPServer do
  @moduledoc """
  A dependency-free MCP server for tests: JSON-RPC 2.0 over stdio, one message
  per line.

      elixir fake_mcp_server.exs [--pid-file PATH] [--slow-init MS]

  Tools: echo, destroy, safe_write, fail, slow, ask, crash, image.
  """
  @png "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
  @object %{"type" => "object", "properties" => %{}}
  @one_field %{
    "type" => "object",
    "properties" => %{"name" => %{"type" => "string"}},
    "required" => ["name"]
  }
  @many_fields %{
    "type" => "object",
    "properties" => %{
      "name" => %{"type" => "string"},
      "count" => %{"type" => "integer"},
      "sure" => %{"type" => "boolean"},
      "color" => %{"type" => "string", "enum" => ["red", "blue"]}
    },
    "required" => ["name"]
  }

  @tools [
    %{
      "name" => "echo",
      "description" => "Echoes the given text back",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{"text" => %{"type" => "string"}},
        "required" => ["text"]
      },
      "annotations" => %{"readOnlyHint" => true}
    },
    %{"name" => "destroy", "description" => "Destroys something", "inputSchema" => @object},
    %{
      "name" => "safe_write",
      "description" => "Writes without destroying",
      "inputSchema" => @object,
      "annotations" => %{"destructiveHint" => false}
    },
    %{"name" => "fail", "description" => "Always fails", "inputSchema" => @object},
    %{
      "name" => "slow",
      "description" => "Sleeps for ms milliseconds",
      "inputSchema" => %{"type" => "object", "properties" => %{"ms" => %{"type" => "integer"}}}
    },
    %{
      "name" => "ask",
      "description" => "Asks the user for a name; many: true asks for several fields",
      "inputSchema" => %{"type" => "object", "properties" => %{"many" => %{"type" => "boolean"}}}
    },
    %{"name" => "crash", "description" => "Exits without replying", "inputSchema" => @object},
    %{"name" => "image", "description" => "Returns a tiny PNG", "inputSchema" => @object}
  ]

  def main(argv) do
    {opts, _, _} = OptionParser.parse(argv, strict: [pid_file: :string, slow_init: :integer])
    if path = opts[:pid_file], do: File.write!(path, System.pid())
    loop(opts[:slow_init] || 0)
  end

  defp loop(slow_init) do
    case IO.read(:stdio, :line) do
      :eof -> System.halt(0)
      {:error, _} -> System.halt(0)
      line -> line |> String.trim() |> handle_line(slow_init)
    end

    loop(slow_init)
  end

  defp handle_line("", _slow_init), do: :ok
  defp handle_line(line, slow_init), do: line |> JSON.decode!() |> handle(slow_init)

  defp handle(%{"id" => id, "method" => "initialize"}, slow_init) do
    Process.sleep(slow_init)

    reply(id, %{
      "protocolVersion" => "2025-03-26",
      "serverInfo" => %{"name" => "fake", "version" => "0"},
      "capabilities" => %{"tools" => %{}}
    })
  end

  defp handle(%{"id" => id, "method" => "ping"}, _), do: reply(id, %{})
  defp handle(%{"id" => id, "method" => "tools/list"}, _), do: reply(id, %{"tools" => @tools})

  defp handle(%{"id" => id, "method" => "tools/call", "params" => params}, _),
    do: call(id, params["name"], params["arguments"] || %{})

  defp handle(%{"id" => id, "method" => method}, _),
    do:
      send_message(%{
        "id" => id,
        "error" => %{"code" => -32_601, "message" => "unknown method #{method}"}
      })

  defp handle(_notification, _), do: :ok

  defp call(id, "echo", %{"text" => text}), do: text_result(id, text)
  defp call(id, "destroy", _), do: text_result(id, "destroyed")
  defp call(id, "safe_write", _), do: text_result(id, "written")
  defp call(id, "fail", _), do: reply(id, %{"content" => [text("it failed")], "isError" => true})

  defp call(id, "slow", args) do
    Process.sleep(args["ms"] || 0)
    text_result(id, "done")
  end

  defp call(id, "ask", args) do
    schema = if args["many"], do: @many_fields, else: @one_field
    elicit_id = "elicit-#{id}"

    send_message(%{
      "id" => elicit_id,
      "method" => "elicitation/create",
      "params" => %{"message" => "Name?", "requestedSchema" => schema}
    })

    text_result(id, answer(await(elicit_id), args["many"]))
  end

  defp call(_id, "crash", _), do: System.halt(1)

  defp call(id, "image", _),
    do:
      reply(id, %{"content" => [%{"type" => "image", "data" => @png, "mimeType" => "image/png"}]})

  defp call(id, name, _),
    do: reply(id, %{"content" => [text("unknown tool #{name}")], "isError" => true})

  defp answer(%{"result" => %{"action" => "accept", "content" => content}}, true),
    do: JSON.encode!(content)

  defp answer(%{"result" => %{"action" => "accept", "content" => %{"name" => name}}}, _),
    do: "hello #{name}"

  defp answer(%{"result" => %{"action" => "decline"}}, _), do: "declined"
  defp answer(%{"result" => %{"action" => "cancel"}}, _), do: "cancelled"
  defp answer(other, _), do: "elicitation error #{JSON.encode!(other)}"

  defp await(elicit_id) do
    case IO.read(:stdio, :line) do
      :eof ->
        System.halt(0)

      line ->
        case JSON.decode!(String.trim(line)) do
          %{"id" => ^elicit_id} = response ->
            response

          %{"id" => id, "method" => "ping"} ->
            reply(id, %{})
            await(elicit_id)

          _other ->
            await(elicit_id)
        end
    end
  end

  defp text(value), do: %{"type" => "text", "text" => value}
  defp text_result(id, value), do: reply(id, %{"content" => [text(value)], "isError" => false})
  defp reply(id, result), do: send_message(%{"id" => id, "result" => result})

  defp send_message(message) do
    IO.write(:stdio, JSON.encode!(Map.put(message, "jsonrpc", "2.0")) <> "\n")
  rescue
    ErlangError -> System.halt(0)
  end
end

FakeMCPServer.main(System.argv())
