defmodule YachTui.AuthCLITest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias YachTui.AuthCLI

  defmodule FakeAuth do
    @moduledoc false
    def logout, do: Process.get(:logout, :ok)
    def status, do: Process.get(:status, :signed_out)

    def complete_login("https://example.com/callback") do
      send(
        Process.get(:subscriber),
        {Yach.Auth.ChatGPT, {:signed_in, %{email: "paste@example.com", plan_usage?: true}}}
      )

      :ok
    end

    def complete_login("https://example.com/stale"), do: {:error, :no_pending_login}
    def complete_login(_url), do: {:error, :invalid_url}

    def start_login(subscriber) do
      start_login(subscriber, Process.get(:start_error))
    end

    defp start_login(_subscriber, {:error, _reason} = error), do: error

    defp start_login(subscriber, nil) do
      outcome =
        Process.get(:outcome, {:signed_in, %{email: "user@example.com", plan_usage?: true}})

      if outcome != :pending, do: send(subscriber, {Yach.Auth.ChatGPT, outcome})
      {:ok, "https://example.com/authorize"}
    end
  end

  defmodule FakeBrowser do
    @moduledoc false
    def open(url) do
      IO.puts("<browser opened>")
      send(self(), {:opened, url})
      :ok
    end
  end

  defmodule DyingAuth do
    @moduledoc false
    def start_login(_subscriber) do
      send(Process.whereis(__MODULE__), :die)
      {:ok, "https://example.com/authorize"}
    end
  end

  test "loopback success prints the URL and paste prompt before opening the browser" do
    {:ok, output} = run_login()
    assert_received {:opened, "https://example.com/authorize"}

    assert output =~
             "Open this URL to sign in to ChatGPT:\nhttps://example.com/authorize\n" <>
               "If the browser cannot reach this machine, paste the address it was redirected to:\n" <>
               "<browser opened>\n"

    assert output =~ "Signed in as user@example.com (ChatGPT plan usage enabled)"
  end

  @tag timeout: 1000
  test "a sign-in server that dies while waiting interrupts the login" do
    server =
      spawn(fn ->
        receive do
          :die -> :ok
        end
      end)

    Process.register(server, DyingAuth)

    assert {{:error, "sign-in was interrupted, run mix yach.auth login again"}, _output} =
             run_login(auth: DyingAuth)
  end

  test "a pasted line without a pending sign-in says so" do
    Process.put(:outcome, :pending)
    parent = self()

    gets = fn _ ->
      case Process.get(:pasted) do
        nil ->
          Process.put(:pasted, true)
          "https://example.com/stale\n"

        true ->
          send(parent, {Yach.Auth.ChatGPT, {:login_failed, :timeout}})
          Process.sleep(:infinity)
      end
    end

    assert {{:error, "sign-in timed out"}, output} = run_login(gets: gets)
    assert output =~ "no sign-in in progress, run mix yach.auth login again"
  end

  test "pasted input skips blank lines and retries invalid URLs before success" do
    Process.put(:outcome, :pending)
    parent = self()

    gets = fn _ ->
      Process.put(:subscriber, parent)

      [line | rest] =
        Process.get(:lines, ["  \n", "invalid\n", " https://example.com/callback \n", :eof])

      Process.put(:lines, rest)
      line
    end

    assert {:ok, output} = run_login(gets: gets)
    assert output =~ "That is not the redirect address of this sign-in; paste it again:"
    assert output =~ "Signed in as paste@example.com (ChatGPT plan usage enabled)"
  end

  @tag timeout: 1000
  test "login failures return cancellation, timeout or the exception message" do
    for {reason, message} <- [
          {%Sycophant.Error.Invalid.OAuthFailed{code: "access_denied"}, "sign-in cancelled"},
          {:timeout, "sign-in timed out"},
          {:cancelled, "sign-in cancelled"},
          {%RuntimeError{message: "exchange failed"}, "exchange failed"}
        ] do
      Process.put(:outcome, {:login_failed, reason})
      assert {{:error, ^message}, _} = run_login()
    end
  end

  test "missing plan usage requests reauthorization, including an absent email" do
    for email <- ["user@example.com", nil] do
      Process.put(:outcome, {:signed_in, %{email: email, plan_usage?: false}})
      assert {:ok, output} = run_login()
      identity = if email, do: "Signed in as user@example.com", else: "Signed in"

      assert output =~
               "#{identity}, but ChatGPT plan usage was not granted; run mix yach.auth login again to re-authorize"
    end
  end

  test "an outcome stops a blocked stdin reader" do
    Process.put(:outcome, :pending)
    parent = self()

    gets = fn _ ->
      send(parent, {:reader, self()})
      send(parent, {Yach.Auth.ChatGPT, {:signed_in, %{email: nil, plan_usage?: true}}})
      Process.sleep(:infinity)
    end

    assert {:ok, output} = run_login(gets: gets)
    assert output =~ "Signed in (ChatGPT plan usage enabled)"
    assert_received {:reader, reader}
    refute Process.alive?(reader)
  end

  defp run_login(opts \\ []) do
    with_io(fn ->
      AuthCLI.main(
        ["login"],
        Keyword.merge(
          [auth: FakeAuth, browser: FakeBrowser, gets: fn _ -> :eof end],
          opts
        )
      )
    end)
  end

  test "a login that cannot start returns a message" do
    for {reason, message} <- [
          {:login_unavailable, "ChatGPT sign-in is unavailable"},
          {:eaddrinuse, "could not start ChatGPT sign-in: :eaddrinuse"},
          {%RuntimeError{message: "authorize failed"}, "authorize failed"}
        ] do
      Process.put(:start_error, {:error, reason})
      assert {{:error, ^message}, ""} = run_login()
    end
  end

  test "unknown arguments return usage" do
    for argv <- [[], ["bogus"], ["login", "extra"], ["--unknown"]] do
      assert {:error, "usage: yach auth login | logout | status"} = AuthCLI.main(argv)
    end
  end

  test "status reports whether the account is signed in" do
    assert {:ok, "Not signed in to ChatGPT\n"} =
             with_io(fn -> AuthCLI.main(["status"], auth: FakeAuth) end)

    Process.put(
      :status,
      {:signed_in,
       %{email: "user@example.com", plan_usage?: true, expires_at: ~U[2026-10-14 18:00:00Z]}}
    )

    assert {:ok,
            "Signed in as user@example.com; plan usage: yes; token expires at 2026-10-14T18:00:00Z\n"} =
             with_io(fn -> AuthCLI.main(["status"], auth: FakeAuth) end)

    Process.put(
      :status,
      {:signed_in, %{email: nil, plan_usage?: false, expires_at: ~U[2026-10-14 18:00:00Z]}}
    )

    assert {:ok, "Signed in; plan usage: no; token expires at 2026-10-14T18:00:00Z\n"} =
             with_io(fn -> AuthCLI.main(["status"], auth: FakeAuth) end)
  end

  test "logout failure keeps the retry instruction" do
    Process.put(:logout, {:error, :sign_out_failed})

    assert {{:error, "could not sign out of ChatGPT, try again"}, ""} =
             with_io(fn -> AuthCLI.main(["logout"], auth: FakeAuth) end)
  end

  test "logout reports success" do
    assert {:ok, "Signed out of ChatGPT\n"} =
             with_io(fn -> AuthCLI.main(["logout"], auth: FakeAuth) end)
  end
end
