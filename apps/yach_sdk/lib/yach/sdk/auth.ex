defmodule Yach.SDK.Auth do
  @moduledoc """
  Credentials the host lends to plugin callbacks through their context.

  The host owns sign-in, storage and refresh. A plugin asks for a credential
  each time it needs one and never stores or refreshes it itself.
  """

  alias Yach.Error.Provider.ChatGPT
  alias Yach.Error.Provider.Claude

  @doc """
  Returns the credential Yach itself uses for `name`.

    * `:chatgpt` is the ChatGPT plan access token, for
      `POST https://api.openai.com/v1/responses`. Requests with it must stream
      and set `store: false`.
    * `:claude` is the Claude Pro/Max plan OAuth token.
    * Any other name is an API-key provider id, such as `:openai` or
      `:anthropic`: the key stored with `/login`, else the provider's
      environment variable.

  Plan tokens are refreshed by the host when they are about to expire, which
  can take a while, so the call waits up to a minute. Plan errors are
  `Yach.Error.Provider.ChatGPT` or `Yach.Error.Provider.Claude`, such as
  `:signed_out`. `{:error, :not_found}` means no API key is set for the
  provider; `{:error, :no_session}` means the context has no reachable host.
  """
  @spec credential(map(), atom()) ::
          {:ok, String.t()} | {:error, ChatGPT.t() | Claude.t() | :not_found | :no_session}
  def credential(%{server: server}, name) when is_pid(server) and is_atom(name) do
    GenServer.call(server, {:credential, name}, 60_000)
  catch
    :exit, _ -> {:error, :no_session}
  end

  def credential(_context, name) when is_atom(name), do: {:error, :no_session}
end
