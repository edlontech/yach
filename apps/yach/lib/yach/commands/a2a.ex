defmodule Yach.Commands.A2A do
  @moduledoc """
  `/a2a`: shows each A2A agent visible to the session as
  `id (scope): <card name>, N skills` or `id (scope): <error>`, then one
  indented line per config warning. Cards not yet cached are fetched first,
  for at most 10 seconds.

    * `/a2a reload` re-reads the global and project A2A config, drops the
      cached cards and lists the config warnings.
    * `/a2a login ID` starts an OAuth sign-in for an agent whose card asks for
      one: the authorization URL is opened in the client's browser and printed,
      and the outcome is reported when the sign-in ends. `/a2a login ID URL`
      completes it with the redirect URL pasted from a browser that cannot
      reach this machine.
    * `/a2a logout ID` deletes the agent's stored sign-in.
  """
  @behaviour Yach.Command

  alias Yach.A2A.Client
  alias Yach.A2A.Directory
  alias Yach.MCP.OAuth

  @usage "usage: /a2a [reload | login <id> [<redirect-url>] | logout <id>]"
  @card_budget 10_000

  @impl true
  def name, do: "a2a"

  @impl true
  def description, do: "list A2A agents, reload their config, sign in or out"

  @impl true
  def call(args, context) do
    case String.split(args) do
      [] -> list(context)
      ["reload"] -> reload(context)
      ["login", id] -> login(id, context)
      ["login", id, url] -> complete(id, url, context)
      ["logout", id] -> logout(id, context)
      _other -> {:error, @usage}
    end
  end

  defp list(context) do
    keys = Yach.ProjectTrust.scope_keys(context.cwd)
    deadline = System.monotonic_time(:millisecond) + @card_budget

    lines =
      case Directory.load_cards(keys, deadline) do
        [] -> ["no A2A agents declared"]
        agents -> Enum.map(agents, &Directory.line/1)
      end

    Yach.UI.notify(context, Enum.join(lines ++ warnings(keys), "\n"))
  end

  defp reload(context) do
    case Directory.reload(context.cwd, refresh: true) do
      :ok ->
        keys = Yach.ProjectTrust.scope_keys(context.cwd)
        Yach.UI.notify(context, Enum.join(["reload: ok" | warnings(keys)], "\n"))

      {:error, reason} ->
        Yach.UI.notify(context, "reload: #{inspect(reason)}")
    end
  end

  defp login(id, context) do
    notify = fn outcome -> Yach.UI.notify(context, outcome_text(id, outcome)) end

    with {:ok, target} <- login_target(id, context),
         {:ok, url} <- OAuth.start_login(target, notify) do
      Yach.UI.open_url(context, url)

      Yach.UI.notify(
        context,
        "Open this URL to sign in to #{id}: #{url}. If the browser cannot reach this " <>
          "machine, paste the final redirect URL with /a2a login #{id} <url>"
      )
    else
      {:error, message} -> Yach.UI.notify(context, "login #{id}: #{message}")
    end
  end

  defp complete(id, url, context) do
    with {:ok, resource} <- resource(id, context),
         :ok <- OAuth.complete_login(resource, url) do
      :ok
    else
      {:error, :invalid_url} ->
        Yach.UI.notify(context, "that URL does not match the pending sign-in for #{id}")

      {:error, :no_pending_login} ->
        Yach.UI.notify(context, "no sign-in in progress for #{id}; run /a2a login #{id}")

      {:error, message} ->
        Yach.UI.notify(context, "login #{id}: #{message}")
    end
  end

  defp logout(id, context) do
    with {:ok, resource} <- resource(id, context),
         :ok <- OAuth.logout(resource) do
      Yach.UI.notify(context, "signed out of #{id}")
    else
      {:error, message} -> Yach.UI.notify(context, "logout #{id}: #{message}")
    end
  end

  defp login_target(id, context) do
    with {:ok, declaration, card} <- agent(id, context),
         do: Yach.A2A.OAuth.login_target(declaration, card)
  end

  # Completing or signing out needs only where the tokens are kept, not the
  # authorization server, which may be down.
  defp resource(id, context) do
    with {:ok, declaration, card} <- agent(id, context),
         {:ok, %{oauth_resource: resource}} when is_binary(resource) <-
           Client.target(declaration, card) do
      {:ok, resource}
    else
      {:ok, _target} -> {:error, "#{id} does not use OAuth"}
      {:error, message} -> {:error, message}
    end
  end

  defp agent(id, context) do
    keys = Yach.ProjectTrust.scope_keys(context.cwd)
    deadline = System.monotonic_time(:millisecond) + @card_budget
    Directory.fetch(keys, id, deadline_ms: deadline)
  end

  defp outcome_text(id, {:signed_in, _resource}), do: "signed in to #{id}"
  defp outcome_text(id, {:login_failed, :cancelled}), do: "sign-in to #{id} cancelled"
  defp outcome_text(id, {:login_failed, :timeout}), do: "sign-in to #{id} timed out"
  defp outcome_text(id, {:login_failed, message}), do: "sign-in to #{id} failed: #{message}"

  defp warnings(keys), do: Enum.map(Directory.config_warnings(keys), &"  warning: #{&1}")
end
