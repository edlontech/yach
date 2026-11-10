defmodule Yach.MCP.OAuth.HTTP do
  @moduledoc """
  An `Assent.HTTPAdapter` over Quiver, used for the OAuth token and client
  registration requests. Requests go through the `Yach.MCP.Quiver` pool with
  a 10 s response limit, so a refresh finishes inside the caller's lease.
  Redirects are never followed.
  """
  @behaviour Assent.HTTPAdapter

  alias Assent.HTTPAdapter.HTTPResponse

  @opts [name: Yach.MCP.Quiver, receive_timeout: 10_000]

  @impl true
  def request(method, url, body, headers, _opts \\ []) do
    request =
      Enum.reduce(
        headers ++ [Assent.HTTPAdapter.user_agent_header()],
        Quiver.new(method, url),
        fn {key, value}, request -> Quiver.header(request, key, value) end
      )

    request = if body, do: Quiver.body(request, body), else: request

    case Quiver.request(request, @opts) do
      {:ok, %Quiver.Response{status: status, headers: headers, body: body}} ->
        {:ok,
         %HTTPResponse{status: status, headers: headers, body: IO.iodata_to_binary(body || "")}}

      {:error, error} ->
        {:error, error}
    end
  end
end
