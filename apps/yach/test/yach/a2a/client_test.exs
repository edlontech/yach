defmodule Yach.A2A.ClientTest do
  use ExUnit.Case, async: true

  # Quiver 0.4.3 logs a crash of its stream keeper when a header wait times out.
  @moduletag :capture_log

  alias Yach.A2A.Client
  alias Yach.A2A.Render
  alias Yach.Test.A2AAgent

  defp declaration(url, overrides \\ %{}) do
    Map.merge(
      %{
        id: "test",
        url: url,
        headers: %{"x-api-key" => "SECRET-KEY"},
        confirm: :send,
        oauth: %{client_id: nil, client_secret: nil},
        cross_origin: false,
        call_timeout: 120_000
      },
      overrides
    )
  end

  defp deadline(ms \\ 5_000), do: System.monotonic_time(:millisecond) + ms

  defp target!(agent, overrides \\ %{}) do
    {:ok, card} = Client.card(agent.url, [])
    {:ok, target} = Client.target(declaration(agent.url, overrides), card)
    target
  end

  defp task(state, extra \\ %{}),
    do: Map.merge(%{"id" => "t1", "contextId" => "c1", "status" => %{"state" => state}}, extra)

  defp message(text),
    do: %{"role" => "ROLE_USER", "messageId" => "m1", "parts" => [%{"text" => text}]}

  test "send_message posts SendMessage with the A2A headers and returns the task" do
    agent = A2AAgent.start!(fn _ -> {:result, %{"task" => task("TASK_STATE_COMPLETED")}} end)

    assert {:ok, {:task, %{"id" => "t1"}}} =
             Client.send_message(target!(agent), message("hi"), deadline_ms: deadline())

    assert [%{method: "SendMessage", params: params, headers: headers}] = A2AAgent.requests(agent)
    assert params["message"]["parts"] == [%{"text" => "hi"}]
    assert params["configuration"]["returnImmediately"] == false
    assert headers["a2a-version"] == "1.0"
    assert headers["content-type"] =~ "application/json"
    assert headers["x-api-key"] == "SECRET-KEY"
  end

  test "a message reply comes back as a message" do
    reply = %{"role" => "ROLE_AGENT", "parts" => [%{"text" => "hello"}]}
    agent = A2AAgent.start!(fn _ -> {:result, %{"message" => reply}} end)

    assert {:ok, {:message, ^reply}} =
             Client.send_message(target!(agent), message("hi"), deadline_ms: deadline())
  end

  test "target picks the first JSON-RPC 1.x interface" do
    card = %{
      "supportedInterfaces" => [
        %{
          "url" => "https://a/rest",
          "protocolBinding" => "HTTP+JSON",
          "protocolVersion" => "1.0"
        },
        %{"url" => "https://a/old", "protocolBinding" => "JSONRPC", "protocolVersion" => "0.3"},
        %{"url" => "https://a/bad", "protocolBinding" => "JSONRPC", "protocolVersion" => "1."},
        %{"url" => "https://a/rpc", "protocolBinding" => "JSONRPC", "protocolVersion" => "1.1"}
      ]
    }

    assert {:ok, %{url: "https://a/rpc"}} = Client.target(declaration("https://a"), card)

    assert {:error, message} =
             Client.target(declaration("https://a", %{headers: %{"Content-Type" => "x"}}), card)

    assert message =~ "content-type"

    assert {:error, "agent supports no A2A 1.0 JSON-RPC interface"} =
             Client.target(declaration("https://a"), %{"supportedInterfaces" => []})
  end

  test "refuses cross-origin credentials" do
    agent =
      A2AAgent.start!(fn _ -> {:result, %{"task" => task("TASK_STATE_COMPLETED")}} end,
        card: fn base -> A2AAgent.card(String.replace(base, "127.0.0.1", "localhost")) end
      )

    {:ok, card} = Client.card(agent.url, [])
    assert {:error, message} = Client.target(declaration(agent.url), card)
    assert message =~ "cross_origin"

    {:ok, target} = Client.target(declaration(agent.url, %{cross_origin: true}), card)
    assert {:ok, _} = Client.send_message(target, message("hi"), deadline_ms: deadline())
    assert [%{headers: %{"x-api-key" => "SECRET-KEY"}}] = A2AAgent.requests(agent)
  end

  test "frames split SSE" do
    events = [
      %{"task" => task("TASK_STATE_SUBMITTED")},
      %{"statusUpdate" => %{"taskId" => "t1", "status" => %{"state" => "TASK_STATE_WORKING"}}},
      %{
        "artifactUpdate" => %{
          "taskId" => "t1",
          "artifact" => %{"artifactId" => "a", "parts" => [%{"text" => "one"}]}
        }
      },
      %{
        "artifactUpdate" => %{
          "taskId" => "t1",
          "append" => true,
          "artifact" => %{"artifactId" => "a", "parts" => [%{"text" => "two"}]}
        }
      },
      %{"statusUpdate" => %{"taskId" => "t1", "status" => %{"state" => "TASK_STATE_COMPLETED"}}}
    ]

    body =
      ": keep-alive\n\n" <>
        (events |> Enum.map_join(&A2AAgent.frame/1) |> String.replace("\n", "\r\n"))

    chunks = for <<chunk::binary-size(7) <- body>>, do: chunk
    rest = binary_part(body, length(chunks) * 7, byte_size(body) - length(chunks) * 7)
    agent = A2AAgent.start!(fn _ -> {:sse, chunks ++ [rest]} end)
    test_pid = self()

    assert {:ok, {:task, final}, false} =
             Client.stream_message(target!(agent), message("hi"), &send(test_pid, {:event, &1}),
               deadline_ms: deadline()
             )

    assert final["status"]["state"] == "TASK_STATE_COMPLETED"
    assert [%{"parts" => [%{"text" => "onetwo"}]}] = final["artifacts"]

    received =
      for _event <- events do
        assert_receive {:event, event}
        event
      end

    assert received == events
    refute_received {:event, _}
    assert [%{method: "SendStreamingMessage"}] = A2AAgent.requests(agent)
  end

  test "an appended chunk joins the text it continues; other parts stay separate" do
    update = fn parts ->
      {:event,
       %{
         "artifactUpdate" => %{
           "taskId" => "t1",
           "append" => true,
           "artifact" => %{"artifactId" => "a", "parts" => parts}
         }
       }}
    end

    agent =
      A2AAgent.start!(fn _ ->
        {:sse,
         [
           {:event, %{"task" => task("TASK_STATE_WORKING")}},
           update.([%{"text" => "Hel"}]),
           update.([%{"text" => "lo"}, %{"data" => %{"n" => 1}}]),
           update.([%{"text" => "next"}])
         ]}
      end)

    assert {:ok, {:task, final}, true} =
             Client.stream_message(target!(agent), message("hi"), fn _ -> :ok end,
               deadline_ms: deadline()
             )

    assert [%{"parts" => [%{"text" => "Hello"}, %{"data" => %{"n" => 1}}, %{"text" => "next"}]}] =
             final["artifacts"]
  end

  test "an artifact update without append replaces the artifact" do
    update = fn text, append ->
      %{
        "artifactUpdate" => %{
          "taskId" => "t1",
          "append" => append,
          "artifact" => %{"artifactId" => "a", "parts" => [%{"text" => text}]}
        }
      }
    end

    agent =
      A2AAgent.start!(fn _ ->
        {:sse,
         [
           {:event, %{"task" => task("TASK_STATE_WORKING")}},
           {:event, update.("one", false)},
           {:event, update.("two", false)},
           {:event,
            %{
              "statusUpdate" => %{
                "taskId" => "t1",
                "status" => %{"state" => "TASK_STATE_COMPLETED"}
              }
            }}
         ]}
      end)

    assert {:ok, {:task, final}, false} =
             Client.stream_message(target!(agent), message("hi"), fn _ -> :ok end,
               deadline_ms: deadline()
             )

    assert [%{"parts" => [%{"text" => "two"}]}] = final["artifacts"]
  end

  test "a JSON-RPC error event ends the stream with an error" do
    error =
      "data: " <>
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "error" => %{"code" => -32_004, "message" => "nope"}
        }) <> "\n\n"

    agent =
      A2AAgent.start!(fn _ ->
        {:sse, [{:event, %{"task" => task("TASK_STATE_WORKING")}}, error]}
      end)

    assert {:error, "UnsupportedOperationError (-32004): nope"} =
             Client.stream_message(target!(agent), message("hi"), fn _ -> :ok end,
               deadline_ms: deadline()
             )
  end

  test "a stream closing before a final state ends early with the last task" do
    agent =
      A2AAgent.start!(fn _ -> {:sse, [{:event, %{"task" => task("TASK_STATE_WORKING")}}]} end)

    assert {:ok, {:task, %{"status" => %{"state" => "TASK_STATE_WORKING"}}}, true} =
             Client.stream_message(target!(agent), message("hi"), fn _ -> :ok end,
               deadline_ms: deadline()
             )
  end

  test "malformed tasks and events are not passed on" do
    agent =
      A2AAgent.start!(fn
        %{method: "SendStreamingMessage"} ->
          {:sse,
           [
             {:event, %{"task" => task("TASK_STATE_WORKING")}},
             {:event, %{"statusUpdate" => %{"taskId" => "t1", "status" => "broken"}}},
             {:event, %{"task" => %{"id" => "t1", "status" => "broken"}}},
             {:event, %{"artifactUpdate" => %{"taskId" => "t1", "artifact" => "broken"}}},
             {:event,
              %{
                "statusUpdate" => %{
                  "taskId" => "t1",
                  "status" => %{"state" => "TASK_STATE_COMPLETED"}
                }
              }}
           ]}

        %{method: "GetTask"} ->
          {:result, %{"id" => "t1", "status" => "broken"}}
      end)

    target = target!(agent)

    assert {:ok, {:task, %{"status" => %{"state" => "TASK_STATE_COMPLETED"}}}, false} =
             Client.stream_message(target, message("hi"), &Render.event/1,
               deadline_ms: deadline()
             )

    assert {:error, "agent returned an invalid task"} =
             Client.get_task(target, "t1", deadline_ms: deadline())
  end

  test "a stream stops when its caller dies" do
    test_pid = self()

    agent =
      A2AAgent.start!(fn _ ->
        {:sse,
         [{:event, %{"task" => task("TASK_STATE_WORKING")}} | List.duplicate({:sleep, 100}, 20)]}
      end)

    target = target!(agent)

    caller =
      spawn(fn ->
        Client.stream_message(
          target,
          message("hi"),
          fn _ -> send(test_pid, {:worker, self()}) end,
          deadline_ms: deadline(30_000)
        )
      end)

    assert_receive {:worker, worker}, 2_000
    ref = Process.monitor(worker)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^worker, _reason}, 1_000
  end

  test "get_task and cancel_task send the task id and render JSON-RPC errors" do
    agent =
      A2AAgent.start!(fn
        %{method: "GetTask", params: %{"id" => "t1"}} -> {:result, task("TASK_STATE_WORKING")}
        %{method: "GetTask"} -> {:error, -32_001, "Task not found"}
        %{method: "CancelTask", params: %{"id" => "t1"}} -> {:result, task("TASK_STATE_CANCELED")}
        %{method: "CancelTask", params: %{"id" => "t2"}} -> {:error, -32_099, "odd"}
        %{method: "CancelTask"} -> {:error, -32_602, "bad params"}
      end)

    target = target!(agent)
    assert {:ok, %{"id" => "t1"}} = Client.get_task(target, "t1", deadline_ms: deadline())

    assert {:error, "TaskNotFoundError (-32001): Task not found"} =
             Client.get_task(target, "t2", deadline_ms: deadline())

    assert {:ok, %{"status" => %{"state" => "TASK_STATE_CANCELED"}}} =
             Client.cancel_task(target, "t1", deadline_ms: deadline())

    assert {:error, "error (-32099): odd"} =
             Client.cancel_task(target, "t2", deadline_ms: deadline())

    assert {:error, "error (-32602): bad params"} =
             Client.cancel_task(target, "t3", deadline_ms: deadline())
  end

  test "a 401 without OAuth reports rejected credentials and no header value" do
    agent = A2AAgent.start!(fn _ -> {:http, 401} end)
    target = target!(agent)

    for result <- [
          Client.send_message(target, message("hi"), deadline_ms: deadline()),
          Client.stream_message(target, message("hi"), fn _ -> :ok end, deadline_ms: deadline())
        ] do
      assert {:error, "agent rejected credentials (HTTP 401)"} = result
    end
  end

  test "errors redact header values an agent echoes" do
    echo = "bad key SECRET-KEY"

    error_event =
      "data: " <>
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "error" => %{"code" => -32_004, "message" => echo}
        }) <>
        "\n\n"

    agent =
      A2AAgent.start!(fn
        %{method: "SendMessage"} -> {:error, -32_004, echo}
        %{method: "SendStreamingMessage"} -> {:sse, [error_event]}
      end)

    target = target!(agent)

    for result <- [
          Client.send_message(target, message("hi"), deadline_ms: deadline()),
          Client.stream_message(target, message("hi"), fn _ -> :ok end, deadline_ms: deadline())
        ] do
      assert {:error, text} = result
      assert text =~ "[redacted]"
      refute text =~ "SECRET"
    end
  end

  test "a card fetch honours the caller's deadline" do
    agent = A2AAgent.start!(fn _ -> :hang end, card_delay: 2_000)
    start = System.monotonic_time(:millisecond)
    assert {:error, _} = Client.card(agent.url, [], deadline_ms: deadline(300))
    assert System.monotonic_time(:millisecond) - start < 1_300
  end

  test "a card whose shown fields are not text is invalid" do
    for card <- [
          %{"name" => %{"x" => 1}},
          %{"name" => "A", "skills" => [%{"name" => 3}]},
          %{"name" => "A", "skills" => [%{"tags" => [1]}]},
          %{"name" => "A", "capabilities" => "streaming"},
          %{"name" => "A", "capabilities" => %{"streaming" => "yes"}},
          %{"description" => "no name"}
        ] do
      agent = A2AAgent.start!(fn _ -> :hang end, card: card)
      assert {:error, "invalid agent card"} = Client.card(agent.url, [])
    end
  end

  test "an event or body over 8 MB is refused" do
    huge = "data: " <> String.duplicate("x", 8_100_000)
    agent = A2AAgent.start!(fn _ -> {:sse, [huge]} end)

    assert {:error, message} =
             Client.stream_message(target!(agent), message("hi"), fn _ -> :ok end,
               deadline_ms: deadline()
             )

    assert message =~ "over 8 MB"
  end

  test "a task with a non-text state is invalid" do
    agent = A2AAgent.start!(fn _ -> {:result, %{"id" => "t1", "status" => %{"state" => 5}}} end)

    assert {:error, "agent returned an invalid task"} =
             Client.get_task(target!(agent), "t1", deadline_ms: deadline())
  end

  test "a task whose artifacts are not maps is invalid" do
    agent =
      A2AAgent.start!(fn _ ->
        {:result, task("TASK_STATE_COMPLETED", %{"artifacts" => ["broken"]})}
      end)

    assert {:error, "agent returned an invalid task"} =
             Client.get_task(target!(agent), "t1", deadline_ms: deadline())
  end

  test "a null error beside a result is not an error" do
    response = fn result ->
      %{"jsonrpc" => "2.0", "id" => 1, "error" => nil, "result" => result}
    end

    agent =
      A2AAgent.start!(fn
        %{method: "GetTask"} ->
          {:json, response.(task("TASK_STATE_COMPLETED"))}

        %{method: "SendStreamingMessage"} ->
          event = response.(%{"task" => task("TASK_STATE_COMPLETED")})
          {:sse, ["data: " <> JSON.encode!(event) <> "\n\n"]}
      end)

    target = target!(agent)
    assert {:ok, %{"id" => "t1"}} = Client.get_task(target, "t1", deadline_ms: deadline())

    assert {:ok, {:task, %{"id" => "t1"}}, false} =
             Client.stream_message(target, message("hi"), fn _ -> :ok end,
               deadline_ms: deadline()
             )
  end

  test "card errors never carry header values" do
    agent = A2AAgent.start!(fn _ -> :hang end, card_status: 500)
    assert {:error, message} = Client.card(agent.url, [{"x-api-key", "SECRET-KEY"}])
    assert message =~ "500"
    refute message =~ "SECRET"
  end

  test "every call honours the deadline" do
    hanging = A2AAgent.start!(fn _ -> :hang end)

    trickling =
      A2AAgent.start!(fn _ ->
        {:sse,
         [
           {:event, %{"task" => task("TASK_STATE_WORKING")}}
           | List.duplicate([": ka\n\n", {:sleep, 100}], 100) |> List.flatten()
         ]}
      end)

    timed = fn fun ->
      start = System.monotonic_time(:millisecond)
      result = fun.(deadline(300))
      {System.monotonic_time(:millisecond) - start, result}
    end

    {elapsed, result} =
      timed.(&Client.send_message(target!(hanging), message("hi"), deadline_ms: &1))

    assert {:error, _} = result
    assert elapsed < 1_300

    {elapsed, result} =
      timed.(
        &Client.stream_message(target!(hanging), message("hi"), fn _ -> :ok end, deadline_ms: &1)
      )

    assert {:error, _} = result
    assert elapsed < 1_300

    {elapsed, result} =
      timed.(
        &Client.stream_message(target!(trickling), message("hi"), fn _ -> :ok end,
          deadline_ms: &1
        )
      )

    assert {:ok, {:task, %{"status" => %{"state" => "TASK_STATE_WORKING"}}}, true} = result
    assert elapsed < 1_300
  end
end
