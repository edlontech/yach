defmodule Yach.Integration.ChatGPTCrossVMTest do
  use ExUnit.Case, async: false

  alias Sycophant.OAuth.Credential

  @moduletag :integration
  @moduletag :tmp_dir

  test "two VMs sharing the database and auth dir refresh an expired token once", %{
    tmp_dir: tmp
  } do
    refreshes = Path.join(tmp, "refreshes.log")

    repo =
      :yach
      |> Application.fetch_env!(Yach.Repo)
      |> Keyword.drop([:pool])
      |> Keyword.put(:database, Path.join(tmp, "yach.db"))

    [first, second] = for _ <- 1..2, do: start_peer(tmp, repo, refreshes)

    {:ok, _, _} =
      eval(
        first,
        "Ecto.Migrator.with_repo(Yach.Repo, &Ecto.Migrator.run(&1, :up, all: true), pool_size: 1)"
      )

    for peer <- [first, second], do: :ok = eval(peer, start_owner())

    :ok =
      :peer.call(first, Yach.Auth.Store, :write, [
        "openai_chatgpt",
        %{
          host_id: "urn:uuid:6ef37cc8-06fc-45fd-b311-df3a016e4fad",
          client_id: "oaiapp_client",
          email: "owner@example.com",
          id_token: "record-id-token",
          credential: expired()
        }
      ])

    results =
      [first, second]
      |> Enum.map(fn peer ->
        Task.async(fn -> :peer.call(peer, Yach.Auth.ChatGPT, :access_token, [], 70_000) end)
      end)
      |> Task.await_many(75_000)

    assert [{:ok, "rotated-" <> _ = token}, {:ok, token}] = results
    assert [_one] = refreshes |> File.read!() |> String.split("\n", trim: true)
  end

  defp start_peer(tmp, repo, refreshes) do
    {:ok, peer, _node} =
      :peer.start_link(%{
        connection: :standard_io,
        exec: {String.to_charlist(Path.join([:code.root_dir(), "bin", "erl"])), []}
      })

    on_exit(fn -> stop(peer) end)
    :ok = :peer.call(peer, :code, :add_pathsa, [:code.get_path()])
    {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:ecto_sqlite3])
    :ok = :peer.call(peer, Logger, :configure, [[level: :warning]])
    :ok = :peer.call(peer, Application, :put_env, [:yach, Yach.Repo, repo])
    :ok = :peer.call(peer, Application, :put_env, [:yach, :auth_dir, Path.join(tmp, "auth")])
    :ok = eval(peer, refresh_stub(refreshes))
    peer
  end

  defp stop(peer) do
    :peer.stop(peer)
  catch
    :exit, _ -> :ok
  end

  defp eval(peer, code) do
    {result, _binding} = :peer.call(peer, Code, :eval_string, [code])
    result
  end

  defp start_owner do
    """
    {:ok, supervisor} =
      Supervisor.start_link([Yach.Repo, Yach.Auth.ChatGPT], strategy: :one_for_one)

    Process.unlink(supervisor)
    :ok
    """
  end

  defp refresh_stub(refreshes) do
    """
    Code.compiler_options(ignore_module_conflict: true)

    defmodule Sycophant.OAuth.OpenAI do
      alias Sycophant.OAuth.Credential

      def plan_usage_enabled?(%Credential{scopes: scopes}),
        do: "chatgpt.tokens.use.direct" in scopes

      def refresh(%Credential{} = credential) do
        File.write!(#{inspect(refreshes)}, "\#{System.pid()}\\n", [:append])
        Process.sleep(1_000)

        {:ok,
         %{
           credential
           | access_token: "rotated-\#{System.pid()}",
             expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
         }}
      end
    end

    :ok
    """
  end

  defp expired do
    %Credential{
      access_token: "stale",
      refresh_token: "refresh-stale",
      id_token: "credential-id-token",
      token_type: "Bearer",
      client_id: "oaiapp_client",
      issuer: "https://auth.openai.com",
      subject: "owner",
      email: "owner@example.com",
      scopes: ["chatgpt.tokens.use.direct"],
      expires_at: DateTime.add(DateTime.utc_now(:second), 60),
      obtained_at: DateTime.utc_now(:second)
    }
  end
end
