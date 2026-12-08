defmodule Yach.Commands.MCP do
  @moduledoc """
  `/mcp`: shows each MCP server visible to the session as
  `id (scope): status, N tools[, reason]`, with one indented line per warning.

    * `/mcp reload` re-reads the global and project MCP config, adding,
      changing and removing servers to match the files, and lists config
      warnings, such as entries it skipped.
    * `/mcp reconnect ID` stops that server, drops its cached catalog and
      probes it again.
    * `/mcp refresh ID` re-reads that server's tools, keeping its cached
      catalog until the new one arrives.
    * `/mcp login ID` starts an OAuth sign-in: the authorization URL is opened
      in the client's browser and printed, and the outcome is reported when the
      sign-in ends. `/mcp login ID URL` completes it with the redirect URL
      pasted from a browser that cannot reach this machine.
    * `/mcp logout ID` deletes the stored sign-in and restarts the server.
  """
  @behaviour Yach.Command

  alias Yach.A2A.Directory
  alias Yach.MCP.Catalog
  alias Yach.MCP.OAuth

  @usage "usage: /mcp [reload | reconnect <id> | refresh <id> | login <id> [<redirect-url>] | logout <id>]"

  @impl true
  def name, do: "mcp"

  @impl true
  def description, do: "list MCP servers, reconnect, refresh tools, sign in or out"

  @impl true
  def call(args, context) do
    case String.split(args) do
      [] -> list(context)
      ["reload"] -> reload(context)
      ["reconnect", id] -> run("reconnect", id, &Catalog.reconnect/2, context)
      ["refresh", id] -> run("refresh", id, &Catalog.refresh/2, context)
      ["login", id] -> login(id, context)
      ["login", id, url] -> complete(id, url, context)
      ["logout", id] -> logout(id, context)
      _other -> {:error, @usage}
    end
  end

  defp reload(context) do
    Directory.reload(context.cwd)

    case Catalog.reload(context.cwd) do
      :ok ->
        warnings = Catalog.config_warnings(Yach.ProjectTrust.scope_keys(context.cwd))

        Yach.UI.notify(
          context,
          Enum.join(["reload: ok" | Enum.map(warnings, &"  warning: #{&1}")], "\n")
        )

      {:error, reason} ->
        Yach.UI.notify(context, "reload: #{inspect(reason)}")
    end
  end

  defp run(action, id, fun, context) do
    case fun.(context.cwd, id) do
      :ok ->
        Yach.UI.notify(context, "#{action} #{id}: ok")

      {:error, reason} when is_binary(reason) ->
        Yach.UI.notify(context, "#{action} #{id}: #{reason}")

      {:error, reason} ->
        Yach.UI.notify(context, "#{action} #{id}: #{inspect(reason)}")
    end
  end

  defp login(id, context) do
    notify = fn outcome -> Yach.UI.notify(context, outcome_text(id, outcome)) end

    with {:ok, target} <- Catalog.auth_target(context.cwd, id),
         {:ok, url} <- OAuth.start_login(target, notify) do
      Yach.UI.open_url(context, url)

      Yach.UI.notify(
        context,
        "Open this URL to sign in to #{id}: #{url}. If the browser cannot reach this " <>
          "machine, paste the final redirect URL with /mcp login #{id} <url>"
      )
    else
      {:error, message} -> Yach.UI.notify(context, "login #{id}: #{message}")
    end
  end

  defp complete(id, url, context) do
    with {:ok, target} <- Catalog.auth_target(context.cwd, id),
         :ok <- OAuth.complete_login(target.resource, url) do
      :ok
    else
      {:error, :invalid_url} ->
        Yach.UI.notify(context, "that URL does not match the pending sign-in for #{id}")

      {:error, :no_pending_login} ->
        Yach.UI.notify(context, "no sign-in in progress for #{id}; run /mcp login #{id}")

      {:error, message} ->
        Yach.UI.notify(context, "login #{id}: #{message}")
    end
  end

  defp logout(id, context) do
    with {:ok, target} <- Catalog.auth_target(context.cwd, id),
         :ok <- OAuth.logout(target.resource) do
      Yach.UI.notify(context, "signed out of #{id}")
    else
      {:error, message} -> Yach.UI.notify(context, "logout #{id}: #{message}")
    end
  end

  defp outcome_text(_id, {:signed_in, id}), do: "signed in to #{id}"
  defp outcome_text(id, {:login_failed, :cancelled}), do: "sign-in to #{id} cancelled"
  defp outcome_text(id, {:login_failed, :timeout}), do: "sign-in to #{id} timed out"
  defp outcome_text(id, {:login_failed, message}), do: "sign-in to #{id} failed: #{message}"

  defp list(context) do
    case Catalog.servers(Yach.ProjectTrust.scope_keys(context.cwd)) do
      [] -> Yach.UI.notify(context, "no MCP servers declared")
      servers -> Yach.UI.notify(context, Enum.map_join(servers, "\n", &line/1))
    end
  end

  defp line(server) do
    status = if server.enabled, do: server.status, else: :disabled
    head = "#{server.id} (#{server.scope}): #{status}, #{server.tool_count} tools"

    head =
      if server.disabled_count > 0, do: "#{head} (#{server.disabled_count} disabled)", else: head

    head = if server.reason, do: "#{head}, #{server.reason}", else: head
    Enum.join([head | Enum.map(server.warnings, &"  warning: #{&1}")], "\n")
  end
end
