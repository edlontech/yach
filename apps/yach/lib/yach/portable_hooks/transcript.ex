defmodule Yach.PortableHooks.Transcript do
  @moduledoc false

  alias Yach.Session.History

  # The hook owns a private projection, not the live database. A monitor also
  # cleans the projection if the hook task is killed before its `after` runs.
  def with_view(session_id, fun) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    dir = Path.join(System.tmp_dir!(), "yach-hook-" <> suffix)
    path = Path.join(dir, "transcript.jsonl")

    with :ok <- File.mkdir(dir) do
      owner = self()
      spawn(fn -> cleanup_after_exit(owner, path, dir) end)

      try do
        with :ok <- File.chmod(dir, 0o700),
             :ok <- File.write(path, lines(session_id)),
             :ok <- File.chmod(path, 0o600) do
          fun.(path)
        end
      after
        cleanup(path, dir)
      end
    end
  end

  defp lines(id) when is_binary(id) do
    case Yach.Store.fetch_session(id) do
      {:ok, session} ->
        session.head_message_id
        |> History.load()
        |> Enum.map(fn row ->
          message = row.message

          [
            JSON.encode_to_iodata!(%{
              "type" => message.role,
              "uuid" => row.id,
              "parentUuid" => row.parent_id,
              "sessionId" => id,
              "message" => %{"role" => message.role, "content" => text(message.content)}
            }),
            "\n"
          ]
        end)

      :error ->
        []
    end
  end

  defp lines(_), do: []
  defp text(content) when is_binary(content), do: content

  defp text(content) when is_list(content) do
    for %Sycophant.Message.Content.Text{text: text} <- content,
        do: %{"type" => "text", "text" => text}
  end

  defp text(_), do: nil

  defp cleanup_after_exit(owner, path, dir) do
    ref = Process.monitor(owner)

    receive do
      {:DOWN, ^ref, :process, ^owner, _} -> cleanup(path, dir)
    end
  end

  defp cleanup(path, dir) do
    File.rm(path)
    File.rmdir(dir)
  end
end
