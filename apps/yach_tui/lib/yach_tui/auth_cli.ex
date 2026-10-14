defmodule YachTui.AuthCLI do
  @moduledoc """
  The `yach auth` command line: `login`, `logout` and `status` for the ChatGPT
  subscription, usable before any session exists.

  `login` prints the authorization URL and the paste prompt, starts opening
  the browser, and then waits for whichever comes first: the browser reaching
  the loopback callback, or the redirect address pasted on stdin. Stdin is
  read by a separate process that is killed once the outcome arrives. When
  `auth:` names a registered process, that process is monitored and its exit
  ends the login with an error instead of waiting forever.

  Options exist for tests: `auth:` (default `Yach.Auth.ChatGPT`), `browser:`
  (default `YachTui.Browser`) and `gets:` (default `IO.gets/1`).
  """

  alias Sycophant.Error.Invalid.OAuthFailed

  @usage "usage: yach auth login | logout | status"
  @interrupted "sign-in was interrupted, run mix yach.auth login again"

  @doc "Runs one subcommand, printing its outcome."
  @spec main([String.t()], keyword()) :: :ok | {:error, String.t()}
  def main(argv, opts \\ []) do
    auth = Keyword.get(opts, :auth, Yach.Auth.ChatGPT)

    case argv do
      ["login"] -> login(auth, opts)
      ["logout"] -> logout(auth.logout())
      ["status"] -> status(auth.status())
      _ -> {:error, @usage}
    end
  end

  defp login(auth, opts) do
    server_ref = monitor_server(auth)

    try do
      case auth.start_login(self()) do
        {:ok, url} -> await_login(auth, url, server_ref, opts)
        {:error, reason} -> {:error, start_failure(reason)}
      end
    after
      if server_ref, do: Process.demonitor(server_ref, [:flush])
    end
  end

  defp monitor_server(auth) do
    case Process.whereis(auth) do
      nil -> nil
      pid -> Process.monitor(pid)
    end
  end

  defp await_login(auth, url, server_ref, opts) do
    browser = Keyword.get(opts, :browser, YachTui.Browser)
    gets = Keyword.get(opts, :gets, &IO.gets/1)

    IO.puts("Open this URL to sign in to ChatGPT:")
    IO.puts(url)
    IO.puts("If the browser cannot reach this machine, paste the address it was redirected to:")
    browser.open(url)

    {reader, ref} = spawn_monitor(fn -> read_lines(auth, gets) end)

    try do
      receive do
        {Yach.Auth.ChatGPT, {:signed_in, info}} -> signed_in(info)
        {Yach.Auth.ChatGPT, {:login_failed, reason}} -> {:error, failure(reason)}
        {:DOWN, ^server_ref, :process, _pid, _reason} -> {:error, @interrupted}
      end
    after
      Process.exit(reader, :kill)

      receive do
        {:DOWN, ^ref, :process, ^reader, _reason} -> :ok
      end
    end
  end

  defp read_lines(auth, gets) do
    case gets.("") do
      line when is_binary(line) ->
        paste(auth, String.trim(line))
        read_lines(auth, gets)

      _eof_or_error ->
        :ok
    end
  end

  defp paste(_auth, ""), do: :ok

  defp paste(auth, url) do
    case auth.complete_login(url) do
      {:error, :invalid_url} ->
        IO.puts("That is not the redirect address of this sign-in; paste it again:")

      {:error, :no_pending_login} ->
        IO.puts("no sign-in in progress, run mix yach.auth login again")

      :ok ->
        :ok
    end
  end

  defp signed_in(%{plan_usage?: true} = info),
    do: IO.puts("#{identity(info.email)} (ChatGPT plan usage enabled)")

  defp signed_in(info) do
    IO.puts(
      "#{identity(info.email)}, but ChatGPT plan usage was not granted; " <>
        "run mix yach.auth login again to re-authorize"
    )
  end

  defp start_failure(:login_unavailable), do: "ChatGPT sign-in is unavailable"
  defp start_failure(error) when is_exception(error), do: Exception.message(error)
  defp start_failure(reason), do: "could not start ChatGPT sign-in: #{inspect(reason)}"

  defp failure(%OAuthFailed{code: "access_denied"}), do: "sign-in cancelled"
  defp failure(:cancelled), do: "sign-in cancelled"
  defp failure(:timeout), do: "sign-in timed out"
  defp failure(error) when is_exception(error), do: Exception.message(error)

  defp logout(:ok), do: IO.puts("Signed out of ChatGPT")

  defp logout({:error, :sign_out_failed}),
    do: {:error, "could not sign out of ChatGPT, try again"}

  defp status(:signed_out), do: IO.puts("Not signed in to ChatGPT")

  defp status({:signed_in, info}) do
    usage = if info.plan_usage?, do: "yes", else: "no"
    expires_at = DateTime.to_iso8601(info.expires_at)
    IO.puts("#{identity(info.email)}; plan usage: #{usage}; token expires at #{expires_at}")
  end

  defp identity(nil), do: "Signed in"
  defp identity(email), do: "Signed in as #{email}"
end
