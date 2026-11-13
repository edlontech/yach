defmodule Yach.Session.CompactionTest do
  use ExUnit.Case, async: true

  alias Sycophant.Message
  alias Yach.Session.Compaction
  alias Yach.Store.Message, as: Row

  test "the latest marker replaces the prefix but keeps its tail in chain order" do
    rows = for id <- ["a", "b", "c"], do: %Row{id: id, message: Message.user(id)}

    marker = %Row{
      id: "m",
      message: %{Message.user("summary") | metadata: %{"compaction" => %{"first_kept_id" => "b"}}}
    }

    after_marker = %Row{id: "d", message: Message.assistant("after")}

    assert Compaction.model_view(rows) == rows

    assert Compaction.model_view(rows ++ [marker, after_marker]) == [
             marker,
             Enum.at(rows, 1),
             Enum.at(rows, 2),
             after_marker
           ]

    nil_tail = %{
      marker
      | message: %{marker.message | metadata: %{"compaction" => %{"first_kept_id" => nil}}}
    }

    assert Compaction.model_view(rows ++ [nil_tail, after_marker]) == [nil_tail, after_marker]
    second = %{marker | id: "m2"}

    assert Compaction.model_view(rows ++ [marker, after_marker, second]) == [
             second,
             Enum.at(rows, 1),
             Enum.at(rows, 2),
             after_marker
           ]
  end

  test "markers carry a non-empty task list after the summary" do
    assert Compaction.marker("s", :auto, nil, nil, "") == Compaction.marker("s", :auto, nil, nil)

    content = Compaction.marker("s", :auto, nil, nil, "#1 [ ] a").content

    assert content ==
             Compaction.marker("s", :auto, nil, nil).content <>
               "\n\nCurrent task list (already includes the changes in the messages that follow):" <>
               "\n<tasks>\n#1 [ ] a\n</tasks>"
  end

  test "markers preserve storage metadata and summary framing" do
    message = Compaction.marker("keep this", :manual, "tail", 123)
    assert message.role == :user

    assert message.content ==
             "The conversation before this point was compacted. Summary:\n\n<summary>\nkeep this\n</summary>"

    assert message.metadata == %{
             "compaction" => %{
               "first_kept_id" => "tail",
               "reason" => "manual",
               "tokens_before" => 123
             }
           }

    assert Compaction.marker?(%Row{message: message})
    refute Compaction.marker?(%Row{message: Message.user("normal")})
    refute Compaction.marker?(%Row{message: %{message | metadata: %{"compaction" => "invalid"}}})
  end

  test "estimates include UTF-8 content bytes and JSON tool arguments" do
    calls = [
      %Sycophant.ToolCall{id: "t", name: "read", arguments: %{"a" => 1}},
      %Sycophant.ToolCall{id: "u", name: "read", arguments: %{}}
    ]

    assert Compaction.estimate(%Row{message: %{Message.assistant("éé") | tool_calls: calls}}) == 3
    assert Compaction.estimate(%Row{message: Message.assistant(nil)}) == 0
  end

  test "estimates count text parts by bytes and images at a flat rate" do
    parts = [
      %Sycophant.Message.Content.Text{text: "abcd"},
      %Sycophant.Message.Content.Image{data: Base.encode64(:binary.copy(<<0>>, 100_000))}
    ]

    assert Compaction.estimate(%Row{message: Message.user(parts)}) == 1 + 1_600
  end

  test "context accounting counts cache tokens once and estimates only after the latest usage" do
    usage = %{
      "input_tokens" => 100,
      "output_tokens" => 20,
      "cache_read_input_tokens" => 30,
      "cache_creation_input_tokens" => 40
    }

    assert Compaction.context_tokens(usage, "anthropic:claude-haiku-4-5") == 120
    assert Compaction.context_tokens(usage, "claude:claude-haiku-4-5") == 120
    assert Compaction.context_tokens(usage, "amazon_bedrock:any") == 120
    assert Compaction.context_tokens(usage, "openai:gpt-4o-mini") == 120
    assert Compaction.context_tokens(%{}, "openai:gpt-4o-mini") == 0

    used = %Row{
      id: "used",
      message: %{Message.assistant("ignored") | metadata: %{"usage" => usage}}
    }

    tail = %Row{id: "tail", message: Message.user("12345678")}
    marker = %Row{id: "m", message: Compaction.marker("summary", :auto, nil, nil)}
    assert Compaction.context_size([used, tail], "openai:gpt-4o-mini") == 122
    assert Compaction.context_size([used, used, tail], "anthropic:claude-haiku-4-5") == 122
    assert Compaction.context_size([used, marker, tail], "openai:gpt-4o-mini") == nil
    assert Compaction.context_size([marker, used, tail], "openai:gpt-4o-mini") == 122
    assert Compaction.context_size([tail], "openai:gpt-4o-mini") == nil
  end

  test "empty usage maps do not hide earlier measured usage" do
    used = %Row{
      message: %{
        Message.assistant("ignored")
        | metadata: %{"usage" => %{"input_tokens" => 100, "output_tokens" => 20}}
      }
    }

    missing = %Row{message: %{Message.assistant("12345678") | metadata: %{"usage" => %{}}}}
    tail = %Row{message: Message.user("four")}

    assert Compaction.context_size([used, missing, tail], "openai:gpt-4o-mini") == 123
    assert Compaction.context_size([missing, tail], "openai:gpt-4o-mini") == nil
  end

  test "overflow summary requests truncate copies by characters and append instructions" do
    call = %Sycophant.ToolCall{id: "t", name: "read", arguments: %{}}
    text = String.duplicate("é", 2_001)
    result = %Row{id: "r", message: Message.tool_result(call, text)}
    user = %Row{id: "u", message: Message.user(text)}
    short = %Row{id: "short", message: Message.tool_result(call, String.duplicate("x", 2_000))}
    rows = [user, result, short]
    {copies, instruction} = Compaction.request(rows, :overflow, "Preserve paths")

    assert Enum.at(copies, 1).message.content ==
             String.duplicate("é", 2_000) <> "\n[truncated for summary]"

    assert hd(copies) == user
    assert List.last(copies) == short
    assert result.message.content == text
    assert instruction.role == :user

    for section <- [
          "goal and latest user request",
          "decisions and constraints",
          "files touched",
          "current state",
          "next steps"
        ],
        do: assert(String.contains?(String.downcase(instruction.content), section))

    assert instruction.content =~ "most recent messages stay visible"
    assert instruction.content =~ "No tools may be called"
    assert String.ends_with?(instruction.content, "\n\nAdditional instructions: Preserve paths")

    for reason <- [:auto, :manual] do
      {unchanged, instruction} = Compaction.request(rows, reason, nil)
      assert unchanged == rows
      refute instruction.content =~ "Additional instructions:"
      assert Compaction.request(rows, reason, "") == {rows, instruction}
    end
  end

  test "only context overflow bad requests qualify for overflow recovery" do
    for {status, body} <- [
          {400,
           %{
             "error" => %{
               "type" => "invalid_request_error",
               "message" => "prompt is too long: 210000 tokens > 200000 maximum"
             }
           }},
          {400,
           %{
             "error" => %{
               "code" => "context_length_exceeded",
               "message" => "This model's maximum context length is 128000 tokens..."
             }
           }},
          {400,
           %{
             "error" => %{
               "code" => 400,
               "status" => "INVALID_ARGUMENT",
               "message" =>
                 "The input token count (210000) exceeds the maximum number of tokens allowed (200000)."
             }
           }},
          {413,
           %{
             "error" => %{
               "type" => "request_too_large",
               "message" => "Request exceeds the maximum size"
             }
           }}
        ] do
      error = %Yach.Error.Provider.RequestFailed{
        cause: %Sycophant.Error.Provider.BadRequest{status: status, body: inspect(body)}
      }

      assert Compaction.overflow?(error)
    end

    unrelated = %Sycophant.Error.Provider.BadRequest{
      status: 400,
      body:
        inspect(%{
          "error" => %{"type" => "invalid_request_error", "message" => "invalid tool schema"}
        })
    }

    refute Compaction.overflow?(%Yach.Error.Provider.RequestFailed{cause: unrelated})
    refute Compaction.overflow?(unrelated)
    refute Compaction.overflow?(%Yach.Error.Provider.RequestFailed{cause: :timeout})
    refute Compaction.overflow?(nil)
  end
end

defmodule Yach.Session.CompactionConfigTest do
  use ExUnit.Case, async: false

  alias Sycophant.Message
  alias Yach.Session.Compaction
  alias Yach.Store.Message, as: Row

  import Yach.SettingsHelper

  setup do
    put_settings([])
  end

  test "due uses known context windows, caches, subsequent estimates and config threshold" do
    for {model, below, above} <- [
          {"openai:gpt-4o-mini", 102_399, 102_400},
          {"anthropic:claude-haiku-4-5", 159_999, 160_000}
        ] do
      row = %Row{
        id: "u",
        message: %{
          Message.assistant("reply")
          | metadata: %{"usage" => %{"input_tokens" => below}}
        }
      }

      refute Compaction.due?([row], model)
      assert Compaction.due?([row, %Row{message: Message.user("four")}], model)
      high = %{row | message: %{row.message | metadata: %{"usage" => %{"input_tokens" => above}}}}
      assert Compaction.due?([high], model)
      refute Compaction.due?([high], "unknown:no-model")
      marker = %Row{id: "m", message: Compaction.marker("summary", :auto, nil, nil)}
      refute Compaction.due?([high, marker], model)

      cached = %{
        row
        | message: %{
            row.message
            | metadata: %{"usage" => %{"input_tokens" => 1, "cache_read_input_tokens" => above}}
          }
      }

      refute Compaction.due?([cached], model)
    end

    put_settings([{"compaction.threshold", "0.5"}])

    assert Compaction.due?(
             [
               %Row{
                 message: %{
                   Message.assistant("reply")
                   | metadata: %{"usage" => %{"input_tokens" => 64_000}}
                 }
               }
             ],
             "openai:gpt-4o-mini"
           )

    refute Compaction.due?([], "openai:gpt-4o-mini")
  end

  test "planning keeps only complete tool exchanges and never the first row" do
    put_settings([{"compaction.tail_tokens", "5"}])
    call = %Sycophant.ToolCall{id: "call", name: "read", arguments: %{}}
    first = %Row{id: "first", message: Message.user("old")}
    assistant = %Row{id: "assistant", message: %{Message.assistant(nil) | tool_calls: [call]}}
    result = %Row{id: "result", message: Message.tool_result(call, String.duplicate("x", 24))}
    marker = %Row{id: "m", message: Compaction.marker("summary", :auto, nil, nil)}
    assert Compaction.plan([]) == :noop
    assert Compaction.plan([marker]) == :noop
    assert Compaction.plan([marker, marker]) == :noop
    assert Compaction.plan([first]) == {:ok, nil}
    assert Compaction.plan([first, assistant, result]) == {:ok, nil}
    small = %{result | message: Message.tool_result(call, "four")}
    assert Compaction.plan([first, assistant, small]) == {:ok, "assistant"}
    latest = %Row{id: "latest", message: Message.user("four")}
    assert Compaction.plan([first, assistant, result, latest]) == {:ok, "latest"}
    put_settings([{"compaction.tail_tokens", "0"}])
    assert Compaction.plan([first, latest]) == {:ok, nil}
  end

  test "generated valid histories retain paired tool calls and results after compaction" do
    :rand.seed(:exsss, {17, 29, 43})

    for run <- 1..80 do
      put_settings([{"compaction.tail_tokens", to_string(:rand.uniform(150) - 1)}])

      rows =
        Enum.flat_map(1..:rand.uniform(12), fn turn ->
          prefix = "#{run}-#{turn}"

          calls =
            for n <- 1..:rand.uniform(3),
                do: %Sycophant.ToolCall{
                  id: "#{prefix}-call-#{n}",
                  name: "read",
                  arguments: %{"path" => "file"}
                }

          user = %Row{
            id: "#{prefix}-user",
            message: Message.user(String.duplicate("u", :rand.uniform(40)))
          }

          assistant = %Row{
            id: "#{prefix}-assistant",
            message: %{Message.assistant(nil) | tool_calls: calls}
          }

          results =
            for call <- calls,
                do: %Row{
                  id: "#{call.id}-result",
                  message: Message.tool_result(call, String.duplicate("r", :rand.uniform(100)))
                }

          [user, assistant] ++
            results ++ [%Row{id: "#{prefix}-reply", message: Message.assistant("done")}]
        end)

      {:ok, first_kept_id} = Compaction.plan(rows)

      marker = %Row{
        id: "#{run}-marker",
        message: Compaction.marker("summary", :auto, first_kept_id, nil)
      }

      view = Compaction.model_view(rows ++ [marker])

      Enum.reduce(view, MapSet.new(), fn row, preceding ->
        case row.message do
          %{role: :assistant, tool_calls: calls} when is_list(calls) ->
            for call <- calls do
              assert Enum.any?(
                       view,
                       &(&1.message.role == :tool_result and &1.message.tool_call_id == call.id)
                     )
            end

            Enum.reduce(calls, preceding, &MapSet.put(&2, &1.id))

          %{role: :tool_result, tool_call_id: id} ->
            assert MapSet.member?(preceding, id)
            preceding

          _ ->
            preceding
        end
      end)
    end
  end
end
