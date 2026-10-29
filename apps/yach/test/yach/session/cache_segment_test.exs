defmodule Yach.Session.CacheSegmentTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions

  setup do
    Mimic.set_mimic_global()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      if List.last(messages).content == "fail" do
        Process.sleep(500)
        {:error, %Sycophant.Error.Provider.RateLimited{}}
      else
        {:ok,
         %Sycophant.Response{
           model: model,
           text: "ok",
           finish_reason: :stop,
           usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
           context: %Sycophant.Context{messages: messages ++ [Sycophant.Message.assistant("ok")]}
         }}
      end
    end)

    :ok
  end

  defp start_session do
    {:ok, id} = Sessions.start(model: "fake:m")
    on_exit(fn -> Sessions.stop(id) end)
    Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    id
  end

  defmacrop cache_event(text) do
    quote do
      %Yach.Event{
        type: :ui_segment,
        data: %{source: "core", key: "cache", segment: %{text: unquote(text)}}
      }
    end
  end

  test "no cache segment before the first completed turn" do
    id = start_session()

    refute Map.has_key?(Session.segments(id), {"core", "cache"})
  end

  test "completed turn shows cache warm, then cold after ttl" do
    Mimic.stub(Yach.PromptCache, :ttl, fn _model -> 100 end)
    id = start_session()

    :ok = Session.prompt(id, "hi")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000

    assert_receive %Yach.Event{
      type: :ui_segment,
      data: %{source: "core", key: "cache", segment: %{text: "cache warm", color: :green}}
    }

    assert_receive %Yach.Event{
                     type: :ui_segment,
                     data: %{
                       source: "core",
                       key: "cache",
                       segment: %{text: "cache cold", color: :dark_gray}
                     }
                   },
                   1_000

    assert %{text: "cache cold"} = Session.segments(id)[{"core", "cache"}]
  end

  test "an expiry during a turn that then fails shows cold" do
    Mimic.stub(Yach.PromptCache, :ttl, fn _model -> 200 end)
    id = start_session()

    :ok = Session.prompt(id, "hi")
    assert_receive %Yach.Event{type: :turn_finished}, 1_000
    assert_receive cache_event("cache warm")

    :ok = Session.prompt(id, "fail")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :error}}, 2_000
    assert_received cache_event("cache cold")
    assert %{text: "cache cold"} = Session.segments(id)[{"core", "cache"}]
  end

  test "the warm segment is broadcast before turn_finished and only when it changes" do
    id = start_session()

    :ok = Session.prompt(id, "hi")

    first =
      receive do
        cache_event("cache warm") -> :segment
        %Yach.Event{type: :turn_finished} -> :finished
      after
        1_000 -> flunk("no turn end")
      end

    assert first == :segment
    assert_receive %Yach.Event{type: :turn_finished}

    :ok = Session.prompt(id, "again")
    assert_receive %Yach.Event{type: :turn_finished}, 1_000
    refute_received %Yach.Event{type: :ui_segment, data: %{key: "cache"}}
  end

  test "retention none shows no cache segment" do
    previous = Application.get_env(:yach, :prompt_cache)
    Application.put_env(:yach, :prompt_cache, retention: [fake: "none"])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:yach, :prompt_cache, previous),
        else: Application.delete_env(:yach, :prompt_cache)
    end)

    id = start_session()
    :ok = Session.prompt(id, "hi")
    assert_receive %Yach.Event{type: :turn_finished}, 1_000

    refute_receive %Yach.Event{type: :ui_segment, data: %{key: "cache"}}, 100
    refute Map.has_key?(Session.segments(id), {"core", "cache"})
  end
end
